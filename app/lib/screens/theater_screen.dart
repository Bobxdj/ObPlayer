import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/accent_extractor.dart';
import '../theme/ob_tokens.dart';
import '../widgets/milkdrop_visualizer.dart';
import '../widgets/spring_button.dart';

/// 1:1 Apple Music / BetterLyrics-inspired Fullscreen "Now Playing + Lyrics" view.
/// Supports:
/// - State 1 (Idle after ~3s): clean full-height left cover feathered right, bottom-left title/artist/6px progress,
///   right-side centered active lyric @45% height with distance blur/scale, progressive 5-layer edge blur,
///   continuous 60fps left-to-right word sweep fill, 3-dot instrumental gap indicator, and hidden cursor.
/// - State 2 (Active on mousemove): floating top-left 6-button pill, bottom-left transport + volume,
///   and bottom-right Lyrics/Queue toggle pill.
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

class _TheaterScreenState extends State<TheaterScreen> with TickerProviderStateMixin {
  String? _loadedKey;
  LyricsDocument? _lyrics;
  ResolvedArtworkDto _artwork = const ResolvedArtworkDto();
  Uint8List? _staticCover;
  /// Latest animated-cover frame. A notifier (not setState) so a new video
  /// frame repaints only the cover subtree, never the whole screen.
  final ValueNotifier<ui.Image?> _animImage = ValueNotifier<ui.Image?>(null);
  /// True while the static cover should still be painted underneath the
  /// video fade-in. Flipped off once the first video frame is visible.
  final ValueNotifier<bool> _showStaticCover = ValueNotifier<bool>(true);
  Timer? _staticFadeTimer;
  bool _decodingFrame = false;
  bool _loadingMeta = false;
  Ticker? _animTicker;
  Timer? _idleTimer;

  bool _uiVisible = true;
  bool _hoveringControls = false;
  bool _liked = false;
  bool _shuffleActive = false;
  bool _showQueue = false;
  double? _scrubRatio;
  double? _dragVolume;

  List<Color> _bgPalette = const [
    Color(0xFF5D1709),
    Color(0xFF9C2C0C),
    Color(0xFF1E0B07),
  ];

  final ScrollController _lyricsScroll = ScrollController();
  final List<GlobalKey> _lineKeys = [];
  /// Active lyric index. The line list rebuilds only when this changes.
  final ValueNotifier<int> _activeLine = ValueNotifier<int>(-1);
  /// Instrumental gap marker: -2 none, -1 before the first line, i >= 0 gap
  /// after line i. Drives the breathing-dots indicator.
  final ValueNotifier<int> _gapLine = ValueNotifier<int>(-2);
  late final Listenable _lyricsRevision = Listenable.merge([_activeLine, _gapLine]);
  List<List<LyricWord>> _wordsCache = const [];
  final FocusNode _focusNode = FocusNode();
  late final AnimationController _ambientDriftCtrl;

