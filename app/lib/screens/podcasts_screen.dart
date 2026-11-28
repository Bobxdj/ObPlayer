import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';

class PodcastsScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;

  const PodcastsScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
  });

  @override
  State<PodcastsScreen> createState() => _PodcastsScreenState();
}

class _PodcastsScreenState extends State<PodcastsScreen> {
  List<TrackDto> _episodes = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final all = await widget.bridge.queryTracks(limit: 1000, offset: 0);
    if (mounted) {
      setState(() {
        _episodes = all
            .where((t) =>
                t.isPodcast ||
                t.genre.toLowerCase().contains('podcast') ||
                t.genre.toLowerCase().contains('audiobook') ||
                t.durationSecs >= 900)
            .toList();
      });
    }
  }

  String _fmt(double secs) {
    final s = secs.isFinite && secs > 0 ? secs.floor() : 0;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final r = s % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
    }
    return '$m:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final speeds = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5];

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Podcasts & Audiobooks',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      color: tk.textPrimary,
                    ),
                  ),
                  Text(
                    'Auto-resume & variable speed (${widget.state.playbackSpeed.toStringAsFixed(2)}x)',
                    style: TextStyle(fontSize: 12.5, color: tk.textSecondary),
                  ),
                ],
              ),
              const Spacer(),
              Wrap(
                spacing: 6,
                children: speeds
                    .map((s) => ChoiceChip(
                          label: Text('${s}x', style: const TextStyle(fontSize: 11.5)),
                          selected: (widget.state.playbackSpeed - s).abs() < 0.05,
                          onSelected: (_) => widget.bridge.sendCommand({
                            'cmd': 'set_playback_speed',
                            'speed': s,
                          }),
                        ))
                    .toList(),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: LiquidGlassSurface(
              tokens: tk,
              telemetry: widget.bridge.telemetry,
              padding: const EdgeInsets.all(14),
              child: _episodes.isEmpty
                  ? Center(
                      child: Text(
                        'No podcasts or audiobooks yet.\nTracks ≥ 15 min, genre "Podcast"/"Audiobook", or marked as Podcast appear here.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: tk.textSecondary),
                      ),
                    )
                  : ListView.builder(
                      itemCount: _episodes.length,
                      itemExtent: 64,
                      itemBuilder: (ctx, i) {
                        final ep = _episodes[i];
                        return ListTile(
                          leading: Icon(Icons.podcasts_rounded, color: tk.accent),
                          title: Text(ep.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            '${ep.artist} • ${_fmt(ep.durationSecs)}'
                            '${ep.resumeSecs > 5 ? ' • Resume at ${_fmt(ep.resumeSecs)}' : ''}',
                          ),
                          trailing: FilledButton.tonal(
                            onPressed: () async {
                              await widget.bridge.resolveAndPlay(
                                ep,
                                queue: _episodes,
                                queueIndex: i,
                              );
                              if (ep.resumeSecs > 5) {
                                Future.delayed(const Duration(milliseconds: 350), () {
                                  widget.bridge.sendCommand({
                                    'cmd': 'seek',
                                    'secs': ep.resumeSecs,
                                  });
                                });
                              }
                            },
                            child: Text(ep.resumeSecs > 5 ? 'Resume' : 'Play'),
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
