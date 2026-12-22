// SPDX-License-Identifier: BSD-3-Clause
#include "engine.hpp"

#include "base64.hpp"

#include <boost/json.hpp>

#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/bdecode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/hasher.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session_stats.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdlib>
#include <ctime>
#include <filesystem>
#include <sys/mount.h>
#include <fstream>
#include <limits>
#include <iostream>
#include <iterator>
#include <optional>
#include <set>
#include <sstream>
#include <thread>

#include "route_limits.hpp"
#include "interface_binding.hpp"
#include "dns_binding.hpp"
#include <net/if.h>
namespace drift {
namespace {
bool parseRates(boost::json::value const& value, drift_limits::Limits& result) {
  if (!value.is_object() || value.as_object().size() > 32) return false;
  drift_limits::Limits rates;
  for (auto const& entry : value.as_object()) {
    std::string name(entry.key());
    if (name.empty() || name.size() >= IFNAMSIZ ||
        name.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-") != std::string::npos ||
        !entry.value().is_array() || entry.value().as_array().size() != 2) return false;
    auto const& pair = entry.value().as_array();
    for (auto const& n : pair)
      if (!n.is_int64() || n.as_int64() < 0 || n.as_int64() > 1000000) return false;
    if (pair[0].as_int64() || pair[1].as_int64())
      rates[name] = {int(pair[0].as_int64()), int(pair[1].as_int64())};
  }
  result = std::move(rates);
  return true;
}
}

namespace {

namespace fs = std::filesystem;

// A stale directory under /Volumes must never silently become the destination.
static bool driveMissing(std::string const& path) {
  if (path.rfind("/Volumes/", 0) != 0) return false;
  auto root = path.substr(0, path.find('/', 9));
  struct statfs st {};
  return ::statfs(root.c_str(), &st) != 0 || root != st.f_mntonname;
}
using namespace std::chrono_literals;
constexpr std::size_t kMaxTorrentMetadataBytes = 20u * 1024 * 1024;
constexpr std::size_t kMaxImportedResumeBytes = 64u * 1024 * 1024;

std::optional<std::string> readBoundedFile(fs::path const& path, std::size_t limit) {
  std::ifstream in(path, std::ios::binary | std::ios::ate);
  if (!in) return std::nullopt;
  auto const size = in.tellg();
  if (size < 0 || static_cast<std::size_t>(size) > limit) return std::nullopt;
  std::string bytes(static_cast<std::size_t>(size), '\0');
  in.seekg(0);
  if (!in.read(bytes.data(), size)) return std::nullopt;
  return bytes;
}

std::string nowStamp() {
  auto const now = std::chrono::system_clock::now();
  auto const tt = std::chrono::system_clock::to_time_t(now);
  std::tm tm{};
  gmtime_r(&tt, &tm);
  char buffer[32];
  std::strftime(buffer, sizeof(buffer), "%Y-%m-%dT%H:%M:%SZ", &tm);
  return buffer;
}

std::string expandHome(std::string path) {
  if (path.rfind("~/", 0) == 0) {
    char const* home = std::getenv("HOME");
    if (home != nullptr) return std::string(home) + path.substr(1);
  }
  return path;
}

int pickFreePort() {
  // Ephemeral listen port by default (D20: coexist with a local qBittorrent).
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_ANY);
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

std::int64_t unixNow() {
  return std::chrono::duration_cast<std::chrono::seconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

std::string prioName(int priority) {
  switch (priority) {
    case 0: return "ignored";
    case 6: return "high";
    case 7: return "maximum";
    default: return "normal";
  }
}

// qBittorrent exposes 0/1/6/7 while libtorrent uses 0..7 (4 = default).
int apiPriority(lt::download_priority_t priority) {
  auto const value = static_cast<std::uint8_t>(priority);
  if (value == 0) return 0;
  if (value <= static_cast<std::uint8_t>(lt::default_priority)) return 1;
  if (value <= 6) return 6;
  return 7;
}

boost::json::object errorResponse(std::string const& op, std::string const& message) {
  boost::json::object out;
  out["op"] = op;
  out["ok"] = false;
  out["message"] = message;
  return out;
}

}  // namespace

Engine::Engine(std::string stateDir, EngineConfig config)
    : stateDir_(std::move(stateDir)), config_(std::move(config)) {
  config_.stateDir = stateDir_;
}

Engine::~Engine() {
  if (session_) session_.reset();
}

bool Engine::init(std::string& error) {
  std::error_code ec;
  fs::create_directories(stateDir_, ec);
  if (ec) {
    error = "cannot create state dir: " + ec.message();
    return false;
  }
  fs::create_directories(fs::path(stateDir_) / "resume", ec);
  if (ec) {
    error = "cannot create resume dir: " + ec.message();
    return false;
  }

  loadConfig();
  if (auto mode = std::getenv("DRIFT_PROTECTION")) protection_ = mode;
  allowanceBlocked_ = std::getenv("DRIFT_VPN_HOLD") != nullptr;
  refreshBinding(true);
  startedAt_ = unixNow();
  discoveryRetryAt_ = startedAt_ + 8;
  initMetricIndices();

  if (config_.listenPort > 0 && config_.session.listenPort == 0 && !config_.session.randomPort) {
    config_.session.listenPort = config_.listenPort;
  }
  int port = config_.session.randomPort ? 0 : config_.session.listenPort;
  if (port == 0) port = pickFreePort();
  config_.session.listenPort = port;

  lt::settings_pack settings;
  settings.set_int(lt::settings_pack::alert_mask,
                   static_cast<std::uint32_t>(lt::alert_category::error
                                              | lt::alert_category::storage
                                              | lt::alert_category::status
                                              | lt::alert_category::stats));
  applySessionSettings(settings, true);

  lt::session_params params(settings);
  if (bindingBlocked_) params.flags |= lt::session::paused;
  // Restore only routing contacts. Keep fresh identities and current settings.
  if (!bindingBlocked_ && config_.session.enableDHT && !config_.session.anonymousMode && config_.session.proxyType == "none") {
    if (auto bytes = readBoundedFile(fs::path(stateDir_) / "dht.nodes", 256 * 1024)) {
      try {
        auto cached = lt::read_session_params(lt::span<char const>(bytes->data(), bytes->size()),
                                              lt::session_handle::save_dht_state);
        params.dht_state.nodes = std::move(cached.dht_state.nodes);
        params.dht_state.nodes6 = std::move(cached.dht_state.nodes6);
      } catch (std::exception const&) {
        emitLog("Ignoring invalid DHT cache");
      }
    }
  }
  drift_limits::publish(config_.session.peerRates);
  session_ = std::make_unique<lt::session>(params);
  if (auto port = session_->listen_port()) config_.listenPort = config_.session.listenPort = port;
  if (config_.savePath.empty()) {
    char const* home = std::getenv("HOME");
    config_.savePath = home != nullptr ? std::string(home) + "/Downloads" : ".";
  }
  config_.savePath = expandHome(config_.savePath);
  if (!driveMissing(config_.savePath)) fs::create_directories(config_.savePath, ec);
  if (config_.session.incompleteTempDirEnabled && !config_.session.incompleteTempDir.empty()) {
    if (!driveMissing(expandHome(config_.session.incompleteTempDir))) fs::create_directories(expandHome(config_.session.incompleteTempDir), ec);
  }

  applyIPFilter();
  loadResumeFiles();
  session_->post_session_stats();
  lastStatsPostedAt_ = unixNow();
  initialized_ = true;
  configDirty_ = !saveConfig();
  emitLog("engine started libtorrent=" LIBTORRENT_VERSION
          " listen=" + std::to_string(config_.listenPort)
          + " state=" + stateDir_);
  return true;
}

void Engine::loadConfig() {
  auto path = fs::path(stateDir_) / "session.conf";
  std::ifstream in(path);
  if (!in) return;
  std::stringstream buffer;
  buffer << in.rdbuf();
  boost::system::error_code ec;
  auto value = boost::json::parse(buffer.str(), ec);
  if (ec || !value.is_object()) {
    emitLog("session.conf unreadable; using defaults");
    return;
  }
  auto const& obj = value.as_object();
  if (auto const* savePath = obj.if_contains("savePath"); savePath && savePath->is_string()) {
    config_.savePath = savePath->as_string().c_str();
  }
  if (config_.listenPort == 0) {
    if (auto const* port = obj.if_contains("listenPort"); port && port->is_int64()) {
      config_.listenPort = static_cast<int>(port->as_int64());
    }
  }
  if (auto const* limit = obj.if_contains("downloadLimit"); limit && limit->is_int64()) {
    config_.downloadLimit = static_cast<int>(limit->as_int64());
  }
  if (auto const* limit = obj.if_contains("uploadLimit"); limit && limit->is_int64()) {
    config_.uploadLimit = static_cast<int>(limit->as_int64());
  }
  if (auto const* categories = obj.if_contains("categories"); categories && categories->is_array()) {
    for (auto const& entry : categories->as_array()) {
      if (!entry.is_object()) continue;
      auto const& c = entry.as_object();
      auto const* name = c.if_contains("name");
      auto const* savePath = c.if_contains("savePath");
      if (name && name->is_string()) {
        categoryPaths_[name->as_string().c_str()] =
            (savePath && savePath->is_string()) ? savePath->as_string().c_str() : "";
      }
    }
  }
  if (auto const* tags = obj.if_contains("tags"); tags && tags->is_array()) {
    for (auto const& tag : tags->as_array()) {
      if (tag.is_string()) knownTags_.push_back(tag.as_string().c_str());
    }
  }
  if (auto const* bans = obj.if_contains("bannedIPs"); bans && bans->is_array()) {
    for (auto const& ip : bans->as_array()) {
      if (ip.is_string()) bannedIPs_.push_back(ip.as_string().c_str());
    }
  }
  if (auto const* torrents = obj.if_contains("torrents"); torrents && torrents->is_object()) {
    for (auto const& [hash, entry] : torrents->as_object()) {
      if (!entry.is_object()) continue;
      TorrentMeta meta;
      auto const& m = entry.as_object();
      if (auto const* category = m.if_contains("category"); category && category->is_string()) {
        meta.category = category->as_string().c_str();
      }
      if (auto const* tags = m.if_contains("tags"); tags && tags->is_array()) {
        for (auto const& tag : tags->as_array()) {
          if (tag.is_string()) meta.tags.push_back(tag.as_string().c_str());
        }
      }
      if (auto const* name = m.if_contains("displayName"); name && name->is_string()) {
        meta.displayName = name->as_string().c_str();
      }
      if (auto const* firstLast = m.if_contains("firstLastPiecePriority");
          firstLast && firstLast->is_bool()) {
        meta.firstLastPiecePriority = firstLast->as_bool();
      }
      if (auto policy = m.if_contains("seedPolicy"); policy && policy->is_int64()
          && policy->as_int64() >= -525600 && policy->as_int64() <= 100000)
        meta.seedPolicy = static_cast<int>(policy->as_int64());
      if (auto flag = m.if_contains("folderMove"); flag && flag->is_bool()) meta.folderMove = flag->as_bool();
      if (auto const* finalSave = m.if_contains("finalSavePath");
          finalSave && finalSave->is_string()) {
        meta.finalSavePath = finalSave->as_string().c_str();
      }
      if (auto const* rechecked = m.if_contains("autoRechecked");
          rechecked && rechecked->is_bool()) {
        meta.autoRechecked = rechecked->as_bool();
      }
      meta_[std::string(hash)] = std::move(meta);
    }
  }
  if (auto const* ss = obj.if_contains("sessionSettings"); ss && ss->is_object()) {
    parseSessionSettings(ss->as_object(), config_.session);
  }
}

bool Engine::saveConfig() const {
  boost::json::object obj;
  obj["savePath"] = config_.savePath;
  obj["listenPort"] = config_.listenPort;
  obj["downloadLimit"] = config_.downloadLimit;
  obj["uploadLimit"] = config_.uploadLimit;
  obj["sessionSettings"] = serializeSessionSettings();
  boost::json::array categories;
  for (auto const& [name, savePath] : categoryPaths_) {
    boost::json::object entry;
    entry["name"] = name;
    entry["savePath"] = savePath;
    categories.push_back(std::move(entry));
  }
  obj["categories"] = std::move(categories);
  boost::json::array tags;
  for (auto const& tag : knownTags_) tags.push_back(boost::json::value(tag));
  obj["tags"] = std::move(tags);
  boost::json::array bans;
  for (auto const& ip : bannedIPs_) bans.push_back(boost::json::value(ip));
  obj["bannedIPs"] = std::move(bans);

  boost::json::object torrents;
  for (auto const& [hash, meta] : meta_) {
    boost::json::object entry;
    if (!meta.category.empty()) entry["category"] = meta.category;
    if (!meta.displayName.empty()) entry["displayName"] = meta.displayName;
    if (meta.firstLastPiecePriority) entry["firstLastPiecePriority"] = true;
    if (meta.seedPolicy) entry["seedPolicy"] = meta.seedPolicy;
    if (meta.folderMove) entry["folderMove"] = true;
    if (!meta.finalSavePath.empty()) entry["finalSavePath"] = meta.finalSavePath;
    if (meta.autoRechecked) entry["autoRechecked"] = true;
    boost::json::array tags;
    for (auto const& tag : meta.tags) tags.push_back(boost::json::value(tag));
    entry["tags"] = std::move(tags);
    torrents[hash] = std::move(entry);
  }
  obj["torrents"] = std::move(torrents);

  auto path = fs::path(stateDir_) / "session.conf";
  auto tmp = fs::path(stateDir_) / "session.conf.tmp";
  std::ofstream out(tmp, std::ios::trunc);
  if (!out) return false;
  out << boost::json::serialize(obj) << "\n";
  out.close();
  if (!out) return false;
  std::error_code ec;
  fs::rename(tmp, path, ec);
  return !ec;
}

void Engine::emitLog(std::string const& message) {
  auto line = "[" + nowStamp() + "] " + message + "\n";
  std::ofstream out(fs::path(stateDir_) / "engine.log", std::ios::app);
  if (out) out << line;
  if (emit_) {
    boost::json::object event;
    event["op"] = "log";
    event["message"] = message;
    emit_(std::move(event));
  }
}

void Engine::emitDiagnostic(char const* code) {
  if (!emit_) return;
  boost::json::object event;
  event["op"] = "diagnostic";
  event["code"] = code;
  emit_(std::move(event));
}

std::string Engine::resumePath(std::string const& hash) const {
  return (fs::path(stateDir_) / "resume" / (hash + ".fastresume")).string();
}

bool Engine::removeResumeAliases(std::string const& id, lt::info_hash_t const& hashes) const {
  for (auto version : {lt::protocol_version::V1, lt::protocol_version::V2}) {
    if (!hashes.has(version)) continue;
    auto const alias = hashHex(hashes.get(version));
    if (alias == id || torrents_.count(alias) > 0) continue;
    std::error_code ec;
    fs::remove(resumePath(alias), ec);
    if (ec) return false;
  }
  return true;
}

std::string Engine::torrentHash(lt::torrent_handle const& handle) const {
  auto const it = torrentIDs_.find(handle);
  return it != torrentIDs_.end() ? it->second : std::string{};
}

std::string Engine::registerTorrent(lt::torrent_handle const& handle, std::string id) {
  auto const [it, inserted] = torrentIDs_.try_emplace(handle, std::move(id));
  if (inserted) torrents_.emplace(it->second, handle);
  return it->second;
}

lt::torrent_handle Engine::find(std::string const& hash) const {
  auto it = torrents_.find(hash);
  if (it != torrents_.end()) return it->second;
  return {};
}

void Engine::loadResumeFiles() {
  std::error_code ec;
  auto dir = fs::path(stateDir_) / "resume";
  if (!fs::is_directory(dir, ec)) return;
  std::multimap<fs::file_time_type, fs::path, std::greater<>> checkpoints;
  for (auto const& entry : fs::directory_iterator(dir, ec)) {
    if (entry.path().extension() != ".fastresume") continue;
    if (entry.is_symlink(ec) || !entry.is_regular_file(ec) || entry.file_size(ec) > kMaxImportedResumeBytes || ec) {
      ++failedLoads_;
      continue;
    }
    auto const modified = entry.last_write_time(ec);
    checkpoints.emplace(ec ? fs::file_time_type::min() : modified, entry.path());
  }
  // If an older build left two aliases, prefer the most recent checkpoint.
  for (auto const& [modified, path] : checkpoints) {
    (void)modified;
    std::ifstream in(path, std::ios::binary);
    if (!in) { ++failedLoads_; continue; }
    std::string bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (bytes.empty()) { ++failedLoads_; continue; }
    lt::error_code ec2;
    auto atp = lt::read_resume_data(
        lt::span<char const>(bytes.data(), static_cast<std::ptrdiff_t>(bytes.size())), ec2);
    if (ec2) {
      ++failedLoads_;
      emitLog("resume load failed " + path.filename().string() + ": " + ec2.message());
      continue;
    }
    if (atp.save_path.empty()) atp.save_path = config_.savePath;
    bool const offline = driveMissing(atp.save_path);
    bool const restart = !(atp.flags & lt::torrent_flags::paused);
    if (offline) {
      atp.flags |= lt::torrent_flags::paused;
      atp.flags &= ~lt::torrent_flags::auto_managed;
    }
    auto handle = session_->add_torrent(std::move(atp), ec2);
    if (ec2) {
      ++failedLoads_;
      emitLog("resume add failed " + path.filename().string() + ": " + ec2.message());
      continue;
    }
    auto const hashes = handle.info_hashes();
    auto const v1 = hashes.has_v1() ? hashHex(hashes.v1) : std::string{};
    auto const preferred = hashHex(hashes.get_best());
    auto const filename = path.stem().string();
    auto id = preferred;
    if (filename == v1 || filename == preferred) id = filename;
    // Older builds could save a hybrid magnet's resume data under its new
    // hash while leaving the torrent's organizer data under the original ID.
    if (id != v1 && !v1.empty() && meta_.count(id) == 0 && meta_.count(v1) > 0) id = v1;
    if (offline) {
      missingVolumes_.insert(id);
      if (restart) resumeOnMount_.insert(id);
    }
    registerTorrent(handle, std::move(id));
    applyTorrentSessionDefaults(handle);
  }
  if (!torrents_.empty()) {
    emitLog("restored " + std::to_string(torrents_.size()) + " torrent(s) from resume data");
  }
}

void Engine::applyAddOptions(lt::add_torrent_params& atp, AddOptions const& options) const {
  auto const finalPath = effectiveSavePath(options);
  if (config_.session.incompleteTempDirEnabled && !config_.session.incompleteTempDir.empty()) {
    atp.save_path = expandHome(config_.session.incompleteTempDir);
  } else {
    atp.save_path = finalPath;
  }
  atp.storage_mode = config_.session.preallocateDisk
                         ? lt::storage_mode_allocate
                         : lt::storage_mode_sparse;
  if (config_.session.maxConnectionsPerTorrent > 0) {
    atp.max_connections = config_.session.maxConnectionsPerTorrent;
  }
  if (config_.session.maxUploadsPerTorrent > 0) {
    atp.max_uploads = config_.session.maxUploadsPerTorrent;
  }
  if (!config_.session.enablePeX) {
    atp.flags |= lt::torrent_flags::disable_pex;
  }
  // Keep private torrents on their own trackers. A magnet's privacy flag
  // isn't known until its metadata arrives.
  if (atp.ti && !atp.ti->priv()) {
    for (auto const& tracker : config_.session.defaultTrackers) {
      if (!tracker.empty()
          && std::find(atp.trackers.begin(), atp.trackers.end(), tracker) == atp.trackers.end()) {
        atp.trackers.push_back(tracker);
      }
    }
  }
  if (options.stopped) {
    atp.flags |= lt::torrent_flags::paused;
    atp.flags &= ~lt::torrent_flags::auto_managed;
  }
  if (options.sequential) atp.flags |= lt::torrent_flags::sequential_download;
  if (!options.stopped && !options.autoManaged && !queueLimit_) {
    atp.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
  }
  if (atp.ti && options.contentLayout != ContentLayout::original) {
    auto const& files = atp.ti->layout();
    for (auto i : files.file_range()) {
      fs::path const path = files.file_path(i);
      if (options.contentLayout == ContentLayout::subfolder && !path.has_parent_path()) {
        atp.renamed_files[i] = (path.stem() / path).string();
      } else if (options.contentLayout == ContentLayout::noSubfolder && path.has_parent_path()) {
        fs::path relative;
        for (auto part = std::next(path.begin()); part != path.end(); ++part) relative /= *part;
        atp.renamed_files[i] = relative.string();
      }
    }
  }
}

std::string Engine::effectiveSavePath(AddOptions const& options) const {
  if (!options.savePath.empty()) return expandHome(options.savePath);
  if (config_.session.autoTorrentManagement && !options.category.empty()) {
    auto it = categoryPaths_.find(options.category);
    if (it != categoryPaths_.end() && !it->second.empty()) {
      return expandHome(it->second);
    }
  }
  return config_.savePath;
}

bool Engine::addMagnet(std::string const& uri, AddOptions const& options,
                       std::string& hash, std::string& error) {
  if (options.contentLayout != ContentLayout::original) {
    error = "custom content layout requires a .torrent file";
    return false;
  }
  lt::error_code ec;
  auto atp = lt::parse_magnet_uri(uri, ec);
  if (ec) {
    error = "invalid magnet: " + ec.message();
    return false;
  }
  auto const finalPath = effectiveSavePath(options);
  if (!options.restoreID.empty()) {
    auto hashes = atp.ti ? atp.ti->info_hashes() : atp.info_hashes;
    if (options.restoreID != hashHex(hashes.get_best()) &&
        (!hashes.has_v1() || options.restoreID != hashHex(hashes.v1))) {
      error = "Backup identity mismatch";
      return false;
    }
    atp.flags |= lt::torrent_flags::duplicate_is_error;
  }
  applyAddOptions(atp, options);
  if (driveMissing(atp.save_path) || driveMissing(finalPath)) {
    error = "Connect the destination drive before adding this download.";
    return false;
  }
  auto handle = session_->add_torrent(std::move(atp), ec);
  if (ec) {
    error = "add failed: " + ec.message();
    return false;
  }
  bool const isNew = !torrentIDs_.count(handle);
  hash = registerTorrent(handle, hashHex(handle.info_hashes().get_best()));
  auto& meta = meta_[hash];
  if (config_.session.incompleteTempDirEnabled && !config_.session.incompleteTempDir.empty()) {
    meta.finalSavePath = finalPath;
    configDirty_ = true;
  }
  if (!options.category.empty()) meta.category = options.category;
  for (auto const& tag : options.tags) {
    if (std::find(meta.tags.begin(), meta.tags.end(), tag) == meta.tags.end()) {
      meta.tags.push_back(tag);
    }
  }
  if (options.firstLastPiecePriority) {
    meta.firstLastPiecePriority = true;
    applyFirstLastPiecePriority(handle, true);
  }
  if (!options.category.empty() || !options.tags.empty() || options.firstLastPiecePriority) {
    configDirty_ = true;
  }
  if (isNew) {
    if (!checkpointNew(handle, error)) return false;
  } else {
    saveResume(handle);
  }
  emitLog("add " + hash + " " + (options.stopped ? "paused" : "started"));
  return true;
}

bool Engine::addTorrentFile(std::string const& bytes, AddOptions const& options,
                            std::string& hash, std::string& error) {
  if (bytes.size() > kMaxTorrentMetadataBytes) {
    error = "torrent metadata is too large";
    return false;
  }
  lt::error_code ec;
  lt::torrent_info info(lt::span<char const>(bytes.data(),
                                             static_cast<std::ptrdiff_t>(bytes.size())),
                        ec, lt::from_span);
  if (ec) {
    error = "invalid torrent file: " + ec.message();
    return false;
  }
  auto const finalPath = effectiveSavePath(options);
  lt::add_torrent_params atp;
  atp.ti = std::make_shared<lt::torrent_info>(info);
  if (!options.restoreID.empty()) {
    auto hashes = atp.ti ? atp.ti->info_hashes() : atp.info_hashes;
    if (options.restoreID != hashHex(hashes.get_best()) &&
        (!hashes.has_v1() || options.restoreID != hashHex(hashes.v1))) {
      error = "Backup identity mismatch";
      return false;
    }
    atp.flags |= lt::torrent_flags::duplicate_is_error;
  }
  applyAddOptions(atp, options);
  if (driveMissing(atp.save_path) || driveMissing(finalPath)) {
    error = "Connect the destination drive before adding this download.";
    return false;
  }
  auto handle = session_->add_torrent(std::move(atp), ec);
  if (ec) {
    error = "add failed: " + ec.message();
    return false;
  }
  bool const isNew = !torrentIDs_.count(handle);
  hash = registerTorrent(handle, hashHex(handle.info_hashes().get_best()));
  auto& meta = meta_[hash];
  if (config_.session.incompleteTempDirEnabled && !config_.session.incompleteTempDir.empty()) {
    meta.finalSavePath = finalPath;
    configDirty_ = true;
  }
  if (!options.category.empty()) meta.category = options.category;
  for (auto const& tag : options.tags) {
    if (std::find(meta.tags.begin(), meta.tags.end(), tag) == meta.tags.end()) {
      meta.tags.push_back(tag);
    }
  }
  if (options.firstLastPiecePriority) {
    meta.firstLastPiecePriority = true;
    applyFirstLastPiecePriority(handle, true);
  }
  if (config_.session.appendIncompleteExtension) {
    applyIncompleteExtension(handle, true);
  }
  if (!options.category.empty() || !options.tags.empty() || options.firstLastPiecePriority) {
    configDirty_ = true;
  }
  if (isNew) {
    if (!checkpointNew(handle, error)) return false;
  } else {
    saveResume(handle);
  }
  emitLog("add " + hash + " file");
  return true;
}

bool Engine::connectPeer(std::string const& hash, std::string const& address, int port) {
  auto handle = find(hash);
  if (!handle.is_valid()) return false;
  lt::error_code ec;
  auto addr = lt::make_address(address, ec);
  if (ec) return false;
  handle.connect_peer(lt::tcp::endpoint(addr, static_cast<std::uint16_t>(port)));
  return true;
}

// New handles have no earlier save requests. Wait for libtorrent's actual
// checkpoint before acknowledging an add. Never delete payload on rollback.
bool Engine::checkpointNew(lt::torrent_handle const& handle, std::string& error) {
  saveResume(handle);
  auto const deadline = std::chrono::steady_clock::now() + 5s;
  while (pendingSaves_.count(handle) && std::chrono::steady_clock::now() < deadline) {
    session_->wait_for_alert(50ms);
    popAlerts();
  }
  if (!pendingSaves_.count(handle) && !failedSaves_.count(handle)) {
    resumeRequestedAt_[torrentHash(handle)] = unixNow();
    return true;
  }
  auto const hash = torrentHash(handle);
  meta_.erase(hash);
  pendingSaves_.erase(handle);
  failedSaves_.erase(handle);
  torrentIDs_.erase(handle);
  torrents_.erase(hash);
  session_->remove_torrent(handle);
  error = "Could not save this torrent. Check available space and permissions, then add it again.";
  return false;
}

bool Engine::saveAllResume() {
  if (!session_) return false;
  for (auto const& [hash, handle] : torrents_) saveResume(handle);
  auto const deadline = std::chrono::steady_clock::now() + 5s;
  while (!pendingSaves_.empty() && std::chrono::steady_clock::now() < deadline) {
    session_->wait_for_alert(50ms);
    popAlerts();
  }
  return saveConfig() && pendingSaves_.empty() && failedSaves_.empty();
}

void Engine::saveResume(lt::torrent_handle const& handle) {
  if (!handle.is_valid() || !torrentIDs_.count(handle)) return;
  if (playHandle_ == handle) restorePlayback();
  handle.save_resume_data(lt::torrent_handle::save_info_dict);
  ++pendingSaves_[handle];
}

void Engine::completeResume(lt::torrent_handle const& handle, bool success) {
  auto it = pendingSaves_.find(handle);
  if (it == pendingSaves_.end()) return;
  if (!--it->second) pendingSaves_.erase(it);
  if (success) failedSaves_.erase(handle);
  else {
    bool const firstFailure = failedSaves_.empty();
    failedSaves_.insert(handle);
    if (firstFailure) emitDiagnostic("resume_write_failed");
  }
}

bool Engine::writeResume(lt::torrent_handle const& handle, lt::add_torrent_params const& atp) {
  auto hash = torrentHash(handle);
  if (hash.empty()) return false;  // Late completion after removal.
  auto bytes = lt::write_resume_data_buf(atp);
  auto path = resumePath(hash);
  auto tmp = path + ".tmp";
  std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
  if (!out) {
    emitLog("cannot write resume " + hash);
    return false;
  }
  out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
  out.close();
  if (!out) {
    emitLog("cannot finish writing resume " + hash);
    return false;
  }
  std::error_code ec;
  fs::rename(tmp, path, ec);
  if (ec) {
    emitLog("resume rename failed " + hash + ": " + ec.message());
    return false;
  }
  // The canonical checkpoint is already committed. Alias cleanup is
  // retried on subsequent saves and required before removal.
  if (!removeResumeAliases(hash, atp.info_hashes)) emitLog("resume alias cleanup failed " + hash);
  return true;
}

void Engine::popAlerts() {
  std::vector<lt::alert*> alerts;
  session_->pop_alerts(&alerts);
  for (auto* alert : alerts) {
    if (auto* statsAlert = lt::alert_cast<lt::session_stats_alert>(alert)) {
      updateSessionStats(statsAlert->counters());
      continue;
    }
    if (auto* saved = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
      completeResume(saved->handle, writeResume(saved->handle, saved->params));
      continue;
    }
    if (auto* failed = lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
      emitLog("resume save failed " + torrentHash(failed->handle) + ": " + failed->message());
      completeResume(failed->handle, failed->error == lt::errors::resume_data_not_modified);
      continue;
    }
    if (auto* error = lt::alert_cast<lt::torrent_error_alert>(alert)) {
      emitLog("torrent error " + torrentHash(error->handle) + ": " + error->message());
      emitDiagnostic("torrent_error");
      if (emit_) {
        boost::json::object event;
        event["op"] = "alert";
        event["level"] = "error";
        event["id"] = torrentHash(error->handle);
        event["message"] = error->message();
        emit_(std::move(event));
      }
      continue;
    }
    if (auto* failed = lt::alert_cast<lt::metadata_failed_alert>(alert)) {
      emitLog("metadata failed " + torrentHash(failed->handle) + ": " + failed->error.message());
      emitDiagnostic("metadata_failed");
      continue;
    }
    if (auto* fileErr = lt::alert_cast<lt::file_error_alert>(alert)) {
      emitLog("file error " + torrentHash(fileErr->handle) + ": " + fileErr->error.message());
      emitDiagnostic("file_error");
      continue;
    }
    if (auto* renameErr = lt::alert_cast<lt::file_rename_failed_alert>(alert)) {
      emitLog("file rename failed " + torrentHash(renameErr->handle) + ": " + renameErr->error.message());
      emitDiagnostic("file_rename_failed");
      continue;
    }
    if (auto* moved = lt::alert_cast<lt::storage_moved_alert>(alert)) {
      if (moved->handle.is_valid()) saveResume(moved->handle);
      continue;
    }
    if (auto* moveErr = lt::alert_cast<lt::storage_moved_failed_alert>(alert)) {
      emitLog("storage move failed " + torrentHash(moveErr->handle) + ": " + moveErr->error.message());
      emitDiagnostic("storage_move_failed");
      continue;
    }
    if (auto* metadata = lt::alert_cast<lt::metadata_received_alert>(alert)) {
      auto hash = torrentHash(metadata->handle);
      if (hash.empty()) continue;
      emitLog("metadata received " + hash);
      auto const info = metadata->handle.torrent_file();
      if (info && !info->priv()) {
        for (auto const& tracker : config_.session.defaultTrackers) {
          if (!tracker.empty()) metadata->handle.add_tracker(lt::announce_entry(tracker));
        }
      }
      auto metaIt = meta_.find(hash);
      if (metaIt != meta_.end() && metaIt->second.firstLastPiecePriority) {
        applyFirstLastPiecePriority(metadata->handle, true);
      }
      if (config_.session.appendIncompleteExtension) {
        applyIncompleteExtension(metadata->handle, true);
      }
      saveResume(metadata->handle);
      continue;
    }
    if (auto* finished = lt::alert_cast<lt::torrent_finished_alert>(alert)) {
      auto hash = torrentHash(finished->handle);
      if (hash.empty()) continue;
      emitLog("torrent finished " + hash);
      applyIncompleteExtension(finished->handle, false);
      auto metaIt = meta_.find(hash);
      if (metaIt != meta_.end()) {
        if (driveMissing(metaIt->second.finalSavePath)) {
          pendingMountMoves_.insert(hash);
        } else if (!metaIt->second.finalSavePath.empty()) {
          auto const st = finished->handle.status(lt::torrent_handle::query_save_path);
          if (st.save_path != metaIt->second.finalSavePath) {
            std::error_code ec;
            if (metaIt->second.folderMove) {
              if (fs::is_directory(metaIt->second.finalSavePath, ec))
                finished->handle.move_storage(metaIt->second.finalSavePath, lt::move_flags_t::fail_if_exist);
              else emitLog("Smart Folder destination unavailable");
            } else {
              fs::create_directories(metaIt->second.finalSavePath, ec);
              if (!ec) finished->handle.move_storage(metaIt->second.finalSavePath, lt::move_flags_t::fail_if_exist);
            }
          }
          metaIt->second.folderMove = false;
          metaIt->second.finalSavePath.clear();
          configDirty_ = true;
        }
        if (config_.session.autoRecheckOnCompletion && !metaIt->second.autoRechecked) {
          metaIt->second.autoRechecked = true;
          configDirty_ = true;
          finished->handle.force_recheck();
        }
      }
      saveResume(finished->handle);
      continue;
    }
    if (auto* listen = lt::alert_cast<lt::listen_succeeded_alert>(alert)) {
      emitLog("listen " + listen->address.to_string() + ":" + std::to_string(listen->port));
      continue;
    }
    if (auto* listen = lt::alert_cast<lt::listen_failed_alert>(alert)) {
      emitLog("listen failed: " + listen->message());
      emitDiagnostic("listen_failed");
      continue;
    }
    if (alert->category() & lt::alert_category::error) {
      emitLog("alert: " + alert->message());
    }
  }
}

#include "playback.inc"

void Engine::refreshBinding(bool force) {
  auto& s = config_.session;
  bool const leased = protection_ != "automatic" && protection_ != "off";
  bool const automatic = protection_ == "automatic" && s.listenInterface.empty() &&
                         s.outgoingInterface.empty() && s.proxyType == "none";
  bool strict = leased || (!s.listenInterface.empty() && s.listenInterface == s.outgoingInterface);
  if (!strict && !automatic && !force) return;
  auto const now = std::chrono::steady_clock::now();
  if (!force && now < nextBindingCheck_) return;
  nextBindingCheck_ = now + (automatic ? 2s : 500ms);
  if (automatic) {
    auto tunnel = drift_binding::defaultTunnel();
    if (!tunnel.empty()) {
      s.listenInterface = s.outgoingInterface = tunnel;
      strict = true;
      force = true;
      configDirty_ = true;
    } else if (!force) return;
  }
  effectiveDevice_ = leased ? protectedDevice_ : s.listenInterface;
  auto const index = strict ? if_nametoindex(effectiveDevice_.c_str()) : 0;
  auto identity = strict ? drift_binding::identity(effectiveDevice_) : std::string{};
  bool const expired = leased && (now >= protectionDeadline_ || !index || index != protectedIndex_ ||
      !drift_binding::isTunnel(effectiveDevice_) ||
      (protection_ == "builtin" && (!resolverIPv4_ || effectiveDevice_.rfind("utun", 0) != 0)));
  bool const blocked = allowanceBlocked_ || expired ||
      (strict && (identity.empty() || s.proxyType != "none"));
  if (!force && blocked == bindingBlocked_ && identity == bindingIdentity_) return;
  bindingBlocked_ = blocked;
  bindingIdentity_ = std::move(identity);
  drift_dns::publish(blocked ? drift_dns::unavailable : index,
                     blocked ? 0 : resolverIPv4_, leased || drift_binding::isTunnel(effectiveDevice_));
  if (!session_) return;

  // Session pause closes old peer sockets without changing per-torrent intent.
  // Apply the new bindings before letting libtorrent reconnect.
  // Even event=stopped must not go out over a route we just lost.
  lt::settings_pack quiet;
  quiet.set_int(lt::settings_pack::stop_tracker_timeout, 0);
  session_->apply_settings(quiet);
  session_->pause();
  lt::settings_pack pack;
  applySessionSettings(pack, true);
  session_->apply_settings(pack);
  if (!blocked) {
    session_->reopen_network_sockets();
    session_->resume();
  }
  ++drift_discovery::networkChanges;
  discoveryAnnounceUntil_ = 0;
  discoveryRetryAt_ = blocked ? 0 : unixNow() + 8;
  emitLog(blocked ? "Interface unavailable: torrent networking suspended" :
                    "Torrent network binding refreshed");
}

void Engine::tick() {
  if (!playToken_.empty() && std::chrono::steady_clock::now() >= playExpiry_) restorePlayback();
  if (!removals_.empty() && std::chrono::steady_clock::now() >= removals_.front().expires) removals_.clear();
  if (!session_) return;
  refreshBinding();
  popAlerts();
  auto const now = unixNow();
  if (configDirty_ && now != lastConfigAttempt_) {
    bool const retry = lastConfigAttempt_ != 0;
    configDirty_ = !saveConfig();
    lastConfigAttempt_ = configDirty_ ? now : 0;
    if (configDirty_ && !retry) emitDiagnostic("config_write_failed");
  }

  // Socket traffic (including partial writes) must not drive library scans.
  auto const clock = std::chrono::steady_clock::now();
  if (clock < nextSnapshot_) return;
  auto const statuses = snapshot();
  bool const active = std::any_of(statuses.begin(), statuses.end(), [](auto const& status) {
    return !(status.flags & lt::torrent_flags::paused);
  });
  nextSnapshot_ = clock + (active ? 250ms : 1s);
  broadcastState(false, statuses);

  if (now == lastStatsPostedAt_) return;
  session_->post_session_stats();
  lastStatsPostedAt_ = now;
  for (auto it = pendingMountMoves_.begin(); it != pendingMountMoves_.end();) {
    auto m = meta_.find(*it);
    auto h = find(*it);
    if (m != meta_.end() && h.is_valid() && !m->second.finalSavePath.empty()) {
      auto& meta = m->second;
      if (driveMissing(meta.finalSavePath)) { ++it; continue; }
      auto const status = h.status(lt::torrent_handle::query_save_path);
      if (status.is_finished && status.save_path != meta.finalSavePath) {
        std::error_code ec;
        if (!meta.folderMove) fs::create_directories(meta.finalSavePath,ec);
        if (!ec && fs::is_directory(meta.finalSavePath,ec))
          h.move_storage(meta.finalSavePath,lt::move_flags_t::fail_if_exist);
        else emitLog("Destination unavailable after reconnect");
        meta.finalSavePath.clear();
        meta.folderMove = false;
        configDirty_ = true;
      }
    }
    it = pendingMountMoves_.erase(it);
  }
  std::map<std::string,bool> drives;
  for (auto const& st : statuses) {
    if (missingVolumes_.empty() && st.save_path.rfind("/Volumes/",0) != 0) continue;
    auto const id = torrentHash(st.handle);
    bool offline = false;
    if (st.save_path.rfind("/Volumes/",0) == 0) {
      auto root = st.save_path.substr(0, st.save_path.find('/',9));
      if (!drives.count(root)) drives[root] = driveMissing(root);
      offline = drives[root];
    }
    if (offline) {
      bool const wasRunning = !(st.flags & lt::torrent_flags::paused);
      if (missingVolumes_.insert(id).second && (wasRunning || st.errc)) resumeOnMount_.insert(id);
      if (wasRunning || (st.flags & lt::torrent_flags::auto_managed)) {
        st.handle.unset_flags(lt::torrent_flags::auto_managed);
        st.handle.pause();
      }
    } else if (missingVolumes_.erase(id) && resumeOnMount_.erase(id)) {
      st.handle.clear_error();
      st.handle.force_recheck();
      if (queueLimit_) st.handle.set_flags(lt::torrent_flags::auto_managed);
      else st.handle.resume();
    }
  }
  std::int64_t payloadRate = 0;
  for (auto const& status : statuses)
    if (!(status.flags & lt::torrent_flags::paused)) payloadRate += status.download_payload_rate;
  drift_discovery::attemptDivisor.store(pressure_.sample(payloadRate, config_.downloadLimit,
      sessionStats_.peersHalfOpen, sessionStats_.diskQueuedBytes, sessionStats_.diskQueuedJobs,
      config_.session.connectionsLimit));
  auto const generation = drift_discovery::networkChanges.load();
  if (generation != networkGeneration_) {
    networkGeneration_ = generation;
    pressure_ = {};
    drift_discovery::attemptDivisor.store(1);
    discoveryRetryAt_ = now + 8;
    discoveryAnnounceUntil_ = 0;
  }
  // A listener change can discard an in-flight DHT bootstrap. Retry once
  // after the replacement sockets have settled, only for an empty table.
  if (!bindingBlocked_ && discoveryRetryAt_ && now >= discoveryRetryAt_) {
    discoveryRetryAt_ = 0;
    auto const& s = config_.session;
    if (s.enableDHT && !s.anonymousMode && s.proxyType == "none" && !sessionStats_.dhtNodes) {
      // Replacing listen sockets in libtorrent creates new DHT nodes with
      // an empty bootstrap list. Restarting DHT reattaches configured routers,
      // including when no routing cache exists yet.
      lt::settings_pack toggle;
      toggle.set_bool(lt::settings_pack::enable_dht, false);
      session_->apply_settings(toggle);
      toggle.set_bool(lt::settings_pack::enable_dht, true);
      session_->apply_settings(toggle);
      discoveryAnnounceUntil_ = now + 45;
      if (auto bytes = readBoundedFile(fs::path(stateDir_) / "dht.nodes", 256 * 1024)) {
        try {
          auto state = lt::read_session_params(lt::span<char const>(bytes->data(), bytes->size()),
                                               lt::session_handle::save_dht_state);
          int remaining = 16;
          for (auto const& node : state.dht_state.nodes) {
            if (!remaining--) break;
            session_->add_dht_node({node.address().to_string(), node.port()});
          }
        } catch (std::exception const&) { emitLog("Ignoring invalid DHT cache"); }
      }
    }
  }
  // The first lookup may have run before any routing contacts answered.
  // Once recovered, give stalled public downloads a single new lookup.
  if (discoveryAnnounceUntil_ && sessionStats_.dhtNodes > 0) {
    auto const& s = config_.session;
    if (!bindingBlocked_ && now <= discoveryAnnounceUntil_ && s.enableDHT && !s.anonymousMode && s.proxyType == "none") {
      int budget = 4;
      for (auto const& status : statuses) {
        if (status.num_peers || status.is_finished || status.flags & lt::torrent_flags::paused) continue;
        auto info = status.handle.torrent_file();
        if (info && info->priv()) continue;
        status.handle.force_dht_announce();
        if (--budget == 0) break;
      }
    }
    discoveryAnnounceUntil_ = 0;
  }
  // Bound work and keep normal tracker minimum intervals. Never add
  // trackers or override binding, anonymous mode, proxy or DHT settings.
  auto const& policy = config_.session;
  if (!bindingBlocked_ && !policy.anonymousMode && policy.proxyType == "none") {
    int budget = 4;
    for (auto const& status : statuses) {
      if (status.flags & lt::torrent_flags::paused || status.is_finished || status.errc ||
          (status.state != lt::torrent_status::downloading &&
           status.state != lt::torrent_status::downloading_metadata)) continue;
      auto const id = torrentHash(status.handle);
      if (id.empty()) continue;
      if (!discovery_[id].due(now, generation, status.num_peers, status.download_payload_rate)) continue;
      auto const info = status.handle.torrent_file();
      if (info && info->priv()) continue;
      if (policy.enableDHT && sessionStats_.dhtNodes && !(status.flags & lt::torrent_flags::disable_dht))
        status.handle.force_dht_announce();
      if (!status.handle.trackers().empty()) status.handle.force_reannounce();
      if (--budget == 0) break;
    }
  }
  for (auto i = discovery_.begin(); i != discovery_.end();) {
    if (!torrents_.count(i->first)) i = discovery_.erase(i);
    else ++i;
  }
  int const resumeInterval = std::max(5, config_.session.resumeSaveInterval);
  for (auto const& status : statuses) {
    auto const& handle = status.handle;
    auto const hash = torrentHash(handle);
    if (hash.empty() || pendingSaves_.count(handle)) continue;
    auto& requested = resumeRequestedAt_[hash];
    if (now - requested >= resumeInterval &&
        (status.need_save_resume_data || failedSaves_.count(handle))) {
      saveResume(handle);
      requested = now;
    }
  }
  enforceSeedingLimits(statuses);
  for (auto it = torrents_.begin(); it != torrents_.end();) {
    if (!it->second.is_valid()) {
      pendingSaves_.erase(it->second);
      failedSaves_.erase(it->second);
      torrentIDs_.erase(it->second);
      it = torrents_.erase(it);
    } else {
      ++it;
    }
  }
}

Engine::Snapshot Engine::snapshot() const {
  // One call across the libtorrent thread boundary, including rate limits.
  return session_->get_torrent_status([](auto const&) { return true; },
      lt::torrent_handle::query_name | lt::torrent_handle::query_save_path
      | lt::torrent_handle::query_torrent_file
      | lt::torrent_handle::query_distributed_copies
      | lt::torrent_handle::query_accurate_download_counters);
}

void Engine::broadcastState(bool force) {
  broadcastState(force, snapshot());
}

void Engine::broadcastState(bool force, Snapshot const& statuses) {
  boost::json::object changed;
  boost::json::array removed;
  for (auto const& status : statuses) {
    auto const hash = torrentHash(status.handle);
    if (hash.empty()) continue;
    auto object = summary(status, hash);
    auto it = lastSummary_.find(hash);
    if (force || it == lastSummary_.end() || it->second != object) {
      lastSummary_[hash] = object;
      changed[hash] = std::move(object);
    }
  }
  for (auto it = lastSummary_.begin(); it != lastSummary_.end();) {
    if (torrents_.count(it->first)) {
      ++it;
    } else {
      removed.push_back(boost::json::value(it->first));
      resumeRequestedAt_.erase(it->first);
      it = lastSummary_.erase(it);
    }
  }
  if (!force && changed.empty() && removed.empty()) return;
  if (!emit_) return;
  boost::json::object event;
  event["op"] = "state";
  event["rid"] = static_cast<std::int64_t>(++rid_);
  event["torrents"] = std::move(changed);
  if (!removed.empty()) event["torrents_removed"] = std::move(removed);
  event["stats"] = stats(statuses);
  emit_(std::move(event));
}

boost::json::object Engine::summary(lt::torrent_status const& status, std::string const& hash) const {
  boost::json::object out;
  out.reserve(30);
  out["id"] = hash;
  auto metaIt = meta_.find(hash);
  out["name"] = (metaIt != meta_.end() && !metaIt->second.displayName.empty())
                    ? metaIt->second.displayName
                    : status.name;
  out["progress"] = static_cast<double>(status.progress);
  out["size"] = status.total;
  // Libtorrent's rolling rates can stay positive well after a pause.
  bool const paused = bool(status.flags & lt::torrent_flags::paused);
  out["downloadSpeed"] = paused ? 0 : status.download_payload_rate;
  out["uploadSpeed"] = paused ? 0 : status.upload_payload_rate;
  auto const remaining = status.total_wanted > status.total_wanted_done
                             ? status.total_wanted - status.total_wanted_done
                             : 0;
  if (!paused && status.state == lt::torrent_status::downloading
      && status.download_payload_rate > 0 && remaining > 0) {
    out["eta"] = static_cast<double>(remaining) / status.download_payload_rate;
  } else {
    out["eta"] = nullptr;
  }
  out["timeActive"] = static_cast<std::int64_t>(status.active_duration.count());
  out["ratio"] = status.all_time_download > 0
                     ? static_cast<double>(status.all_time_upload)
                           / static_cast<double>(status.all_time_download)
                     : 0.0;
  out["seeds"] = status.num_seeds;
  out["peers"] = status.num_peers;
  out["availability"] = static_cast<double>(status.distributed_copies);
  out["downloaded"] = status.all_time_download;
  out["completedBytes"] = status.total_done;
  out["remainingBytes"] = remaining;
  out["uploaded"] = status.all_time_upload;
  out["savePath"] = status.save_path;
  // Compute once per metadata lifetime, including multi-file torrents whose
  // display name does not have an extension. Ignore padding and sidecars.
  if (metaIt != meta_.end()) {
    auto& ext = metaIt->second.primaryExtension;
    if (!ext) {
      if (auto info = status.torrent_file.lock()) {
        auto const& layout = info->layout();
        std::int64_t largest = 0;
        ext.emplace();
        for (auto i : layout.file_range()) {
          if (layout.pad_file_at(i) || layout.file_size(i) <= largest) continue;
          largest = layout.file_size(i);
          auto const name = layout.file_name(i);
          auto const dot = name.rfind('.');
          ext->clear();
          if (dot == std::string_view::npos || name.size() - dot > 12) continue;
          for (unsigned char c : name.substr(dot + 1)) {
            if (!std::isalnum(c) || c >= 128) { ext->clear(); break; }
            ext->push_back(static_cast<char>(std::tolower(c)));
          }
        }
      }
    }
    if (ext && !ext->empty()) out["primaryExtension"] = *ext;
  }
  // Only expose the authority, never a private announce path or passkey.
  auto const& tracker = status.current_tracker;
  if (auto scheme = tracker.find("://"); scheme != std::string::npos) {
    auto host = tracker.substr(scheme + 3, tracker.find_first_of("/?#", scheme + 3) - (scheme + 3));
    host.erase(0, host.rfind('@') + 1);
    if (!host.empty() && host.front() == '[' && host.find(']') != std::string::npos)
      out["trackerHost"] = host.substr(1, host.find(']') - 1);
    else out["trackerHost"] = host.substr(0, host.find(':'));
  }
  if (metaIt != meta_.end() && metaIt->second.seedPolicy) out["seedPolicy"] = metaIt->second.seedPolicy;
  if (status.completed_time > 0) out["completedOn"] = static_cast<std::int64_t>(status.completed_time);
  out["addedOn"] = static_cast<std::int64_t>(status.added_time);
  out["sequential"] = bool(status.flags & lt::torrent_flags::sequential_download);
  out["firstLastPiecePriority"] =
      metaIt != meta_.end() && metaIt->second.firstLastPiecePriority;
  out["superSeeding"] = bool(status.flags & lt::torrent_flags::super_seeding);
  out["autoManaged"] = bool(status.flags & lt::torrent_flags::auto_managed);
  int const dlLimit = status.download_limit;
  int const ulLimit = status.upload_limit;
  out["downloadLimit"] = dlLimit > 0 ? dlLimit : 0;
  out["uploadLimit"] = ulLimit > 0 ? ulLimit : 0;

  std::string state;
  if (status.errc) {
    state = "error";
  } else if (paused) {
    state = !status.is_finished && (status.flags & lt::torrent_flags::auto_managed) ? "queued" : "stopped";
  } else if (status.moving_storage) {
    state = "moving";
  } else {
    switch (status.state) {
      case lt::torrent_status::checking_files:
      case lt::torrent_status::checking_resume_data:
        state = "checking";
        break;
      case lt::torrent_status::downloading_metadata:
        state = "downloading";
        break;
      case lt::torrent_status::downloading:
        state = (status.download_payload_rate == 0 && status.num_peers == 0)
                    ? "stalled"
                    : "downloading";
        break;
      case lt::torrent_status::finished:
        state = "completed";
        break;
      case lt::torrent_status::seeding:
        state = "seeding";
        break;
      default:
        state = "queued";
        break;
    }
  }
  if (missingVolumes_.count(hash) || pendingMountMoves_.count(hash)) out["driveMissing"] = true;
  out["status"] = state;
  if (metaIt != meta_.end() && !metaIt->second.category.empty()) {
    out["category"] = metaIt->second.category;
  } else {
    out["category"] = nullptr;
  }
  boost::json::array tags;
  if (metaIt != meta_.end()) {
    for (auto const& tag : metaIt->second.tags) tags.push_back(boost::json::value(tag));
  }
  out["tags"] = std::move(tags);
  return out;
}

boost::json::object Engine::detailsFor(lt::torrent_handle const& handle) const {
  auto const status = handle.status();
  auto const hash = torrentHash(handle);
  boost::json::object general;
  general["hash"] = hash;
  general["savePath"] = status.save_path;
  general["addedOn"] = static_cast<std::int64_t>(status.added_time);
  if (status.completed_time > 0) general["completedOn"] = static_cast<std::int64_t>(status.completed_time);
  else general["completedOn"] = nullptr;
  general["downloaded"] = status.all_time_download;
  general["uploaded"] = status.all_time_upload;
  general["wasted"] = status.total_failed_bytes + status.total_redundant_bytes;
  general["connections"] = status.num_peers;
  general["seedsConnected"] = status.num_seeds;
  general["seedsTotal"] = status.list_seeds;
  general["peersConnected"] = std::max(0, status.num_peers - status.num_seeds);
  general["peersTotal"] = status.list_peers;
  general["seedingTime"] = static_cast<std::int64_t>(status.seeding_duration.count());
  if (status.last_seen_complete > 0) {
    general["lastSeenComplete"] = static_cast<std::int64_t>(status.last_seen_complete);
  } else {
    general["lastSeenComplete"] = nullptr;
  }
  general["reannounceIn"] = static_cast<std::int64_t>(
      std::max<std::int64_t>(0, std::chrono::duration_cast<std::chrono::seconds>(status.next_announce).count()));
  general["totalWanted"] = status.total_wanted;
  general["totalWantedDone"] = status.total_wanted_done;
  general["piecesTotal"] = 0;
  general["piecesHave"] = status.num_pieces;
  general["pieceLength"] = 0;
  general["isPrivate"] = nullptr;
  general["hashV2"] = handle.info_hashes().has_v2() ? hashHex(handle.info_hashes().v2) : "";
  general["comment"] = "";
  general["createdBy"] = "";
  general["createdOn"] = nullptr;

  boost::json::array trackers;
  boost::json::array webSeeds;
  boost::json::array files;

  if (status.has_metadata) {
    auto const info = handle.torrent_file();
    if (info) {
      general["piecesTotal"] = info->num_pieces();
      general["pieceLength"] = info->piece_length();
      general["isPrivate"] = info->priv();
      // Bound the details payload even for multi-million piece torrents.
      // Each range reports its rarest piece, including our own copy.
      std::vector<int> copies;
      handle.piece_availability(copies);
      if (!copies.empty() && copies.size() == static_cast<std::size_t>(status.pieces.size())) {
        boost::json::array ranges;
        auto const count = std::min<std::size_t>(copies.size(), 256);
        for (std::size_t i = 0; i < count; ++i) {
          int minimum = std::numeric_limits<int>::max();
          for (auto j = i * copies.size() / count; j < (i + 1) * copies.size() / count; ++j) {
            bool const have = status.pieces.get_bit(lt::piece_index_t{static_cast<int>(j)});
            minimum = std::min(minimum, copies[j] + int(have));
          }
          ranges.push_back(minimum);
        }
        general["pieceAvailability"] = std::move(ranges);
      }
      general["comment"] = std::string(info->comment());
      general["createdBy"] = std::string(info->creator());
      if (info->creation_date() > 0) {
        general["createdOn"] = static_cast<std::int64_t>(info->creation_date());
      }
      auto const& storage = info->layout();
      auto const renamed = handle.get_renamed_files();
      lt::filenames const names(storage, renamed);
      std::vector<std::int64_t> progress;
      try {
        progress = handle.file_progress();
      } catch (...) {
        progress.clear();
      }
      for (lt::file_index_t i{0}; static_cast<int>(i) < storage.num_files(); ++i) {
        auto const index = static_cast<int>(i);
        boost::json::object file;
        file["name"] = names.file_path(i);
        file["size"] = storage.file_size(i);
        auto const done = index < static_cast<int>(progress.size()) ? progress[index] : 0;
        auto const size = storage.file_size(i);
        file["progress"] = size > 0 ? static_cast<double>(done) / static_cast<double>(size) : 0.0;
        file["priority"] = apiPriority(handle.file_priority(i));
        files.push_back(std::move(file));
      }
      for (auto const& url : handle.url_seeds()) {
        boost::json::object webSeed;
        webSeed["url"] = url;
        webSeed["seedType"] = "url";
        webSeeds.push_back(std::move(webSeed));
      }
      for (auto const& url : handle.http_seeds()) {
        boost::json::object webSeed;
        webSeed["url"] = url;
        webSeed["seedType"] = "http";
        webSeeds.push_back(std::move(webSeed));
      }
    }
  }

  for (auto const& tracker : handle.trackers()) {
    boost::json::object row;
    row["url"] = tracker.url;
    bool updating = false;
    int fails = 0;
    int complete = -1;
    int incomplete = -1;
    int downloaded = -1;
    bool working = false;
    bool skipped = false;
    bool attempted = false;
    std::string lastError;
    for (auto const& endpoint : tracker.endpoints) {
      for (auto const& ih : endpoint.info_hashes) {
        updating = updating || ih.updating;
        if (ih.last_error == lt::errors::announce_skipped) {
          skipped = true;
          continue;
        }
        attempted |= ih.start_sent || ih.fails > 0;
        fails = std::max(fails, static_cast<int>(ih.fails));
        working = working || (ih.start_sent && ih.fails == 0 && !ih.last_error);
        if (ih.last_error && (lastError.empty() || !endpoint.local_endpoint.address().is_loopback())) {
          const auto& message = ih.message;
          const bool printable = !message.empty() && message.size() <= 240
              && std::all_of(message.begin(), message.end(),
                             [](unsigned char c) { return c >= 32 && c <= 126; });
          lastError = printable ? message : ih.last_error.message();
        }
        if (ih.scrape_complete >= 0) complete = std::max(complete, ih.scrape_complete);
        if (ih.scrape_incomplete >= 0) incomplete = std::max(incomplete, ih.scrape_incomplete);
        if (ih.scrape_downloaded >= 0) downloaded = std::max(downloaded, ih.scrape_downloaded);
      }
    }
    row["status"] = updating ? "Updating"
                             : (working ? "Working"
                                        : (fails > 0 ? "Not working"
                                                     : (tracker.verified ? "Working" : "Not contacted")));
    if (!working && !updating && skipped && !attempted) {
      row["status"] = "Skipped";
      row["error"] = "No compatible route for this announce. Check network binding or retry after reconnecting.";
    }
    if (!working && fails > 0 && !lastError.empty()) row["error"] = lastError;
    row["peers"] = std::max(0, complete + incomplete);
    row["seeds"] = std::max(0, complete);
    row["leeches"] = std::max(0, incomplete);
    row["downloaded"] = std::max(0, downloaded);
    trackers.push_back(std::move(row));
  }

  boost::json::object out;
  out["general"] = std::move(general);
  out["trackers"] = std::move(trackers);
  out["peers"] = peersFor(handle);
  out["webSeeds"] = std::move(webSeeds);
  out["files"] = std::move(files);
  return out;
}

boost::json::array Engine::peersFor(lt::torrent_handle const& handle) {
  boost::json::array peers;
  try {
    std::vector<lt::peer_info> peerInfos;
    handle.get_peer_info(peerInfos);
    for (auto const& peer : peerInfos) {
      boost::json::object row;
      auto endpoint = peer.remote_endpoint();
      row["ip"] = endpoint.address().to_string();
      row["port"] = endpoint.port();
      auto local = peer.local_endpoint().address();
      if (!local.is_unspecified()) row["localAddress"] = local.to_string();
      row["client"] = peer.client;
      std::string flags;
      if (peer.flags & lt::peer_info::seed) flags += "S";
      if (peer.flags & lt::peer_info::utp_socket) flags += "P";
      if (peer.flags & lt::peer_info::rc4_encrypted) flags += "E";
      if (peer.flags & lt::peer_info::plaintext_encrypted) flags += "E";
      if (peer.flags & lt::peer_info::upload_only) flags += "U";
      if (flags.empty()) flags = "-";
      row["flags"] = flags;
      if (peer.connection_type & lt::peer_info::web_seed) row["connection"] = "Web seed";
      else if (peer.flags & lt::peer_info::utp_socket) row["connection"] = "μTP";
      else row["connection"] = "TCP";
      row["progress"] = static_cast<double>(peer.progress);
      row["downSpeed"] = peer.payload_down_speed;
      row["upSpeed"] = peer.payload_up_speed;
      row["country"] = "";
      row["countryCode"] = "";
      row["downloaded"] = peer.total_download;
      row["uploaded"] = peer.total_upload;
      peers.push_back(std::move(row));
    }
  } catch (...) {
    // Peer list is best-effort while a torrent is checking or paused.
  }

  return peers;
}

boost::json::object Engine::add(boost::json::object const& request) {
  AddOptions options;
  if (auto const* raw = request.if_contains("options"); raw && raw->is_object()) {
    auto const& obj = raw->as_object();
    if (auto const* value = obj.if_contains("savePath"); value && value->is_string()) {
      options.savePath = value->as_string().c_str();
    }
    if (auto const* value = obj.if_contains("stopped"); value && value->is_bool()) {
      options.stopped = value->as_bool();
    }
    if (auto const* value = obj.if_contains("sequential"); value && value->is_bool()) {
      options.sequential = value->as_bool();
    }
    if (auto const* value = obj.if_contains("firstLastPiecePriority"); value && value->is_bool()) {
      options.firstLastPiecePriority = value->as_bool();
    }
    if (auto const* value = obj.if_contains("autoManaged"); value && value->is_bool()) {
      options.autoManaged = value->as_bool();
    }
    if (auto const* value = obj.if_contains("contentLayout"); value && value->is_string()) {
      auto const& layout = value->as_string();
      if (layout == "Subfolder") options.contentLayout = ContentLayout::subfolder;
      else if (layout == "NoSubfolder") options.contentLayout = ContentLayout::noSubfolder;
      else if (layout != "Original") return errorResponse("add", "unknown content layout");
    }
    if (auto const* value = obj.if_contains("category"); value && value->is_string()) {
      options.category = value->as_string().c_str();
    }
    if (auto const* value = obj.if_contains("tags"); value && value->is_array()) {
      for (auto const& tag : value->as_array()) {
        if (tag.is_string()) options.tags.push_back(tag.as_string().c_str());
      }
    }
  }

  if (auto id = request.if_contains("restoreID"); id && id->is_string()) {
    options.restoreID = id->as_string().c_str();
    options.stopped = true;
  }
  std::string hash;
  std::string error;
  bool ok = false;
  if (auto const* magnet = request.if_contains("magnet"); magnet && magnet->is_string()) {
    ok = addMagnet(magnet->as_string().c_str(), options, hash, error);
  } else if (auto const* source = request.if_contains("source"); source && source->is_string()) {
    ok = addMagnet(source->as_string().c_str(), options, hash, error);
  } else if (auto const* torrent = request.if_contains("torrent"); torrent && torrent->is_string()) {
    constexpr auto maxEncodedBytes = ((kMaxTorrentMetadataBytes + 2) / 3) * 4;
    if (torrent->as_string().size() > maxEncodedBytes) return errorResponse("add", "torrent metadata is too large");
    auto bytes = base64Decode(torrent->as_string());
    ok = addTorrentFile(bytes, options, hash, error);
  } else {
    error = "missing magnet or torrent";
  }
  if (!ok) return errorResponse("add", error);
  // Publish the row before the reply. A queued full refresh may arrive
  // after a dependent command (e.g. starting a boost).
  if (emit_) {
    auto const status = find(hash).status();
    auto row = summary(status, hash);
    lastSummary_[hash] = row;
    boost::json::object changes;
    changes[hash] = std::move(row);
    emit_({{"op", "state"}, {"rid", ++rid_}, {"torrents", std::move(changes)}});
  }
  boost::json::object out;
  out["op"] = "add";
  out["ok"] = true;
  out["id"] = hash;
  return out;
}

boost::json::object Engine::remove(boost::json::object const& request) {
  std::vector<std::string> ids;
  if (auto const* id = request.if_contains("id"); id && id->is_string()) {
    ids.push_back(id->as_string().c_str());
  }
  if (auto const* list = request.if_contains("ids"); list && list->is_array()) {
    for (auto const& id : list->as_array()) {
      if (id.is_string()) ids.push_back(id.as_string().c_str());
    }
  }
  bool deleteFiles = false;
  if (auto const* value = request.if_contains("deleteFiles"); value && value->is_bool()) {
    deleteFiles = value->as_bool();
  }
  removals_.clear();
  auto const* token = request.if_contains("undoToken");
  boost::json::array removed, failed;
  for (auto const& id : ids) {
    auto it = torrents_.find(id);
    if (it == torrents_.end()) continue;
    // Remove aliases before the canonical checkpoint. A failed unlink must
    // never be followed by a destructive libtorrent removal.
    auto const handle = it->second;
    std::error_code ec;
    bool const aliasesRemoved = !handle.is_valid() || removeResumeAliases(id, handle.info_hashes());
    if (aliasesRemoved) fs::remove(resumePath(id), ec);
    if (!aliasesRemoved || ec) {
      if (handle.is_valid()) {
        handle.unset_flags(lt::torrent_flags::auto_managed);
        handle.pause();
        saveResume(handle);
      }
      failed.push_back(boost::json::value(id));
      continue;
    }
    if (!deleteFiles && handle.is_valid() && token &&
        token->is_string() && token->as_string().size() == 36) {
      auto params = handle.get_resume_data(lt::torrent_handle::save_info_dict);
      if (!params.save_path.empty()) {
        removals_.push_back(Removal{id, token->as_string().c_str(), std::move(params),
                                 meta_[id], std::chrono::steady_clock::now() + std::chrono::seconds(30)});
      }
    }
    pendingSaves_.erase(handle);
    failedSaves_.erase(handle);
    if (handle.is_valid()) {
      session_->remove_torrent(it->second,
                               deleteFiles ? lt::session::delete_files
                                           : lt::remove_flags_t{});
    }
    pendingMountMoves_.erase(id);
    missingVolumes_.erase(id);
    resumeOnMount_.erase(id);
    torrentIDs_.erase(it->second);
    torrents_.erase(it);
    meta_.erase(id);
    resumeRequestedAt_.erase(id);
    removed.push_back(boost::json::value(id));
    emitLog("remove " + id + (deleteFiles ? " (files)" : ""));
  }
  if (!removed.empty()) configDirty_ = true;
  broadcastState(false);
  boost::json::object out;
  out["op"] = "remove";
  out["ok"] = failed.empty();
  if (!failed.empty()) {
    out["message"] = "Could not remove " + std::to_string(failed.size()) +
        " torrent(s). Check storage permissions and retry. Their files were kept.";
    out["failed"] = std::move(failed);
  }
  if (!removals_.empty()) out["undoToken"] = removals_.front().token;
  out["removed"] = std::move(removed);
  return out;
}

boost::json::object Engine::undoRemoval(boost::json::object const& request) {
  auto const* token = request.if_contains("undoToken");
  if (removals_.empty() || !token || !token->is_string() || token->as_string() != removals_.front().token.c_str() ||
      std::chrono::steady_clock::now() >= removals_.front().expires)
    return errorResponse("undo_remove", "Undo is no longer available.");
  auto batch = std::move(removals_);
  removals_.clear();
  boost::json::array restored;
  for (auto& saved : batch) {
    if (torrents_.count(saved.id) || driveMissing(saved.params.save_path)) continue;
    auto& params = saved.params;
    // The files may have changed outside Drift. Never trust checkpoint piece claims.
    params.have_pieces.clear();
    params.verified_pieces.clear();
    params.unfinished_pieces.clear();
    params.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::seed_mode);
    params.flags |= lt::torrent_flags::paused | lt::torrent_flags::duplicate_is_error;
    lt::error_code ec;
    auto handle = session_->add_torrent(std::move(params), ec);
    if (ec) continue;
    registerTorrent(handle, saved.id);
    meta_[saved.id] = std::move(saved.meta);
    configDirty_ = true;
    applyTorrentSessionDefaults(handle);
    saveResume(handle);
    restored.emplace_back(saved.id);
  }
  broadcastState(false);
  if (restored.empty()) return errorResponse("undo_remove", "No torrents restored. Check for duplicates or disconnected drives.");
  return {{"op", "undo_remove"}, {"ok", true}, {"id", restored.front()}, {"ids",restored}};
}

boost::json::object Engine::startStop(boost::json::object const& request, bool start) {
  std::vector<std::string> ids;
  if (auto const* id = request.if_contains("id"); id && id->is_string()) {
    ids.push_back(id->as_string().c_str());
  }
  if (auto const* list = request.if_contains("ids"); list && list->is_array()) {
    for (auto const& id : list->as_array()) {
      if (id.is_string()) ids.push_back(id.as_string().c_str());
    }
  }
  boost::json::array changed;
  for (auto const& id : ids) {
    auto handle = find(id);
    if (!handle.is_valid()) continue;
    if (!start) resumeOnMount_.erase(id);
    if (start && missingVolumes_.count(id)) continue;
    if (start) {
      if (queueLimit_) handle.set_flags(lt::torrent_flags::auto_managed);
      else handle.resume();
    } else {
      // The queue manager may immediately resume an auto-managed torrent.
      handle.unset_flags(lt::torrent_flags::auto_managed);
      handle.pause();
    }
    changed.push_back(boost::json::value(id));
    saveResume(handle);
  }
  broadcastState(false);
  boost::json::object out;
  out["op"] = start ? "start" : "stop";
  out["ok"] = true;
  out["ids"] = std::move(changed);
  return out;
}

int Engine::torrentSlots() const {
  auto const configured = config_.session.activeDownloads;
  if (!queueLimit_) return configured;
  int const remaining = queueLimit_ - reservedFiles_;
  return configured < 0 ? remaining : std::min(remaining, configured);
}

boost::json::object Engine::coordinateQueue(boost::json::object const& request) {
  auto const* limit = request.if_contains("limit");
  auto const* files = request.if_contains("files");
  if (!limit || !limit->is_int64() || limit->as_int64() < 0 || limit->as_int64() > 1024 ||
      !files || !files->is_int64() || files->as_int64() < 0 || files->as_int64() > limit->as_int64())
    return errorResponse("shared_queue", "Invalid slot request");
  bool const enabling = !queueLimit_ && limit->as_int64();
  if (queueLimit_ != limit->as_int64() || reservedFiles_ != files->as_int64()) {
    queueLimit_ = int(limit->as_int64());
    reservedFiles_ = int(files->as_int64());
    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::active_downloads, torrentSlots());
    pack.set_bool(lt::settings_pack::dont_count_slow_torrents, !queueLimit_ && config_.session.dontCountSlowTorrents);
    session_->apply_settings(pack);
    if (enabling) {
      for (auto const& status : snapshot())
        if (!status.is_finished && !(status.flags & lt::torrent_flags::paused))
          status.handle.set_flags(lt::torrent_flags::auto_managed);
    }
  }
  int running = 0;
  for (auto const& status : snapshot())
    if (!status.is_finished && !(status.flags & lt::torrent_flags::paused)) ++running;
  return {{"op","shared_queue"},{"ok",true},{"running",running}};
}