  @override
  void initState() {
    super.initState();
    _ambientDriftCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 14),
    )..repeat(reverse: true);
    _loadForTrack();
    _startAnimPoller();
    _scheduleIdleHide();
    widget.bridge.telemetry.addListener(_onTelemetryTick);
  }

  @override
  void didUpdateWidget(covariant TheaterScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.currentTrack?.path != _loadedKey) {
      _liked = false;
      _scrubRatio = null;
      _loadForTrack(resetVisual: true);
    }
    if (widget.visualSettings.lowGpuMode != oldWidget.visualSettings.lowGpuMode) {
      _startAnimPoller();
    }
    if (widget.visualSettings.artworkPriority != oldWidget.visualSettings.artworkPriority ||
        widget.visualSettings.coverQuality != oldWidget.visualSettings.coverQuality) {
      _loadForTrack(resetVisual: false);
    }
  }

  int _staticMaxDimForQuality(String quality) => switch (quality) {
        'low' => 1024,
        'high' => 2400,
        _ => 2048,
      };

  void _onPointerActivity() {
    if (!_uiVisible) {
      setState(() => _uiVisible = true);
    }
    _scheduleIdleHide();
  }

  void _scheduleIdleHide() {
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _hoveringControls) return;
      setState(() => _uiVisible = false);
    });
  }

  void _setControlHover(bool hovering) {
    _hoveringControls = hovering;
    if (hovering) {
      _idleTimer?.cancel();
      if (!_uiVisible) setState(() => _uiVisible = true);
    } else {
      _scheduleIdleHide();
    }
  }

  void _startAnimPoller() {
    _animTicker?.dispose();
    _animTicker = null;
    if (widget.visualSettings.lowGpuMode || widget.tokens.reduceEffects) {
      _clearAnimImage();
      return;
    }
    // Vsync-aligned: poll once per compositor frame instead of a 38ms timer.
    // Rust returns null when no new decoded frame is pending, so idle vsyncs
    // cost one cheap FFI call and never rebuild.
    _animTicker = createTicker((_) {
      if (!mounted || widget.visualSettings.lowGpuMode) return;
      if (_decodingFrame) return;
      final bytes = widget.bridge.pollAnimatedCoverFrame();
      if (bytes == null) return;
      _decodingFrame = true;
      ui.decodeImageFromList(bytes, (image) {
        _decodingFrame = false;
        if (!mounted || widget.visualSettings.lowGpuMode) {
          image.dispose();
          return;
        }
        _setAnimImage(image);
      });
    })..start();
  }

  /// Swaps in a decoded frame and disposes the previous one after the next
  /// frame so the last painted frame is never freed while still on screen.
  void _setAnimImage(ui.Image image) {
    final prev = _animImage.value;
    _animImage.value = image;
    if (prev == null) {
      // Keep the static cover under the fade-in, then stop painting it
      // entirely so a playing video never draws two full-size layers.
      _staticFadeTimer?.cancel();
      _staticFadeTimer = Timer(const Duration(milliseconds: 600), () {
        if (mounted) _showStaticCover.value = false;
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => prev.dispose());
    }
  }

  void _clearAnimImage() {
    _staticFadeTimer?.cancel();
    _showStaticCover.value = true;
    final prev = _animImage.value;
    _animImage.value = null;
    if (prev != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => prev.dispose());
    }
  }

  Future<void> _loadForTrack({bool resetVisual = true}) async {
    final track = widget.state.currentTrack;
    if (track == null) return;
    _loadedKey = track.path;
    final maxDim = _staticMaxDimForQuality(widget.visualSettings.coverQuality);
    if (resetVisual) {
      _activeLine.value = -1;
      _gapLine.value = -2;
      _clearAnimImage();
      setState(() {
        _loadingMeta = true;
      });
    }

    final thumbFuture = widget.bridge.loadThumbnail(track.path, maxDim: maxDim);
    final lyricsFuture = resetVisual ? widget.bridge.fetchLyrics(track) : Future.value(_lyrics);
    final artFuture = widget.bridge.resolveArtwork(track);

    final thumb = await thumbFuture;
    if (thumb != null) {
      final pal = await extractAmbientPalette(thumb);
      if (mounted && _loadedKey == track.path) {
        setState(() => _bgPalette = pal);
      }
    }

    final lyrics = await lyricsFuture;
    final art = await artFuture;
    if (!mounted || _loadedKey != track.path) return;

    if (resetVisual) {
      _lineKeys
        ..clear()
        ..addAll(List.generate(lyrics?.lines.length ?? 0, (_) => GlobalKey()));
    }

    setState(() {
      _staticCover = thumb;
      _lyrics = lyrics;
      _wordsCache = lyrics?.lines.map(_effectiveWords).toList() ?? const [];
      _artwork = art;
      _loadingMeta = false;
    });

    // Warm up next track's artwork/lyrics cache quietly in background
    final queue = widget.state.queue;
    final nextIdx = (widget.state.queueIndex ?? -1) + 1;
    if (nextIdx >= 0 && nextIdx < queue.length) {
      unawaited(widget.bridge.loadThumbnail(queue[nextIdx].path, maxDim: maxDim));
    }
  }

  @override
  void dispose() {
    widget.bridge.telemetry.removeListener(_onTelemetryTick);
    _animTicker?.dispose();
    _idleTimer?.cancel();
    _ambientDriftCtrl.dispose();
    _staticFadeTimer?.cancel();
    _showStaticCover.dispose();
    _activeLine.dispose();
    _gapLine.dispose();
    _animImage.value?.dispose();
    _animImage.dispose();
    _lyricsScroll.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  String _formatTime(double secs) {
    final total = math.max(0, secs.isFinite ? secs.floor() : 0);
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  void _seekRelative(double deltaSecs) {
    final cur = widget.bridge.telemetry.position;
    final dur = widget.bridge.telemetry.duration > 0
        ? widget.bridge.telemetry.duration
        : (widget.state.currentTrack?.durationSecs ?? 0.0);
    widget.bridge.sendCommand({
      'cmd': 'seek',
      'secs': (cur + deltaSecs).clamp(0.0, math.max(0.0, dur)),
    });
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

  List<LyricWord> _effectiveWords(LyricLine line) {
    if (line.words.isNotEmpty) return line.words;
    final parts = line.text.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) return const [];
    final totalChars = parts.fold<int>(0, (sum, w) => sum + w.length).clamp(1, 10000);
    final spanMs = math.max(200, line.endMs - line.startMs);
    var cursor = line.startMs.toDouble();
    final out = <LyricWord>[];
    for (int i = 0; i < parts.length; i++) {
      final frac = parts[i].length / totalChars;
      final dur = spanMs * frac;
      final start = cursor.round();
      final end = (i == parts.length - 1) ? line.endMs : (cursor + dur).round();
      out.add(LyricWord(startMs: start, endMs: math.max(start + 1, end), text: parts[i]));
      cursor += dur;
    }
    return out;
  }

  Future<void> _openQuickSettingsDialog() async {
    _setControlHover(true);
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
                  const Text('Cover Quality',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'low', label: Text('Low')),
                      ButtonSegment(value: 'medium', label: Text('Medium')),
                      ButtonSegment(value: 'high', label: Text('High')),
                    ],
                    selected: {vs.coverQuality},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(coverQuality: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Higher quality looks sharper but uses more GPU/CPU.',
                    style: TextStyle(fontSize: 11, color: Colors.white60),
                  ),
                  const SizedBox(height: 12),
                  const Text('Visualizer Overlay',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'off', label: Text('Off')),
                      ButtonSegment(value: 'milkdrop', label: Text('MilkDrop')),
                    ],
                    selected: {vs.theaterVisualizer == 'milkdrop' ? 'milkdrop' : 'off'},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(theaterVisualizer: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text('Lyric Offset ${vs.lyricsOffsetMs}ms',
                          style: const TextStyle(fontSize: 12)),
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
    _setControlHover(false);
  }

  Future<void> _openAudioDeviceDialog() async {
    _setControlHover(true);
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
    _setControlHover(false);
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final track = widget.state.currentTrack;
    final vs = widget.visualSettings;
    final lowGpu = vs.lowGpuMode || tk.reduceEffects;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): () =>
            widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _seekRelative(-5),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _seekRelative(5),
        const SingleActivator(LogicalKeyboardKey.escape): widget.onExit,
      },
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        child: MouseRegion(
          cursor: _uiVisible ? SystemMouseCursors.basic : SystemMouseCursors.none,
          onHover: (_) => _onPointerActivity(),
          onEnter: (_) => _onPointerActivity(),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _onPointerActivity(),
            onPointerMove: (_) => _onPointerActivity(),
            child: Scaffold(
              backgroundColor: const Color(0xFF140704),
              body: LayoutBuilder(
                builder: (context, constraints) {
                  final vw = constraints.maxWidth;
                  final vh = constraints.maxHeight;
                  // Physical pixel height of the screen: decode the static cover
                  // at exactly the size it is displayed at instead of 2400px.
                  final coverCacheHeight =
                      (vh * MediaQuery.devicePixelRatioOf(context)).round();

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      // 1. Drifting Animated Dominant-Color Gradient Background + Dark Vignette
                      _buildDriftingBackground(),

                      // 2. Crisp Full-Height Left Cover / Video Feathered Rightward (No Box!)
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: vw * 0.65,
                        child: _buildFeatheredLeftCover(lowGpu, coverCacheHeight),
                      ),

                      // Optional MilkDrop Visualizer if enabled in quick settings
                      if (!lowGpu && vs.theaterVisualizer == 'milkdrop')
                        Positioned.fill(
                          child: IgnorePointer(
                            child: Opacity(
                              opacity: 0.45,
                              child: MilkDropVisualizer(
                                telemetry: widget.bridge.telemetry,
                                tokens: tk,
                              ),
                            ),
                          ),
                        ),

                      // 3. Right-Half Lyrics / Queue Column (clean unboxed scrolling container)
                      Positioned(
                        left: vw * 0.47,
                        top: 0,
                        bottom: 0,
                        width: (vw * 0.43).clamp(320.0, vw * 0.46),
                        child: RepaintBoundary(
                          child: _showQueue
                              ? _buildQueuePane(vw, vh)
                              : _buildLyricsColumn(vw, vh, lowGpu),
                        ),
                      ),

                      // Top & Bottom Progressive Edge Blur spanning full right side -> screen edge (zero vertical seam!)
                      if (!lowGpu && !_showQueue) ...[
                        Positioned(
                          left: vw * 0.45,
                          right: 0,
                          top: 0,
                          height: vh * 0.19,
                          child: RepaintBoundary(
                            child: _ProgressiveEdgeBlur(isTop: true, tint: _bgPalette[2]),
                          ),
                        ),
                        Positioned(
                          left: vw * 0.45,
                          right: 0,
                          bottom: 0,
                          height: vh * 0.19,
                          child: RepaintBoundary(
                            child: _ProgressiveEdgeBlur(isTop: false, tint: _bgPalette[2]),
                          ),
                        ),
                      ],

                      // 4. Bottom-Left Metadata + 6px Progress + (Active Transport/Volume)
                      Positioned(
                        left: 30,
                        bottom: _uiVisible ? 30 : 38,
                        width: math.min(600.0, vw * 0.41),
                        child: RepaintBoundary(child: _buildBottomLeftPlayer(track)),
                      ),

                      // 5. State 2 Top-Left Floating Glassy 6-Button Pill
                      Positioned(
                        left: 24,
                        top: 22,
                        child: RepaintBoundary(
                          child: _ActiveFadeSlide(
                            visible: _uiVisible,
                            offset: const Offset(0, -0.15),
                            onHoverChanged: _setControlHover,
                            child: _buildTopLeftGlassPill(track),
                          ),
                        ),
                      ),

                      // 6. State 2 Bottom-Right Glassy 2-Button Toggle Pill (Lyrics / Queue)
                      Positioned(
                        right: 26,
                        bottom: 24,
                        child: RepaintBoundary(
                          child: _ActiveFadeSlide(
                            visible: _uiVisible,
                            offset: const Offset(0, 0.15),
                            onHoverChanged: _setControlHover,
                            child: _buildBottomRightGlassPill(),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDriftingBackground() {
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _ambientDriftCtrl,
        builder: (context, _) {
          final t = _ambientDriftCtrl.value;
          final c0 = _bgPalette[0];
          final c1 = _bgPalette[1];
          final c2 = _bgPalette[2];
          final alignA = Alignment(-0.8 + t * 0.45, -0.7 + t * 0.35);
          final alignB = Alignment(0.85 - t * 0.35, 0.75 - t * 0.4);
          return Stack(
            fit: StackFit.expand,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 900),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: alignA,
                    end: alignB,
                    colors: [c2, c0, c1, c2],
                    stops: const [0.0, 0.38, 0.74, 1.0],
                  ),
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: Alignment(0.25 - t * 0.15, -0.05 + t * 0.12),
                    radius: 1.05,
                    colors: [
                      c1.withValues(alpha: 0.42),
                      Colors.black.withValues(alpha: 0.56),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildFeatheredLeftCover(bool lowGpu, int cacheHeight) {
    return ShaderMask(
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        stops: [0.0, 0.24, 0.52, 0.78, 1.0],
        colors: [
          Colors.black,
          Colors.black,
          Color(0x88000000),
          Color(0x16000000),
          Colors.transparent,
        ],
      ).createShader(bounds),
      blendMode: BlendMode.dstIn,
      // The cover is its own repaint island: new video frames only repaint here.
      child: RepaintBoundary(
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Static hi-res fallback painted only until the first video frame
            // has faded in; after that the video is the only cover layer.
            ValueListenableBuilder<bool>(
              valueListenable: _showStaticCover,
              builder: (context, showStatic, _) => showStatic
                  ? _buildStaticCoverWidget(cacheHeight)
                  : const SizedBox.shrink(),
            ),
            ValueListenableBuilder<ui.Image?>(
              valueListenable: _animImage,
              builder: (context, image, _) {
                final hasAnim = image != null && !lowGpu;
                return AnimatedOpacity(
                  duration: const Duration(milliseconds: 550),
                  opacity: hasAnim ? 1.0 : 0.0,
                  child: hasAnim
                      ? RawImage(
                          image: image,
                          fit: BoxFit.cover,
                          filterQuality: FilterQuality.medium,
                        )
                      : const SizedBox.shrink(),
                );
              },
            ),
            // Soft darkening + bottom legibility scrim without blurring the cover
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0.0, 0.55, 1.0],
                  colors: [
                    Colors.black.withValues(alpha: 0.20),
                    Colors.black.withValues(alpha: 0.16),
                    Colors.black.withValues(alpha: 0.74),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStaticCoverWidget(int cacheHeight) {
    final preferOnline2400 =
        _artwork.staticCoverUrl != null && widget.visualSettings.coverQuality != 'low';
    if (preferOnline2400) {
      return Image.network(
        _artwork.staticCoverUrl!,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheHeight: cacheHeight,
        filterQuality: FilterQuality.high,
        errorBuilder: (_, _, _) => _staticCover != null
            ? Image.memory(
                _staticCover!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                cacheHeight: cacheHeight,
                filterQuality: FilterQuality.high,
              )
            : const SizedBox.shrink(),
      );
    }
    if (_staticCover != null) {
      return Image.memory(
        _staticCover!,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheHeight: cacheHeight,
        filterQuality: FilterQuality.high,
      );
    }
    if (_artwork.staticCoverUrl != null) {
      return Image.network(
        _artwork.staticCoverUrl!,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        cacheHeight: cacheHeight,
        filterQuality: FilterQuality.high,
      );
    }
    return Container(color: const Color(0xFF1A0D09));
  }

  Widget _buildBottomLeftPlayer(TrackDto? track) {
    return MouseRegion(
      onEnter: (_) => _setControlHover(true),
      onExit: (_) => _setControlHover(false),
      child: AnimatedBuilder(
        animation: widget.bridge.telemetry,
        builder: (context, _) {
          final dur = widget.bridge.telemetry.duration > 0
              ? widget.bridge.telemetry.duration
              : (track?.durationSecs ?? 0.0);
          final pos = _scrubRatio != null ? _scrubRatio! * dur : widget.bridge.telemetry.position;
          final ratio = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                track?.title ?? 'Nothing Playing',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.35,
                  color: Colors.white,
                  shadows: [Shadow(blurRadius: 12, color: Colors.black54)],
                ),
              ),
              const SizedBox(height: 2),
              Text(
                track?.artist ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w400,
                  color: Colors.white.withValues(alpha: 0.72),
                  shadows: const [Shadow(blurRadius: 10, color: Colors.black54)],
                ),
              ),
              const SizedBox(height: 16),

              // 6px Rounded Sleek Progress Bar
              _ProgressPillBar(
                value: ratio,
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
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _formatTime(pos),
                    style: TextStyle(
                      fontSize: 13.5,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                  Text(
                    _formatTime(dur),
                    style: TextStyle(
                      fontSize: 13.5,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                ],
              ),

              // Active Transport + Volume Row (fades smoothly in/out)
              AnimatedClipSizeFade(
                visible: _uiVisible,
                child: Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Row(
                    children: [
                      _PillIconButton(
                        tooltip: _liked ? 'Unlike' : 'Like',
                        icon: _liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        size: 21,
                        color: _liked ? Colors.white : Colors.white.withValues(alpha: 0.88),
                        onTap: track == null
                            ? null
                            : () {
                                final next = !_liked;
                                widget.bridge.rateTrack(track.id, next ? 5 : 0);
                                setState(() => _liked = next);
                              },
                      ),
                      const SizedBox(width: 24),
                      _PillIconButton(
                        tooltip: 'Shuffle',
                        icon: Icons.shuffle_rounded,
                        size: 19,
                        active: _shuffleActive,
                        onTap: _toggleShuffle,
                      ),
                      const SizedBox(width: 14),
                      _PillIconButton(
                        tooltip: 'Previous',
                        icon: Icons.fast_rewind_rounded,
                        size: 24,
                        onTap: () => widget.bridge.sendCommand({'cmd': 'prev'}),
                      ),
                      const SizedBox(width: 10),
                      SpringButton(
                        reduceMotion: widget.tokens.reduceMotion,
                        pressedScale: 0.90,
                        hoverScale: 1.08,
                        onPressed: () =>
                            widget.bridge.sendCommand({'cmd': 'toggle_play_pause'}),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Icon(
                            widget.state.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 34,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      _PillIconButton(
                        tooltip: 'Next',
                        icon: Icons.fast_forward_rounded,
                        size: 24,
                        onTap: () => widget.bridge.sendCommand({'cmd': 'next'}),
                      ),
                      const SizedBox(width: 14),
                      _PillRepeatButton(
                        bridge: widget.bridge,
                        mode: widget.state.repeatMode,
                      ),
                      const SizedBox(width: 18),
                      _PillIconButton(
                        tooltip: widget.state.muted ? 'Unmute' : 'Mute',
                        icon: widget.state.muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        size: 18,
                        onTap: () => widget.bridge.sendCommand({
                          'cmd': 'set_muted',
                          'muted': !widget.state.muted,
                        }),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 98,
                        child: _ProgressPillBar(
                          height: 4,
                          value: (_dragVolume ?? widget.state.volume).clamp(0.0, 1.0),
                          trackOpacity: 0.24,
                          onChanged: (v) {
                            setState(() => _dragVolume = v);
                            widget.bridge.sendCommand({'cmd': 'set_volume', 'volume': v});
                          },
                          onChangeEnd: (_) => setState(() => _dragVolume = null),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildTopLeftGlassPill(TrackDto? track) {
    return _GlassCapsule(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PillIconButton(
            tooltip: 'Toggle Queue List',
            icon: Icons.format_list_bulleted_rounded,
            size: 18,
            active: _showQueue,
            onTap: () => setState(() => _showQueue = !_showQueue),
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Audio Output Device',
            icon: Icons.output_rounded,
            size: 18,
            onTap: _openAudioDeviceDialog,
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Fullscreen Active',
            icon: Icons.fullscreen_rounded,
            size: 19,
            circleHighlight: true,
            onTap: widget.onExit,
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Copy Track Title',
            icon: Icons.filter_none_rounded,
            size: 16,
            onTap: track == null
                ? null
                : () {
                    Clipboard.setData(ClipboardData(text: '${track.artist} - ${track.title}'));
                  },
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Fullscreen Settings',
            icon: Icons.settings_outlined,
            size: 18,
            onTap: _openQuickSettingsDialog,
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Close Fullscreen (Esc)',
            icon: Icons.close_rounded,
            size: 18,
            onTap: widget.onExit,
          ),
        ],
      ),
    );
  }

  Widget _buildBottomRightGlassPill() {
    return _GlassCapsule(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PillIconButton(
            tooltip: 'Synced Lyrics',
            icon: Icons.chat_bubble_outline_rounded,
            size: 17,
            circleHighlight: !_showQueue,
            onTap: () => setState(() => _showQueue = false),
          ),
          const SizedBox(width: 4),
          _PillIconButton(
            tooltip: 'Up Next Queue',
            icon: Icons.playlist_play_rounded,
            size: 20,
            circleHighlight: _showQueue,
            onTap: () => setState(() => _showQueue = !_showQueue),
          ),
        ],
      ),
    );
  }

  Widget _buildQueuePane(double vw, double vh) {
    final queue = widget.state.queue;
    final curIdx = widget.state.queueIndex ?? -1;
    if (queue.isEmpty) {
      return Center(
        child: Text(
          'Queue is empty',
          style: TextStyle(fontSize: 22, color: Colors.white.withValues(alpha: 0.65)),
        ),
      );
    }
    return ListView.separated(
      padding: EdgeInsets.symmetric(vertical: vh * 0.14),
      itemCount: queue.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final t = queue[i];
        final isCur = i == curIdx;
        return Material(
          color: isCur ? Colors.white.withValues(alpha: 0.16) : Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(12),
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
                fontSize: 16,
                fontWeight: isCur ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
            subtitle: Text(
              '${t.artist} • ${t.album}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white.withValues(alpha: 0.65), fontSize: 13),
            ),
            trailing: Text(
              _formatTime(t.durationSecs),
              style: TextStyle(color: Colors.white.withValues(alpha: 0.65)),
            ),
          ),
        );
      },
    );
  }

  /// Same active-line rules as before, extracted so it runs once per
  /// telemetry tick instead of once per widget rebuild.
  int _computeActiveIdx(LyricsDocument doc, int posMs) {
    if (!doc.isLineSynced) return -1;
    for (int i = 0; i < doc.lines.length; i++) {
      if (posMs >= doc.lines[i].startMs && posMs < doc.lines[i].endMs) {
        return i;
      }
    }
    for (int i = doc.lines.length - 1; i >= 0; i--) {
      if (posMs >= doc.lines[i].startMs) {
        final gapToNext = i + 1 < doc.lines.length
            ? doc.lines[i + 1].startMs - doc.lines[i].endMs
            : 0;
        if (gapToNext < 3000 || posMs < doc.lines[i].endMs + 800) return i;
        break;
      }
    }
    return -1;
  }

  int _computeGapLine(LyricsDocument doc, int posMs) {
    if (doc.lines.isEmpty) return -2;
    if (posMs < doc.lines.first.startMs) {
      return doc.lines.first.startMs >= 3000 ? -1 : -2;
    }
    for (int i = 0; i < doc.lines.length - 1; i++) {
      if (posMs >= doc.lines[i].endMs &&
          posMs < doc.lines[i + 1].startMs &&
          doc.lines[i + 1].startMs - doc.lines[i].endMs >= 3000) {
        return i;
      }
    }
    return -2;
  }

  void _onTelemetryTick() {
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) return;
    final posMs = (widget.bridge.telemetry.position * 1000.0).round() +
        widget.visualSettings.lyricsOffsetMs;
    final active = _computeActiveIdx(doc, posMs);
    if (active != _activeLine.value) {
      _activeLine.value = active;
      if (active >= 0) _scrollToActiveLine(active);
    }
    final gap = _computeGapLine(doc, posMs);
    if (gap != _gapLine.value) _gapLine.value = gap;
  }

  void _scrollToActiveLine(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index >= _lineKeys.length) return;
      final ctx = _lineKeys[index].currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.45,
          duration: widget.tokens.reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 580),
          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
        );
      }
    });
  }

  Widget _buildLyricsColumn(double vw, double vh, bool lowGpu) {
    if (_loadingMeta) {
      return const Center(child: CircularProgressIndicator(color: Colors.white70));
    }
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) {
      return Center(
        child: Text(
          'No synced lyrics found for "${widget.state.currentTrack?.title ?? ''}"',
          style: TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w600,
            color: Colors.white.withValues(alpha: 0.55),
          ),
        ),
      );
    }

    final fontSize = (vw * 0.031).clamp(32.0, 56.0);

    return ShaderMask(
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, 0.19, 0.81, 1.0],
        colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
      ).createShader(bounds),
      blendMode: BlendMode.dstIn,
      // Rebuilds only when the active line or the instrumental-gap marker
      // changes, never once per telemetry frame.
      child: AnimatedBuilder(
        animation: _lyricsRevision,
        builder: (context, _) {
          final activeIdx = _activeLine.value;
          final gapLine = _gapLine.value;

          return SingleChildScrollView(
            controller: _lyricsScroll,
            padding: EdgeInsets.only(top: vh * 0.42, bottom: vh * 0.50, right: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (gapLine == -1)
                  _BreathingDotsIndicator(controller: _ambientDriftCtrl),
                for (int i = 0; i < doc.lines.length; i++) ...[
                  RepaintBoundary(
                    child: _LyricLineView(
                      key: i < _lineKeys.length ? _lineKeys[i] : null,
                      line: doc.lines[i],
                      words: i < _wordsCache.length ? _wordsCache[i] : const [],
                      isActive: i == activeIdx,
                      distance: activeIdx >= 0 ? (i - activeIdx).abs() : (i + 1),
                      telemetry: widget.bridge.telemetry,
                      lyricsOffsetMs: widget.visualSettings.lyricsOffsetMs,
                      fontSize: fontSize,
                      lowGpu: lowGpu,
                      onTap: () {
                        if (doc.isLineSynced) {
                          widget.bridge.sendCommand({
                            'cmd': 'seek',
                            'secs': (doc.lines[i].startMs / 1000.0).clamp(0.0, 99999.0),
                          });
                        }
                      },
                    ),
                  ),
                  if (gapLine == i)
                    _BreathingDotsIndicator(controller: _ambientDriftCtrl),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LyricLineView extends StatelessWidget {
  final LyricLine line;
  final List<LyricWord> words;
  final bool isActive;
  final int distance;
  final TelemetryNotifier telemetry;
  final int lyricsOffsetMs;
  final double fontSize;
  final bool lowGpu;
  final VoidCallback onTap;

  const _LyricLineView({
    super.key,
    required this.line,
    required this.words,
    required this.isActive,
    required this.distance,
    required this.telemetry,
    required this.lyricsOffsetMs,
    required this.fontSize,
    required this.lowGpu,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final targetOpacity = isActive
        ? 1.0
        : (distance == 1 ? 0.45 : (distance == 2 ? 0.30 : 0.20));
    // Blur only lines within 3 of the active line; farther lines are just
    // faded, which keeps the expensive ImageFiltered layers few.
    final targetBlur = lowGpu || isActive || distance > 3
        ? 0.0
        : (distance == 1 ? 0.5 : (distance == 2 ? 1.5 : 3.8));
    final targetScale = isActive ? 1.0 : 0.96;

    Widget content;
    if (isActive && words.isNotEmpty) {
      // Only the active line listens to the per-frame position, and only to
      // drive its word-fill sweep. Inactive lines never see posMs.
      content = AnimatedBuilder(
        animation: telemetry,
        builder: (context, _) {
          final posMs = (telemetry.position * 1000.0).round() + lyricsOffsetMs;
          return Wrap(
            spacing: fontSize * 0.24,
            runSpacing: 4,
            children: words.map((w) {
              final span = math.max(1, w.endMs - w.startMs);
              final p = ((posMs - w.startMs) / span).clamp(0.0, 1.0);
              final lift = p > 0.0 && p < 1.0 ? math.sin(math.pi * p) : 0.0;

              Widget wordText = Text(
                w.text,
                style: TextStyle(
                  fontSize: fontSize,
                  height: 1.14,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -1.1,
                  color: Colors.white,
                  shadows: lift > 0.05
                      ? [
                          Shadow(
                            blurRadius: 14 * lift,
                            color: Colors.white.withValues(alpha: 0.38 * lift),
                          ),
                        ]
                      : null,
                ),
              );

              if (p <= 0.0) {
                wordText = Opacity(opacity: 0.45, child: wordText);
              } else if (p < 1.0) {
                final edgeLow = (p - 0.06).clamp(0.0, 1.0);
                final edgeHigh = (p + 0.06).clamp(0.0, 1.0);
                wordText = ShaderMask(
                  shaderCallback: (bounds) => LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    stops: [0.0, edgeLow, edgeHigh, 1.0],
                    colors: [
                      Colors.white,
                      Colors.white,
                      Colors.white.withValues(alpha: 0.45),
                      Colors.white.withValues(alpha: 0.45),
                    ],
                  ).createShader(bounds),
                  blendMode: BlendMode.srcIn,
                  child: wordText,
                );
              }

              return Transform.translate(
                offset: Offset(0, -1.6 * lift),
                child: wordText,
              );
            }).toList(),
          );
        },
      );
    } else {
      content = Text(
        line.text,
        style: TextStyle(
          fontSize: fontSize,
          height: 1.14,
          fontWeight: FontWeight.w700,
          letterSpacing: -1.1,
          color: Colors.white,
        ),
      );
    }

    if (targetBlur > 0.05) {
      content = ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: targetBlur, sigmaY: targetBlur),
        child: content,
      );
    }

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 360),
          opacity: targetOpacity,
          child: AnimatedScale(
            duration: const Duration(milliseconds: 420),
            curve: const Cubic(0.22, 1.0, 0.36, 1.0),
            alignment: Alignment.centerLeft,
            scale: targetScale,
            child: content,
          ),
        ),
      ),
    );
  }
}

class _ProgressiveEdgeBlur extends StatelessWidget {
  final bool isTop;
  final Color tint;

  const _ProgressiveEdgeBlur({required this.isTop, required this.tint});

  @override
  Widget build(BuildContext context) {
    // 5 contiguous static progressive blur strips ramping smoothly from inner edge (0.5) to screen edge (8.8).
    // Note: BackdropFilter is NOT wrapped in ShaderMask so Skia composites blur directly on underlying lyrics.
    const sigmasTopDown = [8.8, 5.0, 2.6, 1.2, 0.5];
    final sigmas = isTop ? sigmasTopDown : sigmasTopDown.reversed.toList();

    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              for (final s in sigmas)
                Expanded(
                  child: ClipRect(
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: s, sigmaY: s),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
            ],
          ),
          ShaderMask(
            shaderCallback: (bounds) => const LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              stops: [0.0, 0.08, 1.0],
              colors: [Colors.transparent, Colors.black, Colors.black],
            ).createShader(bounds),
            blendMode: BlendMode.dstIn,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: isTop ? Alignment.topCenter : Alignment.bottomCenter,
                  end: isTop ? Alignment.bottomCenter : Alignment.topCenter,
                  stops: const [0.0, 0.65, 1.0],
                  colors: [
                    tint.withValues(alpha: 0.45),
                    tint.withValues(alpha: 0.12),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BreathingDotsIndicator extends StatelessWidget {
  final AnimationController controller;

  const _BreathingDotsIndicator({required this.controller});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 6),
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          final v = controller.value;
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: List.generate(3, (i) {
              final wave = 0.5 + 0.5 * math.sin((v * 2 * math.pi) * 3 + i * 0.9);
              return Container(
                width: 9,
                height: 9,
                margin: const EdgeInsets.only(right: 10),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.30 + 0.55 * wave),
                  shape: BoxShape.circle,
                ),
              );
            }),
          );
        },
      ),
    );
  }
}

