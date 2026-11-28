import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

class LibraryScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final VoidCallback? onPlaylistsChanged;

  const LibraryScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    this.onPlaylistsChanged,
  });

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  int _refreshSeq = 0;
  List<TrackDto> _tracks = [];
  int _totalCount = 0;
  bool _busy = false;
  String? _status;
  OnlineSettingsDto _onlineSettings = const OnlineSettingsDto();
  final Map<String, Uint8List?> _thumbCache = {};
  final Map<String, ValueNotifier<Uint8List?>> _thumbNotifiers = {};
  final Set<String> _pendingThumbs = {};

  ValueNotifier<Uint8List?> _thumbNotifierFor(String key) {
    return _thumbNotifiers.putIfAbsent(
      key,
      () => ValueNotifier<Uint8List?>(_thumbCache[key]),
    );
  }

  void _requestThumb(TrackDto track) {
    final key = track.path;
    final notifier = _thumbNotifierFor(key);
    if (_thumbCache.containsKey(key) || _pendingThumbs.contains(key)) return;
    _pendingThumbs.add(key);
    widget.bridge.loadThumbnail(key, maxDim: 96).then((bytes) {
      _pendingThumbs.remove(key);
      if (!mounted) return;
      if (_thumbCache.length > 300) {
        _thumbCache.remove(_thumbCache.keys.first);
      }
      _thumbCache[key] = bytes;
      notifier.value = bytes;
    });
  }

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    for (final n in _thumbNotifiers.values) {
      n.dispose();
    }
    _thumbNotifiers.clear();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _debouncedRefresh() {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) {
        _refresh();
      }
    });
  }

  Future<void> _refresh() async {
    final seq = ++_refreshSeq;
    final tracks = await widget.bridge.queryTracks(
      search: _searchCtrl.text,
      limit: 500,
      offset: 0,
    );
    if (!mounted || seq != _refreshSeq) return;
    final count = widget.bridge.trackCount();
    final online = widget.bridge.getOnlineSettings();
    setState(() {
      _tracks = tracks;
      _totalCount = count;
      _onlineSettings = online;
    });
  }

  Future<void> _openAddLibraryModal() async {
    final spotifyCidCtrl = TextEditingController();
    final spotifyUrlCtrl = TextEditingController();
    final ytmQueryCtrl = TextEditingController();

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('+ Add Library Source'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('1. Local Music Folder',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                FilledButton.icon(
                  onPressed: () async {
                    Navigator.pop(ctx);
                    final folder = widget.bridge.pickFolder();
                    if (folder == null) return;
                    setState(() {
                      _busy = true;
                      _status = 'Scanning $folder...';
                    });
                    final rep = await widget.bridge.scanFolder(folder);
                    await _refresh();
                    if (mounted) {
                      setState(() {
                        _busy = false;
                        _status = 'Scanned ${rep['scanned_files'] ?? 0} files';
                      });
                    }
                  },
                  icon: const Icon(Icons.folder_open_rounded),
                  label: const Text('Select Local Folder'),
                ),
                const Divider(height: 24),
                const Text('2. Spotify Account (PKCE) or Public Playlist URL',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: spotifyCidCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          labelText: 'Spotify Client ID (for PKCE OAuth)',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () async {
                        final cid = spotifyCidCtrl.text.trim();
                        if (cid.isEmpty) return;
                        Navigator.pop(ctx);
                        setState(() {
                          _busy = true;
                          _status = 'Waiting for Spotify OAuth in browser...';
                        });
                        await widget.bridge.spotifyConnect(cid);
                        final sync = await widget.bridge.spotifySync();
                        await _refresh();
                        widget.onPlaylistsChanged?.call();
                        if (mounted) {
                          setState(() {
                            _busy = false;
                            _status = sync['error'] != null
                                ? 'Spotify: ${sync['error']}'
                                : 'Synced ${sync['liked_songs'] ?? 0} Spotify tracks';
                          });
                        }
                      },
                      child: const Text('Connect'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: spotifyUrlCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          labelText: 'Public Spotify Playlist URL',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () async {
                        final url = spotifyUrlCtrl.text.trim();
                        if (url.isEmpty) return;
                        Navigator.pop(ctx);
                        setState(() {
                          _busy = true;
                          _status = 'Importing Spotify playlist...';
                        });
                        final res = await widget.bridge.spotifyImportUrl(url);
                        await _refresh();
                        widget.onPlaylistsChanged?.call();
                        if (mounted) {
                          setState(() {
                            _busy = false;
                            _status = res['error'] != null
                                ? 'Import error: ${res['error']}'
                                : 'Imported ${res['imported'] ?? 0} tracks';
                          });
                        }
                      },
                      child: const Text('Import URL'),
                    ),
                  ],
                ),
                const Divider(height: 24),
                const Text('3. YouTube Music (InnerTube)',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: ytmQueryCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          labelText: 'Search & Add YTM Artist / Album / Mix',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () async {
                        final q = ytmQueryCtrl.text.trim();
                        if (q.isEmpty) return;
                        Navigator.pop(ctx);
                        setState(() {
                          _busy = true;
                          _status = 'Searching YouTube Music for "$q"...';
                        });
                        final count = await widget.bridge.importYtmQuery(q);
                        await _refresh();
                        if (mounted) {
                          setState(() {
                            _busy = false;
                            _status = 'Added $count YouTube Music tracks';
                          });
                        }
                      },
                      child: const Text('Import'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    Navigator.pop(ctx);
                    setState(() {
                      _busy = true;
                      _status = 'Syncing YouTube Music Home Feed...';
                    });
                    final count = await widget.bridge.importYtmHome();
                    await _refresh();
                    if (mounted) {
                      setState(() {
                        _busy = false;
                        _status = 'Imported $count YTM Home recommendations';
                      });
                    }
                  },
                  icon: const Icon(Icons.explore_rounded, size: 17),
                  label: const Text('Sync YouTube Music Home Recommendations'),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _openFixMatchDialog(TrackDto track) async {
    final queryCtrl = TextEditingController(text: '${track.artist} ${track.title}');
    List<Map<String, dynamic>> hifi = [];
    List<Map<String, dynamic>> ytm = [];
    bool searching = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('Fix Audio Match: ${track.title}'),
          content: SizedBox(
            width: 520,
            height: 380,
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: queryCtrl,
                        decoration: const InputDecoration(isDense: true, labelText: 'Search Query'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: searching
                          ? null
                          : () async {
                              setLocal(() => searching = true);
                              final h = await widget.bridge.searchHifi(queryCtrl.text);
                              final y = await widget.bridge.searchYtm(queryCtrl.text);
                              setLocal(() {
                                hifi = h;
                                ytm = y;
                                searching = false;
                              });
                            },
                      child: Text(searching ? '...' : 'Search'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: ListView(
                    children: [
                      if (hifi.isNotEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 4),
                          child: Text('HiFi / Monochrome (FLAC)',
                              style: TextStyle(fontWeight: FontWeight.bold)),
                        ),
                      for (final m in hifi)
                        ListTile(
                          dense: true,
                          title: Text('${m['title']}'),
                          subtitle: Text('${m['artist']} • ${m['quality']}'),
                          onTap: () {
                            widget.bridge.saveOverride(
                              trackKey: track.path,
                              provider: 'hifi',
                              streamId: '${m['id']}',
                              matchedTitle: '${m['title']}',
                              matchedArtist: '${m['artist']}',
                            );
                            Navigator.pop(ctx);
                            setState(() => _status = 'Saved HiFi override for ${track.title}');
                          },
                        ),
                      if (ytm.isNotEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 4),
                          child: Text('YouTube Music (InnerTube)',
                              style: TextStyle(fontWeight: FontWeight.bold)),
                        ),
                      for (final m in ytm)
                        ListTile(
                          dense: true,
                          title: Text('${m['title']}'),
                          subtitle: Text('${m['artist']}'),
                          onTap: () {
                            widget.bridge.saveOverride(
                              trackKey: track.path,
                              provider: 'ytmusic',
                              streamId: '${m['video_id']}',
                              matchedTitle: '${m['title']}',
                              matchedArtist: '${m['artist']}',
                            );
                            Navigator.pop(ctx);
                            setState(() => _status = 'Saved YTM override for ${track.title}');
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ],
        ),
      ),
    );
  }

  Future<void> _downloadFlac(TrackDto track) async {
    setState(() {
      _busy = true;
      _status = 'Searching HiFi FLAC for ${track.title}...';
    });
    final matches = await widget.bridge.searchHifi('${track.artist} ${track.title}');
    if (matches.isEmpty) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'No HiFi FLAC match found for ${track.title}';
        });
      }
      return;
    }
    final m = matches.first;
    final res = await widget.bridge.downloadHifiFlac(
      trackId: '${m['id']}',
      title: track.title,
      artist: track.artist,
      album: track.album,
      coverUrl: m['cover_url'] as String? ?? track.coverUrl,
    );
    await _refresh();
    if (mounted) {
      setState(() {
        _busy = false;
        _status = res['error'] != null
            ? 'Download failed: ${res['error']}'
            : 'Saved FLAC to ${res['path']}';
      });
    }
  }

  Future<void> _openTagEditorDialog(TrackDto track) async {
    final titleCtrl = TextEditingController(text: track.title);
    final artistCtrl = TextEditingController(text: track.artist);
    final albumCtrl = TextEditingController(text: track.album);
    final genreCtrl = TextEditingController(text: track.genre);
    final yearCtrl = TextEditingController(text: track.year?.toString() ?? '');
    final numCtrl = TextEditingController(text: track.trackNumber?.toString() ?? '');

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Edit Tags: ${track.title}'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: 'Title')),
              TextField(controller: artistCtrl, decoration: const InputDecoration(labelText: 'Artist')),
              TextField(controller: albumCtrl, decoration: const InputDecoration(labelText: 'Album')),
              TextField(controller: genreCtrl, decoration: const InputDecoration(labelText: 'Genre')),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: yearCtrl,
                      decoration: const InputDecoration(labelText: 'Year'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: numCtrl,
                      decoration: const InputDecoration(labelText: 'Track #'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          OutlinedButton(
            onPressed: () async {
              Navigator.pop(ctx, false);
              final baseDir = widget.bridge.pickFolder();
              if (baseDir == null) return;
              final res = await widget.bridge.organizeTrack(track: track, baseDir: baseDir);
              await _refresh();
              if (mounted) {
                setState(() => _status = res['error'] != null
                    ? 'Organize error: ${res['error']}'
                    : 'Moved to ${res['path']}');
              }
            },
            child: const Text('Move to Artist/Album Folder'),
          ),
          FilledButton(
            onPressed: () {
              final ok = widget.bridge.updateTrackTags(
                path: track.path,
                title: titleCtrl.text.trim(),
                artist: artistCtrl.text.trim(),
                album: albumCtrl.text.trim(),
                genre: genreCtrl.text.trim(),
                year: int.tryParse(yearCtrl.text.trim()),
                trackNumber: int.tryParse(numCtrl.text.trim()),
              );
              Navigator.pop(ctx, ok);
            },
            child: const Text('Save Tags'),
          ),
        ],
      ),
    );
    if (saved == true) {
      await _refresh();
    }
  }

  String _fmtDuration(double secs) {
    final s = secs.isFinite && secs > 0 ? secs.floor() : 0;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final currentId = widget.state.currentTrack?.id;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Library',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      color: tk.textPrimary,
                    ),
                  ),
                  Text(
                    '$_totalCount tracks indexed${_onlineSettings.offlineMode ? ' • OFFLINE MODE' : ''}',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: _onlineSettings.offlineMode ? Colors.amberAccent : tk.textSecondary,
                    ),
                  ),
                ],
              ),
              const Spacer(),
              if (_status != null) ...[
                Flexible(
                  child: Text(
                    _status!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: tk.accent),
                  ),
                ),
                const SizedBox(width: 12),
              ],
              FilledButton.icon(
                onPressed: _busy ? null : _openAddLibraryModal,
                icon: _busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.add_rounded, size: 18),
                label: Text(_busy ? 'Working...' : '+ Add Library'),
                style: FilledButton.styleFrom(
                  backgroundColor: tk.accent,
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _searchCtrl,
            onChanged: (_) => _debouncedRefresh(),
            decoration: InputDecoration(
              hintText: 'Search title, artist, album, or genre...',
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              filled: true,
              fillColor: tk.bgElevated,
              contentPadding: const EdgeInsets.symmetric(vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: tk.borderSubtle),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: tk.borderSubtle),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: _tracks.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.library_music_rounded, size: 48, color: tk.textSecondary),
                        const SizedBox(height: 12),
                        Text(
                          'No tracks yet. Click "+ Add Library" to connect folders, Spotify, or YouTube Music.',
                          style: TextStyle(color: tk.textSecondary),
                        ),
                      ],
                    ),
                  )
                : RepaintBoundary(
                    child: ListView.builder(
                      itemCount: _tracks.length,
                      itemExtent: 54,
                      itemBuilder: (context, index) {
                        final t = _tracks[index];
                        final isCurrent = t.id == currentId;
                        final unavailableOffline =
                            _onlineSettings.offlineMode && t.source != 'local' && !t.cachedLocally;

                        return Opacity(
                          opacity: unavailableOffline ? 0.40 : 1.0,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: unavailableOffline
                                ? null
                                : () async {
                                    setState(() => _status =
                                        t.source == 'local' ? null : 'Resolving ${t.title}...');
                                    final res = await widget.bridge.resolveAndPlay(
                                      t,
                                      queue: _tracks,
                                      queueIndex: index,
                                    );
                                    if (mounted) {
                                      setState(() {
                                        _status = res['error'] != null
                                            ? '${res['error']}'
                                            : null;
                                      });
                                    }
                                  },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              decoration: BoxDecoration(
                                color: isCurrent
                                    ? tk.accent.withValues(alpha: 0.14)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                children: [
                                  Builder(
                                    builder: (context) {
                                      _requestThumb(t);
                                      return ValueListenableBuilder<Uint8List?>(
                                        valueListenable: _thumbNotifierFor(t.path),
                                        builder: (context, bytes, _) => Container(
                                          width: 40,
                                          height: 40,
                                          margin: const EdgeInsets.only(right: 12),
                                          decoration: BoxDecoration(
                                            color: tk.bgSurface,
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              if (bytes != null)
                                                Image.memory(bytes, fit: BoxFit.cover)
                                              else if (t.coverUrl != null && t.coverUrl!.isNotEmpty)
                                                Image.network(
                                                  t.coverUrl!,
                                                  fit: BoxFit.cover,
                                                  errorBuilder: (_, _, _) => Icon(
                                                    Icons.music_note_rounded,
                                                    size: 18,
                                                    color: tk.textSecondary,
                                                  ),
                                                )
                                              else
                                                Icon(
                                                  Icons.music_note_rounded,
                                                  size: 18,
                                                  color: tk.textSecondary,
                                                ),
                                              if (isCurrent)
                                                Container(
                                                  color: Colors.black.withValues(alpha: 0.48),
                                                  child: Icon(
                                                    Icons.graphic_eq_rounded,
                                                    size: 18,
                                                    color: tk.accent,
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                  Expanded(
                                    flex: 3,
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          t.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontWeight: FontWeight.w600,
                                            fontSize: 13,
                                            color: isCurrent ? tk.accent : tk.textPrimary,
                                          ),
                                        ),
                                        Text(
                                          t.artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: tk.textSecondary),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Expanded(
                                    flex: 2,
                                    child: Text(
                                      t.album,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12, color: tk.textSecondary),
                                    ),
                                  ),
                                  SizedBox(
                                    width: 110,
                                    child: Text(
                                      t.source == 'local'
                                          ? (t.sampleRate != null
                                              ? '${t.format} ${t.sampleRate! ~/ 1000}k'
                                              : t.format)
                                          : '${t.source.toUpperCase()}${t.cachedLocally ? ' • CACHED' : ''}',
                                      style: TextStyle(fontSize: 11, color: tk.textSecondary),
                                    ),
                                  ),
                                  SizedBox(
                                    width: 48,
                                    child: Text(
                                      _fmtDuration(t.durationSecs),
                                      textAlign: TextAlign.right,
                                      style: TextStyle(fontSize: 12, color: tk.textSecondary),
                                    ),
                                  ),
                                  PopupMenuButton<String>(
                                    icon: Icon(Icons.more_horiz, size: 18, color: tk.textSecondary),
                                    onSelected: (act) async {
                                      if (act == 'next') {
                                        widget.bridge.sendCommand({
                                          'cmd': 'enqueue_next',
                                          'track': t.toQueuedJson(),
                                        });
                                      } else if (act == 'end') {
                                        widget.bridge.sendCommand({
                                          'cmd': 'enqueue_end',
                                          'track': t.toQueuedJson(),
                                        });
                                      } else if (act == 'fix') {
                                        _openFixMatchDialog(t);
                                      } else if (act == 'dl') {
                                        _downloadFlac(t);
                                      } else if (act == 'autotag') {
                                        setState(() => _status = 'Fetching MusicBrainz/Deezer tags for ${t.title}...');
                                        final res = await widget.bridge.autoTagTrack(t);
                                        await _refresh();
                                        if (mounted) {
                                          setState(() => _status = res['error'] != null
                                              ? '${res['error']}'
                                              : 'Tagged: ${res['album']}');
                                        }
                                      } else if (act == 'edittags') {
                                        _openTagEditorDialog(t);
                                      } else if (act == 'podcast') {
                                        widget.bridge.setTrackPodcast(t.id, !t.isPodcast);
                                        await _refresh();
                                      } else if (act == 'radio' && t.ytVideoId != null) {
                                        final added = await widget.bridge.startAutoDjRadio(t.ytVideoId!);
                                        if (mounted) {
                                          setState(() => _status = 'Auto-DJ queued $added tracks');
                                        }
                                      }
                                    },
                                    itemBuilder: (_) => [
                                      const PopupMenuItem(value: 'next', child: Text('Play Next')),
                                      const PopupMenuItem(value: 'end', child: Text('Add to Queue')),
                                      const PopupMenuItem(value: 'fix', child: Text('Fix Audio Match')),
                                      const PopupMenuItem(value: 'dl', child: Text('Download FLAC to Library')),
                                      if (t.source == 'local') ...[
                                        const PopupMenuItem(value: 'edittags', child: Text('Edit Tags / Organize File')),
                                        const PopupMenuItem(value: 'autotag', child: Text('Auto-Tag Metadata')),
                                      ],
                                      PopupMenuItem(
                                        value: 'podcast',
                                        child: Text(t.isPodcast ? 'Unmark Podcast' : 'Mark as Podcast'),
                                      ),
                                      if (t.ytVideoId != null)
                                        const PopupMenuItem(value: 'radio', child: Text('Start Auto-DJ Radio')),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
