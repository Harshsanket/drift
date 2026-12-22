// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <string>
#include <string_view>
#include <sstream>
#include <unistd.h>
#include <sys/socket.h>

namespace drift_binding {
inline bool isTunnel(std::string const& name) {
  for (std::string_view prefix : {"utun", "ipsec", "tun", "tap", "ppp", "wg"}) {
    if (name.compare(0, prefix.size(), prefix) == 0 && name.size() > prefix.size() &&
        name.find_first_not_of("0123456789", prefix.size()) == std::string::npos) return true;
  }
  return false;
}

// UDP connect selects a source address without sending a datagram. Require
// both halves of IPv4 space to use the same adapter, ignoring idle tunnels.
inline std::string defaultTunnel() {
#ifdef __APPLE__
  ifaddrs* list = nullptr;
  if (getifaddrs(&list) != 0) return {};
  std::string result;
  for (auto p = list; p; p = p->ifa_next) {
    if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET ||
        !(p->ifa_flags & IFF_UP) || !isTunnel(p->ifa_name)) continue;
    auto const addr = reinterpret_cast<sockaddr_in*>(p->ifa_addr)->sin_addr.s_addr;
    auto uses = [addr](char const* destination) {
      int fd = socket(AF_INET, SOCK_DGRAM, 0);
      if (fd < 0) return false;
      sockaddr_in target{}, local{};
      target.sin_len = sizeof(target);
      target.sin_family = AF_INET;
      target.sin_port = htons(443);
      inet_pton(AF_INET, destination, &target.sin_addr);
      socklen_t size = sizeof(local);
      bool ok = connect(fd, reinterpret_cast<sockaddr*>(&target), sizeof(target)) == 0 &&
          getsockname(fd, reinterpret_cast<sockaddr*>(&local), &size) == 0 &&
          local.sin_addr.s_addr == addr;
      close(fd);
      return ok;
    };
    if (uses("1.1.1.1") && uses("208.67.222.222")) {
      result = p->ifa_name;
      break;
    }
  }
  freeifaddrs(list);
  return result;
#else
  return {};
#endif
}

// macOS tunnel devices must never share a peer rotation with a physical NIC.
// Normalize older profiles that set only one side of the binding.
inline void restrictTunnel(std::string& listen, std::string& outgoing) {
  std::string tunnel;
  if (isTunnel(listen)) tunnel = listen;
  std::istringstream names(outgoing);
  for (std::string name; tunnel.empty() && std::getline(names, name, ',');) {
    auto first = name.find_first_not_of(" \t");
    if (first == std::string::npos) continue;
    name = name.substr(first, name.find_last_not_of(" \t") - first + 1);
    if (isTunnel(name)) tunnel = name;
  }
  if (!tunnel.empty()) listen = outgoing = tunnel;
}

// Only a single explicitly bound interface is a kill switch. Independent
// multi-network routing must keep working when one of its paths drops.
inline std::string identity(std::string const& name) {
  if (name.empty() || name.size() >= IFNAMSIZ) return {};
  ifaddrs* list = nullptr;
  if (getifaddrs(&list) != 0) return {};
  std::string result;
  for (auto p = list; p; p = p->ifa_next) {
    if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET || name != p->ifa_name ||
        (p->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
    auto ip = ntohl(reinterpret_cast<sockaddr_in*>(p->ifa_addr)->sin_addr.s_addr);
    auto index = if_nametoindex(p->ifa_name);
    if (!index || !ip || (ip >> 16) == 0xa9fe) continue;
    result = std::to_string(index) + ":" + std::to_string(ip);
    break;
  }
  freeifaddrs(list);
  return result;
}
}