class _GlassCapsule extends StatelessWidget {
  final Widget child;

  const _GlassCapsule({required this.child});

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.34),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
          ),
          child: child,
        ),
      ),
    );
  }
}

class _PillIconButton extends StatefulWidget {
  final String tooltip;
  final IconData icon;
  final double size;
  final Color? color;
  final bool active;
  final bool circleHighlight;
  final VoidCallback? onTap;

  const _PillIconButton({
    required this.tooltip,
    required this.icon,
    required this.size,
    this.color,
    this.active = false,
    this.circleHighlight = false,
    this.onTap,
  });

  @override
  State<_PillIconButton> createState() => _PillIconButtonState();
}

class _PillIconButtonState extends State<_PillIconButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.circleHighlight
        ? Colors.white.withValues(alpha: 0.85)
        : (_hover ? Colors.white.withValues(alpha: 0.16) : Colors.transparent);
    final fg = widget.circleHighlight
        ? const Color(0xFF1A0D09)
        : (widget.color ??
            (widget.active ? Colors.white : Colors.white.withValues(alpha: 0.82)));

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: widget.onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() {
          _hover = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) {
            setState(() => _pressed = false);
            widget.onTap?.call();
          },
          onTapCancel: () => setState(() => _pressed = false),
          child: AnimatedScale(
            duration: const Duration(milliseconds: 110),
            scale: _pressed ? 0.95 : 1.0,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 34,
              height: 34,
              decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
              child: Icon(widget.icon, size: widget.size, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}

/// 3-state repeat pill: off (dim) -> all (active) -> one (active + "1" badge).
/// Cycles by sending `{'cmd': 'set_repeat', 'mode': ...}`; appearance follows
/// the engine's `state.repeatMode` echoed back on the state poll.
class _PillRepeatButton extends StatefulWidget {
  final ObPlayerBridge bridge;
  final String mode;

  const _PillRepeatButton({required this.bridge, required this.mode});

  @override
  State<_PillRepeatButton> createState() => _PillRepeatButtonState();
}

class _PillRepeatButtonState extends State<_PillRepeatButton> {
  bool _hover = false;
  bool _pressed = false;

  void _cycle() {
    const modes = [RepeatMode.off, RepeatMode.all, RepeatMode.one];
    final next = modes[(modes.indexOf(widget.mode) + 1) % modes.length];
    widget.bridge.sendCommand({'cmd': 'set_repeat', 'mode': next});
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.mode != RepeatMode.off;
    return Tooltip(
      message: widget.mode == RepeatMode.one ? 'Repeat: one track' : 'Repeat: all',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() {
          _hover = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) {
            setState(() => _pressed = false);
            _cycle();
          },
          onTapCancel: () => setState(() => _pressed = false),
          child: AnimatedScale(
            duration: const Duration(milliseconds: 110),
            scale: _pressed ? 0.95 : 1.0,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: _hover ? Colors.white.withValues(alpha: 0.16) : Colors.transparent,
                shape: BoxShape.circle,
              ),
              child: SizedBox(
                width: 17,
                height: 17,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(
                      Icons.repeat_rounded,
                      size: 19,
                      color: active ? Colors.white : Colors.white70,
                      shadows: active
                          ? [
                              Shadow(
                                color: const Color(0xFFFA6577).withValues(alpha: 0.6),
                                blurRadius: 6,
                              ),
                            ]
                          : null,
                    ),
                    if (widget.mode == RepeatMode.one)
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
        ),
      ),
    );
  }
}

