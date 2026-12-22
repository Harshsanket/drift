cmake_minimum_required(VERSION 3.20)
project(drift-engine LANGUAGES CXX)

# Drift embedded torrent engine (EMBEDDED-ENGINE.md §4, D19/D20).
# The engine is a standalone C++17 executable. Everything under engine/ is
# BSD-3 only: libtorrent is vendored as a pinned submodule; qBittorrent and
# search-plugins sources are never built, linked, or bundled here.

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_DEPLOYMENT_TARGET "26.0" CACHE STRING "macOS deployment target")

# D20: arm64-only distribution.
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
  set(CMAKE_OSX_ARCHITECTURES arm64)
endif()

# Static libtorrent, no optional tooling compiled into our build.
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(build_tests OFF CACHE BOOL "" FORCE)
set(build_examples OFF CACHE BOOL "" FORCE)
set(build_tools OFF CACHE BOOL "" FORCE)
set(python-bindings OFF CACHE BOOL "" FORCE)
set(webtorrent OFF CACHE BOOL "" FORCE)

# Homebrew is the supported build environment on this Mac (README).
# Ship a self-contained binary: static Boost + OpenSSL (D20 DMG must not
# depend on Homebrew dylibs at the user's machine).
set(Boost_USE_STATIC_LIBS ON)
set(OPENSSL_USE_STATIC_LIBS TRUE)
find_package(Boost 1.70 REQUIRED COMPONENTS json)
find_package(OpenSSL REQUIRED)

if(APPLE)
  add_compile_options($<$<CONFIG:Release>:-g>)
endif()

add_subdirectory(third_party/libtorrent EXCLUDE_FROM_ALL)

# Generate a patched source in the build directory, leaving the pinned checkout clean.
set(session_source "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/src/session_impl.cpp")
set(route_source "${CMAKE_CURRENT_SOURCE_DIR}/src/peer_routes.inc")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${session_source}" "${route_source}")
file(READ "${session_source}" session_code)
file(READ "${route_source}" route_code)
set(binding "std::string const& ifname = m_outgoing_interfaces[m_interface_index++];")
string(FIND "${session_code}" "${binding}" binding_position)
if(binding_position EQUAL -1)
  message(FATAL_ERROR "Review the peer binding hook for this libtorrent version")
endif()
string(REPLACE "${binding}" "${route_code}" session_code "${session_code}")
set(peer_source "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/src/peer_connection.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${peer_source}")
file(READ "${peer_source}" peer_code)
function(drift_hook source anchor replacement)
  string(FIND "${${source}}" "${anchor}" position)
  if(position EQUAL -1)
    message(FATAL_ERROR "Review libtorrent hook: ${anchor}")
  endif()
  string(REPLACE "${anchor}" "${replacement}" patched "${${source}}")
  set(${source} "${patched}" PARENT_SCOPE)
endfunction()
drift_hook(session_code "int max_connections = m_settings.get_int(settings_pack::connection_speed);"
  "int max_connections = drift_discovery::dialBudget(m_settings.get_int(settings_pack::connection_speed), drift_discovery::attemptDivisor.load(), num_connections(), m_settings.get_int(settings_pack::connections_limit));")
