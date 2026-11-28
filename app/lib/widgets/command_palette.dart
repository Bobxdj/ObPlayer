import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import 'liquid_glass_surface.dart';

class CommandPaletteDialog extends StatefulWidget {
  final ObPlayerBridge bridge;
  final ObTokens tokens;
  final ValueChanged<int> onNavigateTab;
  final VoidCallback onToggleMiniPlayer;
  final VoidCallback onToggleLowGpu;
  final VoidCallback onToggleTheater;

  const CommandPaletteDialog({
    super.key,
    required this.bridge,
    required this.tokens,
    required this.onNavigateTab,
    required this.onToggleMiniPlayer,
    required this.onToggleLowGpu,
    required this.onToggleTheater,
  });

  @override
  State<CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<CommandPaletteDialog> {
  final TextEditingController _ctrl = TextEditingController();
  List<TrackDto> _tracks = [];

  @override
  void initState() {
    super.initState();
    _search('');
  }

  Future<void> _search(String q) async {
    final res = await widget.bridge.queryTracks(search: q, limit: 15, offset: 0);
    if (mounted) {
      setState(() => _tracks = res);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final q = _ctrl.text.trim().toLowerCase();

    final actions = <(String, IconData, VoidCallback)>[
      ('Toggle Play / Pause', Icons.play_arrow_rounded, () => widget.bridge.sendCommand({'cmd': 'toggle_play_pause'})),
      ('Next Track', Icons.skip_next_rounded, () => widget.bridge.sendCommand({'cmd': 'next'})),
      ('Toggle Theater Mode', Icons.theater_comedy_rounded, widget.onToggleTheater),
      ('Toggle Mini-Player', Icons.picture_in_picture_alt_rounded, widget.onToggleMiniPlayer),
      ('Toggle Low-GPU / Game Mode', Icons.speed_rounded, widget.onToggleLowGpu),
      ('Go to Home', Icons.home_rounded, () => widget.onNavigateTab(0)),
      ('Go to Now Playing & Lyrics', Icons.lyrics_rounded, () => widget.onNavigateTab(1)),
      ('Go to Library', Icons.library_music_rounded, () => widget.onNavigateTab(2)),
      ('Go to Playlists', Icons.playlist_play_rounded, () => widget.onNavigateTab(3)),
      ('Go to Podcasts & Audiobooks', Icons.podcasts_rounded, () => widget.onNavigateTab(4)),
      ('Go to Queue', Icons.queue_music_rounded, () => widget.onNavigateTab(5)),
      ('Go to Settings & Health', Icons.tune_rounded, () => widget.onNavigateTab(6)),
    ].where((a) => q.isEmpty || a.$1.toLowerCase().contains(q)).toList();

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 140, vertical: 90),
      child: LiquidGlassSurface(
        tokens: tk,
        telemetry: widget.bridge.telemetry,
        borderRadius: 16,
        padding: const EdgeInsets.all(16),
        width: 560,
        height: 420,
        child: Column(
          children: [
            TextField(
              controller: _ctrl,
              autofocus: true,
              onChanged: _search,
              decoration: InputDecoration(
                hintText: 'Jump to track, view, or command... (Ctrl+K)',
                prefixIcon: const Icon(Icons.search_rounded),
                filled: true,
                fillColor: tk.bgBase.withValues(alpha: 0.7),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: ListView(
                children: [
                  for (final act in actions)
                    ListTile(
                      dense: true,
                      leading: Icon(act.$2, size: 18, color: tk.accent),
                      title: Text(act.$1),
                      onTap: () {
                        Navigator.pop(context);
                        act.$3();
                      },
                    ),
                  if (_tracks.isNotEmpty) const Divider(),
                  for (int i = 0; i < _tracks.length; i++)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.music_note_rounded, size: 18),
                      title: Text(_tracks[i].title, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text('${_tracks[i].artist} • ${_tracks[i].album}',
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () {
                        Navigator.pop(context);
                        widget.bridge.resolveAndPlay(
                          _tracks[i],
                          queue: _tracks,
                          queueIndex: i,
                        );
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
