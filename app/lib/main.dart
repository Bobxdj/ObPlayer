import 'dart:async';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'ffi/obplayer_ffi.dart';
import 'screens/library_screen.dart';
import 'screens/now_playing_screen.dart';
import 'screens/playlists_screen.dart';
import 'screens/podcasts_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/theater_screen.dart';
import 'theme/accent_extractor.dart';
import 'theme/ob_tokens.dart';
import 'widgets/ambient_backdrop.dart';
import 'widgets/command_palette.dart';
import 'widgets/mini_player.dart';
import 'widgets/player_bar.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(ObPlayerApp(launchArgs: args));
}

class ObPlayerApp extends StatefulWidget {
  final List<String> launchArgs;
  const ObPlayerApp({super.key, this.launchArgs = const []});

  @override
  State<ObPlayerApp> createState() => _ObPlayerAppState();
}

class _ObPlayerAppState extends State<ObPlayerApp> with SingleTickerProviderStateMixin {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  ObTokens _tokens = const ObTokens();
  ObPlayerBridge? _bridge;
  String? _initError;
  PlaybackStateDto _state = PlaybackStateDto();
  MediaVisualSettingsDto _visualSettings = const MediaVisualSettingsDto();
  DesktopSettingsDto _desktopSettings = const DesktopSettingsDto();
  int _navIndex = 0;
  bool _miniPlayer = false;
  bool _theaterMode = false;
  String? _lastAccentPath;
  int? _lastNotifiedTrackId;
  bool? _lastNotifiedPlaying;
  bool _scrobbledCurrent = false;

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
          final minimized =
              state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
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
      final ds = bridge.getDesktopSettings();

      // Handle initial CLI files (from Explorer file association / context menu)
      final enqueue = widget.launchArgs.contains('--enqueue');
      final files = widget.launchArgs.where((a) => !a.startsWith('--')).toList();
      if (files.isNotEmpty) {
        bridge.openLocalFiles(files, enqueueOnly: enqueue);
      }

