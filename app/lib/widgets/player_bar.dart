import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart' hide RepeatMode;
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import 'spring_button.dart';

/// 1:1 Figma (`3:8` Mini player) bottom playback bar (`#2C2827`, `1px` `#48403C` top border):
/// Left: 60x60 art + title/artist + favorite star;
/// Center: Shuffle/Prev/Play-Pause/Next/Repeat + format/source label + 3px pill timeline;
/// Right: 3px volume bar + Lyrics / Queue / Fullscreen buttons.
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
  bool _shuffleActive = false;
  double? _scrubRatio;
  double? _dragVolume;

  @override
  void didUpdateWidget(covariant PlayerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final path = widget.state.currentTrack?.path;
    if (path != _lastThumbPath) {
      _lastThumbPath = path;
      _starred = false;
      _scrubRatio = null;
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

  String _fmtTime(double secs) {
    final s = secs.isFinite && secs > 0 ? secs.floor() : 0;
    final m = s ~/ 60;
    final r = s % 60;
    return '$m:${r.toString().padLeft(2, '0')}';
  }

  void _cycleRepeat() {
    const modes = [RepeatMode.off, RepeatMode.all, RepeatMode.one];
    final cur = widget.state.repeatMode;
    final next = modes[(modes.indexOf(cur) + 1) % modes.length];
    widget.bridge.sendCommand({'cmd': 'set_repeat', 'mode': next});
  }

  void _toggleShuffle() {
    final queue = List<TrackDto>.from(widget.state.queue);
    final curIdx = widget.state.queueIndex ?? 0;
    if (queue.length > 2 && curIdx < queue.length - 1) {
      final before = queue.sublist(0, curIdx + 1);
      final rest = queue.sublist(curIdx + 1)..shuffle();
      widget.bridge.sendCommand({
        'cmd': 'set_queue',
        'queue': [...before, ...rest].map((t) => t.toQueuedJson()).toList(),
        'queue_index': curIdx,
      });
    }
    setState(() => _shuffleActive = !_shuffleActive);
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.state.currentTrack;
    final tk = widget.tokens;

    return Container(
      height: 92,
      decoration: const BoxDecoration(
        color: Color(0xFF2C2827),
        border: Border(top: BorderSide(color: Color(0xFF48403C), width: 1)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          // Left: 60x60 artwork + Title / Artist — Album + Favorite Star
          SizedBox(
            width: 315,
            child: Row(
              children: [
                Container(
                  width: 60,
                  height: 60,
                  decoration: BoxDecoration(
                    color: const Color(0xFF3A3432),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _thumbBytes != null
                      ? Image.memory(_thumbBytes!, fit: BoxFit.cover)
                      : const Icon(Icons.music_note_rounded, color: Color(0xFFB6A8A1)),
                ),
                const SizedBox(width: 16),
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
                          letterSpacing: -0.2,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        track != null
                            ? '${track.artist}${track.album.isNotEmpty ? ' — ${track.album}' : ''}'
                            : 'Select a track from Home or Library',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          letterSpacing: -0.2,
                          color: Color(0xFFB6A8A1),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: _starred ? 'Saved Favorite' : 'Favorite',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  icon: Icon(
                    _starred ? Icons.star_rounded : Icons.star_outline_rounded,
                    size: 20,
                    color: _starred ? const Color(0xFFFA6577) : const Color(0xFFB6A8A1),
                  ),
                  onPressed: track == null
                      ? null
                      : () {
                          final next = !_starred;
                          widget.bridge.rateTrack(track.id, next ? 5 : 0);
                          setState(() => _starred = next);
                        },
                ),
              ],
            ),
          ),

          // Center: Transport row + format tag + 3px pill timeline
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _MiniIconBtn(
                          tooltip: 'Shuffle Queue',
                          icon: Icons.shuffle_rounded,
                          size: 18,
                          color: _shuffleActive
                              ? const Color(0xFFFA6577)
                              : const Color(0xFFB6A8A1),
                          onTap: _toggleShuffle,
                        ),
                        const SizedBox(width: 24),
                        _MiniIconBtn(
                          tooltip: 'Previous',
                          icon: Icons.fast_rewind_rounded,
                          size: 23,
                          color: Colors.white,
                          onTap: () => widget.bridge.sendCommand({'cmd': 'prev'}),
                        ),
                        const SizedBox(width: 22),
                        SpringButton(
                          reduceMotion: tk.reduceMotion,
                          pressedScale: 0.88,
                          hoverScale: 1.08,
                          onPressed: () =>
                              widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Icon(
                              widget.state.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              size: 29,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const SizedBox(width: 22),
                        _MiniIconBtn(
                          tooltip: 'Next',
                          icon: Icons.fast_forward_rounded,
                          size: 23,
                          color: Colors.white,
                          onTap: () => widget.bridge.sendCommand({'cmd': 'next'}),
                        ),
                        const SizedBox(width: 24),
                        _RepeatBtn(
                          mode: widget.state.repeatMode,
                          onTap: _cycleRepeat,
                        ),
                      ],
                    ),
                    const SizedBox(height: 1),
                    Text(
                      track != null ? _formatBadge(track) : '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        letterSpacing: -0.2,
                        color: Color(0xFFB6A8A1),
                      ),
                    ),
                    const SizedBox(height: 5),
                    AnimatedBuilder(
                      animation: widget.bridge.telemetry,
                      builder: (context, _) {
                        final dur = widget.bridge.telemetry.duration > 0
                            ? widget.bridge.telemetry.duration
                            : (track?.durationSecs ?? 0.0);
                        final pos = _scrubRatio != null
                            ? _scrubRatio! * dur
                            : widget.bridge.telemetry.position;
                        final ratio = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;
                        return Row(
                          children: [
                            SizedBox(
                              width: 34,
                              child: Text(
                                _fmtTime(pos),
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 10,
                                  letterSpacing: -0.2,
                                  color: Color(0xFFB9A79E),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _SlimPillBar(
                                value: ratio,
                                height: 3,
                                trackColor: const Color(0xFF64544C),
                                fillColor: const Color(0xFFE7CABB),
                                onChanged: (r) => setState(() => _scrubRatio = r),
                                onChangeEnd: (r) {
                                  if (dur > 0) {
                                    widget.bridge.sendCommand({
                                      'cmd': 'seek',
                                      'secs': (r * dur).clamp(0.0, math.max(0.0, dur)),
                                    });
                                  }
                                  setState(() => _scrubRatio = null);
                                },
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 34,
                              child: Text(
                                _fmtTime(dur),
                                textAlign: TextAlign.left,
                                style: const TextStyle(
                                  fontSize: 10,
                                  letterSpacing: -0.2,
                                  color: Color(0xFFB9A79E),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Right: Volume speaker + 97px 3px bar + Lyrics + Queue + Fullscreen
          SizedBox(
            width: 315,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _MiniIconBtn(
                  tooltip: widget.state.muted ? 'Unmute' : 'Mute',
                  icon: widget.state.muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                  size: 21,
                  color: const Color(0xFFDED8D4),
                  onTap: () => widget.bridge.sendCommand({
                    'cmd': 'set_muted',
                    'muted': !widget.state.muted,
                  }),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 97,
                  child: _SlimPillBar(
                    value: (_dragVolume ?? widget.state.volume).clamp(0.0, 1.0),
                    height: 3,
                    trackColor: const Color(0xFF64544C),
                    fillColor: const Color(0xFFCBB2A4),
                    onChanged: (v) {
                      setState(() => _dragVolume = v);
                      widget.bridge.sendCommand({'cmd': 'set_volume', 'volume': v});
                    },
                    onChangeEnd: (_) => setState(() => _dragVolume = null),
                  ),
                ),
                const SizedBox(width: 30),
                if (widget.onOpenNowPlaying != null)
                  _MiniIconBtn(
                    tooltip: 'Lyrics & Now Playing',
                    icon: Icons.chat_bubble_outline_rounded,
                    size: 20,
                    color: const Color(0xFFDED8D4),
                    onTap: widget.onOpenNowPlaying!,
                  ),
                const SizedBox(width: 22),
                if (widget.onOpenQueue != null)
                  _MiniIconBtn(
                    tooltip: 'Queue',
                    icon: Icons.queue_music_rounded,
                    size: 22,
                    color: const Color(0xFFDED8D4),
                    onTap: widget.onOpenQueue!,
                  ),
                const SizedBox(width: 22),
                if (widget.onOpenTheater != null)
                  _MiniIconBtn(
                    tooltip: 'Fullscreen Theater (Ctrl+T)',
                    icon: Icons.open_in_full_rounded,
                    size: 20,
                    color: const Color(0xFFDED8D4),
                    onTap: widget.onOpenTheater!,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Repeat control: off (dim) -> all (accent) -> one (accent + "1" badge).
class _RepeatBtn extends StatelessWidget {
  final String mode;
  final VoidCallback onTap;

  const _RepeatBtn({required this.mode, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final active = mode != RepeatMode.off;
    return Tooltip(
      message: mode == RepeatMode.one ? 'Repeat: one track' : 'Repeat: all',
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: SizedBox(
            width: 17,
            height: 17,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(
                  Icons.repeat_rounded,
                  size: 19,
                  color: active
                      ? const Color(0xFFFA6577)
                      : const Color(0xFFB6A8A1),
                ),
                if (mode == RepeatMode.one)
                  const Positioned(
                    right: -1,
                    bottom: -1,
                    child: Text(
                      '1',
                      style: TextStyle(
                        fontSize: 8,
                        height: 1,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFFA6577),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniIconBtn extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final double size;
  final Color color;
  final VoidCallback onTap;

  const _MiniIconBtn({
    required this.tooltip,
    required this.icon,
    required this.size,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: size, color: color),
        ),
      ),
    );
  }
}

/// Crisp 3px pill progress/volume track matching Figma (`Track timeline` / `Volume track`),
/// revealing a subtle dot only on hover or drag.
class _SlimPillBar extends StatefulWidget {
  final double value;
  final double height;
  final Color trackColor;
  final Color fillColor;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  const _SlimPillBar({
    required this.value,
    required this.height,
    required this.trackColor,
    required this.fillColor,
    required this.onChanged,
    required this.onChangeEnd,
  });

  @override
  State<_SlimPillBar> createState() => _SlimPillBarState();
}

class _SlimPillBarState extends State<_SlimPillBar> {
  bool _hover = false;
  double _lastVal = 0;

  @override
  Widget build(BuildContext context) {
    final v = widget.value.clamp(0.0, 1.0);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final w = constraints.maxWidth;
          final fillW = (w * v).clamp(0.0, w);
          double ratioFor(double dx) => w > 0 ? (dx / w).clamp(0.0, 1.0) : v;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) {
              final r = ratioFor(d.localPosition.dx);
              _lastVal = r;
              widget.onChanged(r);
              widget.onChangeEnd(r);
            },
            onHorizontalDragUpdate: (d) {
              final r = ratioFor(d.localPosition.dx);
              _lastVal = r;
              widget.onChanged(r);
            },
            onHorizontalDragEnd: (_) => widget.onChangeEnd(_lastVal),
            child: SizedBox(
              height: 16,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Container(
                    width: w,
                    height: widget.height,
                    decoration: BoxDecoration(
                      color: widget.trackColor,
                      borderRadius: BorderRadius.circular(widget.height / 2),
                    ),
                  ),
                  Container(
                    width: fillW,
                    height: widget.height,
                    decoration: BoxDecoration(
                      color: widget.fillColor,
                      borderRadius: BorderRadius.circular(widget.height / 2),
                    ),
                  ),
                  if (_hover)
                    Positioned(
                      left: (fillW - 4.5).clamp(0.0, math.max(0.0, w - 9.0)),
                      child: Container(
                        width: 9,
                        height: 9,
                        decoration: const BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