class _ActiveFadeSlide extends StatelessWidget {
  final bool visible;
  final Offset offset;
  final ValueChanged<bool> onHoverChanged;
  final Widget child;

  const _ActiveFadeSlide({
    required this.visible,
    required this.offset,
    required this.onHoverChanged,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !visible,
      child: MouseRegion(
        onEnter: (_) => onHoverChanged(true),
        onExit: (_) => onHoverChanged(false),
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 250),
          opacity: visible ? 1.0 : 0.0,
          child: AnimatedSlide(
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOutCubic,
            offset: visible ? Offset.zero : offset,
            child: child,
          ),
        ),
      ),
    );
  }
}

class AnimatedClipSizeFade extends StatelessWidget {
  final bool visible;
  final Widget child;

  const AnimatedClipSizeFade({
    super.key,
    required this.visible,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedAlign(
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topLeft,
        heightFactor: visible ? 1.0 : 0.0,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 250),
          opacity: visible ? 1.0 : 0.0,
          child: child,
        ),
      ),
    );
  }
}

class _ProgressPillBar extends StatefulWidget {
  final double value;
  final double height;
  final double trackOpacity;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  const _ProgressPillBar({
    required this.value,
    this.height = 6,
    this.trackOpacity = 0.22,
    required this.onChanged,
    required this.onChangeEnd,
  });

  @override
  State<_ProgressPillBar> createState() => _ProgressPillBarState();
}

class _ProgressPillBarState extends State<_ProgressPillBar> {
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
                      color: Colors.white.withValues(alpha: widget.trackOpacity),
                      borderRadius: BorderRadius.circular(widget.height / 2),
                    ),
                  ),
                  Container(
                    width: fillW,
                    height: widget.height,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(widget.height / 2),
                    ),
                  ),
                  if (_hover)
                    Positioned(
                      left: (fillW - 5).clamp(0.0, math.max(0.0, w - 10.0)),
                      child: Container(
                        width: 10,
                        height: 10,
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
