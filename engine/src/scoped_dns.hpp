// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include "dns_binding.hpp"
#include <dns_sd.h>
#include <boost/asio/ip/udp.hpp>
#include <arpa/nameser.h>
#include <resolv.h>
#include <array>
#include <boost/asio/posix/stream_descriptor.hpp>
#include <boost/asio/steady_timer.hpp>
#include <libtorrent/aux_/resolver_interface.hpp>
#include <unistd.h>
#include <cstring>
#include <utility>

namespace drift_dns {
// A scoped lookup cannot use the host resolver as a fallback. DNSService owns
// its socket, so Asio watches a duplicate and never reads DNS packets itself.
class Query : public std::enable_shared_from_this<Query> {
  using Address = libtorrent::address;
  using Handler = libtorrent::aux::resolver_interface::callback_t;
  using Error = libtorrent::error_code;
  using Descriptor = boost::asio::posix::stream_descriptor;
  using UDP = boost::asio::ip::udp;
  UDP::socket socket;
  std::array<unsigned char, 512> question{};
  std::array<unsigned char, 4096> reply{};
  Descriptor reader;
  boost::asio::steady_timer deadline;
  DNSServiceRef service = nullptr;
  std::uint64_t const generation;
  Handler handler;
  std::vector<Address> addresses;
  bool complete = false;

  static void receive(DNSServiceRef, DNSServiceFlags flags, std::uint32_t, DNSServiceErrorType err,
                      char const*, sockaddr const* addr, std::uint32_t, void* context) {
    auto& self = *static_cast<Query*>(context);
    if (!err && addr && (flags & kDNSServiceFlagsAdd)) {
      if (addr->sa_family == AF_INET) {
        auto const* a = reinterpret_cast<sockaddr_in const*>(addr);
        self.addresses.emplace_back(boost::asio::ip::address_v4(ntohl(a->sin_addr.s_addr)));
      } else if (!ipv4Only.load() && addr->sa_family == AF_INET6) {
        auto const* a = reinterpret_cast<sockaddr_in6 const*>(addr);
        boost::asio::ip::address_v6::bytes_type bytes;
        std::memcpy(bytes.data(), &a->sin6_addr, bytes.size());
        self.addresses.emplace_back(boost::asio::ip::address_v6(bytes, a->sin6_scope_id));
      }
    }
    if (!(flags & kDNSServiceFlagsMoreComing) && !self.addresses.empty()) self.complete = true;
  }

  void finish(Error error) {
    if (!handler) return;
    if (route.load() != generation) error = boost::asio::error::operation_aborted;
    Error ignored;
    socket.close(ignored);
    reader.close(ignored);
    deadline.cancel();
    if (service) { DNSServiceRefDeallocate(service); service = nullptr; }
    if (error) addresses.clear();
    auto done = std::exchange(handler, {});
    done(error, addresses);
  }

  // The app-private interface deliberately has no system DNS service.
  // Use only the WireGuard profile resolver, on the bound UDP socket.
  void profileLookup(std::string const& host, unsigned index, unsigned server) {
    auto fail = boost::asio::error::host_not_found;
    struct __res_state state{};
    if (res_ninit(&state)) return finish(fail);
    int size = res_nmkquery(&state, ns_o_query, host.c_str(), ns_c_in, ns_t_a,
                            nullptr, 0, nullptr, question.data(), int(question.size()));
    res_ndestroy(&state);
    if (size < NS_HFIXEDSZ) return finish(fail);
    arc4random_buf(question.data(), 2);
    Error ec;
    socket.open(UDP::v4(), ec);
    if (ec || setsockopt(socket.native_handle(), IPPROTO_IP, IP_BOUND_IF, &index, sizeof(index)))
      return finish(fail);
    socket.connect(UDP::endpoint(boost::asio::ip::address_v4(ntohl(server)), 53), ec);
    if (ec || generation != route.load()) return finish(fail);
    deadline.expires_after(std::chrono::seconds(3));
    deadline.async_wait([self = shared_from_this()](Error e) {
      if (!e) self->finish(boost::asio::error::timed_out);
    });
    socket.async_send(boost::asio::buffer(question.data(), size),
      [self = shared_from_this(), size](Error e, std::size_t) {
        if (!self->handler) return;
        if (e) return self->finish(e);
        self->socket.async_receive(boost::asio::buffer(self->reply),
          [self, size](Error error, std::size_t n) {
            if (!self->handler) return;
            ns_msg msg{};
            auto q = self->question.data(), a = self->reply.data();
            if (error || n < NS_HFIXEDSZ || std::memcmp(q, a, 2) ||
                ns_initparse(a, int(n), &msg) || !ns_msg_getflag(msg, ns_f_qr) ||
                ns_msg_getflag(msg, ns_f_tc) || ns_msg_getflag(msg, ns_f_rcode) ||
                res_queriesmatch(q, q + size, a, a + n) != 1)
              return self->finish(boost::asio::error::host_not_found);
            for (int i = 0; i < ns_msg_count(msg, ns_s_an); ++i) {
              ns_rr rr{};
              if (ns_parserr(&msg, ns_s_an, i, &rr)) break;
              if (ns_rr_class(rr) != ns_c_in || ns_rr_type(rr) != ns_t_a || ns_rr_rdlen(rr) != 4) continue;
              boost::asio::ip::address_v4::bytes_type bytes{};
              std::memcpy(bytes.data(), ns_rr_rdata(rr), 4);
              self->addresses.emplace_back(boost::asio::ip::address_v4(bytes));
            }
            if (self->addresses.empty()) return self->finish(boost::asio::error::host_not_found);
            self->finish({});
          });
      });
  }

  void wait() {
    reader.async_wait(Descriptor::wait_read, [self = shared_from_this()](Error e) {
      if (!self->handler) return;
      if (e || route.load() != self->generation || DNSServiceProcessResult(self->service))
        self->finish(boost::asio::error::host_not_found);
      else if (self->complete) self->finish({});
      else self->wait();
    });
  }

public:
  Query(boost::asio::io_context& io, std::uint64_t key, Handler h)
    : socket(io), reader(io), deadline(io), generation(key), handler(std::move(h)) {}
  ~Query() { if (service) DNSServiceRefDeallocate(service); }
  void start(std::string const& host) {
    auto index = static_cast<std::uint32_t>(generation);
    auto dns = profileDNS.load();
    if (generation != route.load() || index == 0 || index == unavailable)
      return finish(boost::asio::error::operation_aborted);
    if (dns) return profileLookup(host, index, dns);
    if (
        DNSServiceGetAddrInfo(&service, kDNSServiceFlagsTimeout, index, ipv4Only.load() ? kDNSServiceProtocol_IPv4 : 0,
                              host.c_str(), receive, this) != kDNSServiceErr_NoError) {
      finish(boost::asio::error::host_not_found);
      return;
    }
    int fd = dup(DNSServiceRefSockFD(service));
    Error ec;
    if (fd >= 0) reader.assign(fd, ec);
    if (fd < 0 || ec) {
      if (fd >= 0) ::close(fd);
      finish(boost::asio::error::no_descriptors);
      return;
    }
    deadline.expires_after(std::chrono::seconds(5));
    deadline.async_wait([self = shared_from_this()](Error error) {
      if (!error) self->finish(boost::asio::error::timed_out);
    });
    wait();
  }
};
}
