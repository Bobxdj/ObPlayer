import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/milkdrop_visualizer.dart';
import '../widgets/spectrum_bar.dart';
import '../widgets/spring_button.dart';

/// Fullscreen Apple Music-inspired Theater Mode built from the Figma `2:2` design:
/// animated cover / Spotify Canvas ambient backdrop, crisp 1:1 animated cover card,
/// full transport + volume controls, and word-by-word synced lyrics on the right.
class TheaterScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final MediaVisualSettingsDto visualSettings;
  final ValueChanged<MediaVisualSettingsDto> onVisualSettingsChanged;
  final VoidCallback onExit;

  const TheaterScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    required this.visualSettings,
    required this.onVisualSettingsChanged,
    required this.onExit,
  });

  @override
  State<TheaterScreen> createState() => _TheaterScreenState();
}

class _TheaterScreenState extends State<TheaterScreen> {
  String? _loadedKey;
  LyricsDocument? _lyrics;
  ResolvedArtworkDto _artwork = const ResolvedArtworkDto();
  Uint8List? _staticCover;
  Uint8List? _animFrame;
  bool _loadingMeta = false;
  Timer? _animTimer;
  final ScrollController _lyricsScroll = ScrollController();
  int _lastActiveLine = -1;

  bool _starred = false;
  bool _shuffleActive = false;
  bool _repeatActive = false;
  bool _showLyrics = true;
  bool _showQueue = false;
  double? _scrubSecs;
  double? _dragVolume;

  @override
  void initState() {
    super.initState();
    _loadForTrack();
    _startAnimPoller();
  }