      setState(() {
        _bridge = bridge;
        _state = bridge.getState();
        _visualSettings = vs;
        _desktopSettings = ds;
        _tokens = _tokens.copyWith(reduceEffects: vs.lowGpuMode);
      });
      _ticker.start();
      _stateTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!mounted || _bridge == null) return;
        final nextState = _bridge!.getState();
        _handleNativeEvents(_bridge!.pollNativeEvents());
        _syncIntegrations(nextState);
        setState(() {
          _state = nextState;
        });
      });
    } catch (e) {
      if (mounted) {
        setState(() => _initError = e.toString());
      }
    }
  }

  void _handleNativeEvents(List<NativeEventDto> events) {
    for (final ev in events) {
      switch (ev.kind) {
        case 'toggle_mini':
          _toggleMiniPlayer();
          break;
        case 'rate_5':
          final tid = _state.currentTrack?.id;
          if (tid != null && tid > 0) {
            _bridge?.rateTrack(tid, 5);
          }
          break;
        case 'open_files':
          if (ev.paths.isNotEmpty) {
            _bridge?.openLocalFiles(ev.paths, enqueueOnly: false);
          }
          _bridge?.showMainWindow();
          break;
        case 'enqueue_files':
          if (ev.paths.isNotEmpty) {
            _bridge?.openLocalFiles(ev.paths, enqueueOnly: true);
          }
          break;
        case 'quit':
          _bridge?.saveSession();
          SystemNavigator.pop();
          break;
      }
    }
  }

  void _syncIntegrations(PlaybackStateDto st) {
    final cur = st.currentTrack;
    if (cur == null) return;
    if (cur.path != _lastAccentPath) {
      _lastAccentPath = cur.path;
      _updateDynamicAccent(cur.path);
    }
    final trackChanged = cur.id != _lastNotifiedTrackId;
    final playChanged = st.isPlaying != _lastNotifiedPlaying;
    if (trackChanged) {
      _scrobbledCurrent = false;
    }
    if (trackChanged || playChanged) {
      _lastNotifiedTrackId = cur.id;
      _lastNotifiedPlaying = st.isPlaying;
      _bridge?.notifyPlaybackStatus(
        showToast: trackChanged && _desktopSettings.trackChangeToast,
      );
    }
    if (!_scrobbledCurrent &&
        st.isPlaying &&
        st.durationSecs > 20 &&
        (st.positionSecs >= st.durationSecs * 0.5 || st.positionSecs >= 240)) {
      _scrobbledCurrent = true;
      _bridge?.scrobbleCurrent();
    }
    if (st.isPlaying && cur.isPodcast && st.positionSecs > 5) {
      _bridge?.updatePodcastResume(cur.id, st.positionSecs);
    }
  }

  Future<void> _updateDynamicAccent(String path) async {
    final bytes = await _bridge?.loadThumbnail(path, maxDim: 128);
    if (bytes == null) return;
    final extracted = await extractAccentColor(bytes);
    if (extracted != null && mounted && _lastAccentPath == path) {
      setState(() => _tokens = _tokens.copyWith(accent: extracted));
    }
  }

  void _toggleMiniPlayer() {
    final next = !_miniPlayer;
    if (next) _theaterMode = false;
    _bridge?.setMiniPlayer(next);
    setState(() => _miniPlayer = next);
  }

  void _toggleTheaterMode() {
    if (_miniPlayer) {
      _bridge?.setMiniPlayer(false);
    }
    setState(() {
      _miniPlayer = false;
      _theaterMode = !_theaterMode;
    });
  }

  void _openCommandPalette() {
    final ctx = _navKey.currentContext;
    if (ctx == null || _bridge == null) return;
    showDialog<void>(
      context: ctx,
      builder: (_) => CommandPaletteDialog(
        bridge: _bridge!,
        tokens: _tokens,
        onNavigateTab: (idx) => setState(() {
          _theaterMode = false;
          _navIndex = idx;
        }),
        onToggleMiniPlayer: _toggleMiniPlayer,
        onToggleTheater: _toggleTheaterMode,
        onToggleLowGpu: () {
          final next = _visualSettings.copyWith(lowGpuMode: !_visualSettings.lowGpuMode);
          _bridge?.saveVisualSettings(next);
          setState(() {
            _visualSettings = next;
            _tokens = _tokens.copyWith(reduceEffects: next.lowGpuMode);
          });
        },
      ),
    );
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
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: _tokens.accent),
      duration: _tokens.reduceMotion ? Duration.zero : const Duration(milliseconds: 600),
      curve: ObTokens.smoothCurve,
      builder: (context, animatedAccent, _) {
        final tk = _tokens.copyWith(accent: animatedAccent ?? _tokens.accent);
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyK, control: true): _openCommandPalette,
            const SingleActivator(LogicalKeyboardKey.keyM, control: true, shift: true):
                _toggleMiniPlayer,
            const SingleActivator(LogicalKeyboardKey.keyT, control: true): _toggleTheaterMode,
          },
          child: Focus(
            autofocus: true,
            child: MaterialApp(
              navigatorKey: _navKey,
              title: 'ObPlayer',
              debugShowCheckedModeBanner: false,
              theme: tk.toThemeData(),
              home: _miniPlayer && _bridge != null
                  ? MiniPlayerBar(
                      bridge: _bridge!,
                      state: _state,
                      tokens: tk,
                      onExpand: _toggleMiniPlayer,
                    )
                  : _theaterMode && _bridge != null
                      ? TheaterScreen(
                          bridge: _bridge!,
                          state: _state,
                          tokens: tk,
                          visualSettings: _visualSettings,
                          onVisualSettingsChanged: (next) {
                            _bridge!.saveVisualSettings(next);
                            setState(() {
                              _visualSettings = next;
                              _tokens = _tokens.copyWith(reduceEffects: next.lowGpuMode);
                            });
                          },
                          onExit: _toggleTheaterMode,
                        )
                      : Scaffold(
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
                                            tokens: tk,
                                          ),
                                        ),
                                        Column(
                                          children: [
                                            if (_state.statusMessage != null)
                                              Container(
                                                width: double.infinity,
                                                padding: const EdgeInsets.symmetric(
                                                    horizontal: 16, vertical: 6),
                                                color: tk.accent.withValues(alpha: 0.2),
                                                child: Text(
                                                  _state.statusMessage!,
                                                  style: TextStyle(
                                                      fontSize: 12, color: tk.textPrimary),
                                                ),
                                              ),
                                            Expanded(
                                              child: Row(
                                                children: [
                                                  _Sidebar(
                                                    tokens: tk,
                                                    selectedIndex: _navIndex,
                                                    onSelect: (i) => setState(() => _navIndex = i),
                                                    onOpenPalette: _openCommandPalette,
                                                    onToggleMini: _toggleMiniPlayer,
                                                    onHideToTray: () => _bridge?.hideToTray(),
                                                  ),
                                                  Expanded(
                                                    child: AnimatedSwitcher(
                                                      duration: const Duration(milliseconds: 180),
                                                      child: switch (_navIndex) {
                                                        0 => LibraryScreen(
                                                            key: const ValueKey('lib'),
                                                            bridge: _bridge!,
                                                            state: _state,
                                                            tokens: tk,
                                                          ),
                                                        1 => NowPlayingScreen(
                                                            key: const ValueKey('now_playing'),
                                                            bridge: _bridge!,
                                                            state: _state,
                                                            tokens: tk,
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
                                                            tokens: tk,
                                                          ),
                                                        3 => PodcastsScreen(
                                                            key: const ValueKey('podcasts'),
                                                            bridge: _bridge!,
                                                            state: _state,
                                                            tokens: tk,
                                                          ),
                                                        4 => _QueueView(
                                                            key: const ValueKey('queue'),
                                                            bridge: _bridge!,
                                                            state: _state,
                                                            tokens: tk,
                                                          ),
                                                        _ => SettingsScreen(
                                                            key: const ValueKey('settings'),
                                                            bridge: _bridge!,
                                                            state: _state,
                                                            tokens: tk,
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
                                              tokens: tk,
                                              onOpenTheater: _toggleTheaterMode,
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                        ),
            ),
          ),
        );
      },
    );
  }
}

class _Sidebar extends StatelessWidget {
  final ObTokens tokens;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenPalette;
  final VoidCallback onToggleMini;
  final VoidCallback onHideToTray;

  const _Sidebar({
    required this.tokens,
    required this.selectedIndex,
    required this.onSelect,
    required this.onOpenPalette,
    required this.onToggleMini,
    required this.onHideToTray,
  });

  @override
  Widget build(BuildContext context) {
    final items = const [
      (Icons.library_music_rounded, 'Library'),
      (Icons.lyrics_rounded, 'Now Playing'),
      (Icons.playlist_play_rounded, 'Playlists'),
      (Icons.podcasts_rounded, 'Podcasts'),
      (Icons.queue_music_rounded, 'Queue'),
      (Icons.tune_rounded, 'Settings & Health'),
    ];
    return Container(
      width: 215,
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
          const SizedBox(height: 10),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: onOpenPalette,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: tokens.bgSurface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: tokens.borderSubtle),
              ),
              child: Row(
                children: [
                  Icon(Icons.search_rounded, size: 15, color: tokens.textSecondary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('Command...',
                        style: TextStyle(fontSize: 12, color: tokens.textSecondary)),
                  ),
                  Text('Ctrl+K', style: TextStyle(fontSize: 10.5, color: tokens.textSecondary)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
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
          const Spacer(),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: onToggleMini,
                  icon: const Icon(Icons.picture_in_picture_alt_rounded, size: 15),
                  label: const Text('Mini', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: 'Hide to System Tray',
                icon: const Icon(Icons.visibility_off_rounded, size: 17),
                onPressed: onHideToTray,
              ),
            ],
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
    final queue = List<TrackDto>.from(state.queue);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Up Next (${queue.length}) — Drag to Reorder',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: tokens.textPrimary),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: queue.isEmpty
                ? Center(
                    child: Text('Queue is empty', style: TextStyle(color: tokens.textSecondary)),
                  )
                : ReorderableListView.builder(
                    itemCount: queue.length,
                    onReorderItem: (oldIndex, newIndex) {
                      final item = queue.removeAt(oldIndex);
                      queue.insert(newIndex, item);
                      int? nextIdx = state.queueIndex;
                      if (nextIdx != null) {
                        if (nextIdx == oldIndex) {
                          nextIdx = newIndex;
                        } else if (oldIndex < nextIdx && newIndex >= nextIdx) {
                          nextIdx -= 1;
                        } else if (oldIndex > nextIdx && newIndex <= nextIdx) {
                          nextIdx += 1;
                        }
                      }
                      bridge.sendCommand({
                        'cmd': 'set_queue',
                        'queue': queue.map((e) => e.toQueuedJson()).toList(),
                        'queue_index': nextIdx,
                      });
                    },
                    itemBuilder: (context, index) {
                      final t = queue[index];
                      final isCur = state.queueIndex == index;
                      return ListTile(
                        key: ValueKey('q_${t.path}_$index'),
                        dense: true,
                        selected: isCur,
                        selectedColor: tokens.accent,
                        leading: Text('${index + 1}', style: TextStyle(color: tokens.textSecondary)),
                        title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => bridge.resolveAndPlay(
                          t,
                          queue: queue,
                          queueIndex: index,
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
