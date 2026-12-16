// Extra turnover only at capacity with alternate peers available. Leave
// slow but productive peers, pending blocks and small swarms alone.
{
    static thread_local time_point next_probe{};
    if (!m_abort && now >= next_probe && m_settings.get_int(settings_pack::peer_turnover) > 0)
    {
        next_probe = now + seconds(60);
        int budget = 4;
        for (auto const& item : m_torrents)
        {
            auto& t = *item;
            if (t.is_paused() || t.is_finished() || t.num_peers() < 6 || !t.num_connect_candidates()) continue;
            peer_connection* idle = nullptr;
            for (auto* p : t)
            {
                if (p->is_connecting() || p->is_disconnecting() || p->is_seed()) continue;
                if (drift_discovery::protectedPeer(total_seconds(now - p->last_received()),
                        p->statistics().total_payload_download(), p->statistics().total_payload_upload())) continue;
                if (!drift_discovery::replaceIdle(t.num_peers(), t.max_connections(),
                        m_settings.get_int(settings_pack::peer_turnover_cutoff), t.num_connect_candidates(),
                        total_seconds(now - p->connected_time()), p->statistics().download_payload_rate(),
                        p->statistics().upload_payload_rate(), !p->download_queue().empty() ||
                        !p->request_queue().empty() || !p->upload_queue().empty())) continue;
                if (!idle || p->last_received() < idle->last_received()) idle = p;
            }
            if (!idle) continue;
            idle->disconnect(errors::optimistic_disconnect, operation_t::bittorrent);
            if (--budget == 0) break;
        }
    }
}
