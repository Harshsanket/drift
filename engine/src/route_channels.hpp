// SPDX-License-Identifier: BSD-3-Clause
#pragma once
#include "route_limits.hpp"
#include <libtorrent/aux_/peer_class_set.hpp>
#include <libtorrent/address.hpp>
#include <algorithm>

namespace drift_limits {
// One network thread per embedded libtorrent session. Class objects must
// survive outstanding bandwidth requests, including when a cap is removed.
struct Channels {
    std::map<lt::address, std::string> names;
    std::map<std::string, lt::peer_class_t> classes;
    unsigned seen = 0;
    bool refresh = false;

    bool sync(lt::peer_class_pool& pool) {
        if (seen == revision.load()) return false;
        std::lock_guard<std::mutex> guard(lock);
        for (auto const& [name, id] : classes) {
            if (configured.count(name)) continue;
            pool.at(id)->set_download_limit(0);
            pool.at(id)->set_upload_limit(0);
        }
        for (auto const& [name, rates] : configured) {
            if (!classes.count(name)) {
                if (std::none_of(names.begin(), names.end(),
                    [&](auto const& entry) { return entry.second == name; })) continue;
                classes.emplace(name, pool.new_peer_class("adapter " + name));
            }
            auto* channel = pool.at(classes.at(name));
            channel->set_download_limit(rates.first * 1024);
            channel->set_upload_limit(rates.second * 1024);
        }
        refresh = true;
        seen = revision.load();
        return true;
    }

    void bind(lt::aux::peer_class_set& peer, lt::peer_class_pool& pool, lt::address const& address) {
        sync(pool);
        auto const route = names.find(address);
        if (route == names.end()) return;
        auto const found = classes.find(route->second);
        if (found != classes.end() && !peer.has_class(found->second))
            peer.add_class(pool, found->second);
    }
};
inline Channels& channels() { static thread_local Channels state; return state; }
}
