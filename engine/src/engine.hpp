// SPDX-License-Identifier: BSD-3-Clause
// Drift engine — session, torrent state and wire protocol handlers.
#pragma once
#include "discovery.hpp"

#include <boost/json.hpp>

#include <libtorrent/session.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>

#include <chrono>
#include <optional>
#include <libtorrent/add_torrent_params.hpp>
#include <set>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace drift {

enum class ContentLayout { original, subfolder, noSubfolder };

struct AddOptions {
  std::string restoreID;
  std::string savePath;
  bool stopped = false;
  bool sequential = false;
  bool firstLastPiecePriority = false;
  bool autoManaged = true;
  ContentLayout contentLayout = ContentLayout::original;
  std::string category;
  std::vector<std::string> tags;
};

struct SessionSettings {
  // Connection
  int listenPort = 0;
  bool randomPort = false;
  std::string listenInterface;
  std::string outgoingInterface;
  std::map<std::string, std::pair<int,int>> peerRates;
  std::string protocolMode = "both";  // both | tcp | utp
  bool enableUPnP = false;
  bool enableNATPMP = false;
  int connectionsLimit = 500;
  int maxConnectionsPerTorrent = 100;
  int uploadSlotsLimit = 20;
  int maxUploadsPerTorrent = 8;
  std::string proxyType = "none";  // none | socks4 | socks5 | http
  std::string proxyHost;
  int proxyPort = 8080;
  std::string proxyUsername;
  std::string proxyPassword;
  bool proxyPeerConnections = true;
  bool proxyTrackerConnections = true;
  bool proxyHostnames = true;
  bool ipFilterEnabled = false;
  std::string ipFilterPath;
  bool applyIPFilterToTrackers = true;

  // BitTorrent & Privacy
  bool enableDHT = true;
  bool enableLSD = true;
  bool enablePeX = true;
  std::string encryptionMode = "prefer";  // prefer | require | disable
  bool anonymousMode = false;
  int activeDownloads = 4;
  int activeSeeds = 4;
  int activeLimit = 8;
  bool dontCountSlowTorrents = true;
  int inactiveDownRate = 2048;
  int inactiveUpRate = 2048;
  int autoManageStartup = 60;
  double seedingRatioLimit = -1.0;
  int seedingTimeLimit = -1;
  int inactiveSeedingTimeLimit = -1;
  std::string seedingLimitAction = "stop";  // stop | remove | removeWithFiles
  std::vector<std::string> defaultTrackers;

  // Speed & Rate Limiting
  bool rateLimitIPOverhead = false;
  std::string mixedModeAlgorithm = "prefer_tcp";  // prefer_tcp | peer_proportional

  // Downloads & Files
  bool preallocateDisk = false;
  bool incompleteTempDirEnabled = false;
  std::string incompleteTempDir;
  bool appendIncompleteExtension = false;
  bool autoTorrentManagement = false;

  // Advanced (libtorrent settings_pack & engine behavior)
  bool allowMultipleConnectionsPerIP = true;
  bool validateHTTPSTrackers = true;
  bool ssrfMitigation = true;
  bool announceToAllTrackers = false;
  bool announceToAllTiers = false;
  int outgoingPort = 0;
  int numOutgoingPorts = 0;
  int peerTOS = 0;
  int peerTurnover = 4;
  int peerTurnoverCutoff = 90;
  int peerTurnoverInterval = 300;
  int aioThreads = 4;
  int hashingThreads = 1;
  int filePoolSize = 40;
  std::string diskIOReadMode = "enable_os_cache";
  std::string diskIOWriteMode = "enable_os_cache";
  int checkingMemUsage = 1024;
  int maxQueuedDiskBytes = 1048576;
  int sendBufferWatermark = 512000;
  int sendBufferLowWatermark = 10240;
  int sendBufferWatermarkFactor = 50;
  int maxOutRequestQueue = 500;
  int maxAllowedInRequestQueue = 500;
  std::string chokingAlgorithm = "fixed_slots";
  std::string seedChokingAlgorithm = "round_robin";
  std::string suggestMode = "no_piece_suggestions";
  int connectionSpeed = 30;
  int maxConcurrentHTTPAnnounces = 50;
  int trackerCompletionTimeout = 30;
  int peerConnectTimeout = 15;
  int requestTimeout = 60;
  std::string dhtBootstrapNodes =
      "router.bittorrent.com:6881,router.utorrent.com:6881,dht.transmissionbt.com:6881,dht.aelitis.com:6881";
  bool autoRecheckOnCompletion = false;
  int resumeSaveInterval = 30;
};

struct EngineConfig {
  std::string stateDir;
  std::string savePath;
  int listenPort = 0;
  int downloadLimit = 0;
  int uploadLimit = 0;
  SessionSettings session;
};

class Engine {
 public:
  using Emit = std::function<void(boost::json::object)>;

  Engine(std::string stateDir, EngineConfig config);
  ~Engine();

  bool init(std::string& error);
  bool shutdown();

  void setEmitter(Emit emit) { emit_ = std::move(emit); }
  void tick();