boost::json::object Engine::list() {
  boost::json::object torrents;
  auto const statuses = snapshot();
  torrents.reserve(statuses.size());
  for (auto const& status : statuses) {
    auto const hash = torrentHash(status.handle);
    if (!hash.empty()) torrents[hash] = summary(status, hash);
  }
  boost::json::object out;
  out["op"] = "list";
  out["ok"] = true;
  out["full_update"] = true;
  out["rid"] = static_cast<std::int64_t>(++rid_);
  out["torrents"] = std::move(torrents);
  auto categoryResponse = categories();
  out["categories"] = categoryResponse["categories"];
  auto tagResponse = tags();
  out["tags"] = tagResponse["tags"];
  out["stats"] = stats(statuses);
  return out;
}

boost::json::object Engine::details(std::string const& hash) {
  auto handle = find(hash);
  if (!handle.is_valid()) return errorResponse("details", "unknown torrent");
  boost::json::object out;
  out["op"] = "details";
  out["ok"] = true;
  out["torrent"] = detailsFor(handle);
  return out;
}

boost::json::object Engine::peers(std::string const& hash) {
  auto handle = find(hash);
  if (!handle.is_valid()) return errorResponse("peers", "unknown torrent");
  return {{"op", "peers"}, {"ok", true}, {"peers", peersFor(handle)}};
}

