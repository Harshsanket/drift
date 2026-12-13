// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include <atomic>
#include <map>
#include <mutex>
#include <string>
#include <utility>

namespace drift_limits {
using Limits = std::map<std::string, std::pair<int,int>>;
inline std::mutex lock;
inline Limits configured;
inline std::atomic<unsigned> revision{0};
inline void publish(Limits const& limits) {
    std::lock_guard<std::mutex> guard(lock);
    configured = limits;
    ++revision;
}
}
