import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

class LibraryScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;

  const LibraryScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
  });

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  List<TrackDto> _tracks = [];
  int _totalCount = 0;
  bool _scanning = false;
  String? _scanStatus;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final tracks = await widget.bridge.queryTracks(
      search: _searchCtrl.text,
      limit: 500,
      offset: 0,
    );
    final count = widget.bridge.trackCount();
    if (mounted) {
      setState(() {
        _tracks = tracks;
        _totalCount = count;
      });
    }
  }

  Future<void> _addAndScanFolder() async {
    final folder = widget.bridge.pickFolder();
    if (folder == null) return;
    setState(() {
      _scanning = true;
      _scanStatus = 'Scanning $folder...';
    });
    final report = await widget.bridge.scanFolder(folder);
    await _refresh();
    if (mounted) {
      final updated = report['updated_tracks'] ?? 0;
      final scanned = report['scanned_files'] ?? 0;
      setState(() {
        _scanning = false;
        _scanStatus = 'Scanned $scanned files ($updated updated)';
      });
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
                    '$_totalCount local tracks indexed',
                    style: TextStyle(fontSize: 12.5, color: tk.textSecondary),
                  ),
                ],
              ),
              const Spacer(),
              if (_scanStatus != null) ...[
                Text(_scanStatus!, style: TextStyle(fontSize: 12, color: tk.accent)),
                const SizedBox(width: 12),
              ],
              FilledButton.icon(
                onPressed: _scanning ? null : _addAndScanFolder,
                icon: _scanning
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.create_new_folder_rounded, size: 18),
                label: Text(_scanning ? 'Scanning...' : '+ Add Folder'),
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
            onChanged: (_) => _refresh(),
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
                          'No tracks yet. Click "+ Add Folder" to scan your music.',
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
                        return InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            widget.bridge.sendCommand({
                              'cmd': 'play_track',
                              'track': t.toQueuedJson(),
                              'queue': _tracks.map((e) => e.toQueuedJson()).toList(),
                              'queue_index': index,
                            });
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
                                SizedBox(
                                  width: 32,
                                  child: Text(
                                    isCurrent ? '▶' : '${index + 1}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: isCurrent ? tk.accent : tk.textSecondary,
                                    ),
                                  ),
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
                                  width: 90,
                                  child: Text(
                                    t.sampleRate != null
                                        ? '${t.format} ${t.sampleRate! ~/ 1000}k'
                                        : t.format,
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
                                  onSelected: (act) {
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
                                    }
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(value: 'next', child: Text('Play Next')),
                                    PopupMenuItem(value: 'end', child: Text('Add to Queue')),
                                  ],
                                ),
                              ],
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