boost::json::object Engine::exportTorrent(std::string const& hash) {
  auto handle = find(hash);
  if (!handle.is_valid()) return errorResponse("export_torrent", "unknown torrent");
  auto const info = handle.torrent_file();
  if (!info) return errorResponse("export_torrent", "metadata not available");
  auto const metadata = info->metadata();
  auto const size = info->metadata_size();
  if (!metadata || size <= 0) return errorResponse("export_torrent", "metadata not available");
  if (static_cast<std::size_t>(size) > kMaxTorrentMetadataBytes) {
    return errorResponse("export_torrent", "torrent metadata is too large");
  }
  std::string torrent = "d4:info";
  torrent.append(metadata.get(), static_cast<std::size_t>(size));
  torrent.push_back('e');
  boost::json::object out;
  out["op"] = "export_torrent";
  out["ok"] = true;
  out["data"] = base64Encode(torrent);
  out["encoding"] = "base64";
  return out;
}

boost::json::object Engine::pieceStates(std::string const& hash) {
  auto handle = find(hash);
  if (!handle.is_valid()) return errorResponse("piece_states", "unknown torrent");
  auto const status = handle.status(lt::torrent_handle::query_pieces);
  if (!status.has_metadata) return errorResponse("piece_states", "metadata not available");
  boost::json::array states;
  states.reserve(status.pieces.size());
  for (int i = 0; i < status.pieces.size(); ++i) {
    states.push_back(boost::json::value(status.pieces.get_bit(lt::piece_index_t{i}) ? 1 : 0));
  }
  boost::json::object out;
  out["op"] = "piece_states";
  out["ok"] = true;
  out["states"] = std::move(states);
  return out;
}

