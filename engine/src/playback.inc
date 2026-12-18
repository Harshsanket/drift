// One player at a time. Never change file selection or sequential mode.
void Engine::restorePlayback() {
  if (playHandle_.is_valid() && !playPriorities_.empty()) {
    playHandle_.prioritize_pieces(playPriorities_);
  }
  playPriorities_.clear();
  playHandle_ = {};
  playToken_.clear();
}

boost::json::object Engine::playback(boost::json::object const& request) {
  auto const* token = request.if_contains("token");
  if (!token || !token->is_string() || token->as_string().empty()) return errorResponse("playback", "missing token");
  std::string key(token->as_string().c_str());
  if (request.if_contains("stop")) {
    if (playToken_ == key) restorePlayback();
    return {{"op","playback"},{"ok",true}};
  }
  auto const* hash = request.if_contains("id");
  auto const* index = request.if_contains("index");
  auto const* position = request.if_contains("offset");
  if (!hash || !hash->is_string() || !index || !index->is_int64() || !position || !position->is_int64())
    return errorResponse("playback", "invalid request");
  auto h = find(hash->as_string().c_str());
  auto info = h.is_valid() ? h.torrent_file() : nullptr;
  if (!info || index->as_int64() < 0 || index->as_int64() >= info->layout().num_files())
    return errorResponse("playback", "file unavailable");
  auto const& storage = info->layout();
  lt::file_index_t file{static_cast<int>(index->as_int64())};
  auto offset = position->as_int64();
  auto size = storage.file_size(file);
  if (offset < 0 || offset >= size || h.file_priority(file) == lt::dont_download || storage.pad_file_at(file))
    return errorResponse("playback", "invalid range or skipped file");
  auto st = h.status(lt::torrent_handle::query_save_path);
  auto renamed = h.get_renamed_files();
  lt::filenames names(storage, renamed);
  auto path = names.file_path(file);
  if (st.state == lt::torrent_status::checking_files || st.state == lt::torrent_status::checking_resume_data
      || st.errc || st.save_path.empty() || fs::path(path).is_absolute())
    return errorResponse("playback", "file not ready");
  if (st.moving_storage) {
    return {{"op","playback"},{"ok",true},{"root",st.save_path},{"path",path},
            {"bytes",0},{"size",size}};
  }
  auto const base = storage.file_offset(file);
  auto const width = info->piece_length();
  auto first = static_cast<int>((base + offset) / width);
  auto last = static_cast<int>((base + size - 1) / width);
  if (playToken_ != key || playHandle_ != h || first != playFirst_) {
    restorePlayback();
    playToken_ = key;
    playHandle_ = h;
    playFirst_ = first;
    std::vector<std::pair<lt::piece_index_t,lt::download_priority_t>> updates;
    for (int i = first; i <= last && i - first < 12; ++i) {
      lt::piece_index_t piece{i};
      if (h.have_piece(piece)) continue;
      auto prior = h.piece_priority(piece);
      if (prior == lt::dont_download || prior == lt::top_priority) continue;
      playPriorities_.emplace_back(piece, prior);
      updates.emplace_back(piece, lt::top_priority);
    }
    // While reading the final window, stage the beginning of the next selected episode.
    auto next = request.if_contains("next");
    if (last - first < 12 && next && next->is_int64() && next->as_int64() >= 0 &&
        next->as_int64() < storage.num_files()) {
      lt::file_index_t following{static_cast<int>(next->as_int64())};
      lt::piece_index_t piece{static_cast<int>(storage.file_offset(following) / width)};
      if (storage.file_size(following) && !storage.pad_file_at(following) &&
          h.file_priority(following) != lt::dont_download && !h.have_piece(piece) &&
          (static_cast<int>(piece) < first || static_cast<int>(piece) > last)) {
        auto prior = h.piece_priority(piece);
        if (prior != lt::dont_download && prior != lt::top_priority) {
          playPriorities_.emplace_back(piece, prior);
          updates.emplace_back(piece, lt::top_priority);
        }
      }
    }
    if (!updates.empty()) h.prioritize_pieces(updates);
  }
  playExpiry_ = std::chrono::steady_clock::now() + std::chrono::seconds(4);
  std::int64_t end = offset;
  for (int i = first; i <= last && end - offset < 524288; ++i) {
    if (!h.have_piece(lt::piece_index_t{i})) break;
    end = std::min<std::int64_t>(size, (std::int64_t(i) + 1) * width - base);
  }
  return {{"op","playback"},{"ok",true},{"root",st.save_path},{"path",path},
          {"wait",st.download_payload_rate > 0 ? 1 + (width-1)/st.download_payload_rate : 0},
          {"bytes",std::min<std::int64_t>(end - offset,524288)},{"size",size}};
}
