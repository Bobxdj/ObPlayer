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

  const PlayerBar({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    this.onOpenTheater,
  });

  @override
  State<PlayerBar> createState() => _PlayerBarState();
}

class _PlayerBarState extends State<PlayerBar> {
  String? _lastThumbPath;
  Uint8List? _thumbBytes;

  @override
  void didUpdateWidget(covariant PlayerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final path = widget.state.currentTrack?.path;
    if (path != _lastThumbPath) {
      _lastThumbPath = path;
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

  @override
  Widget build(BuildContext context) {
    final track = widget.state.currentTrack;
    final tk = widget.tokens;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: LiquidGlassSurface(
        tokens: tk,
        telemetry: widget.bridge.telemetry,
        borderRadius: 18,
        height: 92,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        child: Row(
        children: [
          // Left: Cover art + Title/Artist + Audio Badge
          SizedBox(
            width: 300,
            child: Row(
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: tk.bgSurface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tk.borderSubtle),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _thumbBytes != null
                      ? Image.memory(_thumbBytes!, fit: BoxFit.cover)
                      : Icon(Icons.music_note_rounded, color: tk.textSecondary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track?.title ?? 'Nothing Playing',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                          color: tk.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        track?.artist ?? 'Select a track from Library',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: tk.textSecondary),
                      ),
                      if (track != null && widget.state.sampleRate > 0) ...[
                        const SizedBox(height: 3),
                        Text(
                          '${track.format} • ${(widget.state.sampleRate / 1000).toStringAsFixed(1)} kHz'
                          '${widget.state.outputMode == 'wasapi_exclusive' ? ' • EXCLUSIVE' : ''}',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: tk.accent,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Center: Transport + 60Hz Seekbar
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.skip_previous_rounded, size: 22),
                      onPressed: () => widget.bridge.sendCommand({'cmd': 'prev'}),
                      tooltip: 'Previous',
                    ),
                    const SizedBox(width: 8),
                    SpringButton(
                      reduceMotion: tk.reduceMotion,
                      pressedScale: 0.90,
                      hoverScale: 1.07,
                      onPressed: () =>
                          widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
                      child: Container(
                        padding: const EdgeInsets.all(11),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: tk.accent,
                        ),
                        child: Icon(
                          widget.state.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 22,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.skip_next_rounded, size: 22),
                      onPressed: () => widget.bridge.sendCommand({'cmd': 'next'}),
                      tooltip: 'Next',
                    ),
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

          // Right: Mini spectrum + Sleep Timer + Volume
          SizedBox(
            width: 300,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                SizedBox(
                  width: 96,
                  child: SpectrumBar(
                    telemetry: widget.bridge.telemetry,
                    tokens: tk,
                    height: 28,
                  ),
                ),
                const SizedBox(width: 8),
                if (widget.onOpenTheater != null)
                  IconButton(
                    tooltip: 'Theater Mode',
                    icon: Icon(Icons.theater_comedy_rounded, size: 18, color: tk.textSecondary),
                    onPressed: widget.onOpenTheater,
                  ),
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
                            : tk.textSecondary,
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
                    color: widget.state.sleepTimerActive ? tk.accent : tk.textSecondary,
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
                    color: tk.textSecondary,
                  ),
                  onPressed: () => widget.bridge.sendCommand({
                    'cmd': 'set_muted',
                    'muted': !widget.state.muted,
                  }),
                ),
                SizedBox(
                  width: 100,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                    ),
                    child: Slider(
                      value: widget.state.volume.clamp(0.0, 1.0),
                      onChanged: (v) => widget.bridge.sendCommand({'cmd': 'set_volume', 'volume': v}),
                    ),
                  ),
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