boost::json::object Engine::boostPiece(boost::json::object const& request, bool submit) {
  auto const op = submit ? "boost_piece" : "boost_piece_status";
  auto const* id = request.if_contains("id");
  auto const* index = request.if_contains("piece");
  if (!id || !id->is_string() || !index || !index->is_int64()) {
    return errorResponse(op, "missing torrent ID or piece index");
  }
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse(op, "unknown torrent");
  auto const info = handle.torrent_file();
  if (!info || !info->v1()) return errorResponse(op, "BitTorrent v1 piece hashes required");
  if (index->as_int64() < 0 || index->as_int64() >= info->num_pieces()) {
    return errorResponse(op, "piece index out of range");
  }
  auto const piece = lt::piece_index_t{static_cast<int>(index->as_int64())};
  boost::json::object out;
  out["op"] = op;
  out["ok"] = true;
  auto const status = handle.status({});
  if (status.errc) return errorResponse(op, status.errc.message());
  if (status.moving_storage || status.state == lt::torrent_status::checking_files
      || status.state == lt::torrent_status::checking_resume_data) {
    return errorResponse(op, "torrent storage is being checked or moved");
  }
  auto const havePiece = handle.have_piece(piece);
  if (!submit) {
    out["havePiece"] = havePiece;
    return out;
  }
  out["accepted"] = !havePiece;
  if (havePiece) return out;

  constexpr std::size_t maxPieceBytes = 16u * 1024 * 1024;
  auto const size = static_cast<std::size_t>(info->piece_size_for_req(piece));
  auto const* data = request.if_contains("data");
  if (size > maxPieceBytes || !data || !data->is_string()
      || data->as_string().size() != ((size + 2) / 3) * 4) {
    return errorResponse(op, "invalid or oversized piece data");
  }
  auto const bytes = base64Decode(data->as_string());
  if (bytes.size() != size || lt::hasher(lt::span<char const>(bytes)).final() != info->hash_for_piece(piece)) {
    return errorResponse(op, "piece data failed verification");
  }
  // Libtorrent owns the active storage layout, part files and piece picker.
  // The default add_piece flags preserve blocks already written by peers.
  handle.add_piece(piece, std::vector<char>(bytes.begin(), bytes.end()));
  return out;
}

boost::json::object Engine::limits() {
  boost::json::object out;
  out["op"] = "limits";
  out["ok"] = true;
  out["download"] = config_.downloadLimit;
  out["upload"] = config_.uploadLimit;
  return out;
}

boost::json::object Engine::setLimits(boost::json::object const& request) {
  auto const previousDownload = config_.downloadLimit;
  auto const previousUpload = config_.uploadLimit;
  lt::settings_pack pack;
  if (auto const* value = request.if_contains("download"); value && value->is_int64()) {
    pack.set_int(lt::settings_pack::download_rate_limit,
                 static_cast<int>(value->as_int64()));
    config_.downloadLimit = static_cast<int>(value->as_int64());
  }
  if (auto const* value = request.if_contains("upload"); value && value->is_int64()) {
    pack.set_int(lt::settings_pack::upload_rate_limit,
                 static_cast<int>(value->as_int64()));
    config_.uploadLimit = static_cast<int>(value->as_int64());
  }
  if (!saveConfig()) {
    config_.downloadLimit = previousDownload;
    config_.uploadLimit = previousUpload;
    return errorResponse("set_limits", "Could not save transfer limits. Previous limits remain in effect.");
  }
  configDirty_ = false;
  session_->apply_settings(pack);
  return limits();
}

std::vector<std::string> Engine::idsFrom(boost::json::object const& request) {
  std::vector<std::string> ids;
  if (auto const* id = request.if_contains("id"); id && id->is_string()) {
    ids.push_back(id->as_string().c_str());
  }
  if (auto const* list = request.if_contains("ids"); list && list->is_array()) {
    for (auto const& id : list->as_array()) {
      if (id.is_string()) ids.push_back(id.as_string().c_str());
    }
  }
  return ids;
}

std::vector<std::string> Engine::stringsFrom(boost::json::object const& request,
                                             char const* key) {
  std::vector<std::string> values;
  if (auto const* list = request.if_contains(key); list && list->is_array()) {
    for (auto const& value : list->as_array()) {
      if (value.is_string()) values.push_back(value.as_string().c_str());
    }
  } else if (auto const* value = request.if_contains(key); value && value->is_string()) {
    values.push_back(value->as_string().c_str());
  }
  return values;
}

