import 'dart:async';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'ffi/obplayer_ffi.dart';
import 'screens/library_screen.dart';
import 'screens/now_playing_screen.dart';
import 'screens/playlists_screen.dart';
import 'screens/settings_screen.dart';
import 'theme/ob_tokens.dart';
import 'widgets/ambient_backdrop.dart';
import 'widgets/player_bar.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ObPlayerApp());
}

class ObPlayerApp extends StatefulWidget {
  const ObPlayerApp({super.key});

  @override
  State<ObPlayerApp> createState() => _ObPlayerAppState();
}

class _ObPlayerAppState extends State<ObPlayerApp> with SingleTickerProviderStateMixin {
  ObTokens _tokens = const ObTokens();
  ObPlayerBridge? _bridge;
  String? _initError;
  PlaybackStateDto _state = PlaybackStateDto();
  MediaVisualSettingsDto _visualSettings = const MediaVisualSettingsDto();
  int _navIndex = 0;

  late final Ticker _ticker;
  Timer? _stateTimer;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((_) {
      _bridge?.pollTelemetry();
    });

    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        _bridge?.saveSession();
        return AppExitResponse.exit;
      },
      onStateChange: (state) {
        if (_visualSettings.autoPauseGpuOnMinimize && _bridge != null) {
          final minimized = state == AppLifecycleState.hidden ||
              state == AppLifecycleState.paused;
          _bridge!.setAnimatedCoverPaused(minimized);
          if (mounted) {
            setState(() {
              _tokens = _tokens.copyWith(
                reduceEffects: minimized || _visualSettings.lowGpuMode,
              );
            });
          }
        }
      },
    );

    _boot();
  }

  Future<void> _boot() async {
    try {
      final bridge = await ObPlayerBridge.open();
      if (!mounted) {
        bridge.dispose();
        return;
      }
      final vs = bridge.getVisualSettings();
      setState(() {
        _bridge = bridge;
        _state = bridge.getState();
        _visualSettings = vs;
        _tokens = _tokens.copyWith(reduceEffects: vs.lowGpuMode);
      });
      _ticker.start();
      _stateTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!mounted || _bridge == null) return;
        setState(() {
          _state = _bridge!.getState();
        });
      });
    } catch (e) {
      if (mounted) {
        setState(() => _initError = e.toString());
      }
    }
  }

  @override
  void dispose() {
    _stateTimer?.cancel();
    _ticker.dispose();
    _lifecycle.dispose();
    _bridge?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ObPlayer',
      debugShowCheckedModeBanner: false,
      theme: _tokens.toThemeData(),
      home: Scaffold(
        body: _initError != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text('Failed to load obplayer_ffi.dll:\n$_initError'),
                ),
              )
            : _bridge == null
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      Positioned.fill(
                        child: AmbientBackdrop(
                          telemetry: _bridge!.telemetry,
                          tokens: _tokens,
                        ),
                      ),
                      Column(
                        children: [
                          if (_state.statusMessage != null)
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                              color: _tokens.accent.withValues(alpha: 0.2),
                              child: Text(
                                _state.statusMessage!,
                                style: TextStyle(fontSize: 12, color: _tokens.textPrimary),
                              ),
                            ),
                          Expanded(
                            child: Row(
                              children: [
                                _Sidebar(
                                  tokens: _tokens,
                                  selectedIndex: _navIndex,
                                  onSelect: (i) => setState(() => _navIndex = i),
                                ),
                                Expanded(
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 180),
                                    child: switch (_navIndex) {
                                      0 => LibraryScreen(
                                          key: const ValueKey('lib'),
                                          bridge: _bridge!,
                                          state: _state,
                                          tokens: _tokens,
                                        ),
                                      1 => NowPlayingScreen(
                                          key: const ValueKey('now_playing'),
                                          bridge: _bridge!,
                                          state: _state,
                                          tokens: _tokens,
                                          visualSettings: _visualSettings,
                                          onVisualSettingsChanged: (next) {
                                            _bridge!.saveVisualSettings(next);
                                            setState(() {
                                              _visualSettings = next;
                                              _tokens = _tokens.copyWith(
                                                reduceEffects: next.lowGpuMode,
                                              );
                                            });
                                          },
                                        ),
                                      2 => PlaylistsScreen(
                                          key: const ValueKey('playlists'),
                                          bridge: _bridge!,
                                          tokens: _tokens,
                                        ),
                                      3 => _QueueView(
                                          key: const ValueKey('queue'),
                                          bridge: _bridge!,
                                          state: _state,
                                          tokens: _tokens,
                                        ),
                                      _ => SettingsScreen(
                                          key: const ValueKey('settings'),
                                          bridge: _bridge!,
                                          state: _state,
                                          tokens: _tokens,
                                          onTokensChanged: (next) =>
                                              setState(() => _tokens = next),
                                          visualSettings: _visualSettings,
                                          onVisualSettingsChanged: (next) {
                                            _bridge!.saveVisualSettings(next);
                                            setState(() {
                                              _visualSettings = next;
                                              _tokens = _tokens.copyWith(
                                                reduceEffects: next.lowGpuMode,
                                              );
                                            });
                                          },
                                        ),
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
                          PlayerBar(
                            bridge: _bridge!,
                            state: _state,
                            tokens: _tokens,
                          ),
                        ],
                      ),
                    ],
                  ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  final ObTokens tokens;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  const _Sidebar({
    required this.tokens,
    required this.selectedIndex,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    final items = const [
      (Icons.library_music_rounded, 'Library'),
      (Icons.lyrics_rounded, 'Now Playing'),
      (Icons.playlist_play_rounded, 'Playlists'),
      (Icons.queue_music_rounded, 'Queue'),
      (Icons.tune_rounded, 'Settings & Health'),
    ];
    return Container(
      width: 210,
      decoration: BoxDecoration(
        color: tokens.bgElevated,
        border: Border(right: BorderSide(color: tokens.borderSubtle)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.graphic_eq_rounded, color: tokens.accent, size: 22),
                const SizedBox(width: 8),
                Text(
                  'ObPlayer',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: tokens.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          for (int i = 0; i < items.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => onSelect(i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: selectedIndex == i
                        ? tokens.accent.withValues(alpha: 0.16)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        items[i].$1,
                        size: 19,
                        color: selectedIndex == i ? tokens.accent : tokens.textSecondary,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        items[i].$2,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: selectedIndex == i ? FontWeight.w600 : FontWeight.w400,
                          color: selectedIndex == i ? tokens.textPrimary : tokens.textSecondary,
                        ),
                      ),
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

class _QueueView extends StatelessWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;

  const _QueueView({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Up Next (${state.queue.length})',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: tokens.textPrimary),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: state.queue.isEmpty
                ? Center(
                    child: Text('Queue is empty', style: TextStyle(color: tokens.textSecondary)),
                  )
                : ListView.builder(
                    itemCount: state.queue.length,
                    itemExtent: 48,
                    itemBuilder: (context, index) {
                      final t = state.queue[index];
                      final isCur = state.queueIndex == index;
                      return ListTile(
                        dense: true,
                        selected: isCur,
                        selectedColor: tokens.accent,
                        leading: Text('${index + 1}', style: TextStyle(color: tokens.textSecondary)),
                        title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => bridge.sendCommand({
                          'cmd': 'play_track',
                          'track': t.toQueuedJson(),
                          'queue': state.queue.map((e) => e.toQueuedJson()).toList(),
                          'queue_index': index,
                        }),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