set(idle_source "${CMAKE_CURRENT_SOURCE_DIR}/src/idle_peers.inc")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${idle_source}")
file(READ "${idle_source}" idle_code)
drift_hook(session_code "reopen_network_sockets({});" "reopen_network_sockets({}); ++drift_discovery::networkChanges;")
drift_hook(session_code "m_cached_interfaces = ifs;" [=[
  m_cached_interfaces = ifs;
  drift_limits::channels().refresh = true;
  drift_limits::channels().seen = 0;
  drift_limits::channels().names.clear();
  for (auto const& iface : ifs)
    drift_limits::channels().names.emplace(iface.interface_address, iface.name);
]=])
drift_hook(session_code "m_last_second_tick = now;" [=[
  m_last_second_tick = now;
  drift_limits::channels().sync(m_classes);
  if (std::exchange(drift_limits::channels().refresh, false))
    for (auto const& peer : m_connections)
      drift_limits::channels().bind(*peer, m_classes, peer->local_endpoint().address());
]=])
drift_hook(session_code "m_last_second_tick = now;" "m_last_second_tick = now;
${idle_code}")
string(PREPEND session_code "#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/discovery.hpp\"
")
drift_hook(peer_code "m_local = m_socket.local_endpoint(ec);" [=[
  m_local = m_socket.local_endpoint(ec);
  if (!ec) drift_limits::channels().bind(*this, m_ses.peer_classes(), m_local.address());
]=])
set(channel_header "#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/route_channels.hpp\"
")
string(PREPEND session_code "${channel_header}")
string(PREPEND peer_code "${channel_header}")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/drift_peer.cpp" CONTENT "@peer_code@" @ONLY)
string(PREPEND session_code "#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/dns_binding.hpp\"\n")
drift_hook(session_code "expand_devices(ifs, eps);" [=[
    expand_devices(ifs, eps);
    if (drift_dns::ipv4Only.load())
      eps.erase(std::remove_if(eps.begin(), eps.end(), [](auto const& ep) {
        return ep.addr.is_v6() || ep.device.empty();
      }), eps.end());
]=])
drift_hook(session_code "bind_ep.address(bind_socket_to_device(m_io_context, s" [=[
    if (drift_dns::ipv4Only.load()) {
      if (remote_address.is_v6() || if_nametoindex(ifname.c_str()) != std::uint32_t(drift_dns::route.load())) {
        ec = boost::asio::error::network_unreachable;
        return bind_ep;
      }
      bind_device(s, ifname.c_str(), ec);
      if (!ec) s.bind(bind_ep, ec);
      return bind_ep;
    }
    bind_ep.address(bind_socket_to_device(m_io_context, s
]=])
foreach(binding IN ITEMS "bind_device(*ret->sock, lep.device.c_str(), ec);" "bind_device(ret->udp_sock->sock, lep.device.c_str(), ec);")
  drift_hook(session_code "${binding}" "${binding}
if (ec && drift_dns::ipv4Only.load()) return {};")
endforeach()
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/drift_session.cpp" CONTENT "@session_code@" @ONLY)
# Scope DNS for trackers, DHT routers and web seeds to the same adapter.
set(resolver_source "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/src/resolver.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${resolver_source}")
file(READ "${resolver_source}" resolver_code)
drift_hook(resolver_code "if (!ec)
		{
			post(m_ios, [h, ec, ip]" [=[
    if (!ec && ip.is_v6() && drift_dns::ipv4Only.load()) {
      post(m_ios, [h] { callback(h, boost::asio::error::host_not_found, {}); });
      return;
    }
    if (!ec) {
      post(m_ios, [h, ec, ip]
]=])
drift_hook(resolver_code "auto const i = m_cache.find(host);" [=[
  auto const key = drift_dns::route.load();
  if (static_cast<std::uint32_t>(key) != 0)
  {
    if (flags & resolver_interface::cache_only) {
      post(m_ios, [h] { callback(h, boost::asio::error::host_not_found, {}); });
      return;
    }
    auto query = std::make_shared<drift_dns::Query>(m_ios, key, std::move(h));
    post(m_ios, [query, host] { query->start(host); });
    return;
  }
  auto const i = m_cache.find(host);
]=])
string(PREPEND resolver_code "#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/scoped_dns.hpp\"\n")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/drift_resolver.cpp" CONTENT "@resolver_code@" @ONLY)
set(http_source "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/src/http_connection.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${http_source}")
file(READ "${http_source}" http_code)
string(PREPEND http_code "#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/dns_binding.hpp\"\n")
drift_hook(http_code "if (m_bind_addr)
	{
		m_sock->open" [=[
  if (drift_dns::ipv4Only.load() && (!m_bind_addr || m_bind_addr->ip.is_v6() ||
      if_nametoindex(m_bind_addr->device.c_str()) != std::uint32_t(drift_dns::route.load()))) {
    ec = boost::asio::error::network_unreachable;
    return;
  }
  if (m_bind_addr) {
    m_sock->open
]=])
drift_hook(http_code "bind_device(*m_sock, m_bind_addr->device.c_str(), ignore);" [=[
  bind_device(*m_sock, m_bind_addr->device.c_str(), ignore);
  if (ignore && drift_dns::ipv4Only.load()) { ec = ignore; return; }
]=])
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/drift_http.cpp" CONTENT "@http_code@" @ONLY)
get_target_property(torrent_sources torrent-rasterbar SOURCES)
list(FILTER torrent_sources EXCLUDE REGEX "src/(session_impl|peer_connection|resolver|http_connection)[.]cpp$")
set_property(TARGET torrent-rasterbar PROPERTY SOURCES "${torrent_sources};${CMAKE_CURRENT_BINARY_DIR}/drift_peer.cpp;${CMAKE_CURRENT_BINARY_DIR}/drift_session.cpp;${CMAKE_CURRENT_BINARY_DIR}/drift_resolver.cpp;${CMAKE_CURRENT_BINARY_DIR}/drift_http.cpp")

add_executable(drift-engine
  src/main.cpp
  src/engine.cpp
  src/uds_server.cpp
  src/selftest.cpp
)
target_link_libraries(drift-engine PRIVATE torrent-rasterbar Boost::json OpenSSL::SSL OpenSSL::Crypto resolv)
target_compile_definitions(drift-engine PRIVATE
  DRIFT_ENGINE_VERSION="0.2.0"
  LIBTORRENT_VERSION_STRING="${LIBTORRENT_VERSION}"
)

install(TARGETS drift-engine RUNTIME DESTINATION .)