namespace {

std::string trimCopy(std::string_view sv) {
  std::size_t start = 0;
  while (start < sv.size() && std::isspace(static_cast<unsigned char>(sv[start]))) ++start;
  std::size_t end = sv.size();
  while (end > start && std::isspace(static_cast<unsigned char>(sv[end - 1]))) --end;
  return std::string(sv.substr(start, end - start));
}

std::string normalizeDatOctets(std::string const& raw) {
  // Converts eMule zero-padded IPv4 octets (e.g. 001.002.003.004) to 1.2.3.4
  std::string out;
  std::stringstream ss(raw);
  std::string part;
  int count = 0;
  while (std::getline(ss, part, '.')) {
    if (part.empty()) return raw;
    for (unsigned char ch : part) {
      if (!std::isdigit(ch)) return raw;
    }
    int val = std::atoi(part.c_str());
    if (val < 0 || val > 255) return raw;
    if (count++ > 0) out.push_back('.');
    out += std::to_string(val);
  }
  return count == 4 ? out : raw;
}

void addFilterLine(lt::ip_filter& filter, std::string line) {
  auto hashPos = line.find('#');
  if (hashPos != std::string::npos) line.resize(hashPos);
  line = trimCopy(line);
  if (line.empty()) return;

  // PeerGuardian .p2p format: "Description:startIP-endIP"
  auto colonPos = line.rfind(':');
  if (colonPos != std::string::npos) {
    auto candidate = trimCopy(std::string_view(line).substr(colonPos + 1));
    auto dashPos = candidate.find('-');
    if (dashPos != std::string::npos) {
      lt::error_code ec1, ec2;
      auto a = lt::make_address(trimCopy(std::string_view(candidate).substr(0, dashPos)), ec1);
      auto b = lt::make_address(trimCopy(std::string_view(candidate).substr(dashPos + 1)), ec2);
      if (!ec1 && !ec2 && a <= b) {
        filter.add_rule(a, b, lt::ip_filter::blocked);
        return;
      }
    }
  }

  // eMule .dat format: "startIP - endIP , level , description"
  auto commaPos = line.find(',');
  auto rangePart = commaPos == std::string::npos ? line : trimCopy(std::string_view(line).substr(0, commaPos));
  auto dashPos = rangePart.find('-');
  if (dashPos != std::string::npos) {
    auto s1 = normalizeDatOctets(trimCopy(std::string_view(rangePart).substr(0, dashPos)));
    auto s2 = normalizeDatOctets(trimCopy(std::string_view(rangePart).substr(dashPos + 1)));
    lt::error_code ec1, ec2;
    auto a = lt::make_address(s1, ec1);
    auto b = lt::make_address(s2, ec2);
    if (!ec1 && !ec2 && a <= b) {
      filter.add_rule(a, b, lt::ip_filter::blocked);
      return;
    }
  }

  // CIDR v4: "a.b.c.d/prefix"
  auto slashPos = rangePart.find('/');
  if (slashPos != std::string::npos) {
    auto ipStr = normalizeDatOctets(trimCopy(std::string_view(rangePart).substr(0, slashPos)));
    int prefix = std::atoi(trimCopy(std::string_view(rangePart).substr(slashPos + 1)).c_str());
    lt::error_code ec;
    auto addr = lt::make_address_v4(ipStr, ec);
    if (!ec && prefix >= 0 && prefix <= 32) {
      std::uint32_t mask = prefix == 0 ? 0u : (~0u << (32 - prefix));
      std::uint32_t base = addr.to_uint() & mask;
      std::uint32_t top = base | ~mask;
      filter.add_rule(lt::address_v4(base), lt::address_v4(top), lt::ip_filter::blocked);
      return;
    }
  }

  lt::error_code ec;
  auto single = lt::make_address(normalizeDatOctets(rangePart), ec);
  if (!ec) filter.add_rule(single, single, lt::ip_filter::blocked);
}

}  // namespace

void Engine::applyIPFilter() {
  lt::ip_filter filter;
  for (auto const& text : bannedIPs_) {
    lt::error_code ec;
    auto address = lt::make_address(text, ec);
    if (ec) continue;
    filter.add_rule(address, address, lt::ip_filter::blocked);
  }
  if (config_.session.ipFilterEnabled && !config_.session.ipFilterPath.empty()) {
    auto resolved = expandHome(config_.session.ipFilterPath);
    std::error_code ec;
    auto const size = fs::file_size(resolved, ec);
    if (!ec && size <= 32u * 1024u * 1024u) {
      std::ifstream in(resolved);
      std::string line;
      while (std::getline(in, line)) {
        addFilterLine(filter, line);
      }
    }
  }
  session_->set_ip_filter(filter);
}

void Engine::applyFirstLastPiecePriority(lt::torrent_handle const& handle, bool enabled) {
  auto info = handle.torrent_file();
  if (!info) return;
  auto const& storage = info->files();
  auto const pieceLength = info->piece_length();
  if (pieceLength <= 0) return;
  for (lt::file_index_t i{0}; static_cast<int>(i) < storage.num_files(); ++i) {
    auto const offset = storage.file_offset(i);
    auto const size = storage.file_size(i);
    if (size <= 0) continue;
    auto const first = static_cast<int>(offset / pieceLength);
    auto const last = static_cast<int>((offset + size - 1) / pieceLength);
    if (enabled) {
      handle.set_piece_deadline(lt::piece_index_t{first}, 0);
      handle.set_piece_deadline(lt::piece_index_t{last}, 0);
    } else {
      handle.reset_piece_deadline(lt::piece_index_t{first});
      handle.reset_piece_deadline(lt::piece_index_t{last});
    }
  }
}

boost::json::object Engine::importQbittorrent(boost::json::object const& request) {
  auto const* pathValue = request.if_contains("path");
  if (!pathValue || !pathValue->is_string()) {
    return errorResponse("import_qb", "missing BT_backup path");
  }
  auto const* saveValue = request.if_contains("savePath");
  std::string target = (saveValue && saveValue->is_string())
                           ? saveValue->as_string().c_str()
                           : "";
  bool startImported = true;
  if (auto const* start = request.if_contains("start"); start && start->is_bool()) {
    startImported = start->as_bool();
  }

  std::error_code ec;
  fs::path directory(pathValue->as_string().c_str());
  if (!fs::is_directory(directory, ec)) {
    return errorResponse("import_qb", "BT_backup directory not found");
  }

  int imported = 0;
  int skipped = 0;
  boost::json::array errors;
  std::set<std::string> withResume;

  auto importOne = [&](fs::path const& torrentPath, fs::path const* resumePath) {
    auto const torrentBytes = readBoundedFile(torrentPath, kMaxTorrentMetadataBytes);
    if (!torrentBytes) {
      ++skipped;
      if (errors.size() < 12) {
        errors.push_back(boost::json::value("unreadable or oversized " + torrentPath.filename().string()));
      }
      return;
    }
    lt::error_code torrentError;
    lt::torrent_info info(lt::span<char const>(*torrentBytes), torrentError, lt::from_span);
    if (torrentError) {
      ++skipped;
      if (errors.size() < 12) {
        errors.push_back(boost::json::value(torrentPath.filename().string() + ": " + torrentError.message()));
      }
      return;
    }

    lt::add_torrent_params atp;
    lt::bdecode_node resumeNode;
    std::string resumeBytes;
    if (resumePath != nullptr) {
      auto bytes = readBoundedFile(*resumePath, kMaxImportedResumeBytes);
      if (bytes) {
        resumeBytes = std::move(*bytes);
      } else if (errors.size() < 12) {
        errors.push_back(boost::json::value("unreadable or oversized " + resumePath->filename().string()));
      }
    }
    if (!resumeBytes.empty()) {
      lt::error_code resumeError;
      auto parsed = lt::read_resume_data(
          lt::span<char const>(resumeBytes.data(),
                               static_cast<std::ptrdiff_t>(resumeBytes.size())),
          resumeError);
      if (!resumeError) atp = std::move(parsed);
      else if (errors.size() < 12) {
        errors.push_back(boost::json::value(torrentPath.stem().string()
                                            + " resume: " + resumeError.message()));
      }
      lt::error_code bdecodeError;
      resumeNode = lt::bdecode(
          lt::span<char const>(resumeBytes.data(),
                               static_cast<std::ptrdiff_t>(resumeBytes.size())),
          bdecodeError);
    }

    atp.ti = std::make_shared<lt::torrent_info>(info);
    if (!target.empty()) atp.save_path = target;
    else if (atp.save_path.empty()) atp.save_path = config_.savePath;
    if (startImported) {
      if (queueLimit_) atp.flags |= lt::torrent_flags::auto_managed | lt::torrent_flags::paused;
      else atp.flags &= ~lt::torrent_flags::paused;
    } else {
      atp.flags |= lt::torrent_flags::paused;
      atp.flags &= ~lt::torrent_flags::auto_managed;
    }
    atp.flags |= lt::torrent_flags::duplicate_is_error;
    lt::error_code addError;
    auto handle = session_->add_torrent(std::move(atp), addError);
    if (addError) {
      ++skipped;
      if (addError != lt::errors::duplicate_torrent && errors.size() < 12) {
        errors.push_back(boost::json::value(torrentPath.stem().string()
                                            + ": " + addError.message()));
      }
      return;
    }

    auto const hash = registerTorrent(handle, hashHex(handle.info_hashes().get_best()));
    std::string checkpointError;
    if (!checkpointNew(handle, checkpointError)) {
      ++skipped;
      if (errors.size() < 12) errors.push_back(boost::json::value(checkpointError));
      return;
    }
    auto& meta = meta_[hash];
    if (resumeNode.type() == lt::bdecode_node::dict_t) {
      auto const name = resumeNode.dict_find_string_value("qBt-name");
      if (!name.empty()) meta.displayName = std::string(name);
      auto const category = resumeNode.dict_find_string_value("qBt-category");
      if (!category.empty()) meta.category = std::string(category);
      auto const tags = resumeNode.dict_find_list("qBt-tags");
      if (tags.type() == lt::bdecode_node::list_t) {
        for (int i = 0; i < tags.list_size(); ++i) {
          auto const tag = tags.list_string_value_at(i);
          if (!tag.empty()) meta.tags.push_back(std::string(tag));
        }
      }
      if (resumeNode.dict_find_int_value("qBt-firstLastPiecePriority", 0) != 0) {
        meta.firstLastPiecePriority = true;
        applyFirstLastPiecePriority(handle, true);
      }
    }
    if (!meta.category.empty() && categoryPaths_.find(meta.category) == categoryPaths_.end()) {
      categoryPaths_[meta.category] = "";
    }
    for (auto const& tag : meta.tags) {
      if (std::find(knownTags_.begin(), knownTags_.end(), tag) == knownTags_.end()) {
        knownTags_.push_back(tag);
      }
    }
    ++imported;
    if (meta.firstLastPiecePriority) saveResume(handle);
    emitLog("imported " + hash + " from qBittorrent");
  };

  for (auto const& entry : fs::directory_iterator(directory, ec)) {
    if (entry.path().extension() != ".fastresume") continue;
    if (entry.is_symlink(ec) || !entry.is_regular_file(ec) || entry.file_size(ec) > kMaxImportedResumeBytes || ec) {
      withResume.insert(entry.path().stem().string());
      ++skipped;
      if (errors.size() < 12) errors.emplace_back("Invalid or oversized resume file");
      continue;
    }
    auto stem = entry.path().stem().string();
    withResume.insert(stem);
    auto torrentPath = directory / (stem + ".torrent");
    if (!fs::is_regular_file(torrentPath, ec)) {
      ++skipped;
      if (errors.size() < 12) errors.push_back(boost::json::value(stem + ": missing .torrent"));
      continue;
    }
    importOne(torrentPath, &entry.path());
  }

  // qBittorrent can have torrents that never wrote fastresume data yet.
  for (auto const& entry : fs::directory_iterator(directory, ec)) {
    if (!entry.is_regular_file()) continue;
    if (entry.path().extension() != ".torrent") continue;
    auto stem = entry.path().stem().string();
    if (withResume.find(stem) != withResume.end()) continue;
    importOne(entry.path(), nullptr);
  }

  configDirty_ = !saveConfig();
  if (configDirty_) emitDiagnostic("config_write_failed");
  broadcastState(true);
  boost::json::object out;
  out["op"] = "import_qb";
  out["ok"] = true;
  out["imported"] = imported;
  out["skipped"] = skipped;
  out["errors"] = std::move(errors);
  return out;
}

boost::json::object Engine::stats() {
  return stats(snapshot());
}

boost::json::object Engine::stats(Snapshot const& statuses) {
  std::int64_t received = 0;
  std::int64_t sent = 0;
  std::int64_t receivedAll = 0;
  std::int64_t sentAll = 0;
  std::int64_t downSpeed = 0;
  std::int64_t upSpeed = 0;
  std::int64_t wasted = 0;
  std::int64_t totalFailed = 0;
  std::int64_t totalRedundant = 0;
  std::int64_t totalSeeds = 0;
  std::int64_t totalLeeches = 0;
  std::int64_t totalSize = 0;
  std::int64_t totalRemaining = 0;
  for (auto const& status : statuses) {
    received += status.total_download;
    sent += status.total_upload;
    receivedAll += status.all_time_download;
    sentAll += status.all_time_upload;
    if (!(status.flags & lt::torrent_flags::paused)) {
      downSpeed += status.download_payload_rate;
      upSpeed += status.upload_payload_rate;
    }
    totalFailed += status.total_failed_bytes;
    totalRedundant += status.total_redundant_bytes;
    wasted += status.total_failed_bytes + status.total_redundant_bytes;
    totalSeeds += status.num_seeds;
    totalLeeches += std::max(0, status.num_peers - status.num_seeds);
    totalSize += status.total_wanted;
    if (status.total_wanted > status.total_wanted_done) {
      totalRemaining += status.total_wanted - status.total_wanted_done;
    }
  }
  std::error_code ec;
  auto const space = fs::space(config_.savePath, ec);
  auto const now = unixNow();
  boost::json::object out;
  out["received"] = received;
  out["sent"] = sent;
  out["wasted"] = wasted;
  out["globalRatio"] = receivedAll > 0
                           ? static_cast<double>(sentAll) / static_cast<double>(receivedAll)
                           : 0.0;
  out["freeSpaceOnDisk"] = ec ? 0 : static_cast<std::int64_t>(space.available);
  out["downloadSpeed"] = downSpeed;
  out["uploadSpeed"] = upSpeed;

  // Detailed metrics
  out["allTimeDownload"] = receivedAll;
  out["allTimeUpload"] = sentAll;
  out["totalFailedBytes"] = totalFailed;
  out["totalRedundantBytes"] = totalRedundant;
  out["totalSeeds"] = totalSeeds;
  out["totalLeeches"] = totalLeeches;
  out["totalSize"] = totalSize;
  out["totalRemaining"] = totalRemaining;
  out["uptimeSeconds"] = startedAt_ > 0 ? std::max<std::int64_t>(0, now - startedAt_) : 0;
  out["listenPort"] = listenPort();

  out["payloadDownload"] = sessionStats_.netRecvPayload;
  out["payloadUpload"] = sessionStats_.netSentPayload;
  out["protocolOverheadDown"] = sessionStats_.netRecvIPOverhead;
  out["protocolOverheadUp"] = sessionStats_.netSentIPOverhead;
  out["trackerDownload"] = sessionStats_.netRecvTracker;
  out["trackerUpload"] = sessionStats_.netSentTracker;
  out["hasIncomingConnections"] = sessionStats_.hasIncomingConnections;

  out["peersConnected"] = sessionStats_.peersConnected;
  out["peersHalfOpen"] = sessionStats_.peersHalfOpen;
  out["peersTCP"] = sessionStats_.peersTCP;
  out["peersUTP"] = sessionStats_.peersUTP;
  out["peersBanned"] = sessionStats_.peersBanned;
  out["peersBannedHash"] = sessionStats_.peersBannedHash;
  out["unchokeSlots"] = sessionStats_.sesUnchokeSlots;

  out["dhtNodes"] = sessionStats_.dhtNodes;
  out["dhtTorrents"] = sessionStats_.dhtTorrents;
  out["dhtBytesIn"] = sessionStats_.dhtBytesIn;
  out["dhtBytesOut"] = sessionStats_.dhtBytesOut;

  out["diskQueuedBytes"] = sessionStats_.diskQueuedBytes;
  out["diskQueuedJobs"] = sessionStats_.diskQueuedJobs;
  out["diskReadOps"] = sessionStats_.diskReadOps;
  out["diskWriteOps"] = sessionStats_.diskWriteOps;
  out["diskBlocksRead"] = sessionStats_.diskBlocksRead;
  out["diskBlocksWritten"] = sessionStats_.diskBlocksWritten;
  out["diskFilePoolHits"] = sessionStats_.diskFilePoolHits;
  out["diskFilePoolMisses"] = sessionStats_.diskFilePoolMisses;

  out["bindingBlocked"] = bindingBlocked_;
  if (drift_binding::isTunnel(effectiveDevice_)) out["vpnInterface"] = effectiveDevice_;
  out["protection"] = protection_;
  out["dhtEnabled"] = !bindingBlocked_ && config_.session.enableDHT;
  out["lsdEnabled"] = allowLocalDiscovery() && config_.session.enableLSD;
  out["pexEnabled"] = config_.session.enablePeX;
  out["upnpEnabled"] = allowLocalDiscovery() && config_.session.enableUPnP;
  out["natpmpEnabled"] = allowLocalDiscovery() && config_.session.enableNATPMP;
  out["anonymousMode"] = config_.session.anonymousMode;
  out["encryptionMode"] = config_.session.encryptionMode;
  out["proxyType"] = config_.session.proxyType;
  return out;
}

boost::json::object Engine::setFlags(boost::json::object const& request) {
  auto const ids = idsFrom(request);
  auto const* sequential = request.if_contains("sequential");
  auto const* superSeeding = request.if_contains("superSeeding");
  auto const* autoManaged = request.if_contains("autoManaged");
  auto const* firstLast = request.if_contains("firstLastPiecePriority");
  for (auto const& id : ids) {
    auto handle = find(id);
    if (!handle.is_valid()) continue;
    if (auto policy = request.if_contains("seedPolicy"); policy && policy->is_int64()
        && policy->as_int64() >= -525600 && policy->as_int64() <= 100000)
      meta_[id].seedPolicy = static_cast<int>(policy->as_int64());
    if (auto path = request.if_contains("folderOnFinish"); path && path->is_string()
        && !handle.status().is_finished && meta_[id].finalSavePath.empty()) {
      fs::path dest(path->as_string().c_str());
      std::error_code ec;
      if (dest.is_absolute() && fs::is_directory(dest, ec)) {
        meta_[id].finalSavePath = dest.string();
        meta_[id].folderMove = true;
      }
    }
    if (sequential && sequential->is_bool()) {
      if (sequential->as_bool()) handle.set_flags(lt::torrent_flags::sequential_download);
      else handle.unset_flags(lt::torrent_flags::sequential_download);
    }
    if (superSeeding && superSeeding->is_bool()) {
      if (superSeeding->as_bool()) handle.set_flags(lt::torrent_flags::super_seeding);
      else handle.unset_flags(lt::torrent_flags::super_seeding);
    }
    if (autoManaged && autoManaged->is_bool()) {
      if (autoManaged->as_bool()) handle.set_flags(lt::torrent_flags::auto_managed);
      else if (!queueLimit_) handle.unset_flags(lt::torrent_flags::auto_managed);
    }
    if (firstLast && firstLast->is_bool()) {
      meta_[id].firstLastPiecePriority = firstLast->as_bool();
      applyFirstLastPiecePriority(handle, firstLast->as_bool());
    }
    saveResume(handle);
  }
  configDirty_ = true;
  boost::json::object out;
  out["op"] = "set_flags";
  out["ok"] = true;
  out["ids"] = boost::json::array();
  for (auto const& id : ids) out["ids"].as_array().push_back(boost::json::value(id));
  return out;
}

