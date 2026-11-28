import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import 'liquid_glass_surface.dart';
import 'spring_button.dart';

class MiniPlayerBar extends StatelessWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final VoidCallback onExpand;

  const MiniPlayerBar({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    required this.onExpand,
  });

  @override
  Widget build(BuildContext context) {
    final track = state.currentTrack;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Padding(
        padding: const EdgeInsets.all(6),
        child: LiquidGlassSurface(
          tokens: tokens,
          telemetry: bridge.telemetry,
          borderRadius: 14,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track?.title ?? 'ObPlayer Mini',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: tokens.textPrimary,
                      ),
                    ),
                    Text(
                      track?.artist ?? 'Idle',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: tokens.textSecondary),
                    ),
                  ],
                ),
              ),
              IconButton(
                iconSize: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: const Icon(Icons.skip_previous_rounded),
                onPressed: () => bridge.sendCommand({'cmd': 'prev'}),
              ),
              SpringButton(
                reduceMotion: tokens.reduceMotion,
                onPressed: () => bridge.sendCommand({'cmd': 'toggle_play_pause'}),
                child: Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(shape: BoxShape.circle, color: tokens.accent),
                  child: Icon(
                    state.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 16,
                    color: Colors.white,
                  ),
                ),
              ),
              IconButton(
                iconSize: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: const Icon(Icons.skip_next_rounded),
                onPressed: () => bridge.sendCommand({'cmd': 'next'}),
              ),
              IconButton(
                iconSize: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                tooltip: 'Expand',
                icon: const Icon(Icons.open_in_full_rounded),
                onPressed: onExpand,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
