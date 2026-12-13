// Prefer a lightly loaded eligible adapter for TCP peers. Rotate ties and
// periodically probe every configured route, including after a link change.
auto const start = m_interface_index++;
std::size_t chosen = start;
if (m_outgoing_interfaces.size() > 1
    && m_settings.get_int(settings_pack::proxy_type) == settings_pack::none)
{
    auto best = m_connections.size() + 1;
    bool rotatingRouteAvailable = false;
    for (std::size_t offset = 0; offset < m_outgoing_interfaces.size(); ++offset)
    {
        auto const index = (start + offset) % m_outgoing_interfaces.size();
        auto const& name = m_outgoing_interfaces[index];
        error_code parse_error;
        auto const ip = make_address(name.c_str(), parse_error);
        auto const route = std::find_if(m_cached_interfaces.begin(), m_cached_interfaces.end(),
            [&](ip_interface const& iface) {
                return iface.interface_address.is_v4() == remote_address.is_v4()
                    && (parse_error ? name == iface.name : ip == iface.interface_address);
            });
        if (route == m_cached_interfaces.end()) continue;
        if (offset == 0) rotatingRouteAvailable = true;
        auto const count = std::size_t(std::count_if(m_connections.begin(), m_connections.end(),
            [&](auto const& peer) {
                return peer->local_endpoint().address() == route->interface_address;
            }));
        if (count < best) { best = count; chosen = index; }
    }
    // No established peers may indicate a dead link. Retain round-robin
    // probing until both links have answered instead of starving the live one.
    if (best == 0 && rotatingRouteAvailable) chosen = start;
}
auto const& ifname = m_outgoing_interfaces[chosen];
