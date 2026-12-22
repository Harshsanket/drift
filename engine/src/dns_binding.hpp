// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <atomic>
#include <cstdint>

namespace drift_dns {
// One libtorrent session per engine. Publish the interface before creating
// sockets, and change the generation when the same adapter gains a new IP.
inline std::atomic<std::uint64_t> route{0};
inline constexpr std::uint32_t unavailable = UINT32_MAX;
inline std::atomic<std::uint32_t> profileDNS{0};
inline std::atomic<bool> ipv4Only{false};
inline void publish(std::uint32_t index, std::uint32_t dns = 0, bool restricted = false) {
  auto const serial = (route.load() >> 32) + 1;
  route.store((serial << 32) | unavailable);
  profileDNS.store(dns);
  ipv4Only.store(restricted);
  route.store((serial << 32) | index);
}
}