  // Protocol commands. Every handler returns a response object (always with
  // an "op" field); errors carry "ok": false and "message".
  boost::json::object handle(boost::json::object const& request);

  // Used by --selftest (not part of the wire protocol).
  bool addMagnet(std::string const& uri, AddOptions const& options,
                 std::string& hash, std::string& error);
  bool addTorrentFile(std::string const& bytes, AddOptions const& options,
                      std::string& hash, std::string& error);
  bool connectPeer(std::string const& hash, std::string const& address, int port);
  bool saveAllResume();
  std::vector<std::string> hashes() const;
  float progress(std::string const& hash) const;
  int listenPort() const { return session_ ? session_->listen_port() : 0; }
  std::string stateDir() const { return stateDir_; }

 private:
  lt::torrent_handle playHandle_;
  std::string playToken_;
  int playFirst_ = -1;
  std::chrono::steady_clock::time_point playExpiry_{};
  std::vector<std::pair<lt::piece_index_t,lt::download_priority_t>> playPriorities_;
  void restorePlayback();
  boost::json::object playback(boost::json::object const& request);

  struct TorrentMeta {
    std::string category;
    std::vector<std::string> tags;
    std::string displayName;
    bool firstLastPiecePriority = false;
    std::string finalSavePath;
    bool autoRechecked = false;
    bool folderMove = false;
    // 0 inherits global policy, -1 unlimited, positive ratio in hundredths,
    // values below -1 are negative minutes. Custom limits always pause.
    int seedPolicy = 0;
    mutable std::optional<std::string> primaryExtension;
  };

  struct Removal {
    std::string id, token;
    lt::add_torrent_params params;
    TorrentMeta meta;
    std::chrono::steady_clock::time_point expires;
  };
  std::vector<Removal> removals_;
  std::set<std::string> pendingMountMoves_;
  std::set<std::string> missingVolumes_;
  std::set<std::string> resumeOnMount_;
  int failedLoads_ = 0;
  boost::json::object undoRemoval(boost::json::object const& request);

  struct SessionStatsSnapshot {
    std::int64_t netSentPayload = 0;
    std::int64_t netSentTotal = 0;
    std::int64_t netSentIPOverhead = 0;
    std::int64_t netSentTracker = 0;
    std::int64_t netRecvPayload = 0;
    std::int64_t netRecvTotal = 0;
    std::int64_t netRecvIPOverhead = 0;
    std::int64_t netRecvTracker = 0;
    std::int64_t netRecvFailed = 0;
    std::int64_t netRecvRedundant = 0;
    bool hasIncomingConnections = false;
    std::int64_t peersConnected = 0;
    std::int64_t peersHalfOpen = 0;
    std::int64_t peersTCP = 0;
    std::int64_t peersUTP = 0;
    std::int64_t peersBanned = 0;
    std::int64_t peersBannedHash = 0;
    std::int64_t dhtNodes = 0;
    std::int64_t dhtTorrents = 0;
    std::int64_t dhtBytesIn = 0;
    std::int64_t dhtBytesOut = 0;
    std::int64_t diskQueuedBytes = 0;
    std::int64_t diskQueuedJobs = 0;
    std::int64_t diskReadOps = 0;
    std::int64_t diskWriteOps = 0;
    std::int64_t diskBlocksRead = 0;
    std::int64_t diskBlocksWritten = 0;
    std::int64_t diskFilePoolHits = 0;
    std::int64_t diskFilePoolMisses = 0;
    std::int64_t sesUnchokeSlots = 0;
  };

  boost::json::object add(boost::json::object const& request);
  boost::json::object remove(boost::json::object const& request);
  boost::json::object startStop(boost::json::object const& request, bool start);
  boost::json::object list();
  boost::json::object details(std::string const& hash);
  boost::json::object peers(std::string const& hash);
  boost::json::object exportTorrent(std::string const& hash);
  boost::json::object pieceStates(std::string const& hash);
  boost::json::object boostPiece(boost::json::object const& request, bool submit);
  boost::json::object limits();
  boost::json::object setLimits(boost::json::object const& request);
  boost::json::object setTorrentLimits(boost::json::object const& request);
  boost::json::object setFlags(boost::json::object const& request);
  boost::json::object recheck(boost::json::object const& request);
  boost::json::object queue(boost::json::object const& request);
  boost::json::object rename(boost::json::object const& request);
  boost::json::object setLocation(boost::json::object const& request);
  boost::json::object setFilePriority(boost::json::object const& request);
  boost::json::object categories();
  boost::json::object createCategory(boost::json::object const& request);
  boost::json::object removeCategories(boost::json::object const& request);
  boost::json::object setCategory(boost::json::object const& request);
  boost::json::object tags();
  boost::json::object createTags(boost::json::object const& request);
  boost::json::object deleteTags(boost::json::object const& request);
  boost::json::object addRemoveTags(boost::json::object const& request, bool add);
  boost::json::object addTrackers(boost::json::object const& request);
  boost::json::object editTracker(boost::json::object const& request);
  boost::json::object removeTrackers(boost::json::object const& request);
  boost::json::object reannounce(boost::json::object const& request);
  boost::json::object addWebSeeds(boost::json::object const& request);
  boost::json::object editWebSeed(boost::json::object const& request);
  boost::json::object removeWebSeeds(boost::json::object const& request);
  boost::json::object banIPs(boost::json::object const& request, bool ban);
  boost::json::object importQbittorrent(boost::json::object const& request);
  boost::json::object stats();
  boost::json::object getSessionSettings();
  boost::json::object setSessionSettings(boost::json::object const& request);
  boost::json::object createTorrent(boost::json::object const& request);