boost::json::object Engine::recheck(boost::json::object const& request) {
  for (auto const& id : idsFrom(request)) {
    auto handle = find(id);
    if (handle.is_valid()) handle.force_recheck();
  }
  boost::json::object out;
  out["op"] = "recheck";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::queue(boost::json::object const& request) {
  auto const* move = request.if_contains("move");
  auto const direction = (move && move->is_string()) ? std::string(move->as_string().c_str()) : "";
  for (auto const& id : idsFrom(request)) {
    auto handle = find(id);
    if (!handle.is_valid()) continue;
    if (direction == "top") handle.queue_position_top();
    else if (direction == "up") handle.queue_position_up();
    else if (direction == "down") handle.queue_position_down();
    else if (direction == "bottom") handle.queue_position_bottom();
  }
  boost::json::object out;
  out["op"] = "queue";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::rename(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  auto const* name = request.if_contains("name");
  if (!id || !id->is_string() || !name || !name->is_string()) {
    return errorResponse("rename", "missing id or name");
  }
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("rename", "unknown torrent");
  auto const newName = std::string(name->as_string());
  if (newName.empty() || newName == "." || newName == ".."
      || newName.find('\0') != std::string::npos || fs::path(newName).filename() != newName) {
    return errorResponse("rename", "name must be a single path component");
  }
  auto info = handle.torrent_file();
  if (info) {
    auto const& storage = info->layout();
    auto const renamed = handle.get_renamed_files();
    lt::filenames const names(storage, renamed);
    if (storage.num_files() == 1) {
      auto const index = lt::file_index_t{0};
      fs::path const path = names.file_path(index);
      handle.rename_file(index, (path.parent_path() / newName).string());
    } else {
      auto const current = meta_.find(id->as_string().c_str());
      auto const oldName = current != meta_.end() && !current->second.displayName.empty()
                               ? current->second.displayName : info->name();
      for (auto i : storage.file_range()) {
        auto const path = names.file_path(i);
        if (path.rfind(oldName + "/", 0) == 0) {
          handle.rename_file(i, newName + path.substr(oldName.size()));
        }
      }
    }
  }
  meta_[id->as_string().c_str()].displayName = newName;
  configDirty_ = true;
  saveResume(handle);
  broadcastState(false);
  boost::json::object out;
  out["op"] = "rename";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::setLocation(boost::json::object const& request) {
  auto const* location = request.if_contains("location");
  if (!location || !location->is_string()) return errorResponse("set_location", "missing location");
  for (auto const& id : idsFrom(request)) {
    auto handle = find(id);
    if (!handle.is_valid()) continue;
    if (meta_[id].folderMove) {
      meta_[id].finalSavePath.clear();
      meta_[id].folderMove = false;
      configDirty_ = true;
    }
    handle.move_storage(location->as_string().c_str());
  }
  boost::json::object out;
  out["op"] = "set_location";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::setTorrentLimits(boost::json::object const& request) {
  auto const* dl = request.if_contains("downloadLimit");
  auto const* ul = request.if_contains("uploadLimit");
  int const dlVal = (dl && dl->is_int64() && dl->as_int64() > 0) ? static_cast<int>(dl->as_int64()) : -1;
  int const ulVal = (ul && ul->is_int64() && ul->as_int64() > 0) ? static_cast<int>(ul->as_int64()) : -1;
  for (auto const& id : idsFrom(request)) {
    auto handle = find(id);
    if (!handle.is_valid()) continue;
    if (dl && dl->is_int64()) handle.set_download_limit(dlVal);
    if (ul && ul->is_int64()) handle.set_upload_limit(ulVal);
    saveResume(handle);
  }
  boost::json::object out;
  out["op"] = "set_torrent_limits";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::setFilePriority(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  auto const* index = request.if_contains("fileIndex");
  auto const* priority = request.if_contains("priority");
  if (!id || !id->is_string() || !index || !index->is_int64() || !priority || !priority->is_int64()) {
    return errorResponse("file_priority", "missing id/fileIndex/priority");
  }
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("file_priority", "unknown torrent");
  auto const value = static_cast<int>(priority->as_int64());
  lt::download_priority_t converted = lt::default_priority;
  if (value == 0) converted = lt::dont_download;
  else if (value == 6) converted = lt::download_priority_t{6};
  else if (value == 7) converted = lt::download_priority_t{7};
  if (playHandle_ == handle) restorePlayback();
  handle.file_priority(lt::file_index_t{static_cast<int>(index->as_int64())}, converted);
  saveResume(handle);
  boost::json::object out;
  out["op"] = "file_priority";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::categories() {
  boost::json::array list;
  for (auto const& [name, savePath] : categoryPaths_) {
    boost::json::object entry;
    entry["name"] = name;
    entry["savePath"] = savePath;
    list.push_back(std::move(entry));
  }
  boost::json::object out;
  out["op"] = "categories";
  out["ok"] = true;
  out["categories"] = std::move(list);
  return out;
}

boost::json::object Engine::createCategory(boost::json::object const& request) {
  auto const* name = request.if_contains("name");
  if (!name || !name->is_string()) return errorResponse("create_category", "missing name");
  auto const* savePath = request.if_contains("savePath");
  categoryPaths_[name->as_string().c_str()] =
      (savePath && savePath->is_string()) ? savePath->as_string().c_str() : "";
  configDirty_ = true;
  return categories();
}

boost::json::object Engine::removeCategories(boost::json::object const& request) {
  for (auto const& name : stringsFrom(request, "names")) {
    categoryPaths_.erase(name);
    for (auto& [hash, meta] : meta_) {
      (void)hash;
      if (meta.category == name) meta.category.clear();
    }
  }
  configDirty_ = true;
  return categories();
}

boost::json::object Engine::setCategory(boost::json::object const& request) {
  auto const* category = request.if_contains("category");
  std::string name = (category && category->is_string()) ? category->as_string().c_str() : "";
  if (!name.empty() && categoryPaths_.find(name) == categoryPaths_.end()) {
    categoryPaths_[name] = "";
  }
  std::string targetDir = config_.savePath;
  if (!name.empty()) {
    auto it = categoryPaths_.find(name);
    if (it != categoryPaths_.end() && !it->second.empty()) {
      targetDir = expandHome(it->second);
    }
  }
  for (auto const& id : idsFrom(request)) {
    auto& meta = meta_[id];
    meta.category = name;
    if (config_.session.autoTorrentManagement) {
      auto handle = find(id);
      if (handle.is_valid()) {
        if (!meta.finalSavePath.empty()) {
          meta.finalSavePath = targetDir;
        } else {
          auto const st = handle.status(lt::torrent_handle::query_save_path);
          if (st.save_path != targetDir && !driveMissing(targetDir)) {
            std::error_code ec;
            fs::create_directories(targetDir, ec);
            handle.move_storage(targetDir);
          }
        }
      }
    }
  }
  configDirty_ = true;
  broadcastState(false);
  boost::json::object out;
  out["op"] = "set_category";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::tags() {
  boost::json::array list;
  for (auto const& tag : knownTags_) list.push_back(boost::json::value(tag));
  boost::json::object out;
  out["op"] = "tags";
  out["ok"] = true;
  out["tags"] = std::move(list);
  return out;
}

boost::json::object Engine::createTags(boost::json::object const& request) {
  for (auto const& tag : stringsFrom(request, "names")) {
    if (std::find(knownTags_.begin(), knownTags_.end(), tag) == knownTags_.end()) {
      knownTags_.push_back(tag);
    }
  }
  configDirty_ = true;
  return tags();
}

boost::json::object Engine::deleteTags(boost::json::object const& request) {
  for (auto const& tag : stringsFrom(request, "names")) {
    knownTags_.erase(std::remove(knownTags_.begin(), knownTags_.end(), tag), knownTags_.end());
    for (auto& [hash, meta] : meta_) {
      (void)hash;
      meta.tags.erase(std::remove(meta.tags.begin(), meta.tags.end(), tag), meta.tags.end());
    }
  }
  configDirty_ = true;
  broadcastState(false);
  return tags();
}

boost::json::object Engine::addRemoveTags(boost::json::object const& request, bool add) {
  auto const tags = stringsFrom(request, "tags");
  for (auto const& id : idsFrom(request)) {
    auto& list = meta_[id].tags;
    for (auto const& tag : tags) {
      if (add) {
        if (std::find(list.begin(), list.end(), tag) == list.end()) list.push_back(tag);
        if (std::find(knownTags_.begin(), knownTags_.end(), tag) == knownTags_.end()) {
          knownTags_.push_back(tag);
        }
      } else {
        list.erase(std::remove(list.begin(), list.end(), tag), list.end());
      }
    }
  }
  configDirty_ = true;
  broadcastState(false);
  boost::json::object out;
  out["op"] = add ? "add_tags" : "remove_tags";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::addTrackers(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  if (!id || !id->is_string()) return errorResponse("add_trackers", "missing id");
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("add_trackers", "unknown torrent");
  for (auto const& url : stringsFrom(request, "urls")) {
    handle.add_tracker(lt::announce_entry(url));
  }
  saveResume(handle);
  boost::json::object out;
  out["op"] = "add_trackers";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::editTracker(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  auto const* oldURL = request.if_contains("oldURL");
  auto const* newURL = request.if_contains("newURL");
  if (!id || !id->is_string() || !oldURL || !oldURL->is_string()
      || !newURL || !newURL->is_string()) {
    return errorResponse("edit_tracker", "missing id/oldURL/newURL");
  }
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("edit_tracker", "unknown torrent");
  std::vector<lt::announce_entry> trackers = handle.trackers();
  for (auto& tracker : trackers) {
    if (tracker.url == oldURL->as_string()) tracker.url = newURL->as_string().c_str();
  }
  handle.replace_trackers(trackers);
  handle.force_reannounce();
  saveResume(handle);
  boost::json::object out;
  out["op"] = "edit_tracker";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::removeTrackers(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  if (!id || !id->is_string()) return errorResponse("remove_trackers", "missing id");
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("remove_trackers", "unknown torrent");
  auto removed = stringsFrom(request, "urls");
  std::vector<lt::announce_entry> trackers = handle.trackers();
  trackers.erase(std::remove_if(trackers.begin(), trackers.end(), [&](auto const& tracker) {
                   return std::find(removed.begin(), removed.end(), tracker.url) != removed.end();
                 }),
                 trackers.end());
  handle.replace_trackers(trackers);
  saveResume(handle);
  boost::json::object out;
  out["op"] = "remove_trackers";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::reannounce(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  if (!id || !id->is_string()) return errorResponse("reannounce", "missing id");
  auto handle = find(id->as_string().c_str());
  if (handle.is_valid()) handle.force_reannounce();
  boost::json::object out;
  out["op"] = "reannounce";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::addWebSeeds(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  if (!id || !id->is_string()) return errorResponse("add_web_seeds", "missing id");
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("add_web_seeds", "unknown torrent");
  for (auto const& url : stringsFrom(request, "urls")) handle.add_url_seed(url);
  saveResume(handle);
  boost::json::object out;
  out["op"] = "add_web_seeds";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::editWebSeed(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  auto const* oldURL = request.if_contains("oldURL");
  auto const* newURL = request.if_contains("newURL");
  if (!id || !id->is_string() || !oldURL || !oldURL->is_string()
      || !newURL || !newURL->is_string()) {
    return errorResponse("edit_web_seed", "missing id/oldURL/newURL");
  }
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("edit_web_seed", "unknown torrent");
  handle.remove_url_seed(oldURL->as_string().c_str());
  handle.add_url_seed(newURL->as_string().c_str());
  saveResume(handle);
  boost::json::object out;
  out["op"] = "edit_web_seed";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::removeWebSeeds(boost::json::object const& request) {
  auto const* id = request.if_contains("id");
  if (!id || !id->is_string()) return errorResponse("remove_web_seeds", "missing id");
  auto handle = find(id->as_string().c_str());
  if (!handle.is_valid()) return errorResponse("remove_web_seeds", "unknown torrent");
  for (auto const& url : stringsFrom(request, "urls")) handle.remove_url_seed(url);
  saveResume(handle);
  boost::json::object out;
  out["op"] = "remove_web_seeds";
  out["ok"] = true;
  return out;
}

boost::json::object Engine::banIPs(boost::json::object const& request, bool ban) {
  auto const ips = stringsFrom(request, "ips");
  for (auto const& ip : ips) {
    if (ban) {
      if (std::find(bannedIPs_.begin(), bannedIPs_.end(), ip) == bannedIPs_.end()) {
        bannedIPs_.push_back(ip);
      }
    } else {
      bannedIPs_.erase(std::remove(bannedIPs_.begin(), bannedIPs_.end(), ip), bannedIPs_.end());
    }
  }
  applyIPFilter();
  configDirty_ = true;
  boost::json::array list;
  for (auto const& ip : bannedIPs_) list.push_back(boost::json::value(ip));
  boost::json::object out;
  out["op"] = ban ? "ban_ips" : "unban_ips";
  out["ok"] = true;
  out["ips"] = std::move(list);
  return out;
}

boost::json::object Engine::handle(boost::json::object const& request) {
  auto const op = request.if_contains("op");
  if (!op || !op->is_string()) return errorResponse("", "missing op");
  try {
    auto const name = std::string(op->as_string().c_str());
    if (name == "hello") {
      boost::json::object out;
      out["op"] = "hello";
      out["ok"] = true;
      out["v"] = 1;
      out["engine"] = "drift-engine";
      out["engineVersion"] = DRIFT_ENGINE_VERSION;
      out["libtorrent"] = LIBTORRENT_VERSION;
      out["listenPort"] = listenPort();
      return out;
    }
    if (name == "ping") {
      boost::json::object out;
      out["op"] = "pong";
      out["ok"] = true;
      out["engine"] = "drift-engine";
      out["engineVersion"] = DRIFT_ENGINE_VERSION;
      out["libtorrent"] = LIBTORRENT_VERSION;
      out["listenPort"] = listenPort();
      return out;
    }
    if (name == "checkpoint") {
      if (!saveAllResume()) return errorResponse(name, "Unable to save all engine state.");
      return {{"op", name}, {"ok", true}};
    }
    if (name == "list") return list();
    if (name == "details") {
      auto const* id = request.if_contains("id");
      if (!id || !id->is_string()) return errorResponse("details", "missing id");
      return details(id->as_string().c_str());
    }
    if (name == "peers") {
      auto const* id = request.if_contains("id");
      if (!id || !id->is_string()) return errorResponse("peers", "missing id");
      return peers(id->as_string().c_str());
    }
    if (name == "recovery_report") return {{"op",name},{"ok",true},{"failed",failedLoads_}};
    if (name == "backup_item") {
      auto id = request.if_contains("id");
      if (!id || !id->is_string()) return errorResponse(name, "missing id");
      auto h = find(id->as_string().c_str());
      if (!h.is_valid()) return errorResponse(name, "unknown torrent");
      auto params = h.get_resume_data(lt::torrent_handle::save_info_dict);
      boost::json::object result{{"op",name},{"ok",true}};
      if (!params.ti) result["magnet"] = lt::make_magnet_uri(params);
      else {
        auto bytes = lt::write_torrent_file_buf(params, {});
        if (bytes.size() > kMaxTorrentMetadataBytes) return errorResponse(name,"Metadata too large");
        result["torrent"] = base64Encode({bytes.data(),bytes.size()});
      }
      boost::json::array priorities;
      for (auto priority : params.file_priorities) priorities.emplace_back(apiPriority(priority));
      result["priorities"] = std::move(priorities);
      return result;
    }
    if (name == "export_torrent") {
      auto const* id = request.if_contains("id");
      if (!id || !id->is_string()) return errorResponse("export_torrent", "missing id");
      return exportTorrent(id->as_string().c_str());
    }
    if (name == "playback") return playback(request);
    if (name == "piece_states") {
      auto const* id = request.if_contains("id");
      if (!id || !id->is_string()) return errorResponse("piece_states", "missing id");
      return pieceStates(id->as_string().c_str());
    }
    if (name == "boost_piece") return boostPiece(request, true);
    if (name == "boost_piece_status") return boostPiece(request, false);
    if (name == "add") return add(request);
    if (name == "undo_remove") return undoRemoval(request);
    if (name == "remove") return remove(request);
    if (name == "start") return startStop(request, true);
    if (name == "stop") return startStop(request, false);
    if (name == "shared_queue") return coordinateQueue(request);
    if (name == "limits") return limits();
    if (name == "set_limits") return setLimits(request);
    if (name == "set_flags") return setFlags(request);
    if (name == "force_start") {
      for (auto const& id : idsFrom(request)) {
        auto handle = find(id);
        if (!handle.is_valid()) continue;
        if (queueLimit_) handle.set_flags(lt::torrent_flags::auto_managed);
        else {
          handle.unset_flags(lt::torrent_flags::auto_managed);
          handle.resume();
        }
      }
      boost::json::object out;
      out["op"] = "force_start";
      out["ok"] = true;
      return out;
    }
    if (name == "recheck") return recheck(request);
    if (name == "queue") return queue(request);
    if (name == "rename") return rename(request);
    if (name == "relink") {
      auto ids = idsFrom(request);
      auto path = request.if_contains("location");
      if (ids.size() != 1 || !path || !path->is_string())
        return errorResponse(name, "Select a torrent and its new parent folder.");
      auto h = find(ids.front());
      if (!h.is_valid() || !(h.flags() & lt::torrent_flags::paused) ||
          (h.flags() & lt::torrent_flags::auto_managed))
        return errorResponse(name, "Stop the torrent before relinking.");
      auto info = h.torrent_file();
      if (!info) return errorResponse(name, "Torrent metadata is not available.");
      fs::path root(path->as_string().c_str());
      std::error_code ec;
      if (!root.is_absolute() || !fs::is_directory(root, ec))
        return errorResponse(name, "Select an accessible folder.");
      auto const renamed = h.get_renamed_files();
      auto const& layout = info->layout();
      lt::filenames const names(layout, renamed);
      bool found = false;
      for (lt::file_index_t i{0}; static_cast<int>(i) < layout.num_files(); ++i) {
        fs::path rel(names.file_path(i));
        if (rel.is_absolute()) return errorResponse(name, "Expected relative file paths.");
        auto candidate = root;
        for (auto const& part : rel) {
          candidate /= part;
          if (part == ".." || fs::is_symlink(candidate, ec))
            return errorResponse(name, "Cannot relink through an indirect path.");
        }
        if (fs::is_regular_file(candidate, ec)) {
          if (fs::file_size(candidate, ec) > static_cast<std::uintmax_t>(layout.file_size(i)))
            return errorResponse(name, "A file is larger than expected.");
          found = true;
        }
      }
      if (!found) return errorResponse(name, "No matching files. Select the parent of the original download.");
      h.move_storage(root.string(), lt::move_flags_t::reset_save_path);
      meta_[ids.front()].folderMove = false;
      meta_[ids.front()].finalSavePath.clear();
      configDirty_ = true;
      return {{"op","relink"},{"ok",true}};
    }
    if (name == "set_location") return setLocation(request);
    if (name == "set_torrent_limits") return setTorrentLimits(request);
    if (name == "file_priority") return setFilePriority(request);
    if (name == "categories") return categories();
    if (name == "create_category") return createCategory(request);
    if (name == "edit_category") return createCategory(request);
    if (name == "remove_categories") return removeCategories(request);
    if (name == "set_category") return setCategory(request);
    if (name == "tags") return tags();
    if (name == "create_tags") return createTags(request);
    if (name == "delete_tags") return deleteTags(request);
    if (name == "add_tags") return addRemoveTags(request, true);
    if (name == "remove_tags") return addRemoveTags(request, false);
    if (name == "add_trackers") return addTrackers(request);
    if (name == "edit_tracker") return editTracker(request);
    if (name == "remove_trackers") return removeTrackers(request);
    if (name == "protection") {
      auto field = [&](char const* key) -> std::string {
        auto v = request.if_contains(key);
        return v && v->is_string() ? std::string(v->as_string()) : "";
      };
      auto mode = field("mode");
      if (mode != "builtin" && mode != "system" && mode != "automatic" && mode != "off")
        return errorResponse(name, "Invalid VPN mode");
      auto device = field("device");
      auto const* n = request.if_contains("index");
      auto index = n && n->is_int64() && n->as_int64() > 0 && n->as_int64() < UINT32_MAX
          ? std::uint32_t(n->as_int64()) : 0;
      auto const* hold = request.if_contains("hold");
      bool blocked = !hold || !hold->is_bool() || hold->as_bool();
      in_addr dns{};
      if (mode == "builtin") inet_pton(AF_INET, field("dns").c_str(), &dns);
      bool changed = protection_ != mode || protectedDevice_ != device || protectedIndex_ != index ||
                     resolverIPv4_ != dns.s_addr || allowanceBlocked_ != blocked;
      protection_ = mode;
      protectedDevice_ = device;
      protectedIndex_ = index;
      resolverIPv4_ = dns.s_addr;
      allowanceBlocked_ = blocked;
      protectionDeadline_ = std::chrono::steady_clock::now() + 10s;
      nextBindingCheck_ = {};
      refreshBinding(changed);
      return {{"op", name}, {"ok", true}, {"blocked", bindingBlocked_}};
    }
    if (name == "network_changed") {
      nextBindingCheck_ = {};
      refreshBinding();
      ++drift_discovery::networkChanges;
      return {{"op", "network_changed"}, {"ok", true}};
    }
    if (name == "reannounce") return reannounce(request);
    if (name == "add_web_seeds") return addWebSeeds(request);
    if (name == "edit_web_seed") return editWebSeed(request);
    if (name == "remove_web_seeds") return removeWebSeeds(request);
    if (name == "ban_ips") return banIPs(request, true);
    if (name == "unban_ips") return banIPs(request, false);
    if (name == "banned_ips") {
      boost::json::array list;
      for (auto const& ip : bannedIPs_) list.push_back(boost::json::value(ip));
      boost::json::object out;
      out["op"] = "banned_ips";
      out["ok"] = true;
      out["ips"] = std::move(list);
      return out;
    }
    if (name == "import_qb") return importQbittorrent(request);
    if (name == "get_session_settings") return getSessionSettings();
    if (name == "set_session_settings") return setSessionSettings(request);
    if (name == "create_torrent") return createTorrent(request);
    if (name == "stats") {
      auto out = stats();
      out["op"] = "stats";
      out["ok"] = true;
      return out;
    }
    emitDiagnostic("engine_unknown_op");
    return errorResponse(name, "unknown op");
  } catch (std::exception const& e) {
    emitDiagnostic("engine_ipc_exception");
    return errorResponse("", e.what());
  }
}

std::vector<std::string> Engine::hashes() const {
  std::vector<std::string> out;
  for (auto const& [hash, handle] : torrents_) {
    if (handle.is_valid()) out.push_back(hash);
  }
  return out;
}

float Engine::progress(std::string const& hash) const {
  auto handle = find(hash);
  if (!handle.is_valid()) return -1.f;
  return handle.status().progress;
}

bool Engine::shutdown() {
  if (!session_) return true;
  bool const saved = saveAllResume();
  if (config_.session.enableDHT && !config_.session.anonymousMode && config_.session.proxyType == "none") {
    auto const flags = lt::session_handle::save_dht_state;
    auto state = session_->session_state(flags);
    state.dht_state.nids.clear();
    if (!state.dht_state.nodes.empty() || !state.dht_state.nodes6.empty()) {
      auto const data = lt::write_session_params_buf(state, flags);
      auto path = fs::path(stateDir_) / "dht.nodes";
      auto tmp = path.string() + ".tmp";
      std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
      out.write(data.data(), data.size());
      out.close();
      std::error_code ec;
      if (out) fs::rename(tmp, path, ec);
      if (!out || ec) fs::remove(tmp, ec);
    }
  }
  emitLog("engine stop");
  session_->pause();
  session_.reset();
  initialized_ = false;
  return saved;
}

void Engine::initMetricIndices() {
  metricIdx_.clear();
  for (auto const& m : lt::session_stats_metrics()) {
    metricIdx_[m.name] = m.value_index;
  }
}

void Engine::updateSessionStats(lt::span<std::int64_t const> counters) {
  auto get = [&](char const* name) -> std::int64_t {
    auto it = metricIdx_.find(name);
    if (it == metricIdx_.end() || it->second < 0) return 0;
    auto const idx = static_cast<std::size_t>(it->second);
    return idx < static_cast<std::size_t>(counters.size()) ? counters[idx] : 0;
  };
  sessionStats_.netSentPayload = get("net.sent_payload_bytes");
  sessionStats_.netSentTotal = get("net.sent_bytes");
  sessionStats_.netSentIPOverhead = get("net.sent_ip_overhead_bytes");
  sessionStats_.netSentTracker = get("net.sent_tracker_bytes");
  sessionStats_.netRecvPayload = get("net.recv_payload_bytes");
  sessionStats_.netRecvTotal = get("net.recv_bytes");
  sessionStats_.netRecvIPOverhead = get("net.recv_ip_overhead_bytes");
  sessionStats_.netRecvTracker = get("net.recv_tracker_bytes");
  sessionStats_.netRecvFailed = get("net.recv_failed_bytes");
  sessionStats_.netRecvRedundant = get("net.recv_redundant_bytes");
  sessionStats_.hasIncomingConnections = get("net.has_incoming_connections") > 0;
  sessionStats_.peersConnected = get("peer.num_peers_connected");
  sessionStats_.peersHalfOpen = get("peer.num_peers_half_open");
  sessionStats_.peersTCP = get("peer.num_tcp_peers");
  sessionStats_.peersUTP = get("peer.num_utp_peers");
  sessionStats_.peersBanned = get("peer.num_banned_peers");
  sessionStats_.peersBannedHash = get("peer.banned_for_hash_failure");
  sessionStats_.dhtNodes = get("dht.dht_nodes");
  sessionStats_.dhtTorrents = get("dht.dht_torrents");
  sessionStats_.dhtBytesIn = get("dht.dht_bytes_in");
  sessionStats_.dhtBytesOut = get("dht.dht_bytes_out");
  sessionStats_.diskQueuedBytes = get("disk.queued_write_bytes");
  sessionStats_.diskQueuedJobs = get("disk.queued_disk_jobs");
  sessionStats_.diskReadOps = get("disk.num_read_ops");
  sessionStats_.diskWriteOps = get("disk.num_write_ops");
  sessionStats_.diskBlocksRead = get("disk.num_blocks_read");
  sessionStats_.diskBlocksWritten = get("disk.num_blocks_written");
  sessionStats_.diskFilePoolHits = get("disk.file_pool_hits");
  sessionStats_.diskFilePoolMisses = get("disk.file_pool_misses");
  sessionStats_.sesUnchokeSlots = get("ses.num_unchoke_slots");
}

bool Engine::allowLocalDiscovery() const {
  return !bindingBlocked_ && !config_.session.anonymousMode &&
         !drift_binding::isTunnel(effectiveDevice_);
}

void Engine::applySessionSettings(lt::settings_pack& pack, bool includeListenInterfaces) const {
  auto const& s = config_.session;
  if (includeListenInterfaces) {
    std::string iface = effectiveDevice_.empty() ? "0.0.0.0" : effectiveDevice_;
    int port = s.randomPort ? 0 : s.listenPort;
    auto listeners = iface + ":" + std::to_string(port);
    if (effectiveDevice_.empty() && s.outgoingInterface.empty() && s.proxyType == "none" && !s.anonymousMode)
      listeners += ",[::]:" + std::to_string(port);
    pack.set_str(lt::settings_pack::listen_interfaces, bindingBlocked_ ? "" : listeners);
  }
  pack.set_str(lt::settings_pack::outgoing_interfaces, drift_binding::isTunnel(effectiveDevice_) ? effectiveDevice_ : s.outgoingInterface);

  // A voluntary route reset should not leave the only known seed on the
  // ordinary 60-second reconnect cooldown. Keep normal retry backoff elsewhere.
  bool const strict = !s.listenInterface.empty() && s.listenInterface == s.outgoingInterface;
  pack.set_int(lt::settings_pack::min_reconnect_time, strict ? 5 : 60);
  pack.set_int(lt::settings_pack::stop_tracker_timeout, bindingBlocked_ ? 0 : 5);
  bool tcp = !bindingBlocked_ && (s.protocolMode != "utp");
  bool utp = !bindingBlocked_ && (s.protocolMode != "tcp");
  pack.set_bool(lt::settings_pack::enable_incoming_tcp, tcp);
  pack.set_bool(lt::settings_pack::enable_outgoing_tcp, tcp);
  pack.set_bool(lt::settings_pack::enable_incoming_utp, utp);
  pack.set_bool(lt::settings_pack::enable_outgoing_utp, utp);

  pack.set_bool(lt::settings_pack::enable_upnp, allowLocalDiscovery() && s.enableUPnP);
  pack.set_bool(lt::settings_pack::enable_natpmp, allowLocalDiscovery() && s.enableNATPMP);
  pack.set_bool(lt::settings_pack::enable_dht, !bindingBlocked_ && s.enableDHT);
  pack.set_bool(lt::settings_pack::enable_lsd, allowLocalDiscovery() && s.enableLSD);
  pack.set_bool(lt::settings_pack::anonymous_mode, s.anonymousMode);

  pack.set_int(lt::settings_pack::connections_limit, std::max(2, s.connectionsLimit));
  pack.set_int(lt::settings_pack::unchoke_slots_limit, s.uploadSlotsLimit);

  int proxyType = lt::settings_pack::none;
  if (s.proxyType == "socks4") proxyType = lt::settings_pack::socks4;
  else if (s.proxyType == "socks5") {
    proxyType = s.proxyUsername.empty() ? lt::settings_pack::socks5 : lt::settings_pack::socks5_pw;
  } else if (s.proxyType == "http") {
    proxyType = s.proxyUsername.empty() ? lt::settings_pack::http : lt::settings_pack::http_pw;
  }
  pack.set_int(lt::settings_pack::proxy_type, bindingBlocked_ ? lt::settings_pack::none : proxyType);
  pack.set_str(lt::settings_pack::proxy_hostname, s.proxyHost);
  pack.set_int(lt::settings_pack::proxy_port, std::clamp(s.proxyPort, 0, 65535));
  pack.set_str(lt::settings_pack::proxy_username, s.proxyUsername);
  pack.set_str(lt::settings_pack::proxy_password, s.proxyPassword);
  pack.set_bool(lt::settings_pack::proxy_peer_connections, s.proxyPeerConnections);
  pack.set_bool(lt::settings_pack::proxy_tracker_connections, s.proxyTrackerConnections);
  pack.set_bool(lt::settings_pack::proxy_hostnames, s.proxyHostnames);

  pack.set_bool(lt::settings_pack::apply_ip_filter_to_trackers, s.applyIPFilterToTrackers);

  int encPolicy = lt::settings_pack::pe_enabled;
  if (s.encryptionMode == "require") encPolicy = lt::settings_pack::pe_forced;
  else if (s.encryptionMode == "disable") encPolicy = lt::settings_pack::pe_disabled;
  pack.set_int(lt::settings_pack::out_enc_policy, encPolicy);
  pack.set_int(lt::settings_pack::in_enc_policy, encPolicy);
  pack.set_int(lt::settings_pack::allowed_enc_level, lt::settings_pack::pe_both);

  pack.set_int(lt::settings_pack::active_downloads, torrentSlots());
  pack.set_int(lt::settings_pack::active_seeds, s.activeSeeds);
  pack.set_int(lt::settings_pack::active_limit, s.activeLimit);
  pack.set_bool(lt::settings_pack::dont_count_slow_torrents, !queueLimit_ && s.dontCountSlowTorrents);
  pack.set_int(lt::settings_pack::inactive_down_rate, std::max(0, s.inactiveDownRate));
  pack.set_int(lt::settings_pack::inactive_up_rate, std::max(0, s.inactiveUpRate));
  pack.set_int(lt::settings_pack::auto_manage_startup, std::max(1, s.autoManageStartup));

  pack.set_int(lt::settings_pack::download_rate_limit, config_.downloadLimit);
  pack.set_int(lt::settings_pack::upload_rate_limit, config_.uploadLimit);
  pack.set_bool(lt::settings_pack::rate_limit_ip_overhead, s.rateLimitIPOverhead);
  pack.set_int(lt::settings_pack::mixed_mode_algorithm,
               s.mixedModeAlgorithm == "prefer_tcp"
                   ? lt::settings_pack::prefer_tcp
                   : lt::settings_pack::peer_proportional);

  pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip,
                s.allowMultipleConnectionsPerIP);
  pack.set_bool(lt::settings_pack::validate_https_trackers, s.validateHTTPSTrackers);
  pack.set_bool(lt::settings_pack::ssrf_mitigation, s.ssrfMitigation);
  pack.set_bool(lt::settings_pack::announce_to_all_trackers, s.announceToAllTrackers);
  pack.set_bool(lt::settings_pack::announce_to_all_tiers, s.announceToAllTiers);
  pack.set_int(lt::settings_pack::outgoing_port, std::clamp(s.outgoingPort, 0, 65535));
  pack.set_int(lt::settings_pack::num_outgoing_ports, std::max(0, s.numOutgoingPorts));
  pack.set_int(lt::settings_pack::peer_tos, std::clamp(s.peerTOS, 0, 255));
  pack.set_int(lt::settings_pack::peer_turnover, std::clamp(s.peerTurnover, 0, 100));
  pack.set_int(lt::settings_pack::peer_turnover_cutoff, std::clamp(s.peerTurnoverCutoff, 0, 100));
  pack.set_int(lt::settings_pack::peer_turnover_interval, std::max(10, s.peerTurnoverInterval));

  pack.set_int(lt::settings_pack::aio_threads, std::clamp(s.aioThreads, 1, 64));
  pack.set_int(lt::settings_pack::hashing_threads, std::clamp(s.hashingThreads, 1, 16));
  pack.set_int(lt::settings_pack::file_pool_size, std::clamp(s.filePoolSize, 1, 5000));

  auto ioMode = [](std::string const& mode) {
    if (mode == "disable_os_cache") return lt::settings_pack::disable_os_cache;
    if (mode == "write_through") return lt::settings_pack::write_through;
    return lt::settings_pack::enable_os_cache;
  };
  pack.set_int(lt::settings_pack::disk_io_read_mode,
               s.diskIOReadMode == "disable_os_cache"
                   ? lt::settings_pack::disable_os_cache
                   : lt::settings_pack::enable_os_cache);
  pack.set_int(lt::settings_pack::disk_io_write_mode, ioMode(s.diskIOWriteMode));
  pack.set_int(lt::settings_pack::checking_mem_usage, std::max(64, s.checkingMemUsage));
  pack.set_int(lt::settings_pack::max_queued_disk_bytes, std::max(1024, s.maxQueuedDiskBytes));
  pack.set_int(lt::settings_pack::send_buffer_watermark, std::max(1024, s.sendBufferWatermark));
  pack.set_int(lt::settings_pack::send_buffer_low_watermark,
               std::max(1024, s.sendBufferLowWatermark));
  pack.set_int(lt::settings_pack::send_buffer_watermark_factor,
               std::clamp(s.sendBufferWatermarkFactor, 1, 500));
  pack.set_int(lt::settings_pack::max_out_request_queue, std::max(1, s.maxOutRequestQueue));
  pack.set_int(lt::settings_pack::max_allowed_in_request_queue,
               std::max(1, s.maxAllowedInRequestQueue));

  pack.set_int(lt::settings_pack::choking_algorithm,
               s.chokingAlgorithm == "rate_based"
                   ? lt::settings_pack::rate_based_choker
                   : lt::settings_pack::fixed_slots_choker);
  int seedChoker = lt::settings_pack::round_robin;
  if (s.seedChokingAlgorithm == "fastest_upload") seedChoker = lt::settings_pack::fastest_upload;
  else if (s.seedChokingAlgorithm == "anti_leech") seedChoker = lt::settings_pack::anti_leech;
  pack.set_int(lt::settings_pack::seed_choking_algorithm, seedChoker);
  pack.set_int(lt::settings_pack::suggest_mode,
               s.suggestMode == "suggest_read_cache"
                   ? lt::settings_pack::suggest_read_cache
                   : lt::settings_pack::no_piece_suggestions);

  pack.set_int(lt::settings_pack::connection_speed, std::clamp(s.connectionSpeed, 1, 1000));
  pack.set_int(lt::settings_pack::max_concurrent_http_announces,
               std::max(1, s.maxConcurrentHTTPAnnounces));
  pack.set_int(lt::settings_pack::tracker_completion_timeout,
               std::max(5, s.trackerCompletionTimeout));
  pack.set_int(lt::settings_pack::peer_connect_timeout, std::max(1, s.peerConnectTimeout));
  pack.set_int(lt::settings_pack::request_timeout, std::max(5, s.requestTimeout));
  if (bindingBlocked_) {
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes, "");
  } else if (!s.dhtBootstrapNodes.empty()) {
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes, s.dhtBootstrapNodes);
  }
  pack.set_str(lt::settings_pack::user_agent,
               s.anonymousMode ? "" : "Drift/" DRIFT_ENGINE_VERSION " libtorrent/" LIBTORRENT_VERSION);
}

void Engine::applyTorrentSessionDefaults(lt::torrent_handle const& handle) const {
  if (!handle.is_valid()) return;
  auto const& s = config_.session;
  handle.set_max_connections(s.maxConnectionsPerTorrent > 0 ? s.maxConnectionsPerTorrent : -1);
  handle.set_max_uploads(s.maxUploadsPerTorrent > 0 ? s.maxUploadsPerTorrent : -1);
  if (s.enablePeX) handle.unset_flags(lt::torrent_flags::disable_pex);
  else handle.set_flags(lt::torrent_flags::disable_pex);
}

void Engine::applyIncompleteExtension(lt::torrent_handle const& handle, bool addExtension) const {
  if (!handle.is_valid()) return;
  auto info = handle.torrent_file();
  if (!info) return;
  auto const& files = info->layout();
  static constexpr std::string_view kExt = ".!drift";
  for (auto i : files.file_range()) {
    auto const current = files.file_path(i);
    if (addExtension) {
      if (current.size() < kExt.size()
          || current.compare(current.size() - kExt.size(), kExt.size(), kExt) != 0) {
        handle.rename_file(i, current + std::string(kExt));
      }
    } else {
      if (current.size() > kExt.size()
          && current.compare(current.size() - kExt.size(), kExt.size(), kExt) == 0) {
        handle.rename_file(i, current.substr(0, current.size() - kExt.size()));
      }
    }
  }
}

void Engine::enforceSeedingLimits(Snapshot const& statuses) {
  auto const& s = config_.session;

  std::vector<std::string> toRemove;
  bool deleteFiles = (s.seedingLimitAction == "removeWithFiles");
  bool removeTorrent = deleteFiles || (s.seedingLimitAction == "remove");

  for (auto const& status : statuses) {
    auto const& handle = status.handle;
    if (!status.is_seeding || (status.flags & lt::torrent_flags::paused)) continue;
    auto const hash = torrentHash(handle);
    if (hash.empty()) continue;
    auto const it = meta_.find(hash);
    auto const policy = it == meta_.end() ? 0 : it->second.seedPolicy;
    if (policy == -1) continue;
    double ratioLimit = policy == 0 ? s.seedingRatioLimit : (policy > 0 ? policy / 100.0 : -1);
    int minuteLimit = policy == 0 ? s.seedingTimeLimit : (policy < -1 ? -policy : -1);

    bool exceeded = false;
    if (ratioLimit >= 0 && status.all_time_download > 0) {
      double ratio = static_cast<double>(status.all_time_upload)
                     / static_cast<double>(status.all_time_download);
      if (ratio >= ratioLimit) exceeded = true;
    }
    if (!exceeded && minuteLimit >= 0) {
      auto seedingSecs = static_cast<std::int64_t>(status.seeding_duration.count());
      if (seedingSecs >= static_cast<std::int64_t>(minuteLimit) * 60) exceeded = true;
    }
    if (!policy && !exceeded && s.inactiveSeedingTimeLimit >= 0 && status.last_upload.time_since_epoch().count() > 0) {
      auto idleSecs = std::chrono::duration_cast<std::chrono::seconds>(
                          lt::clock_type::now() - status.last_upload)
                          .count();
      if (idleSecs >= static_cast<std::int64_t>(s.inactiveSeedingTimeLimit) * 60) exceeded = true;
    }
    if (!exceeded) continue;

    if (!policy && removeTorrent) {
      toRemove.push_back(hash);
    } else {
      handle.unset_flags(lt::torrent_flags::auto_managed);
      handle.pause();
      saveResume(handle);
      emitLog("seeding limit reached: paused " + hash);
    }
  }

  if (!toRemove.empty()) {
    boost::json::array ids;
    for (auto const& id : toRemove) ids.push_back(boost::json::value(id));
    auto result = remove({{"ids", std::move(ids)}, {"deleteFiles", deleteFiles}});
    if (!result.at("ok").as_bool()) emitDiagnostic("resume_write_failed");
  }
}

boost::json::object Engine::serializeSessionSettings() const {
  auto const& s = config_.session;
  boost::json::object out;
  out["savePath"] = config_.savePath;
  out["listenPort"] = s.listenPort;
  out["randomPort"] = s.randomPort;
  out["listenInterface"] = s.listenInterface;
  out["outgoingInterface"] = s.outgoingInterface;
  boost::json::object rates;
  for (auto const& [name, pair] : s.peerRates) rates[name] = boost::json::array{pair.first, pair.second};
  out["peerRates"] = std::move(rates);
  out["protocolMode"] = s.protocolMode;
  out["enableUPnP"] = s.enableUPnP;
  out["enableNATPMP"] = s.enableNATPMP;
  out["connectionsLimit"] = s.connectionsLimit;
  out["maxConnectionsPerTorrent"] = s.maxConnectionsPerTorrent;
  out["uploadSlotsLimit"] = s.uploadSlotsLimit;
  out["maxUploadsPerTorrent"] = s.maxUploadsPerTorrent;
  out["proxyType"] = s.proxyType;
  out["proxyHost"] = s.proxyHost;
  out["proxyPort"] = s.proxyPort;
  out["proxyUsername"] = s.proxyUsername;
  out["proxyPassword"] = s.proxyPassword;
  out["proxyPeerConnections"] = s.proxyPeerConnections;
  out["proxyTrackerConnections"] = s.proxyTrackerConnections;
  out["proxyHostnames"] = s.proxyHostnames;
  out["ipFilterEnabled"] = s.ipFilterEnabled;
  out["ipFilterPath"] = s.ipFilterPath;
  out["applyIPFilterToTrackers"] = s.applyIPFilterToTrackers;

  out["enableDHT"] = s.enableDHT;
  out["enableLSD"] = s.enableLSD;
  out["enablePeX"] = s.enablePeX;
  out["encryptionMode"] = s.encryptionMode;
  out["anonymousMode"] = s.anonymousMode;
  out["activeDownloads"] = s.activeDownloads;
  out["activeSeeds"] = s.activeSeeds;
  out["activeLimit"] = s.activeLimit;
  out["dontCountSlowTorrents"] = s.dontCountSlowTorrents;
  out["inactiveDownRate"] = s.inactiveDownRate;
  out["inactiveUpRate"] = s.inactiveUpRate;
  out["autoManageStartup"] = s.autoManageStartup;
  out["seedingRatioLimit"] = s.seedingRatioLimit;
  out["seedingTimeLimit"] = s.seedingTimeLimit;
  out["inactiveSeedingTimeLimit"] = s.inactiveSeedingTimeLimit;
  out["seedingLimitAction"] = s.seedingLimitAction;
  boost::json::array trackers;
  for (auto const& t : s.defaultTrackers) trackers.push_back(boost::json::value(t));
  out["defaultTrackers"] = std::move(trackers);

  out["rateLimitIPOverhead"] = s.rateLimitIPOverhead;
  out["mixedModeAlgorithm"] = s.mixedModeAlgorithm;

  out["preallocateDisk"] = s.preallocateDisk;
  out["incompleteTempDirEnabled"] = s.incompleteTempDirEnabled;
  out["incompleteTempDir"] = s.incompleteTempDir;
  out["appendIncompleteExtension"] = s.appendIncompleteExtension;
  out["autoTorrentManagement"] = s.autoTorrentManagement;

  out["allowMultipleConnectionsPerIP"] = s.allowMultipleConnectionsPerIP;
  out["validateHTTPSTrackers"] = s.validateHTTPSTrackers;
  out["ssrfMitigation"] = s.ssrfMitigation;
  out["announceToAllTrackers"] = s.announceToAllTrackers;
  out["announceToAllTiers"] = s.announceToAllTiers;
  out["outgoingPort"] = s.outgoingPort;
  out["numOutgoingPorts"] = s.numOutgoingPorts;
  out["peerTOS"] = s.peerTOS;
  out["peerTurnover"] = s.peerTurnover;
  out["peerTurnoverCutoff"] = s.peerTurnoverCutoff;
  out["peerTurnoverInterval"] = s.peerTurnoverInterval;
  out["aioThreads"] = s.aioThreads;
  out["hashingThreads"] = s.hashingThreads;
  out["filePoolSize"] = s.filePoolSize;
  out["diskIOReadMode"] = s.diskIOReadMode;
  out["diskIOWriteMode"] = s.diskIOWriteMode;
  out["checkingMemUsage"] = s.checkingMemUsage;
  out["maxQueuedDiskBytes"] = s.maxQueuedDiskBytes;
  out["sendBufferWatermark"] = s.sendBufferWatermark;
  out["sendBufferLowWatermark"] = s.sendBufferLowWatermark;
  out["sendBufferWatermarkFactor"] = s.sendBufferWatermarkFactor;
  out["maxOutRequestQueue"] = s.maxOutRequestQueue;
  out["maxAllowedInRequestQueue"] = s.maxAllowedInRequestQueue;
  out["chokingAlgorithm"] = s.chokingAlgorithm;
  out["seedChokingAlgorithm"] = s.seedChokingAlgorithm;
  out["suggestMode"] = s.suggestMode;
  out["connectionSpeed"] = s.connectionSpeed;
  out["maxConcurrentHTTPAnnounces"] = s.maxConcurrentHTTPAnnounces;
  out["trackerCompletionTimeout"] = s.trackerCompletionTimeout;
  out["peerConnectTimeout"] = s.peerConnectTimeout;
  out["requestTimeout"] = s.requestTimeout;
  out["dhtBootstrapNodes"] = s.dhtBootstrapNodes;
  out["autoRecheckOnCompletion"] = s.autoRecheckOnCompletion;
  out["resumeSaveInterval"] = s.resumeSaveInterval;
  return out;
}

void Engine::parseSessionSettings(boost::json::object const& obj, SessionSettings& target) const {
  auto getBool = [&](char const* k, bool& dst) {
    if (auto const* v = obj.if_contains(k); v && v->is_bool()) dst = v->as_bool();
  };
  auto getInt = [&](char const* k, int& dst) {
    if (auto const* v = obj.if_contains(k); v && v->is_int64()) dst = static_cast<int>(v->as_int64());
  };
  auto getDouble = [&](char const* k, double& dst) {
    if (auto const* v = obj.if_contains(k); v) {
      if (v->is_double()) dst = v->as_double();
      else if (v->is_int64()) dst = static_cast<double>(v->as_int64());
    }
  };
  auto getStr = [&](char const* k, std::string& dst) {
    if (auto const* v = obj.if_contains(k); v && v->is_string()) dst = v->as_string().c_str();
  };

  getInt("listenPort", target.listenPort);
  getBool("randomPort", target.randomPort);
  getStr("listenInterface", target.listenInterface);
  getStr("outgoingInterface", target.outgoingInterface);
  drift_binding::restrictTunnel(target.listenInterface, target.outgoingInterface);
  if (auto const* rates = obj.if_contains("peerRates")) parseRates(*rates, target.peerRates);
  getStr("protocolMode", target.protocolMode);
  getBool("enableUPnP", target.enableUPnP);
  getBool("enableNATPMP", target.enableNATPMP);
  getInt("connectionsLimit", target.connectionsLimit);
  getInt("maxConnectionsPerTorrent", target.maxConnectionsPerTorrent);
  getInt("uploadSlotsLimit", target.uploadSlotsLimit);
  getInt("maxUploadsPerTorrent", target.maxUploadsPerTorrent);
  getStr("proxyType", target.proxyType);
  getStr("proxyHost", target.proxyHost);
  getInt("proxyPort", target.proxyPort);
  getStr("proxyUsername", target.proxyUsername);
  getStr("proxyPassword", target.proxyPassword);
  getBool("proxyPeerConnections", target.proxyPeerConnections);
  getBool("proxyTrackerConnections", target.proxyTrackerConnections);
  getBool("proxyHostnames", target.proxyHostnames);
  getBool("ipFilterEnabled", target.ipFilterEnabled);
  getStr("ipFilterPath", target.ipFilterPath);
  getBool("applyIPFilterToTrackers", target.applyIPFilterToTrackers);

  getBool("enableDHT", target.enableDHT);
  getBool("enableLSD", target.enableLSD);
  getBool("enablePeX", target.enablePeX);
  getStr("encryptionMode", target.encryptionMode);
  getBool("anonymousMode", target.anonymousMode);
  getInt("activeDownloads", target.activeDownloads);
  getInt("activeSeeds", target.activeSeeds);
  getInt("activeLimit", target.activeLimit);
  getBool("dontCountSlowTorrents", target.dontCountSlowTorrents);
  getInt("inactiveDownRate", target.inactiveDownRate);
  getInt("inactiveUpRate", target.inactiveUpRate);
  getInt("autoManageStartup", target.autoManageStartup);
  getDouble("seedingRatioLimit", target.seedingRatioLimit);
  getInt("seedingTimeLimit", target.seedingTimeLimit);
  getInt("inactiveSeedingTimeLimit", target.inactiveSeedingTimeLimit);
  getStr("seedingLimitAction", target.seedingLimitAction);
  if (auto const* list = obj.if_contains("defaultTrackers"); list && list->is_array()) {
    target.defaultTrackers.clear();
    for (auto const& item : list->as_array()) {
      if (item.is_string() && !item.as_string().empty()) {
        target.defaultTrackers.push_back(item.as_string().c_str());
      }
    }
  }

  getBool("rateLimitIPOverhead", target.rateLimitIPOverhead);
  getStr("mixedModeAlgorithm", target.mixedModeAlgorithm);

  getBool("preallocateDisk", target.preallocateDisk);
  getBool("incompleteTempDirEnabled", target.incompleteTempDirEnabled);
  getStr("incompleteTempDir", target.incompleteTempDir);
  getBool("appendIncompleteExtension", target.appendIncompleteExtension);
  getBool("autoTorrentManagement", target.autoTorrentManagement);

  getBool("allowMultipleConnectionsPerIP", target.allowMultipleConnectionsPerIP);
  getBool("validateHTTPSTrackers", target.validateHTTPSTrackers);
  getBool("ssrfMitigation", target.ssrfMitigation);
  getBool("announceToAllTrackers", target.announceToAllTrackers);
  getBool("announceToAllTiers", target.announceToAllTiers);
  getInt("outgoingPort", target.outgoingPort);
  getInt("numOutgoingPorts", target.numOutgoingPorts);
  getInt("peerTOS", target.peerTOS);
  getInt("peerTurnover", target.peerTurnover);
  getInt("peerTurnoverCutoff", target.peerTurnoverCutoff);
  getInt("peerTurnoverInterval", target.peerTurnoverInterval);
  getInt("aioThreads", target.aioThreads);
  getInt("hashingThreads", target.hashingThreads);
  getInt("filePoolSize", target.filePoolSize);
  getStr("diskIOReadMode", target.diskIOReadMode);
  getStr("diskIOWriteMode", target.diskIOWriteMode);
  getInt("checkingMemUsage", target.checkingMemUsage);
  getInt("maxQueuedDiskBytes", target.maxQueuedDiskBytes);
  getInt("sendBufferWatermark", target.sendBufferWatermark);
  getInt("sendBufferLowWatermark", target.sendBufferLowWatermark);
  getInt("sendBufferWatermarkFactor", target.sendBufferWatermarkFactor);
  getInt("maxOutRequestQueue", target.maxOutRequestQueue);
  getInt("maxAllowedInRequestQueue", target.maxAllowedInRequestQueue);
  getStr("chokingAlgorithm", target.chokingAlgorithm);
  getStr("seedChokingAlgorithm", target.seedChokingAlgorithm);
  getStr("suggestMode", target.suggestMode);
  getInt("connectionSpeed", target.connectionSpeed);
  getInt("maxConcurrentHTTPAnnounces", target.maxConcurrentHTTPAnnounces);
  getInt("trackerCompletionTimeout", target.trackerCompletionTimeout);
  getInt("peerConnectTimeout", target.peerConnectTimeout);
  getInt("requestTimeout", target.requestTimeout);
  getStr("dhtBootstrapNodes", target.dhtBootstrapNodes);
  getBool("autoRecheckOnCompletion", target.autoRecheckOnCompletion);
  getInt("resumeSaveInterval", target.resumeSaveInterval);
}

boost::json::object Engine::getSessionSettings() {
  boost::json::object out;
  out["op"] = "get_session_settings";
  out["ok"] = true;
  out["settings"] = serializeSessionSettings();
  return out;
}

boost::json::object Engine::setSessionSettings(boost::json::object const& request) {
  auto const* settingsObj = request.if_contains("settings");
  if (!settingsObj || !settingsObj->is_object()) {
    return errorResponse("set_session_settings", "missing settings object");
  }
  auto const& obj = settingsObj->as_object();
  if (auto const* rates = obj.if_contains("peerRates")) {
    drift_limits::Limits checked;
    if (!parseRates(*rates, checked)) return errorResponse("set_session_settings", "Invalid interface rates");
  }
  auto const prevPort = config_.session.listenPort;
  auto const prevRandom = config_.session.randomPort;
  auto const previous = config_.session;
  auto const prevListenIface = config_.session.listenInterface;
  auto const prevFilterEnabled = config_.session.ipFilterEnabled;
  auto const prevFilterPath = config_.session.ipFilterPath;

  if (auto const* save = obj.if_contains("savePath"); save && save->is_string() && !save->as_string().empty()) {
    config_.savePath = expandHome(save->as_string().c_str());
    std::error_code ec;
    if (!driveMissing(config_.savePath)) fs::create_directories(config_.savePath, ec);
  }
  parseSessionSettings(obj, config_.session);
  drift_limits::publish(config_.session.peerRates);
  if (config_.session.incompleteTempDirEnabled && !config_.session.incompleteTempDir.empty()) {
    std::error_code ec;
    if (!driveMissing(expandHome(config_.session.incompleteTempDir))) fs::create_directories(expandHome(config_.session.incompleteTempDir), ec);
  }

  bool listenChanged = (prevPort != config_.session.listenPort)
                       || (prevRandom != config_.session.randomPort)
                       || (prevListenIface != config_.session.listenInterface)
                       || previous.outgoingInterface != config_.session.outgoingInterface
                       || previous.anonymousMode != config_.session.anonymousMode
                       || previous.proxyType != config_.session.proxyType;
  if (previous.outgoingInterface != config_.session.outgoingInterface ||
      prevListenIface != config_.session.listenInterface || previous.proxyType != config_.session.proxyType) {
    refreshBinding(true);
  } else {
    lt::settings_pack pack;
    applySessionSettings(pack, listenChanged);
    session_->apply_settings(pack);
    if (listenChanged) {
      ++drift_discovery::networkChanges;
      discoveryAnnounceUntil_ = 0;
      discoveryRetryAt_ = unixNow() + 8;
    }
  }
  if (listenChanged) {
    if (auto port = session_->listen_port()) config_.listenPort = config_.session.listenPort = port;
  }
  if (prevFilterEnabled != config_.session.ipFilterEnabled
      || prevFilterPath != config_.session.ipFilterPath) {
    applyIPFilter();
  }
  for (auto const& [hash, handle] : torrents_) {
    (void)hash;
    applyTorrentSessionDefaults(handle);
  }
  configDirty_ = !saveConfig();
  if (configDirty_) return errorResponse("set_session_settings",
      "Settings applied but could not be saved. Check storage permissions and retry.");

  boost::json::object out;
  out["op"] = "set_session_settings";
  out["ok"] = true;
  out["settings"] = serializeSessionSettings();
  out["stats"] = stats();
  return out;
}

boost::json::object Engine::createTorrent(boost::json::object const& request) {
  auto const* sourceVal = request.if_contains("sourcePath");
  auto const* outputVal = request.if_contains("outputPath");
  if (!sourceVal || !sourceVal->is_string() || !outputVal || !outputVal->is_string()) {
    return errorResponse("create_torrent", "missing sourcePath or outputPath");
  }
  std::string sourcePath = expandHome(sourceVal->as_string().c_str());
  std::string outputPath = expandHome(outputVal->as_string().c_str());
  std::error_code fsEc;
  if (!fs::exists(sourcePath, fsEc)) {
    return errorResponse("create_torrent", "source path does not exist");
  }

  int pieceSize = 0;
  if (auto const* ps = request.if_contains("pieceSize"); ps && ps->is_int64()) {
    pieceSize = static_cast<int>(ps->as_int64());
  }
  bool isPrivate = false;
  if (auto const* priv = request.if_contains("isPrivate"); priv && priv->is_bool()) {
    isPrivate = priv->as_bool();
  }
  bool startSeeding = false;
  if (auto const* seed = request.if_contains("startSeeding"); seed && seed->is_bool()) {
    startSeeding = seed->as_bool();
  }
  std::string comment;
  if (auto const* c = request.if_contains("comment"); c && c->is_string()) {
    comment = c->as_string().c_str();
  }

  lt::file_storage storage;
  lt::add_files(storage, sourcePath);
  if (storage.num_files() == 0 || storage.total_size() <= 0) {
    return errorResponse("create_torrent", "no non-empty files found in source path");
  }

  lt::create_torrent creator(storage, pieceSize);
  creator.set_creator("Drift/" DRIFT_ENGINE_VERSION " libtorrent/" LIBTORRENT_VERSION);
  if (!comment.empty()) creator.set_comment(comment.c_str());
  if (isPrivate) creator.set_priv(true);

  int tier = 0;
  for (auto const& tracker : stringsFrom(request, "trackers")) {
    if (!tracker.empty()) creator.add_tracker(tracker, tier++);
  }
  for (auto const& seed : stringsFrom(request, "webSeeds")) {
    if (!seed.empty()) creator.add_url_seed(seed);
  }

  auto const parentDir = fs::path(sourcePath).parent_path();
  lt::error_code ec;
  lt::set_piece_hashes(creator, parentDir.empty() ? std::string(".") : parentDir.string(), ec);
  if (ec) {
    return errorResponse("create_torrent", "hashing failed: " + ec.message());
  }

  auto const entry = creator.generate();
  std::string bencoded;
  lt::bencode(std::back_inserter(bencoded), entry);

  auto const outParent = fs::path(outputPath).parent_path();
  if (!outParent.empty()) fs::create_directories(outParent, fsEc);
  std::ofstream outFile(outputPath, std::ios::binary | std::ios::trunc);
  if (!outFile) {
    return errorResponse("create_torrent", "cannot open output path for writing");
  }
  outFile.write(bencoded.data(), static_cast<std::streamsize>(bencoded.size()));
  outFile.close();
  if (!outFile) {
    return errorResponse("create_torrent", "failed writing torrent file");
  }

  std::string hash;
  if (startSeeding) {
    AddOptions opts;
    opts.savePath = parentDir.empty() ? std::string(".") : parentDir.string();
    opts.stopped = false;
    std::string addErr;
    if (!addTorrentFile(bencoded, opts, hash, addErr)) {
      emitLog("create_torrent created file but seeding failed: " + addErr);
    }
  }

  boost::json::object out;
  out["op"] = "create_torrent";
  out["ok"] = true;
  out["outputPath"] = outputPath;
  if (!hash.empty()) out["id"] = hash;
  return out;
}

}  // namespace drift
