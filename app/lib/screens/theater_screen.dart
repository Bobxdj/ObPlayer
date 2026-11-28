import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';
import '../widgets/milkdrop_visualizer.dart';
import '../widgets/spectrum_bar.dart';

enum TheaterVizMode { milkdrop, spectrum, off }

class TheaterScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final MediaVisualSettingsDto visualSettings;
  final VoidCallback onExit;

  const TheaterScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    required this.visualSettings,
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
  Timer? _animTimer;
  TheaterVizMode _vizMode = TheaterVizMode.milkdrop;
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
  }

  void _startAnimPoller() {
    _animTimer?.cancel();
    if (widget.visualSettings.lowGpuMode || widget.tokens.reduceEffects) {
      _animFrame = null;
      return;
    }
    _animTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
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

    final thumb = await widget.bridge.loadThumbnail(track.path, maxDim: 512);
    final lyrics = await widget.bridge.fetchLyrics(track);
    final art = await widget.bridge.resolveArtwork(track);
    if (!mounted || _loadedKey != track.path) return;
    setState(() {
      _staticCover = thumb;
      _lyrics = lyrics;
      _artwork = art;
    });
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
    final lowGpu = widget.visualSettings.lowGpuMode || tk.reduceEffects;

    return Scaffold(
      backgroundColor: tk.bgBase,
      body: Stack(
        children: [
          // 1. Full-bleed Album Art / Animated Canvas Backdrop
          Positioned.fill(child: _buildBackdropImage()),

          // 2. Progressive Bottom-Up Blur over Animated Art / Canvas
          if (!lowGpu)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: MediaQuery.of(context).size.height * 0.72,
              child: ShaderMask(
                shaderCallback: (bounds) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black, Colors.black],
                  stops: [0.0, 0.45, 1.0],
                ).createShader(bounds),
                blendMode: BlendMode.dstIn,
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          tk.bgBase.withValues(alpha: 0.20),
                          tk.bgBase.withValues(alpha: 0.88),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // 3. MilkDrop GLSL Visualizer Layer
          if (!lowGpu && _vizMode == TheaterVizMode.milkdrop)
            Positioned.fill(
              child: IgnorePointer(
                child: MilkDropVisualizer(
                  telemetry: widget.bridge.telemetry,
                  tokens: tk,
                ),
              ),
            ),

          // 4. Foreground Controls + Word-Synced Lyrics
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(32, 20, 32, 24),
              child: Column(
                children: [
                  Row(
                    children: [
                      LiquidGlassSurface(
                        tokens: tk,
                        telemetry: widget.bridge.telemetry,
                        borderRadius: 12,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        child: Row(
                          children: [
                            Icon(Icons.theater_comedy_rounded, size: 18, color: tk.accent),
                            const SizedBox(width: 8),
                            const Text('Theater Mode',
                                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                          ],
                        ),
                      ),
                      const Spacer(),
                      SegmentedButton<TheaterVizMode>(
                        segments: const [
                          ButtonSegment(value: TheaterVizMode.milkdrop, label: Text('MilkDrop')),
                          ButtonSegment(value: TheaterVizMode.spectrum, label: Text('Spectrum')),
                          ButtonSegment(value: TheaterVizMode.off, label: Text('Off')),
                        ],
                        selected: {_vizMode},
                        onSelectionChanged: (s) => setState(() => _vizMode = s.first),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.tonalIcon(
                        onPressed: widget.onExit,
                        icon: const Icon(Icons.close_fullscreen_rounded, size: 18),
                        label: const Text('Exit Theater'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  Expanded(
                    child: Row(
                      children: [
                        // Left: Track Card + Spectrum
                        SizedBox(
                          width: 340,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              LiquidGlassSurface(
                                tokens: tk,
                                telemetry: widget.bridge.telemetry,
                                borderRadius: 18,
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    AspectRatio(
                                      aspectRatio: 1,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(12),
                                        child: _buildBackdropImage(),
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      track?.title ?? 'Nothing Playing',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w700,
                                        color: tk.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      track != null ? '${track.artist} — ${track.album}' : '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 13, color: tk.textSecondary),
                                    ),
                                    const SizedBox(height: 12),
                                    if (!lowGpu && _vizMode != TheaterVizMode.off)
                                      SpectrumBar(
                                        telemetry: widget.bridge.telemetry,
                                        tokens: tk,
                                        height: 46,
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 36),

                        // Right: Large Word-Synced Lyrics
                        Expanded(
                          child: _buildTheaterLyrics(tk),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBackdropImage() {
    if (_animFrame != null && !widget.visualSettings.lowGpuMode) {
      return Image.memory(_animFrame!, fit: BoxFit.cover, gaplessPlayback: true);
    }
    if (_staticCover != null) {
      return Image.memory(_staticCover!, fit: BoxFit.cover);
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

  Widget _buildTheaterLyrics(ObTokens tk) {
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) {
      return Center(
        child: Text(
          widget.state.currentTrack?.title ?? '',
          style: TextStyle(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            color: tk.textPrimary.withValues(alpha: 0.75),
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
        }
        if (activeIdx >= 0 && activeIdx != _lastActiveLine && _lyricsScroll.hasClients) {
          _lastActiveLine = activeIdx;
          final target =
              (activeIdx * 64.0 - 180.0).clamp(0.0, _lyricsScroll.position.maxScrollExtent);
          _lyricsScroll.animateTo(
            target,
            duration: tk.reduceMotion ? Duration.zero : const Duration(milliseconds: 340),
            curve: ObTokens.smoothCurve,
          );
        }

        return ListView.builder(
          controller: _lyricsScroll,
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
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: line.words.isNotEmpty && isActive
                    ? Wrap(
                        spacing: 8,
                        children: line.words.map((w) {
                          final lit = posMs >= w.startMs;
                          return Text(
                            w.text,
                            style: TextStyle(
                              fontSize: 30,
                              fontWeight: FontWeight.w800,
                              color: lit ? tk.accent : Colors.white.withValues(alpha: 0.45),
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
                              : Colors.white.withValues(alpha: 0.42),
                        ),
                        child: Text(line.text),
                      ),
              ),
            );
          },
        );
      },
    );
  }
}
