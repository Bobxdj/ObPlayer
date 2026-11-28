import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';
import '../widgets/milkdrop_visualizer.dart';
import '../widgets/spectrum_bar.dart';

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
                  const Text('Lyrics Position', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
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
                  const Text('Background Priority', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'spotify_canvas_first', label: Text('Spotify Canvas')),
                      ButtonSegment(value: 'apple_music_first', label: Text('Apple Animated')),
                    ],
                    selected: {vs.artworkPriority},
                    onSelectionChanged: (s) {
                      widget.onVisualSettingsChanged(vs.copyWith(artworkPriority: s.first));
                      setLocal(() {});
                    },
                  ),
                  const SizedBox(height: 12),
                  const Text('Visualizer Overlay', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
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
                child: const Text('Reload Lyrics/Art'),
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

  @override
  void dispose() {
    _animTimer?.cancel();
    _lyricsScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final track = widget.state.currentTrack;
    final vs = widget.visualSettings;
    final lowGpu = vs.lowGpuMode || tk.reduceEffects;
    final align = vs.lyricsAlignment;

    return Scaffold(
      backgroundColor: tk.bgBase,
      body: Stack(
        children: [
          // 1. Full-bleed Animated Cover / Spotify Canvas Backdrop
          Positioned.fill(child: _buildBackdropImage(fullBleed: true)),

          // 2. Clean cinematic gradient scrim + subtle progressive bottom-up blur for legibility
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: align == 'left'
                      ? Alignment.centerRight
                      : (align == 'center' ? Alignment.topCenter : Alignment.centerLeft),
                  end: align == 'left'
                      ? Alignment.centerLeft
                      : (align == 'center' ? Alignment.bottomCenter : Alignment.centerRight),
                  colors: [
                    Colors.black.withValues(alpha: 0.22),
                    Colors.black.withValues(alpha: 0.68),
                  ],
                ),
              ),
            ),
          ),
          if (!lowGpu)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: MediaQuery.of(context).size.height * 0.45,
              child: ShaderMask(
                shaderCallback: (bounds) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black],
                ).createShader(bounds),
                blendMode: BlendMode.dstIn,
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(color: tk.bgBase.withValues(alpha: 0.35)),
                ),
              ),
            ),

          // 3. Optional MilkDrop Visualizer (only when enabled in Settings / gear)
          if (!lowGpu && vs.theaterVisualizer == 'milkdrop')
            Positioned.fill(
              child: IgnorePointer(
                child: MilkDropVisualizer(
                  telemetry: widget.bridge.telemetry,
                  tokens: tk,
                ),
              ),
            ),

          // 4. Minimal Fullscreen Content + Small Settings Gear & Exit Icon
          SafeArea(
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(36, 28, 36, 28),
                  child: align == 'center'
                      ? Column(
                          children: [
                            Expanded(child: _buildTheaterLyrics(tk, TextAlign.center)),
                            const SizedBox(height: 16),
                            _buildCompactTrackStrip(tk, track, lowGpu, vs.theaterVisualizer),
                          ],
                        )
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: align == 'left'
                              ? [
                                  Expanded(flex: 6, child: _buildTheaterLyrics(tk, TextAlign.left)),
                                  const SizedBox(width: 40),
                                  _buildTrackCard(tk, track, lowGpu, vs.theaterVisualizer),
                                ]
                              : [
                                  _buildTrackCard(tk, track, lowGpu, vs.theaterVisualizer),
                                  const SizedBox(width: 40),
                                  Expanded(flex: 6, child: _buildTheaterLyrics(tk, TextAlign.left)),
                                ],
                        ),
                ),
                // Small top-right gear + exit icons (no full settings clutter)
                Positioned(
                  top: 14,
                  right: 18,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Theater Settings',
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black.withValues(alpha: 0.38),
                        ),
                        icon: const Icon(Icons.settings_rounded, size: 18, color: Colors.white70),
                        onPressed: _openQuickSettingsDialog,
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: 'Exit Fullscreen',
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black.withValues(alpha: 0.38),
                        ),
                        icon: const Icon(Icons.close_fullscreen_rounded,
                            size: 18, color: Colors.white70),
                        onPressed: widget.onExit,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTrackCard(ObTokens tk, TrackDto? track, bool lowGpu, String vizMode) {
    return SizedBox(
      width: 310,
      child: LiquidGlassSurface(
        tokens: tk,
        telemetry: widget.bridge.telemetry,
        borderRadius: 18,
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: _buildBackdropImage(fullBleed: false),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              track?.title ?? 'Nothing Playing',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: tk.textPrimary),
            ),
            const SizedBox(height: 2),
            Text(
              track != null ? '${track.artist} — ${track.album}' : '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: tk.textSecondary),
            ),
            if (!lowGpu && vizMode == 'spectrum') ...[
              const SizedBox(height: 10),
              SpectrumBar(telemetry: widget.bridge.telemetry, tokens: tk, height: 38),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCompactTrackStrip(ObTokens tk, TrackDto? track, bool lowGpu, String vizMode) {
    return LiquidGlassSurface(
      tokens: tk,
      telemetry: widget.bridge.telemetry,
      borderRadius: 14,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      width: 480,
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(width: 46, height: 46, child: _buildBackdropImage(fullBleed: false)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(track?.title ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                Text(track?.artist ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: tk.textSecondary)),
              ],
            ),
          ),
          if (!lowGpu && vizMode == 'spectrum')
            SizedBox(
              width: 110,
              child: SpectrumBar(telemetry: widget.bridge.telemetry, tokens: tk, height: 30),
            ),
        ],
      ),
    );
  }

  Widget _buildBackdropImage({required bool fullBleed}) {
    if (_animFrame != null && !widget.visualSettings.lowGpuMode) {
      return Image.memory(
        _animFrame!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
      );
    }
    if (fullBleed && _artwork.staticCoverUrl != null) {
      return Image.network(
        _artwork.staticCoverUrl!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => _staticCover != null
            ? Image.memory(_staticCover!, fit: BoxFit.cover)
            : Container(color: widget.tokens.bgBase),
      );
    }
    if (_staticCover != null) {
      return Image.memory(
        _staticCover!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
      );
    }
    if (_artwork.staticCoverUrl != null) {
      return Image.network(
        _artwork.staticCoverUrl!,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => Container(color: widget.tokens.bgBase),
      );
    }
    return Container(color: widget.tokens.bgBase);
  }

  Widget _buildTheaterLyrics(ObTokens tk, TextAlign textAlign) {
    if (_loadingMeta) {
      return const Center(child: CircularProgressIndicator());
    }
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) {
      return Center(
        child: Text(
          'No synced lyrics found for "${widget.state.currentTrack?.title ?? ''}"',
          textAlign: textAlign,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            color: Colors.white.withValues(alpha: 0.65),
          ),
        ),
      );
    }

    return AnimatedBuilder(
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
          final target =
              (activeIdx * 66.0 - 200.0).clamp(0.0, _lyricsScroll.position.maxScrollExtent);
          _lyricsScroll.animateTo(
            target,
            duration: tk.reduceMotion ? Duration.zero : const Duration(milliseconds: 340),
            curve: ObTokens.smoothCurve,
          );
        }

        final wrapAlign = textAlign == TextAlign.center
            ? WrapAlignment.center
            : WrapAlignment.start;

        return ListView.builder(
          controller: _lyricsScroll,
          padding: const EdgeInsets.symmetric(vertical: 48),
          itemCount: doc.lines.length,
          itemBuilder: (context, i) {
            final line = doc.lines[i];
            final isActive = i == activeIdx;
            return InkWell(
              onTap: () {
                if (doc.isLineSynced) {
                  widget.bridge.sendCommand({
                    'cmd': 'seek',
                    'secs': (line.startMs / 1000.0).clamp(0.0, 99999.0),
                  });
                }
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: line.words.isNotEmpty && isActive
                    ? Wrap(
                        alignment: wrapAlign,
                        spacing: 8,
                        runSpacing: 4,
                        children: line.words.map((w) {
                          final lit = posMs >= w.startMs;
                          return Text(
                            w.text,
                            style: TextStyle(
                              fontSize: 30,
                              fontWeight: FontWeight.w800,
                              color: lit ? tk.accent : Colors.white.withValues(alpha: 0.45),
                              shadows: const [
                                Shadow(blurRadius: 12, color: Colors.black54),
                              ],
                            ),
                          );
                        }).toList(),
                      )
                    : AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 200),
                        style: TextStyle(
                          fontSize: isActive ? 30 : 21,
                          fontWeight: isActive ? FontWeight.w800 : FontWeight.w500,
                          color: isActive
                              ? Colors.white
                              : Colors.white.withValues(alpha: 0.46),
                          shadows: const [
                            Shadow(blurRadius: 10, color: Colors.black54),
                          ],
                        ),
                        child: Text(line.text, textAlign: textAlign),
                      ),
              ),
            );
          },
        );
      },
    );
  }
}