  @override
  void didUpdateWidget(covariant TheaterScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.currentTrack?.path != _loadedKey) {
      _starred = false;
      _scrubSecs = null;
      _loadForTrack();
    }
    if (widget.visualSettings.lowGpuMode != oldWidget.visualSettings.lowGpuMode) {
      _startAnimPoller();
    }
    if (widget.visualSettings.artworkPriority != oldWidget.visualSettings.artworkPriority) {
      _loadForTrack();
    }
  }

  void _startAnimPoller() {
    _animTimer?.cancel();
    if (widget.visualSettings.lowGpuMode || widget.tokens.reduceEffects) {
      _animFrame = null;
      return;
    }
    _animTimer = Timer.periodic(const Duration(milliseconds: 42), (_) {
      if (!mounted || widget.visualSettings.lowGpuMode) return;
      final bytes = widget.bridge.pollAnimatedCoverFrame();
      if (bytes != null && mounted) {
        setState(() => _animFrame = bytes);
      }
    });
  }

  Future<void> _loadForTrack() async {
    final track = widget.state.currentTrack;
    if (track == null) return;
    _loadedKey = track.path;
    _lastActiveLine = -1;
    setState(() {
      _loadingMeta = true;
      _animFrame = null;
    });

    final thumbFuture = widget.bridge.loadThumbnail(track.path, maxDim: 512);
    final lyricsFuture = widget.bridge.fetchLyrics(track);
    final artFuture = widget.bridge.resolveArtwork(track);

    final thumb = await thumbFuture;
    final lyrics = await lyricsFuture;
    final art = await artFuture;
    if (!mounted || _loadedKey != track.path) return;
    setState(() {
      _staticCover = thumb;
      _lyrics = lyrics;
      _artwork = art;
      _loadingMeta = false;
    });
  }

  @override
  void dispose() {
    _animTimer?.cancel();
    _lyricsScroll.dispose();
    super.dispose();
  }

  String _formatTime(double secs) {
    final total = math.max(0, secs.round());
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _sourceLabel(TrackDto? track) {
    if (track == null) return 'ObPlayer';
    final src = switch (track.source) {
      'hifi' => 'HiFi Lossless',
      'ytmusic' => 'YouTube Music',
      'spotify' => 'Spotify',
      _ => 'Local Files',
    };
    var fmt = track.format.trim().toUpperCase();
    if (fmt.isEmpty && track.path.contains('.')) {
      fmt = track.path.split('.').last.toUpperCase();
    }
    if (fmt.isEmpty) fmt = 'AUDIO';
    return '$fmt - $src';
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

  Future<void> _openQuickSettingsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final vs = widget.visualSettings;
          return AlertDialog(
            title: const Text('Fullscreen Display'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Lyrics Alignment',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'left', label: Text('Left')),
                      ButtonSegment(value: 'center', label: Text('Center')),
                      ButtonSegment(value: 'right', label: Text('Right')),
                    ],
                    selected: {vs.lyricsAlignment},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(lyricsAlignment: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 12),
                  const Text('Animated Cover Source',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'apple_music_first', label: Text('Apple Animated')),
                      ButtonSegment(value: 'spotify_canvas_first', label: Text('Spotify Canvas')),
                    ],
                    selected: {vs.artworkPriority},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(artworkPriority: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 12),
                  const Text('Visualizer Overlay',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'off', label: Text('Off')),
                      ButtonSegment(value: 'spectrum', label: Text('Spectrum')),
                      ButtonSegment(value: 'milkdrop', label: Text('MilkDrop')),
                    ],
                    selected: {vs.theaterVisualizer},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(theaterVisualizer: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text('Offset ${vs.lyricsOffsetMs}ms', style: const TextStyle(fontSize: 12)),
                      Expanded(
                        child: Slider(
                          min: -1500,
                          max: 1500,
                          divisions: 60,
                          value: vs.lyricsOffsetMs.toDouble().clamp(-1500, 1500),
                          onChanged: (v) {
                            widget.onVisualSettingsChanged(vs.copyWith(lyricsOffsetMs: v.round()));
                            setLocal(() {});
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  _loadForTrack();
                },
                child: const Text('Reload Lyrics & Art'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Done'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _openAudioDeviceDialog() async {
    final devices = widget.bridge.listDevices();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Audio Output'),
        content: SizedBox(
          width: 360,
          child: devices.isEmpty
              ? const Text('Using default Windows audio output.')
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: devices
                      .map(
                        (d) => ListTile(
                          dense: true,
                          leading: Icon(
                            d.name == widget.state.selectedDevice ||
                                    (widget.state.selectedDevice == null && d.isDefault)
                                ? Icons.check_circle_rounded
                                : Icons.speaker_rounded,
                            color: widget.tokens.accent,
                          ),
                          title: Text(d.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: d.isDefault ? const Text('System Default') : null,
                          onTap: () {
                            widget.bridge.sendCommand({
                              'cmd': 'set_output_device',
                              'device': d.name,
                            });
                            Navigator.pop(ctx);
                          },
                        ),
                      )
                      .toList(),
                ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final track = widget.state.currentTrack;
    final vs = widget.visualSettings;
    final lowGpu = vs.lowGpuMode || tk.reduceEffects;

    final accentWarm = Color.lerp(const Color(0xFF6D3C2D), tk.accent, 0.35)!;
    final topWarm = Color.lerp(const Color(0xFF422E29), tk.accent, 0.18)!;

    return Scaffold(
      backgroundColor: const Color(0xFF2E2321),
      body: Stack(
        children: [
          // 1. Animated Cover / Spotify Canvas Blurred Ambient Background
          Positioned.fill(
            child: RepaintBoundary(
              child: Transform.scale(
                scale: 1.15,
                child: lowGpu
                    ? _buildCoverMedia(filterQuality: FilterQuality.low)
                    : ImageFiltered(
                        imageFilter: ImageFilter.blur(sigmaX: 54, sigmaY: 54),
                        child: _buildCoverMedia(filterQuality: FilterQuality.low),
                      ),
              ),
            ),
          ),

          // 2. Warm Atmospheric Overlay matching Figma gradient stops
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: const Alignment(-0.85, -0.75),
                  end: const Alignment(0.85, 0.85),
                  stops: const [0.11, 0.54, 0.89],
                  colors: [
                    topWarm.withValues(alpha: 0.72),
                    accentWarm.withValues(alpha: 0.64),
                    const Color(0xFF241D1C).withValues(alpha: 0.90),
                  ],
                ),
              ),
            ),
          ),

          // 3. Optional MilkDrop Visualizer overlay
          if (!lowGpu && vs.theaterVisualizer == 'milkdrop')
            Positioned.fill(
              child: IgnorePointer(
                child: MilkDropVisualizer(
                  telemetry: widget.bridge.telemetry,
                  tokens: tk,
                ),
              ),
            ),

          // 4. Foreground Content
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final w = constraints.maxWidth;
                final h = constraints.maxHeight;
                final compact = w < 1040 || h < 680;
                final hPad = (w * 0.055).clamp(24.0, 92.0);
                final colGap = (w * 0.055).clamp(24.0, 110.0);

                return Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 22, hPad, 24),
                  child: Column(
                    children: [
                      _buildTopBar(track),
                      SizedBox(height: compact ? 16 : 28),
                      Expanded(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: vs.lyricsAlignment == 'left'
                              ? [
                                  Expanded(child: _buildRightStageColumn(tk, vs, h)),
                                  SizedBox(width: colGap),
                                  SizedBox(
                                    width: (w * 0.34).clamp(310.0, 480.0),
                                    child: _buildLeftPlayerColumn(tk, track, lowGpu, vs, h),
                                  ),
                                ]
                              : [
                                  SizedBox(
                                    width: (w * 0.34).clamp(310.0, 480.0),
                                    child: _buildLeftPlayerColumn(tk, track, lowGpu, vs, h),
                                  ),
                                  SizedBox(width: colGap),
                                  Expanded(child: _buildRightStageColumn(tk, vs, h)),
                                ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRightStageColumn(ObTokens tk, MediaVisualSettingsDto vs, double h) {
    final textAlign = vs.lyricsAlignment == 'center' ? TextAlign.center : TextAlign.left;
    return Column(
      children: [
        Expanded(
          child: _showQueue
              ? _buildQueueOverlay(tk)
              : (_showLyrics
                  ? _buildTheaterLyrics(tk, textAlign, h)
                  : Center(
                      child: Text(
                        'Lyrics hidden',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.45),
                          fontSize: 16,
                        ),
                      ),
                    )),
        ),
        const SizedBox(height: 12),
        _buildBottomRightControls(tk),
      ],
    );
  }

  Widget _buildTopBar(TrackDto? track) {
    return SizedBox(
      height: 50,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Collapse Fullscreen',
            icon: Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 28,
              color: Colors.white.withValues(alpha: 0.85),
            ),
            onPressed: widget.onExit,
          ),
          const Spacer(),
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                'PLAYING FROM YOUR COLLECTION',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.0,
                  color: const Color(0xFFC8B0A3).withValues(alpha: 0.92),
                ),
              ),
              const SizedBox(height: 3),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Text(
                  (track?.album.isNotEmpty ?? false) ? track!.album : 'Now Playing',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.25,
                    color: Color(0xFFF4E8E0),
                  ),
                ),
              ),
            ],
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Fullscreen & Lyric Settings',
            icon: Icon(
              Icons.tune_rounded,
              size: 20,
              color: Colors.white.withValues(alpha: 0.80),
            ),
            onPressed: _openQuickSettingsDialog,
          ),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Exit Fullscreen',
            icon: Icon(
              Icons.close_fullscreen_rounded,
              size: 22,
              color: Colors.white.withValues(alpha: 0.88),
            ),
            onPressed: widget.onExit,
          ),
        ],
      ),
    );
  }

  Widget _buildLeftPlayerColumn(
    ObTokens tk,
    TrackDto? track,
    bool lowGpu,
    MediaVisualSettingsDto vs,
    double viewportHeight,
  ) {
    final maxArtSize = (viewportHeight - 415).clamp(170.0, 440.0);
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxArtSize, maxHeight: maxArtSize),
            child: AspectRatio(
              aspectRatio: 1,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.34),
                      blurRadius: 36,
                      offset: const Offset(0, 18),
                    ),
                  ],
                ),
                clipBehavior: Clip.antiAlias,
                child: _buildCoverMedia(filterQuality: FilterQuality.medium),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Title / Artist / Album + Star / More pills
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track?.title ?? 'Nothing Playing',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 27,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.25,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    track?.artist ?? 'Select a track',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w400,
                      letterSpacing: -0.25,
                      color: Color(0xFFDCC0B0),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    track != null
                        ? '${track.album}${track.year != null ? '  •  ${track.year}' : ''}'
                        : '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      letterSpacing: -0.2,
                      color: Color(0xFFCBAE9E),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            _frostedCircleButton(
              tooltip: _starred ? 'Saved Favorite' : 'Favorite Track',
              icon: _starred ? Icons.star_rounded : Icons.star_outline_rounded,
              iconColor: _starred ? Colors.white : const Color(0xFFF4E8E0),
              onTap: track == null
                  ? null
                  : () {
                      final next = !_starred;
                      widget.bridge.rateTrack(track.id, next ? 5 : 0);
                      setState(() => _starred = next);
                    },
            ),
            const SizedBox(width: 12),
            _frostedCircleButton(
              tooltip: 'Display Options',
              icon: Icons.more_horiz_rounded,
              iconColor: Colors.white,
              onTap: _openQuickSettingsDialog,
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 60Hz Timeline Seekbar + Elapsed / Format / Duration
        AnimatedBuilder(
          animation: widget.bridge.telemetry,
          builder: (context, _) {
            final dur = widget.bridge.telemetry.duration > 0
                ? widget.bridge.telemetry.duration
                : (track?.durationSecs ?? 1.0);
            final pos = (_scrubSecs ?? widget.bridge.telemetry.position).clamp(0.0, dur);
            return Column(
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 5,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    activeTrackColor: const Color(0xFFE6D4CA),
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.19),
                    thumbColor: const Color(0xFFF7EEE8),
                  ),
                  child: Slider(
                    min: 0.0,
                    max: math.max(1.0, dur),
                    value: pos,
                    onChanged: (v) => setState(() => _scrubSecs = v),
                    onChangeEnd: (v) {
                      widget.bridge.sendCommand({'cmd': 'seek', 'secs': v});
                      setState(() => _scrubSecs = null);
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _formatTime(pos),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: Color(0xFFD7BAAB),
                        ),
                      ),
                      Text(
                        _sourceLabel(track),
                        style: TextStyle(
                          fontSize: 13,
                          color: const Color(0xFFCBAE9E).withValues(alpha: 0.62),
                          letterSpacing: -0.2,
                        ),
                      ),
                      Text(
                        _formatTime(dur),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: Color(0xFFD7BAAB),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 6),

        // Transport Controls Row: Shuffle, Prev, Play/Pause, Next, Repeat
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _transportPillButton(
              icon: Icons.shuffle_rounded,
              size: 22,
              active: _shuffleActive,
              tooltip: 'Shuffle Queue',
              onTap: _toggleShuffle,
            ),
            IconButton(
              tooltip: 'Previous',
              icon: const Icon(Icons.fast_rewind_rounded, size: 30, color: Colors.white),
              onPressed: () => widget.bridge.sendCommand({'cmd': 'prev'}),
            ),
            SpringButton(
              reduceMotion: tk.reduceMotion,
              pressedScale: 0.88,
              hoverScale: 1.08,
              onPressed: () => widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  widget.state.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  size: 40,
                  color: Colors.white,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Next',
              icon: const Icon(Icons.fast_forward_rounded, size: 30, color: Colors.white),
              onPressed: () => widget.bridge.sendCommand({'cmd': 'next'}),
            ),
            _transportPillButton(
              icon: Icons.repeat_rounded,
              size: 22,
              active: _repeatActive,
              tooltip: 'Repeat',
              onTap: () => setState(() => _repeatActive = !_repeatActive),
            ),
          ],
        ),
        const SizedBox(height: 6),

        // Volume Bar
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Row(
            children: [
              Icon(
                Icons.volume_down_rounded,
                size: 19,
                color: Colors.white.withValues(alpha: 0.72),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 4,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4.5),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                    activeTrackColor: const Color(0xFFE3CCC0),
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.19),
                    thumbColor: Colors.white,
                  ),
                  child: Slider(
                    min: 0.0,
                    max: 1.0,
                    value: (_dragVolume ?? widget.state.volume).clamp(0.0, 1.0),
                    onChanged: (v) {
                      setState(() => _dragVolume = v);
                      widget.bridge.sendCommand({'cmd': 'set_volume', 'volume': v});
                    },
                    onChangeEnd: (_) => setState(() => _dragVolume = null),
                  ),
                ),
              ),
              Icon(
                Icons.volume_up_rounded,
                size: 20,
                color: Colors.white.withValues(alpha: 0.78),
              ),
            ],
          ),
        ),

        if (!lowGpu && vs.theaterVisualizer == 'spectrum') ...[
          const SizedBox(height: 8),
          SpectrumBar(telemetry: widget.bridge.telemetry, tokens: tk, height: 28),
        ],
      ],
    );
  }

  Widget _frostedCircleButton({
    required String tooltip,
    required IconData icon,
    required Color iconColor,
    required VoidCallback? onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.12),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Icon(icon, size: 19, color: iconColor),
          ),
        ),
      ),
    );
  }

  Widget _transportPillButton({
    required IconData icon,
    required double size,
    required bool active,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? Colors.white.withValues(alpha: 0.16) : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 38,
            height: 38,
            child: Icon(
              icon,
              size: size,
              color: active ? Colors.white : Colors.white.withValues(alpha: 0.72),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomRightControls(ObTokens tk) {
    return SizedBox(
      height: 38,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Audio Output Device',
            icon: Icon(
              Icons.speaker_group_rounded,
              size: 21,
              color: Colors.white.withValues(alpha: 0.78),
            ),
            onPressed: _openAudioDeviceDialog,
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Lyric Offset & Source Settings',
            icon: Icon(
              Icons.translate_rounded,
              size: 18,
              color: Colors.white.withValues(alpha: 0.72),
            ),
            onPressed: _openQuickSettingsDialog,
          ),
          const SizedBox(width: 14),
          _transportPillButton(
            icon: Icons.chat_bubble_rounded,
            size: 18,
            active: _showLyrics && !_showQueue,
            tooltip: 'Toggle Lyrics',
            onTap: () => setState(() {
              _showQueue = false;
              _showLyrics = !_showLyrics;
            }),
          ),
          const SizedBox(width: 14),
          _transportPillButton(
            icon: Icons.queue_music_rounded,
            size: 21,
            active: _showQueue,
            tooltip: 'Up Next Queue',
            onTap: () => setState(() => _showQueue = !_showQueue),
          ),
        ],
      ),
    );
  }

  Widget _buildQueueOverlay(ObTokens tk) {
    final queue = widget.state.queue;
    final curIdx = widget.state.queueIndex ?? -1;
    if (queue.isEmpty) {
      return Center(
        child: Text(
          'Queue is empty',
          style: TextStyle(color: Colors.white.withValues(alpha: 0.65), fontSize: 18),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 16),
      itemCount: queue.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, i) {
        final t = queue[i];
        final isCur = i == curIdx;
        return Material(
          color: isCur ? Colors.white.withValues(alpha: 0.14) : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            onTap: () => widget.bridge.sendCommand({
              'cmd': 'set_queue',
              'queue': queue.map((x) => x.toQueuedJson()).toList(),
              'queue_index': i,
            }),
            leading: Icon(
              isCur ? Icons.graphic_eq_rounded : Icons.music_note_rounded,
              color: isCur ? Colors.white : Colors.white60,
            ),
            title: Text(
              t.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white,
                fontWeight: isCur ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
            subtitle: Text(
              '${t.artist} • ${t.album}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Color(0xFFCBAE9E), fontSize: 12),
            ),
            trailing: Text(
              _formatTime(t.durationSecs),
              style: const TextStyle(color: Color(0xFFD7BAAB), fontSize: 12),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCoverMedia({required FilterQuality filterQuality}) {
    if (_animFrame != null && !widget.visualSettings.lowGpuMode) {
      return Image.memory(
        _animFrame!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
        filterQuality: filterQuality,
      );
    }
    if (_staticCover != null) {
      return Image.memory(
        _staticCover!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        filterQuality: filterQuality,
      );
    }
    if (_artwork.staticCoverUrl != null) {
      return Image.network(
        _artwork.staticCoverUrl!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        filterQuality: filterQuality,
        errorBuilder: (_, _, _) => Container(color: const Color(0xFF2B201E)),
      );
    }
    return Container(
      color: const Color(0xFF2B201E),
      child: const Center(
        child: Icon(Icons.album_rounded, size: 96, color: Colors.white38),
      ),
    );
  }

  Widget _buildTheaterLyrics(ObTokens tk, TextAlign textAlign, double viewportHeight) {
    if (_loadingMeta) {
      return const Center(child: CircularProgressIndicator(color: Colors.white70));
    }
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) {
      return Center(
        child: Text(
          'No synced lyrics found for "${widget.state.currentTrack?.title ?? ''}"',
          textAlign: textAlign,
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w600,
            color: const Color(0xFFCBAE9E).withValues(alpha: 0.78),
          ),
        ),
      );
    }

    final activeFont = (viewportHeight * 0.044).clamp(28.0, 46.0);
    final inactiveFont = (viewportHeight * 0.038).clamp(24.0, 40.0);

    return ShaderMask(
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, 0.08, 0.90, 1.0],
        colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
      ).createShader(bounds),
      blendMode: BlendMode.dstIn,
      child: AnimatedBuilder(
        animation: widget.bridge.telemetry,
        builder: (context, _) {
          final posMs = (widget.bridge.telemetry.position * 1000.0).round() +
              widget.visualSettings.lyricsOffsetMs;
          int activeIdx = -1;
          if (doc.isLineSynced) {
            for (int i = 0; i < doc.lines.length; i++) {
              if (posMs >= doc.lines[i].startMs && posMs < doc.lines[i].endMs) {
                activeIdx = i;
                break;
              }
            }
            if (activeIdx == -1 && doc.lines.isNotEmpty && posMs >= doc.lines.last.startMs) {
              activeIdx = doc.lines.length - 1;
            }
          }
          if (activeIdx >= 0 && activeIdx != _lastActiveLine && _lyricsScroll.hasClients) {
            _lastActiveLine = activeIdx;
            final target = (activeIdx * 98.0 - viewportHeight * 0.25)
                .clamp(0.0, _lyricsScroll.position.maxScrollExtent);
            _lyricsScroll.animateTo(
              target,
              duration: tk.reduceMotion ? Duration.zero : const Duration(milliseconds: 380),
              curve: ObTokens.smoothCurve,
            );
          }

          final wrapAlign = switch (textAlign) {
            TextAlign.center => WrapAlignment.center,
            TextAlign.right => WrapAlignment.end,
            _ => WrapAlignment.start,
          };

          return ListView.builder(
            controller: _lyricsScroll,
            padding: const EdgeInsets.symmetric(vertical: 56),
            itemCount: doc.lines.length,
            itemBuilder: (context, i) {
              final line = doc.lines[i];
              final isActive = i == activeIdx;
              final distance = activeIdx >= 0 ? (i - activeIdx).abs() : 1;
              final warmMuted = distance <= 1
                  ? const Color(0xFFCFB0A0).withValues(alpha: 0.78)
                  : const Color(0xFFC5A597).withValues(alpha: 0.56);

              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  if (doc.isLineSynced) {
                    widget.bridge.sendCommand({
                      'cmd': 'seek',
                      'secs': (line.startMs / 1000.0).clamp(0.0, 99999.0),
                    });
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
                  child: line.words.isNotEmpty && isActive
                      ? Wrap(
                          alignment: wrapAlign,
                          spacing: 10,
                          runSpacing: 4,
                          children: line.words.map((w) {
                            final lit = posMs >= w.startMs;
                            return Text(
                              w.text,
                              style: TextStyle(
                                fontSize: activeFont,
                                height: 1.18,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -1.1,
                                color: lit ? Colors.white : const Color(0xFFBFA092),
                              ),
                            );
                          }).toList(),
                        )
                      : AnimatedDefaultTextStyle(
                          duration: const Duration(milliseconds: 220),
                          style: TextStyle(
                            fontSize: isActive ? activeFont : inactiveFont,
                            height: 1.18,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -1.0,
                            color: isActive ? Colors.white : warmMuted,
                          ),
                          child: Text(line.text, textAlign: textAlign),
                        ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
