// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <atomic>
#include <cstdint>

namespace drift_discovery {
// The embedded engine owns one session per process. libtorrent handles
// rebinding on its network thread. Defer retries to the engine tick.
inline std::atomic<unsigned> networkChanges{0};

struct Retry {
  std::int64_t weakSince = 0;
  std::int64_t next = 0;
  unsigned attempts = 0;
  unsigned generation = 0;

  bool due(std::int64_t now, unsigned network, int peers, int rate) {
    if (network != generation) {
      generation = network;
      attempts = 0;
      weakSince = now;
      next = now + 5;
    }
    if (peers >= 5 || rate >= 32768) {
      weakSince = 0;
      attempts = 0;
      return false;
    }
    if (!weakSince) weakSince = now;
    if (now < next || attempts >= 3) return false;
    if (now - weakSince < (network && !attempts ? 5 : peers ? 45 : 20)) return false;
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
