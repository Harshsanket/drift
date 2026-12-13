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
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/drift_session.cpp" CONTENT "@session_code@" @ONLY)
get_target_property(torrent_sources torrent-rasterbar SOURCES)
list(FILTER torrent_sources EXCLUDE REGEX "src/session_impl[.]cpp$")
set_property(TARGET torrent-rasterbar PROPERTY SOURCES "${torrent_sources};${CMAKE_CURRENT_BINARY_DIR}/drift_session.cpp")

add_executable(drift-engine
  src/main.cpp
  src/engine.cpp
  src/uds_server.cpp
  src/selftest.cpp
)
target_link_libraries(drift-engine PRIVATE torrent-rasterbar Boost::json OpenSSL::SSL OpenSSL::Crypto)
target_compile_definitions(drift-engine PRIVATE
  DRIFT_ENGINE_VERSION="0.2.0"
  LIBTORRENT_VERSION_STRING="${LIBTORRENT_VERSION}"
)

install(TARGETS drift-engine RUNTIME DESTINATION .)
