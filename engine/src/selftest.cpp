// SPDX-License-Identifier: BSD-3-Clause
// E1 acceptance harness: create a torrent, seed it in a private session, add
// it to the engine as a magnet, download it over loopback, then restart the
// engine and verify the resume data restored the transfer.
#include "engine.hpp"
#include "base64.hpp"

#include <libtorrent/alert_types.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_info.hpp>

#include <chrono>
#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <thread>

#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

namespace drift {
namespace {

namespace fs = std::filesystem;
using namespace std::chrono_literals;

int freePort() {
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  int port = 0;
  if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) {
    socklen_t len = sizeof(addr);
    if (::getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &len) == 0) {
      port = ntohs(addr.sin_port);
    }
  }
  ::close(fd);
  return port;
}

void drain(lt::session& session) {
  std::vector<lt::alert*> alerts;
  session.pop_alerts(&alerts);
}

bool waitFor(std::chrono::seconds timeout, std::function<bool()> const& predicate) {
  auto const deadline = std::chrono::steady_clock::now() + timeout;
  while (std::chrono::steady_clock::now() < deadline) {
    if (predicate()) return true;
    std::this_thread::sleep_for(100ms);
  }
  return predicate();
}

}  // namespace

bool runSelfTest(std::string const& root, std::string& error) {
  auto const base = fs::path(root) / "selftest";
  lt::error_code ec;
  std::error_code fsEc;
  fs::remove_all(base, fsEc);
  fs::create_directories(base / "seed", fsEc);
  fs::create_directories(base / "download", fsEc);
  fs::create_directories(base / "state", fsEc);
  if (fsEc) {
    error = "selftest: cannot create directories: " + fsEc.message();
    return false;
  }

  // Mostly full 16 KiB pieces and one short final piece.
  constexpr std::size_t kSize = 512 * 1024 + 733;
  std::vector<char> payload(kSize);
  for (std::size_t i = 0; i < payload.size(); ++i) {
    payload[i] = static_cast<char>((i * 31 + 7) & 0xff);
  }
  {
    std::ofstream out(base / "seed" / "payload.bin", std::ios::binary);
    out.write(payload.data(), static_cast<std::streamsize>(payload.size()));
  }

  std::cout << "selftest: dirs ready" << std::endl;
  lt::file_storage storage;
  storage.add_file("payload.bin", static_cast<std::int64_t>(kSize));
  std::cout << "selftest: storage ready" << std::endl;
  lt::create_torrent creator(storage, 16 * 1024);
  std::cout << "selftest: creator ready" << std::endl;
  creator.set_creator("drift-selftest");
  lt::set_piece_hashes(creator, (base / "seed").string(), ec);
  if (ec) {
    error = "selftest: set_piece_hashes failed: " + ec.message();
    return false;
  }
  auto const entry = creator.generate();
  std::cout << "selftest: entry generated" << std::endl;
  std::vector<char> torrentBytes;
  lt::bencode(std::back_inserter(torrentBytes), entry);
  std::cout << "selftest: bencoded " << torrentBytes.size() << std::endl;
  lt::error_code infoError;
  lt::torrent_info info(lt::span<char const>(torrentBytes.data(),
                                              static_cast<std::ptrdiff_t>(torrentBytes.size())),
                        infoError, lt::from_span);
  if (infoError) {
    error = "selftest: torrent_info failed: " + infoError.message();
    return false;
  }
  std::cout << "selftest: fixture torrent created" << std::endl;
  // Enter with only the v1 hash, then receive metadata for the hybrid torrent.
  auto const v1Hash = hashHex(info.info_hashes().v1);
  auto const magnet = "magnet:?xt=urn:btih:" + v1Hash;
  std::cout << "selftest: magnet " << magnet << std::endl;

  std::cout << "selftest: creating fixture" << std::endl;
  lt::settings_pack seedSettings;
  seedSettings.set_str(lt::settings_pack::listen_interfaces,
                       "127.0.0.1:" + std::to_string(freePort()));
  seedSettings.set_bool(lt::settings_pack::enable_dht, false);
  seedSettings.set_bool(lt::settings_pack::enable_lsd, false);
  seedSettings.set_bool(lt::settings_pack::enable_upnp, false);
  seedSettings.set_bool(lt::settings_pack::enable_natpmp, false);
  seedSettings.set_int(lt::settings_pack::upload_rate_limit, 128 * 1024);
  lt::session seeder{lt::session_params(seedSettings)};

  lt::add_torrent_params seedParams;
  seedParams.ti = std::make_shared<lt::torrent_info>(info);
  seedParams.save_path = (base / "seed").string();
  seedParams.flags |= lt::torrent_flags::seed_mode;
  seedParams.flags &= ~lt::torrent_flags::auto_managed;
  seedParams.flags &= ~lt::torrent_flags::paused;
  auto seedHandle = seeder.add_torrent(std::move(seedParams), ec);
  if (ec) {
    error = "selftest: seed add failed: " + ec.message();
    return false;
  }
  seedHandle.set_upload_limit(256 * 1024);
  auto const seedPort = seeder.listen_port();
  if (!waitFor(30s, [&] {
        drain(seeder);
        return seedHandle.status().is_seeding;
      })) {
    error = "selftest: seeder did not reach seeding state";
    return false;
  }
  std::cout << "selftest: seeder ready on 127.0.0.1:" << seedPort << std::endl;

  EngineConfig config;
  config.savePath = (base / "download").string();
  config.session.outgoingInterface = "lo0";
  config.session.protocolMode = "tcp";
  // Both fixture sessions share the per-process policy. Exercise the
  // seeder upload and the downloader receive channel in separate runs.
  auto const* mode = std::getenv("DRIFT_TEST_CHANNEL");
  if (mode) {
    bool const upload = std::string(mode) == "upload";
    config.session.peerRates["lo0"] = {upload ? 0 : 32, upload ? 32 : 0};
  }
  Engine engine((base / "state").string(), config);
  if (!engine.init(error)) {
    error = "selftest: engine init failed: " + error;
    return false;
  }
  std::cout << "selftest: engine listening on port " << engine.listenPort() << std::endl;

  AddOptions options;
  options.savePath = (base / "download").string();
  options.category = "selftest";
  std::string hash;
  if (!engine.addMagnet(magnet, options, hash, error)) {
    error = "selftest: add magnet failed: " + error;
    return false;
  }
  std::cout << "selftest: added magnet " << hash << std::endl;
  auto const began = std::chrono::steady_clock::now();
  if (!engine.connectPeer(hash, "127.0.0.1", static_cast<int>(seedPort))) {
    error = "selftest: connect_peer failed";
    return false;
  }

  auto const currentRow = [&] {
    return engine.handle({{"op", "list"}}).at("torrents").as_object().at(hash).as_object();
  };
  if (!waitFor(20s, [&] {
        engine.tick();
        drain(seeder);
        auto const row = currentRow();
        return row.at("downloadSpeed").as_int64() > 0 && !row.at("eta").is_null();
      })) {
    error = "selftest: active download did not report a speed and ETA";
    return false;
  }
  auto const general = engine.handle({{"op", "details"}, {"id", hash}})
                           .at("torrent").as_object().at("general").as_object();
  if (general.at("pieceAvailability").as_array().empty()
      || general.at("isPrivate") != false || currentRow().at("availability").as_double() < 1) {
    error = "selftest: missing availability or incorrect privacy";
    return false;
  }
  engine.handle({{"op", "set_flags"}, {"ids", boost::json::array{hash}}, {"autoManaged", true}});
  engine.handle({{"op", "stop"}, {"id", hash}});
  auto const stopped = currentRow();
  if (stopped.at("status") != "stopped" || stopped.at("autoManaged") != false
      || stopped.at("downloadSpeed") != 0 || stopped.at("uploadSpeed") != 0
      || !stopped.at("eta").is_null()) {
    error = "selftest: stopped torrent still active";
    return false;
  }
  std::cout << "selftest: rates, availability and manual stop verified" << std::endl;
  engine.handle({{"op", "start"}, {"id", hash}});
  engine.connectPeer(hash, "127.0.0.1", static_cast<int>(seedPort));
  bool sawBoundPeer = false;
  bool completed = waitFor(120s, [&] {
    engine.tick();
    drain(seeder);
    if (!sawBoundPeer) {
      auto const reply = engine.handle({{"op", "peers"}, {"id", hash}});
      for (auto const& item : reply.at("peers").as_array()) {
        auto const& peer = item.as_object();
        auto const* local = peer.if_contains("localAddress");
        if (local && *local == "127.0.0.1" && peer.at("connection") == "TCP") {
          sawBoundPeer = true;
          break;
        }
      }
    }
    return engine.progress(hash) >= 0.999f;
  });
  if (!completed) {
    error = "selftest: download did not complete (progress "
            + std::to_string(engine.progress(hash)) + ")";
    return false;
  }
  if (mode) {
    auto const elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - began).count();
    std::cout << "32 KiB/s fixture elapsed " << elapsed << " seconds" << std::endl;
    if (elapsed < 14 || elapsed > 45) {
      error = "per-interface rate outside fixture tolerance";
      return false;
    }
  }
  if (!sawBoundPeer) {
    error = "selftest: no TCP peer reported its bound loopback address";
    return false;
  }
  std::cout << "selftest: TCP peer reported its bound loopback address" << std::endl;
  std::cout << "selftest: download complete" << std::endl;
  auto const active = engine.handle({{"op", "list"}}).at("torrents").as_object();
  if (hash != v1Hash || active.size() != 1 || !active.contains(hash)
      || active.at(hash).as_object().at("id").as_string() != hash
      || active.at(hash).as_object().at("category").as_string() != options.category) {
    error = "selftest: v1 magnet lost its public ID or metadata";
    return false;
  }

  auto const downloaded = base / "download" / "payload.bin";
  std::ifstream in(downloaded, std::ios::binary);
  std::string actual((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  if (actual.size() != payload.size()
      || !std::equal(payload.begin(), payload.end(), actual.begin())) {
    error = "selftest: downloaded payload differs";
    return false;
  }
  std::cout << "selftest: payload verified (" << actual.size() << " bytes)" << std::endl;

  engine.handle({{"op", "stop"}, {"id", hash}});
  if (!engine.saveAllResume()) {
    error = "selftest: resume save timed out";
    return false;
  }
  engine.shutdown();
  seeder.pause();

  Engine restored((base / "state").string(), EngineConfig{});
  std::string restoreError;
  if (!restored.init(restoreError)) {
    error = "selftest: restart init failed: " + restoreError;
    return false;
  }
  auto const hashes = restored.hashes();
  auto it = std::find(hashes.begin(), hashes.end(), hash);
  if (it == hashes.end()) {
    error = "selftest: torrent missing after restart";
    return false;
  }
  auto const restoredProgress = restored.progress(hash);
  if (restoredProgress < 0.999f) {
    error = "selftest: progress lost after restart ("
            + std::to_string(restoredProgress) + ")";
    return false;
  }
  auto const state = restored.handle({{"op", "list"}}).at("torrents").as_object();
  if (state.size() != 1 || state.at(hash).as_object().at("category").as_string() != options.category) {
    error = "selftest: torrent identity or category changed on restart";
    return false;
  }
  if (state.at(hash).as_object().at("status") != "stopped") {
    error = "selftest: manual stop lost after restart";
    return false;
  }
  std::cout << "selftest: resume restored progress " << restoredProgress << std::endl;
  restored.shutdown();

  EngineConfig boostConfig;
  boostConfig.savePath = (base / "boost").string();
  Engine boost((base / "boost-state").string(), boostConfig);
  if (!boost.init(error)) return false;
  AddOptions boostOptions;
  boostOptions.stopped = true;
  std::string boostID;
  if (!boost.addTorrentFile(std::string(torrentBytes.begin(), torrentBytes.end()),
                            boostOptions, boostID, error)) return false;
  boost::json::object statusRequest{{"op", "boost_piece_status"}, {"id", boostID},
                                   {"piece", info.num_pieces() - 1}};
  if (!waitFor(10s, [&] {
        boost.tick();
        return boost.handle(statusRequest).at("ok") == true;
      })) {
    error = "selftest: native boost storage did not become ready";
    return false;
  }
  auto const finalPiece = lt::piece_index_t{info.num_pieces() - 1};
  auto const finalLength = static_cast<std::size_t>(info.piece_size(finalPiece));
  std::string_view piece(payload.data() + payload.size() - finalLength, finalLength);
  auto const submit = [&](std::string_view bytes) {
    return boost.handle({{"op", "boost_piece"}, {"id", boostID},
                         {"piece", static_cast<int>(finalPiece)}, {"data", base64Encode(bytes)}});
  };
  std::string corrupted(piece);
  corrupted.front() ^= 1;
  if (submit(corrupted).at("ok") != false || submit(piece).at("accepted") != true
      || !waitFor(10s, [&] {
           boost.tick();
           auto const result = boost.handle(statusRequest);
           return result.at("ok") == true && result.at("havePiece") == true;
         }) || submit(piece).at("accepted") != false) {
    error = "selftest: native boost failed validation, acknowledgement or duplicate handling";
    return false;
  }
  auto const boostState = boost.handle({{"op", "list"}}).at("torrents").as_object();
  if (boostState.at(boostID).as_object().at("status") != "stopped") {
    error = "selftest: native boost changed the torrent's paused state";
    return false;
  }
  boost.shutdown();
  std::cout << "selftest: native piece submission and acknowledgement verified" << std::endl;

  fs::remove_all(base, fsEc);
  std::cout << "SELFTEST PASS" << std::endl;
  return true;
}

}  // namespace drift