  using Snapshot = std::vector<lt::torrent_status>;
  Snapshot snapshot() const;
  boost::json::object stats(Snapshot const& statuses);
  boost::json::object summary(lt::torrent_status const& status, std::string const& hash) const;
  boost::json::object detailsFor(lt::torrent_handle const& handle) const;
  static boost::json::array peersFor(lt::torrent_handle const& handle);

  bool checkpointNew(lt::torrent_handle const& handle, std::string& error);
  void completeResume(lt::torrent_handle const& handle, bool success);
  void popAlerts();
  void saveResume(lt::torrent_handle const& handle);
  bool writeResume(lt::torrent_handle const& handle, lt::add_torrent_params const& atp);
  void loadResumeFiles();
  void broadcastState(bool force);
  void broadcastState(bool force, Snapshot const& statuses);
  void emitLog(std::string const& message);
  void emitDiagnostic(char const* code);
  void loadConfig();
  bool saveConfig() const;
  std::string resumePath(std::string const& hash) const;
  bool removeResumeAliases(std::string const& id, lt::info_hash_t const& hashes) const;
  std::string torrentHash(lt::torrent_handle const& handle) const;
  std::string registerTorrent(lt::torrent_handle const& handle, std::string id);
  lt::torrent_handle find(std::string const& hash) const;
  void applyAddOptions(lt::add_torrent_params& atp, AddOptions const& options) const;
  std::string effectiveSavePath(AddOptions const& options) const;
  void applyIPFilter();
  void applyFirstLastPiecePriority(lt::torrent_handle const& handle, bool enabled);
  bool allowLocalDiscovery() const;
  void applySessionSettings(lt::settings_pack& pack, bool includeListenInterfaces) const;
  void applyTorrentSessionDefaults(lt::torrent_handle const& handle) const;
  void applyIncompleteExtension(lt::torrent_handle const& handle, bool addExtension) const;
  void enforceSeedingLimits(Snapshot const& statuses);
  void initMetricIndices();
  void updateSessionStats(lt::span<std::int64_t const> counters);
  boost::json::object serializeSessionSettings() const;
  void parseSessionSettings(boost::json::object const& obj, SessionSettings& target) const;
  static std::vector<std::string> idsFrom(boost::json::object const& request);
  static std::vector<std::string> stringsFrom(boost::json::object const& request, char const* key);

  std::string stateDir_;
  EngineConfig config_;
  int queueLimit_ = 0;
  int reservedFiles_ = 0;
  int torrentSlots() const;
  boost::json::object coordinateQueue(boost::json::object const& request);
  Emit emit_;

  std::unique_ptr<lt::session> session_;
  std::map<std::string, lt::torrent_handle> torrents_;
  std::map<lt::torrent_handle, std::string> torrentIDs_;
  std::map<std::string, TorrentMeta> meta_;
  std::map<std::string, std::string> categoryPaths_;
  std::vector<std::string> knownTags_;
  std::vector<std::string> bannedIPs_;
  std::chrono::steady_clock::time_point nextSnapshot_{};
  std::map<std::string, boost::json::object> lastSummary_;
  std::map<std::string, std::int64_t> resumeRequestedAt_;
  std::map<lt::torrent_handle, unsigned> pendingSaves_;
  std::set<lt::torrent_handle> failedSaves_;
  std::int64_t lastConfigAttempt_ = 0;
  SessionStatsSnapshot sessionStats_;
  std::map<std::string, int> metricIdx_;
  std::int64_t startedAt_ = 0;
  std::int64_t lastStatsPostedAt_ = 0;
  std::int64_t discoveryAnnounceUntil_ = 0;
  std::map<std::string, drift_discovery::Retry> discovery_;
  drift_discovery::Pressure pressure_;
  unsigned networkGeneration_ = 0;
  void refreshBinding(bool force = false);
  // Protected modes begin suspended until the app confirms a usable route.
  // Never persist helper devices, DNS addresses or transient interface indices.
  std::string protection_ = "automatic", protectedDevice_, effectiveDevice_;
  std::uint32_t protectedIndex_ = 0, resolverIPv4_ = 0;
  bool allowanceBlocked_ = false;
  std::chrono::steady_clock::time_point protectionDeadline_{};
  bool bindingBlocked_ = false;
  std::string bindingIdentity_;
  std::chrono::steady_clock::time_point nextBindingCheck_{};
  std::int64_t discoveryRetryAt_ = 0;
  bool configDirty_ = false;
  std::uint64_t rid_ = 0;
  bool initialized_ = false;
};

}  // namespace drift
