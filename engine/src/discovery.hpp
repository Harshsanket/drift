// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <algorithm>
#include <atomic>
#include <cstdint>

namespace drift_discovery {
// The embedded engine owns one session per process. libtorrent handles
// rebinding on its network thread. Defer retries to the engine tick.
inline std::atomic<unsigned> networkChanges{0};

// Limit new outbound attempts only. Never evict peers to enforce a
// transient budget. Recover gradually after disk or socket pressure.
inline std::atomic<int> attemptDivisor{1};
struct Pressure {
  int level = 1;
  int clearTicks = 0;
  int sample(std::int64_t rate, int cap, std::int64_t pending,
             std::int64_t bytes, std::int64_t jobs, int connections) {
    // A normal startup burst can have several dozen handshakes in flight.
    // Scale socket pressure with the session budget, retaining a hard ceiling.
    int const threshold = std::clamp(connections / 4, 32, 128);
    int const demand = bytes >= 8*1024*1024 || jobs >= 128 || pending >= threshold ? 4 :
      (cap > 0 && rate >= cap * 0.95) || (connections >= 8 && pending >= connections / 2) ? 2 : 1;
    if (demand >= level) { level = demand; clearTicks = 0; }
    else if (++clearTicks >= 3) { level /= 2; clearTicks = 0; }
    return level;
  }
};

inline int attempts(int configured, int divisor) {
  return configured <= 0 ? configured : 1 + (configured - 1) / divisor;
}

// Soft ceiling for routine dials under sustained pressure. Keep at least
// one exploration slot per tick for starved torrents in large queues.
inline int dialBudget(int configured, int divisor, int current, int maximum) {
  auto const rate = attempts(configured, divisor);
  if (rate <= 0 || divisor == 1 || maximum <= 32) return rate;
  int const target = 32 + (maximum - 32) / divisor;
  if (current >= target) return 1;
  return rate > target - current ? target - current : rate;
}

inline bool protectedPeer(long silent, std::int64_t downloaded, std::int64_t uploaded) {
  return silent < (downloaded || uploaded ? 150 : 45);
}

struct Retry {
  std::int64_t weakSince = 0;
  std::int64_t next = 0;
  unsigned attempts = 0;
  unsigned generation = 0;

  bool settling = false;
  bool due(std::int64_t now, unsigned network, int peers, int rate) {
    if (network != generation) {
      generation = network;
      settling = true;
      attempts = 0;
      weakSince = now;
      next = now + 5;
    }
    if ((peers >= 5 && rate > 0) || rate >= 32768) {
      weakSince = 0;
      settling = false;
      attempts = 0;
      return false;
    }
    if (!weakSince) weakSince = now;
    if (now < next || attempts >= 3) return false;
    if (now - weakSince < (settling ? 5 : peers ? 45 : 20)) return false;
    settling = false;
    next = now + (120 << attempts++);
    return true;
  }
};

inline bool replaceIdle(int count, int limit, int cutoff, int candidates,
                        long age, int download, int upload, bool pending) {
  return limit >= 6 && count >= 6 && count >= limit * 0.01 * cutoff &&
         candidates > 0 && age >= 90 && !download && !upload && !pending;
}
}
