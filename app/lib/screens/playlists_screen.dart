import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';

class PlaylistsScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final ObTokens tokens;
  final VoidCallback? onPlaylistsChanged;

  const PlaylistsScreen({
    super.key,
    required this.bridge,
    required this.tokens,
    this.onPlaylistsChanged,
  });

  @override
  State<PlaylistsScreen> createState() => _PlaylistsScreenState();
}

class _PlaylistsScreenState extends State<PlaylistsScreen> {
  List<PlaylistDto> _playlists = [];
  List<SmartPlaylistDto> _smart = [];
  List<TrackDto> _previewTracks = [];
  String _selectedTitle = '';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _playlists = widget.bridge.listPlaylists();
      _smart = widget.bridge.listSmartPlaylists();
    });
  }

  Future<void> _createSmartPlaylistDialog() async {
    final nameCtrl = TextEditingController(text: 'Lossless Favorites');
    String field = 'format';
    String op = 'equals';
    final valCtrl = TextEditingController(text: 'flac');
    bool matchAll = true;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('New Smart Playlist'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Playlist Name'),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Text('Match: '),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(value: true, label: Text('ALL rules')),
                        ButtonSegment(value: false, label: Text('ANY rule')),
                      ],
                      selected: {matchAll},
                      onSelectionChanged: (s) => setLocal(() => matchAll = s.first),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    DropdownButton<String>(
                      value: field,
                      items: const [
                        DropdownMenuItem(value: 'format', child: Text('Format')),
                        DropdownMenuItem(value: 'genre', child: Text('Genre')),
                        DropdownMenuItem(value: 'source', child: Text('Source')),
                        DropdownMenuItem(value: 'year', child: Text('Year')),
                        DropdownMenuItem(value: 'bpm', child: Text('BPM')),
                        DropdownMenuItem(value: 'rating', child: Text('Rating')),
                      ],
                      onChanged: (v) => setLocal(() => field = v ?? 'format'),
                    ),
                    const SizedBox(width: 8),
                    DropdownButton<String>(
                      value: op,
                      items: const [
                        DropdownMenuItem(value: 'equals', child: Text('Equals')),
                        DropdownMenuItem(value: 'contains', child: Text('Contains')),
                        DropdownMenuItem(value: 'gt', child: Text('>')),
                        DropdownMenuItem(value: 'lt', child: Text('<')),
                      ],
                      onChanged: (v) => setLocal(() => op = v ?? 'equals'),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: valCtrl,
                        decoration: const InputDecoration(labelText: 'Value'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                widget.bridge.saveSmartPlaylist(
                  SmartPlaylistDto(
                    name: nameCtrl.text.trim(),
                    matchAll: matchAll,
                    rules: [
                      SmartPlaylistRule(
                        field: field,
                        op: op,
                        value: valCtrl.text.trim(),
                      ),
                    ],
                  ),
                );
                Navigator.pop(ctx, true);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );

    if (saved == true) {
      _reload();
      widget.onPlaylistsChanged?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'Playlists & Smart Rules',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: tk.textPrimary),
              ),
              const Spacer(),
              FilledButton.icon(
                onPressed: _createSmartPlaylistDialog,
                icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                label: const Text('+ Smart Playlist'),
                style: FilledButton.styleFrom(backgroundColor: tk.accent, foregroundColor: Colors.white),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: Row(
              children: [
                SizedBox(
                  width: 300,
                  child: LiquidGlassSurface(
                    tokens: tk,
                    telemetry: widget.bridge.telemetry,
                    padding: const EdgeInsets.all(12),
                    child: ListView(
                      children: [
                        Text('Smart Playlists',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: tk.accent)),
                        const SizedBox(height: 6),
                        for (final sp in _smart)
                          ListTile(
                            dense: true,
                            leading: const Icon(Icons.auto_awesome_rounded, size: 18),
                            title: Text(sp.name),
                            subtitle: Text('${sp.rules.length} rule(s)'),
                            onTap: () {
                              final tracks = widget.bridge.evaluateSmartPlaylist(sp);
                              setState(() {
                                _selectedTitle = sp.name;
                                _previewTracks = tracks;
                              });
                            },
                          ),
                        const Divider(height: 20),
                        Text('Synced & Local Playlists',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: tk.textSecondary)),
                        const SizedBox(height: 6),
                        for (final pl in _playlists)
                          ListTile(
                            dense: true,
                            leading: Icon(
                              pl.source == 'spotify' ? Icons.cloud_done_rounded : Icons.queue_music_rounded,
                              size: 18,
                            ),
                            title: Text(pl.name),
                            subtitle: Text('${pl.trackCount} tracks • ${pl.source.toUpperCase()}'),
                            trailing: PopupMenuButton<String>(
                              icon: const Icon(Icons.download_rounded, size: 16),
                              tooltip: 'Export Playlist',
                              onSelected: (fmt) {
                                final res = widget.bridge.exportPlaylist(pl.id, pl.name, fmt);
                                if (res['path'] != null) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('Exported to ${res['path']}')),
                                  );
                                }
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(value: 'm3u8', child: Text('Export .m3u8')),
                                PopupMenuItem(value: 'json', child: Text('Export .json')),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: LiquidGlassSurface(
                    tokens: tk,
                    telemetry: widget.bridge.telemetry,
                    padding: const EdgeInsets.all(16),
                    child: _previewTracks.isEmpty
                        ? Center(
                            child: Text(
                              _selectedTitle.isEmpty
                                  ? 'Select a Smart Playlist to evaluate matching tracks'
                                  : 'No tracks match "$_selectedTitle"',
                              style: TextStyle(color: tk.textSecondary),
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('$_selectedTitle (${_previewTracks.length})',
                                  style: TextStyle(
                                      fontSize: 16, fontWeight: FontWeight.w600, color: tk.textPrimary)),
                              const SizedBox(height: 10),
                              Expanded(
                                child: ListView.builder(
                                  itemCount: _previewTracks.length,
                                  itemExtent: 48,
                                  itemBuilder: (ctx, i) {
                                    final t = _previewTracks[i];
                                    return ListTile(
                                      dense: true,
                                      title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                                      subtitle: Text('${t.artist} • ${t.format}',
                                          maxLines: 1, overflow: TextOverflow.ellipsis),
                                      onTap: () => widget.bridge.resolveAndPlay(
                                        t,
                                        queue: _previewTracks,
                                        queueIndex: i,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
