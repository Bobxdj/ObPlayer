import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';
import '../widgets/spectrum_bar.dart';

class NowPlayingScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final MediaVisualSettingsDto visualSettings;
  final ValueChanged<MediaVisualSettingsDto> onVisualSettingsChanged;

  const NowPlayingScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    required this.visualSettings,
    required this.onVisualSettingsChanged,
  });

  @override
  State<NowPlayingScreen> createState() => _NowPlayingScreenState();
}

class _NowPlayingScreenState extends State<NowPlayingScreen> {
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
    _loadForCurrentTrack();
    _startAnimPoller();
  }

  @override
  void didUpdateWidget(covariant NowPlayingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.currentTrack?.path != _loadedKey) {
      _loadForCurrentTrack();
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

  Future<void> _loadForCurrentTrack() async {
    final track = widget.state.currentTrack;
    if (track == null) {
      setState(() {
        _loadedKey = null;
        _lyrics = null;
        _artwork = const ResolvedArtworkDto();
        _staticCover = null;
        _animFrame = null;
      });
      return;
    }
    final key = track.path;
    _loadedKey = key;
    _lastActiveLine = -1;
    setState(() {
      _loadingMeta = true;
      _animFrame = null;
    });

    final thumbFuture = widget.bridge.loadThumbnail(track.path, maxDim: 512);
    final lyricsFuture = widget.bridge.fetchLyrics(track);
    final artworkFuture = widget.bridge.resolveArtwork(track);

    final thumb = await thumbFuture;
    final lyrics = await lyricsFuture;
    final artwork = await artworkFuture;

    if (!mounted || _loadedKey != key) return;
    setState(() {
      _staticCover = thumb;
      _lyrics = lyrics;
      _artwork = artwork;
      _loadingMeta = false;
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
    final vs = widget.visualSettings;

    if (track == null) {
      return Center(
        child: Text(
          'Play a track to see synced lyrics and animated artwork',
          style: TextStyle(color: tk.textSecondary, fontSize: 15),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 14),
      child: Column(
        children: [
          Row(
            children: [
              Text(
                'Now Playing',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: tk.textPrimary),
              ),
              const SizedBox(width: 12),
              if (_artwork.activeVideoKind != null && !vs.lowGpuMode)
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(
                    _artwork.activeVideoKind == 'spotify_canvas'
                        ? 'Spotify Canvas'
                        : 'Apple Animated Art',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              const Spacer(),
              Text('Offset ${vs.lyricsOffsetMs}ms',
                  style: TextStyle(fontSize: 11.5, color: tk.textSecondary)),
              SizedBox(
                width: 130,
                child: Slider(
                  min: -1500,
                  max: 1500,
                  divisions: 60,
                  value: vs.lyricsOffsetMs.toDouble().clamp(-1500, 1500),
                  onChanged: (v) {
                    widget.onVisualSettingsChanged(MediaVisualSettingsDto(
                      artworkPriority: vs.artworkPriority,
                      lyricsOffsetMs: v.round(),
                      lowGpuMode: vs.lowGpuMode,
                      autoPauseGpuOnMinimize: vs.autoPauseGpuOnMinimize,
                    ));
                  },
                ),
              ),
              FilterChip(
                selected: vs.lowGpuMode,
                label: const Text('Low-GPU / Game Mode'),
                onSelected: (sel) {
                  widget.onVisualSettingsChanged(MediaVisualSettingsDto(
                    artworkPriority: vs.artworkPriority,
                    lyricsOffsetMs: vs.lyricsOffsetMs,
                    lowGpuMode: sel,
                    autoPauseGpuOnMinimize: vs.autoPauseGpuOnMinimize,
                  ));
                },
              ),
            ],
          ),
          const SizedBox(height: 14),
          Expanded(
            child: Row(
              children: [
                // Left: Animated Cover / Spotify Canvas + Spectrum
                SizedBox(
                  width: 340,
                  child: Column(
                    children: [
                      Expanded(
                        child: LiquidGlassSurface(
                          tokens: tk,
                          telemetry: widget.bridge.telemetry,
                          borderRadius: 18,
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            children: [
                              Expanded(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(12),
                                  child: _buildCoverVisual(tk),
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 17, fontWeight: FontWeight.w700, color: tk.textPrimary),
                              ),
                              Text(
                                '${track.artist} • ${track.album}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12.5, color: tk.textSecondary),
                              ),
                              const SizedBox(height: 10),
                              if (!vs.lowGpuMode)
                                SpectrumBar(
                                  telemetry: widget.bridge.telemetry,
                                  tokens: tk,
                                  height: 44,
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 20),

                // Right: Word-by-word / Line-Synced Lyrics
                Expanded(
                  child: LiquidGlassSurface(
                    tokens: tk,
                    telemetry: widget.bridge.telemetry,
                    borderRadius: 18,
                    padding: const EdgeInsets.all(20),
                    child: _buildLyricsPane(tk, vs.lyricsOffsetMs),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCoverVisual(ObTokens tk) {
    if (_animFrame != null && !widget.visualSettings.lowGpuMode) {
      return Image.memory(
        _animFrame!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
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
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => Icon(Icons.album_rounded, size: 84, color: tk.textSecondary),
      );
    }
    return Center(child: Icon(Icons.album_rounded, size: 84, color: tk.textSecondary));
  }

  Widget _buildLyricsPane(ObTokens tk, int offsetMs) {
    if (_loadingMeta) {
      return const Center(child: CircularProgressIndicator());
    }
    final doc = _lyrics;
    if (doc == null || doc.lines.isEmpty) {
      return Center(
        child: Text(
          'No synced lyrics found for this track',
          style: TextStyle(color: tk.textSecondary, fontSize: 14),
        ),
      );
    }

    return AnimatedBuilder(
      animation: widget.bridge.telemetry,
      builder: (context, _) {
        final posMs = (widget.bridge.telemetry.position * 1000.0).round() + offsetMs;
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
          final target = (activeIdx * 56.0 - 140.0).clamp(0.0, _lyricsScroll.position.maxScrollExtent);
          _lyricsScroll.animateTo(
            target,
            duration: widget.tokens.reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 320),
            curve: ObTokens.smoothCurve,
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  'Lyrics • ${doc.provider}',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: tk.accent),
                ),
                const SizedBox(width: 8),
                if (doc.isWordSynced)
                  Text('Word-Synced', style: TextStyle(fontSize: 11, color: tk.textSecondary)),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: ListView.builder(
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
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: line.words.isNotEmpty && isActive
                          ? Wrap(
                              spacing: 6,
                              children: line.words.map((w) {
                                final lit = posMs >= w.startMs;
                                return Text(
                                  w.text,
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: lit ? tk.accent : tk.textPrimary.withValues(alpha: 0.45),
                                  ),
                                );
                              }).toList(),
                            )
                          : AnimatedDefaultTextStyle(
                              duration: const Duration(milliseconds: 180),
                              style: TextStyle(
                                fontSize: isActive ? 22 : 17,
                                fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                                color: isActive
                                    ? tk.textPrimary
                                    : tk.textSecondary.withValues(alpha: 0.65),
                              ),
                              child: Text(line.text),
                            ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}
