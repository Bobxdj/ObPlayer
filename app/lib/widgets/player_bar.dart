import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import 'liquid_glass_surface.dart';
import 'spectrum_bar.dart';
import 'spring_button.dart';

class PlayerBar extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final VoidCallback? onOpenTheater;
  final VoidCallback? onOpenNowPlaying;
  final VoidCallback? onOpenQueue;

  const PlayerBar({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    this.onOpenTheater,
    this.onOpenNowPlaying,
    this.onOpenQueue,
  });

  @override
  State<PlayerBar> createState() => _PlayerBarState();
}

class _PlayerBarState extends State<PlayerBar> {
  String? _lastThumbPath;
  Uint8List? _thumbBytes;
  bool _starred = false;

  @override
  void didUpdateWidget(covariant PlayerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final path = widget.state.currentTrack?.path;
    if (path != _lastThumbPath) {
      _lastThumbPath = path;
      _starred = false;
      if (path != null) {
        widget.bridge.loadThumbnail(path, maxDim: 128).then((bytes) {
          if (mounted && _lastThumbPath == path) {
            setState(() => _thumbBytes = bytes);
          }
        });
      } else {
        _thumbBytes = null;
      }
    }
  }

  String _formatBadge(TrackDto? track) {
    if (track == null) return '';
    var fmt = track.format.trim().toLowerCase();
    if (fmt.isEmpty && track.path.contains('.')) {
      fmt = track.path.split('.').last.toLowerCase();
    }
    final src = switch (track.source) {
      'hifi' => 'hifi lossless',
      'ytmusic' => 'youtube music',
      'spotify' => 'spotify',
      _ => 'local files',
    };
    return fmt.isNotEmpty ? '$fmt - $src' : src;
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.state.currentTrack;
    final tk = widget.tokens;

    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF2C2827),
        border: Border(top: BorderSide(color: Color(0xFF48403C))),
      ),
      child: LiquidGlassSurface(
        tokens: tk,
        telemetry: widget.bridge.telemetry,
        borderRadius: 0,
        height: 92,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            // Left: Cover art + Title/Artist + Favorite Star
            SizedBox(
              width: 320,
              child: Row(
                children: [
                  Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      color: const Color(0xFF3A3432),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: _thumbBytes != null
                        ? Image.memory(_thumbBytes!, fit: BoxFit.cover)
                        : const Icon(Icons.music_note_rounded, color: Color(0xFFB6A8A1)),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track?.title ?? 'Nothing Playing',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          track != null
                              ? '${track.artist}${track.album.isNotEmpty ? ' — ${track.album}' : ''}'
                              : 'Select a track from Home or Library',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, color: Color(0xFFB6A8A1)),
                        ),
                      ],
                    ),
                  ),
                  if (track != null)
                    IconButton(
                      tooltip: _starred ? 'Saved Favorite' : 'Favorite',
                      icon: Icon(
                        _starred ? Icons.star_rounded : Icons.star_outline_rounded,
                        size: 20,
                        color: _starred ? Colors.white : const Color(0xFFB6A8A1),
                      ),
                      onPressed: () {
                        final next = !_starred;
                        widget.bridge.rateTrack(track.id, next ? 5 : 0);
                        setState(() => _starred = next);
                      },
                    ),
                ],
              ),
            ),

            // Center: Transport + Format Subtitle + 60Hz Seekbar
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.fast_rewind_rounded, size: 22, color: Colors.white),
                        onPressed: () => widget.bridge.sendCommand({'cmd': 'prev'}),
                        tooltip: 'Previous',
                      ),
                      const SizedBox(width: 10),
                      SpringButton(
                        reduceMotion: tk.reduceMotion,
                        pressedScale: 0.90,
                        hoverScale: 1.07,
                        onPressed: () =>
                            widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                          child: Icon(
                            widget.state.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 28,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      IconButton(
                        icon: const Icon(Icons.fast_forward_rounded, size: 22, color: Colors.white),
                        onPressed: () => widget.bridge.sendCommand({'cmd': 'next'}),
                        tooltip: 'Next',
                      ),
                      if (track != null) ...[
                        const SizedBox(width: 14),
                        Text(
                          _formatBadge(track),
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFFB6A8A1),
                          ),
                        ),
                      ],
                    ],
                  ),
                  TelemetrySeekbar(
                    telemetry: widget.bridge.telemetry,
                    tokens: tk,
                    onSeek: (secs) => widget.bridge.sendCommand({'cmd': 'seek', 'secs': secs}),
                  ),
                ],
              ),
            ),

            // Right: Speed + Sleep + Volume + Lyrics + Queue + Fullscreen
            SizedBox(
              width: 340,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  PopupMenuButton<double>(
                    tooltip: 'Playback Speed (${widget.state.playbackSpeed.toStringAsFixed(2)}x)',
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: Text(
                        '${widget.state.playbackSpeed.toStringAsFixed(widget.state.playbackSpeed == 1.0 ? 0 : 2)}x',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: (widget.state.playbackSpeed - 1.0).abs() > 0.05
                              ? tk.accent
                              : const Color(0xFFB6A8A1),
                        ),
                      ),
                    ),
                    onSelected: (spd) => widget.bridge.sendCommand({
                      'cmd': 'set_playback_speed',
                      'speed': spd,
                    }),
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 0.75, child: Text('0.75x')),
                      PopupMenuItem(value: 1.0, child: Text('1.0x (Normal)')),
                      PopupMenuItem(value: 1.25, child: Text('1.25x')),
                      PopupMenuItem(value: 1.5, child: Text('1.5x')),
                      PopupMenuItem(value: 2.0, child: Text('2.0x')),
                      PopupMenuItem(value: 2.5, child: Text('2.5x')),
                    ],
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Sleep Timer',
                    icon: Icon(
                      Icons.bedtime_rounded,
                      size: 18,
                      color: widget.state.sleepTimerActive ? tk.accent : const Color(0xFFB6A8A1),
                    ),
                    onSelected: (val) {
                      if (val == 'off') {
                        widget.bridge.sendCommand({'cmd': 'set_sleep_timer', 'mode': {'type': 'off'}});
                      } else if (val == 'eot') {
                        widget.bridge.sendCommand({'cmd': 'set_sleep_timer', 'mode': {'type': 'end_of_track'}});
                      } else {
                        final mins = double.parse(val);
                        widget.bridge.sendCommand({
                          'cmd': 'set_sleep_timer',
                          'mode': {'type': 'duration', 'remaining_secs': mins * 60.0},
                        });
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'off', child: Text('Sleep Timer: Off')),
                      PopupMenuItem(value: '15', child: Text('15 minutes')),
                      PopupMenuItem(value: '30', child: Text('30 minutes')),
                      PopupMenuItem(value: '60', child: Text('60 minutes')),
                      PopupMenuItem(value: 'eot', child: Text('End of current track')),
                    ],
                  ),
                  IconButton(
                    icon: Icon(
                      widget.state.muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                      size: 19,
                      color: const Color(0xFFDED8D4),
                    ),
                    onPressed: () => widget.bridge.sendCommand({
                      'cmd': 'set_muted',
                      'muted': !widget.state.muted,
                    }),
                  ),
                  SizedBox(
                    width: 88,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 3,
                        activeTrackColor: const Color(0xFFCBB2A4),
                        inactiveTrackColor: const Color(0xFF64544C),
                        thumbColor: Colors.white,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4.5),
                      ),
                      child: Slider(
                        value: widget.state.volume.clamp(0.0, 1.0),
                        onChanged: (v) =>
                            widget.bridge.sendCommand({'cmd': 'set_volume', 'volume': v}),
                      ),
                    ),
                  ),
                  if (widget.onOpenNowPlaying != null)
                    IconButton(
                      tooltip: 'Lyrics & Now Playing',
                      icon: const Icon(Icons.chat_bubble_outline_rounded,
                          size: 18, color: Color(0xFFDED8D4)),
                      onPressed: widget.onOpenNowPlaying,
                    ),
                  if (widget.onOpenQueue != null)
                    IconButton(
                      tooltip: 'Queue',
                      icon: const Icon(Icons.queue_music_rounded,
                          size: 20, color: Color(0xFFDED8D4)),
                      onPressed: widget.onOpenQueue,
                    ),
                  if (widget.onOpenTheater != null)
                    IconButton(
                      tooltip: 'Fullscreen Theater (Ctrl+T)',
                      icon: const Icon(Icons.open_in_full_rounded,
                          size: 18, color: Color(0xFFDED8D4)),
                      onPressed: widget.onOpenTheater,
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
