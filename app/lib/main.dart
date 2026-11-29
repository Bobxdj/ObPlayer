import 'dart:async';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'ffi/obplayer_ffi.dart';
import 'screens/home_screen.dart';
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
  List<PlaylistDto> _playlists = const [];
  int _navIndex = 0;
  final List<int> _backStack = [];
  final List<int> _forwardStack = [];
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
      final playlists = bridge.listPlaylists();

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
        _playlists = playlists;
        _tokens = _tokens.copyWith(reduceEffects: vs.lowGpuMode);
      });
      _ticker.start();
      _stateTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!mounted || _bridge == null) return;
        final nextState = _bridge!.getState();
        _handleNativeEvents(_bridge!.pollNativeEvents());
        _syncIntegrations(nextState);
        if (_shouldRebuildForState(_state, nextState)) {
          setState(() {
            _state = nextState;
          });
        } else {
          _state = nextState;
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() => _initError = e.toString());
      }
    }
  }

  void _refreshPlaylists() {
    final bridge = _bridge;
    if (bridge == null || !mounted) return;
    final next = bridge.listPlaylists();
    setState(() => _playlists = next);
  }

  bool _shouldRebuildForState(PlaybackStateDto prev, PlaybackStateDto next) {
    return prev.isPlaying != next.isPlaying ||
        prev.muted != next.muted ||
        (prev.volume - next.volume).abs() > 1e-4 ||
        prev.currentTrack?.id != next.currentTrack?.id ||
        prev.currentTrack?.path != next.currentTrack?.path ||
        prev.queueIndex != next.queueIndex ||
        prev.queueVersion != next.queueVersion ||
        prev.outputMode != next.outputMode ||
        prev.selectedDevice != next.selectedDevice ||
        prev.sampleRate != next.sampleRate ||
        prev.channels != next.channels ||
        (prev.playbackSpeed - next.playbackSpeed).abs() > 1e-4 ||
        prev.repeatMode != next.repeatMode ||
        prev.sleepTimerActive != next.sleepTimerActive ||
        prev.sleepTimerEndOfTrack != next.sleepTimerEndOfTrack ||
        prev.statusMessage != next.statusMessage;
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

  void _navigateTo(int idx) {
    if (idx == _navIndex) return;
    setState(() {
      _theaterMode = false;
      _backStack.add(_navIndex);
      if (_backStack.length > 25) _backStack.removeAt(0);
      _forwardStack.clear();
      _navIndex = idx;
    });
  }

  void _navigateBack() {
    if (_backStack.isEmpty) return;
    setState(() {
      _forwardStack.add(_navIndex);
      _navIndex = _backStack.removeLast();
    });
  }

  void _navigateForward() {
    if (_forwardStack.isEmpty) return;
    setState(() {
      _backStack.add(_navIndex);
      _navIndex = _forwardStack.removeLast();
    });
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
                          backgroundColor: const Color(0xFF1B1A1A),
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
                                        if (tk.surfaceMode != SurfaceMode.solidDark && !tk.reduceEffects)
                                          Positioned.fill(
                                            child: Opacity(
                                              opacity: 0.32,
                                              child: AmbientBackdrop(
                                                telemetry: _bridge!.telemetry,
                                                tokens: tk,
                                              ),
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
                                                    playlists: _playlists,
                                                    tokens: tk,
                                                    selectedIndex: _navIndex,
                                                    onSelect: _navigateTo,
                                                    onOpenPalette: _openCommandPalette,
                                                    onToggleMini: _toggleMiniPlayer,
                                                    onHideToTray: () => _bridge?.hideToTray(),
                                                  ),
                                                  Expanded(
                                                    child: Column(
                                                      children: [
                                                        _TopToolbar(
                                                          canBack: _backStack.isNotEmpty,
                                                          canForward: _forwardStack.isNotEmpty,
                                                          onBack: _navigateBack,
                                                          onForward: _navigateForward,
                                                          onOpenHistory: () => _navigateTo(5),
                                                          onOpenSettings: () => _navigateTo(6),
                                                        ),
                                                        Expanded(
                                                          child: AnimatedSwitcher(
                                                            duration: const Duration(milliseconds: 180),
                                                            child: switch (_navIndex) {
                                                              0 => HomeScreen(
                                                                  key: const ValueKey('home'),
                                                                  bridge: _bridge!,
                                                                  state: _state,
                                                                  tokens: tk,
                                                                  onOpenLibrary: () => _navigateTo(2),
                                                                  onOpenPlaylists: () => _navigateTo(3),
                                                                  onOpenNowPlaying: () => _navigateTo(1),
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
                                                              2 => LibraryScreen(
                                                                  key: const ValueKey('lib'),
                                                                  bridge: _bridge!,
                                                                  state: _state,
                                                                  tokens: tk,
                                                                  onPlaylistsChanged: _refreshPlaylists,
                                                                ),
                                                              3 => PlaylistsScreen(
                                                                  key: const ValueKey('playlists'),
                                                                  bridge: _bridge!,
                                                                  tokens: tk,
                                                                  onPlaylistsChanged: _refreshPlaylists,
                                                                ),
                                                              4 => PodcastsScreen(
                                                                  key: const ValueKey('podcasts'),
                                                                  bridge: _bridge!,
                                                                  state: _state,
                                                                  tokens: tk,
                                                                ),
                                                              5 => _QueueView(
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
                                                ],
                                              ),
                                            ),
                                            PlayerBar(
                                              bridge: _bridge!,
                                              state: _state,
                                              tokens: tk,
                                              onOpenTheater: _toggleTheaterMode,
                                              onOpenNowPlaying: () => _navigateTo(1),
                                              onOpenQueue: () => _navigateTo(5),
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

class _TopToolbar extends StatelessWidget {
  final bool canBack;
  final bool canForward;
  final VoidCallback onBack;
  final VoidCallback onForward;
  final VoidCallback onOpenHistory;
  final VoidCallback onOpenSettings;

  const _TopToolbar({
    required this.canBack,
    required this.canForward,
    required this.onBack,
    required this.onForward,
    required this.onOpenHistory,
    required this.onOpenSettings,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 62,
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Back',
            icon: Icon(
              Icons.chevron_left_rounded,
              size: 24,
              color: canBack ? const Color(0xFFE1DCDA) : const Color(0xFF5D5652),
            ),
            onPressed: canBack ? onBack : null,
          ),
          IconButton(
            tooltip: 'Forward',
            icon: Icon(
              Icons.chevron_right_rounded,
              size: 24,
              color: canForward ? const Color(0xFFE1DCDA) : const Color(0xFF5D5652),
            ),
            onPressed: canForward ? onForward : null,
          ),
          const SizedBox(width: 14),
          const Text(
            'Your music. Your world.',
            style: TextStyle(
              fontSize: 13,
              color: Color(0xFFAAA09B),
              letterSpacing: -0.2,
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Queue & Listening History',
            icon: const Icon(Icons.history_rounded, size: 21, color: Color(0xFFDED8D4)),
            onPressed: onOpenHistory,
          ),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Settings & Health',
            icon: const Icon(Icons.tune_rounded, size: 21, color: Color(0xFFDED8D4)),
            onPressed: onOpenSettings,
          ),
        ],
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  final List<PlaylistDto> playlists;
  final ObTokens tokens;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback onOpenPalette;
  final VoidCallback onToggleMini;
  final VoidCallback onHideToTray;

  const _Sidebar({
    required this.playlists,
    required this.tokens,
    required this.selectedIndex,
    required this.onSelect,
    required this.onOpenPalette,
    required this.onToggleMini,
    required this.onHideToTray,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 230,
      decoration: const BoxDecoration(
        color: Color(0xFF252323),
        border: Border(right: BorderSide(color: Color(0xFF3A3635))),
      ),
      padding: const EdgeInsets.fromLTRB(12, 22, 12, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
            child: Row(
              children: [
                Icon(Icons.graphic_eq_rounded, color: tokens.textPrimary, size: 24),
                const SizedBox(width: 10),
                const Text(
                  'ObPlayer',
                  style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                    color: Color(0xFFF5F3F1),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          InkWell(
            borderRadius: BorderRadius.circular(7),
            onTap: onOpenPalette,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF171616),
                borderRadius: BorderRadius.circular(7),
              ),
              child: const Row(
                children: [
                  Icon(Icons.search_rounded, size: 17, color: Color(0xFFA8A19D)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Search',
                      style: TextStyle(fontSize: 13, color: Color(0xFFA8A19D)),
                    ),
                  ),
                  Text('Ctrl+K', style: TextStyle(fontSize: 10.5, color: Color(0xFF7B7470))),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),

          Expanded(
            child: ListView(
              children: [
                _SidebarNavTile(
                  icon: Icons.home_rounded,
                  label: 'Home',
                  selected: selectedIndex == 0,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(0),
                ),
                _SidebarNavTile(
                  icon: Icons.lyrics_rounded,
                  label: 'Now Playing',
                  selected: selectedIndex == 1,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(1),
                ),
                const SizedBox(height: 18),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Text(
                    'Library',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFA49B96),
                    ),
                  ),
                ),
                _SidebarNavTile(
                  icon: Icons.history_rounded,
                  label: 'Recently added',
                  selected: false,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(2),
                ),
                _SidebarNavTile(
                  icon: Icons.person_outline_rounded,
                  label: 'Artists',
                  selected: false,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(2),
                ),
                _SidebarNavTile(
                  icon: Icons.album_outlined,
                  label: 'Albums',
                  selected: false,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(2),
                ),
                _SidebarNavTile(
                  icon: Icons.music_note_rounded,
                  label: 'Songs',
                  selected: selectedIndex == 2,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(2),
                ),
                _SidebarNavTile(
                  icon: Icons.podcasts_rounded,
                  label: 'Podcasts',
                  selected: selectedIndex == 4,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(4),
                ),
                _SidebarNavTile(
                  icon: Icons.queue_music_rounded,
                  label: 'Queue',
                  selected: selectedIndex == 5,
                  selectedColor: const Color(0xFF4D3033),
                  onTap: () => onSelect(5),
                ),
                const SizedBox(height: 18),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  child: Row(
                    children: [
                      const Text(
                        'Playlists',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFA49B96),
                        ),
                      ),
                      const Spacer(),
                      InkWell(
                        borderRadius: BorderRadius.circular(4),
                        onTap: () => onSelect(3),
                        child: const Padding(
                          padding: EdgeInsets.all(2),
                          child: Icon(Icons.add_rounded, size: 16, color: Color(0xFFA49B96)),
                        ),
                      ),
                    ],
                  ),
                ),
                if (playlists.isEmpty)
                  _SidebarNavTile(
                    icon: Icons.playlist_play_rounded,
                    label: 'All Playlists',
                    selected: selectedIndex == 3,
                    selectedColor: const Color(0xFF4D3033),
                    onTap: () => onSelect(3),
                  )
                else
                  for (final pl in playlists.take(5))
                    _SidebarNavTile(
                      icon: Icons.playlist_play_rounded,
                      label: pl.name,
                      selected: selectedIndex == 3,
                      selectedColor: const Color(0xFF4D3033),
                      onTap: () => onSelect(3),
                    ),
              ],
            ),
          ),

          const Divider(color: Color(0xFF3A3635), height: 14),
          _SidebarNavTile(
            icon: Icons.tune_rounded,
            label: 'Settings',
            selected: selectedIndex == 6,
            selectedColor: const Color(0xFF4D3033),
            onTap: () => onSelect(6),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: onToggleMini,
                  icon: const Icon(Icons.picture_in_picture_alt_rounded, size: 14),
                  label: const Text('Mini', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: 'Hide to System Tray',
                icon: const Icon(Icons.visibility_off_rounded, size: 17, color: Color(0xFFA69B94)),
                onPressed: onHideToTray,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SidebarNavTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final Color selectedColor;
  final VoidCallback onTap;

  const _SidebarNavTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.selectedColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: selected ? selectedColor : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 19,
                color: selected ? Colors.white : const Color(0xFFDED8D4),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? Colors.white : const Color(0xFFDED8D4),
                    letterSpacing: -0.2,
                  ),
                ),
              ),
            ],
          ),
        ),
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
