import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/liquid_glass_surface.dart';

const List<String> _bandLabels = [
  '31Hz', '62Hz', '125Hz', '250Hz', '500Hz',
  '1kHz', '2kHz', '4kHz', '8kHz', '16kHz',
];

class SettingsScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final ValueChanged<ObTokens>? onTokensChanged;
  final MediaVisualSettingsDto? visualSettings;
  final ValueChanged<MediaVisualSettingsDto>? onVisualSettingsChanged;

  const SettingsScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    this.onTokensChanged,
    this.visualSettings,
    this.onVisualSettingsChanged,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  List<AudioDeviceInfo> _devices = [];
  List<HifiInstanceDto> _hifiInstances = [];
  OnlineSettingsDto _online = const OnlineSettingsDto();
  int _cacheBytes = 0;
  final TextEditingController _hifiUrlCtrl = TextEditingController();
  List<ApiHealthItem> _health = [];
  List<DebugLogEntry> _logs = [];
  bool _checkingHealth = false;

  @override
  void initState() {
    super.initState();
    _devices = widget.bridge.listDevices();
    _reloadOnline();
    _logs = widget.bridge.getDebugLogs();
  }

  @override
  void dispose() {
    _hifiUrlCtrl.dispose();
    super.dispose();
  }

  void _reloadOnline() {
    setState(() {
      _hifiInstances = widget.bridge.listHifiInstances();
      _online = widget.bridge.getOnlineSettings();
      _cacheBytes = widget.bridge.cacheBytes();
    });
  }

  void _updateOnline(OnlineSettingsDto next) {
    widget.bridge.saveOnlineSettings(next);
    setState(() => _online = next);
  }

  void _sendEq(EqConfig eq) {
    widget.bridge.sendCommand({'cmd': 'set_eq', 'eq': eq.toJson()});
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final st = widget.state;
    final eq = st.eq;
    final activeDeviceName = st.selectedDevice ??
        _devices.where((d) => d.isDefault).map((d) => d.name).firstOrNull ??
        'Default';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Audio Engine & DSP',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: tk.textPrimary),
          ),
          const SizedBox(height: 18),

          // Visual Surface Mode (Solid Dark | Frosted Blur | Liquid Glass)
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: 'Visual Surface & Effects',
            child: Row(
              children: [
                const Text('Surface Mode: '),
                const SizedBox(width: 12),
                SegmentedButton<SurfaceMode>(
                  segments: const [
                    ButtonSegment(value: SurfaceMode.solidDark, label: Text('Solid Dark')),
                    ButtonSegment(value: SurfaceMode.frostedBlur, label: Text('Frosted Blur')),
                    ButtonSegment(value: SurfaceMode.liquidGlass, label: Text('Liquid Glass')),
                  ],
                  selected: {tk.surfaceMode},
                  onSelectionChanged: (s) {
                    widget.onTokensChanged?.call(tk.copyWith(surfaceMode: s.first));
                  },
                ),
                const Spacer(),
                Checkbox(
                  value: tk.reduceEffects,
                  onChanged: (v) {
                    widget.onTokensChanged?.call(tk.copyWith(reduceEffects: v ?? false));
                  },
                ),
                const Text('Reduce Effects'),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Output Device & Mode
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: 'Output Device & Bit-Perfect Mode',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('Output Mode: '),
                    const SizedBox(width: 12),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'shared', label: Text('Shared Mode')),
                        ButtonSegment(value: 'wasapi_exclusive', label: Text('WASAPI Exclusive')),
                      ],
                      selected: {st.outputMode},
                      onSelectionChanged: (s) {
                        widget.bridge.sendCommand({'cmd': 'set_output_mode', 'mode': s.first});
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const Text('Device: '),
                    const SizedBox(width: 12),
                    Expanded(
                      child: DropdownButtonFormField<String?>(
                        initialValue: _devices.any((d) => d.name == st.selectedDevice)
                            ? st.selectedDevice
                            : null,
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: tk.bgBase,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        items: [
                          const DropdownMenuItem<String?>(
                            value: null,
                            child: Text('System Default Device'),
                          ),
                          ..._devices.map((d) => DropdownMenuItem<String?>(
                                value: d.name,
                                child: Text(d.isDefault ? '${d.name} (Default)' : d.name),
                              )),
                        ],
                        onChanged: (dev) {
                          widget.bridge.sendCommand({'cmd': 'set_output_device', 'device': dev});
                          final preset = widget.bridge.loadDeviceEq(dev ?? activeDeviceName);
                          if (preset != null) {
                            _sendEq(preset);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.refresh_rounded),
                      tooltip: 'Refresh Devices',
                      onPressed: () => setState(() => _devices = widget.bridge.listDevices()),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // ReplayGain & Crossfade
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: 'ReplayGain & Smart Crossfade',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('ReplayGain: '),
                    const SizedBox(width: 12),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'off', label: Text('Off')),
                        ButtonSegment(value: 'track', label: Text('Track')),
                        ButtonSegment(value: 'album', label: Text('Album')),
                      ],
                      selected: {st.replayGainMode},
                      onSelectionChanged: (s) {
                        widget.bridge.sendCommand({
                          'cmd': 'set_replay_gain',
                          'mode': s.first,
                          'preamp_db': st.replayGainPreampDb,
                        });
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text('Crossfade (${st.crossfadeSecs.toStringAsFixed(1)}s): '),
                    Expanded(
                      child: Slider(
                        min: 0.0,
                        max: 12.0,
                        divisions: 24,
                        value: st.crossfadeSecs.clamp(0.0, 12.0),
                        onChanged: (v) {
                          widget.bridge.sendCommand({
                            'cmd': 'set_crossfade',
                            'secs': v,
                            'smart': st.smartCrossfade,
                          });
                        },
                      ),
                    ),
                    Checkbox(
                      value: st.smartCrossfade,
                      onChanged: (v) {
                        widget.bridge.sendCommand({
                          'cmd': 'set_crossfade',
                          'secs': st.crossfadeSecs,
                          'smart': v ?? true,
                        });
                      },
                    ),
                    const Text('Smart (off for albums)'),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // 10-Band Parametric EQ
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: '10-Band Parametric Equalizer ($activeDeviceName)',
            child: Column(
              children: [
                Row(
                  children: [
                    Switch(
                      value: eq.enabled,
                      onChanged: (v) => _sendEq(EqConfig(
                        enabled: v,
                        preampDb: eq.preampDb,
                        bandsDb: eq.bandsDb,
                        qFactors: eq.qFactors,
                      )),
                    ),
                    const Text('Enable EQ'),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        widget.bridge.saveDeviceEq(activeDeviceName, eq);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Saved EQ preset for $activeDeviceName')),
                        );
                      },
                      child: const Text('Save Device Preset'),
                    ),
                    TextButton(
                      onPressed: () => _sendEq(EqConfig(enabled: eq.enabled)),
                      child: const Text('Reset Flat'),
                    ),
                  ],
                ),
                Row(
                  children: [
                    SizedBox(
                      width: 80,
                      child: Text('Preamp ${eq.preampDb.toStringAsFixed(1)}dB',
                          style: const TextStyle(fontSize: 11.5)),
                    ),
                    Expanded(
                      child: Slider(
                        min: -12.0,
                        max: 12.0,
                        value: eq.preampDb.clamp(-12.0, 12.0),
                        onChanged: (v) => _sendEq(EqConfig(
                          enabled: eq.enabled,
                          preampDb: v,
                          bandsDb: eq.bandsDb,
                          qFactors: eq.qFactors,
                        )),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 180,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: List.generate(10, (i) {
                      final val = eq.bandsDb[i].clamp(-12.0, 12.0);
                      return Column(
                        children: [
                          Text('${val >= 0 ? '+' : ''}${val.toStringAsFixed(1)}',
                              style: TextStyle(fontSize: 10, color: tk.textSecondary)),
                          Expanded(
                            child: RotatedBox(
                              quarterTurns: 3,
                              child: Slider(
                                min: -12.0,
                                max: 12.0,
                                value: val,
                                onChanged: (v) {
                                  final next = List<double>.from(eq.bandsDb);
                                  next[i] = v;
                                  _sendEq(EqConfig(
                                    enabled: eq.enabled,
                                    preampDb: eq.preampDb,
                                    bandsDb: next,
                                    qFactors: eq.qFactors,
                                  ));
                                },
                              ),
                            ),
                          ),
                          Text(_bandLabels[i],
                              style: TextStyle(fontSize: 10.5, color: tk.textSecondary)),
                        ],
                      );
                    }),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Hybrid Streaming, Cache & HiFi API Instances
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: 'Hybrid Streaming, Disk Cache & HiFi Instances',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('Stream Quality: '),
                    const SizedBox(width: 12),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'hi_res_flac', label: Text('Hi-Res FLAC')),
                        ButtonSegment(value: 'high', label: Text('High')),
                        ButtonSegment(value: 'data_saver', label: Text('Data Saver')),
                      ],
                      selected: {_online.streamQuality},
                      onSelectionChanged: (s) => _updateOnline(OnlineSettingsDto(
                        streamQuality: s.first,
                        cacheMaxGb: _online.cacheMaxGb,
                        offlineMode: _online.offlineMode,
                        sponsorblockEnabled: _online.sponsorblockEnabled,
                      )),
                    ),
                    const Spacer(),
                    Checkbox(
                      value: _online.offlineMode,
                      onChanged: (v) => _updateOnline(OnlineSettingsDto(
                        streamQuality: _online.streamQuality,
                        cacheMaxGb: _online.cacheMaxGb,
                        offlineMode: v ?? false,
                        sponsorblockEnabled: _online.sponsorblockEnabled,
                      )),
                    ),
                    const Text('Offline Mode'),
                    const SizedBox(width: 12),
                    Checkbox(
                      value: _online.sponsorblockEnabled,
                      onChanged: (v) => _updateOnline(OnlineSettingsDto(
                        streamQuality: _online.streamQuality,
                        cacheMaxGb: _online.cacheMaxGb,
                        offlineMode: _online.offlineMode,
                        sponsorblockEnabled: v ?? true,
                      )),
                    ),
                    const Text('SponsorBlock'),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text(
                      'Audio Cache: ${(_cacheBytes / (1024 * 1024)).toStringAsFixed(1)} MB / ${_online.cacheMaxGb.toStringAsFixed(0)} GB',
                    ),
                    Expanded(
                      child: Slider(
                        min: 1.0,
                        max: 10.0,
                        divisions: 9,
                        value: _online.cacheMaxGb.clamp(1.0, 10.0),
                        onChanged: (v) => _updateOnline(OnlineSettingsDto(
                          streamQuality: _online.streamQuality,
                          cacheMaxGb: v,
                          offlineMode: _online.offlineMode,
                          sponsorblockEnabled: _online.sponsorblockEnabled,
                        )),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        widget.bridge.clearCache();
                        _reloadOnline();
                      },
                      child: const Text('Clear Cache'),
                    ),
                  ],
                ),
                const Divider(height: 18),
                const Text('Monochrome / HiFi API Instances (Auto-Failover):',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                for (final inst in _hifiInstances)
                  Row(
                    children: [
                      Checkbox(
                        value: inst.enabled,
                        onChanged: (v) {
                          widget.bridge.upsertHifiInstance(
                            inst.url,
                            priority: inst.priority,
                            enabled: v ?? true,
                          );
                          _reloadOnline();
                        },
                      ),
                      Expanded(child: Text(inst.url, style: const TextStyle(fontSize: 12.5))),
                      IconButton(
                        icon: const Icon(Icons.delete_outline_rounded, size: 18),
                        onPressed: () {
                          widget.bridge.removeHifiInstance(inst.url);
                          _reloadOnline();
                        },
                      ),
                    ],
                  ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _hifiUrlCtrl,
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: 'https://custom-hifi-instance.example',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () {
                        final u = _hifiUrlCtrl.text.trim();
                        if (u.isEmpty) return;
                        widget.bridge.upsertHifiInstance(u, priority: _hifiInstances.length);
                        _hifiUrlCtrl.clear();
                        _reloadOnline();
                      },
                      child: const Text('Add Instance'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Lyrics & Animated Artwork / Low-GPU Mode
          if (widget.visualSettings != null)
            _SectionCard(
              tokens: tk,
              telemetry: widget.bridge.telemetry,
              title: 'Lyrics, Animated Covers & Low-GPU Mode',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text('Animated Cover Priority: '),
                      const SizedBox(width: 10),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                              value: 'spotify_canvas_first', label: Text('Spotify Canvas First')),
                          ButtonSegment(
                              value: 'apple_music_first', label: Text('Apple Music First')),
                        ],
                        selected: {widget.visualSettings!.artworkPriority},
                        onSelectionChanged: (s) {
                          final vs = widget.visualSettings!;
                          widget.onVisualSettingsChanged?.call(MediaVisualSettingsDto(
                            artworkPriority: s.first,
                            lyricsOffsetMs: vs.lyricsOffsetMs,
                            lowGpuMode: vs.lowGpuMode,
                            autoPauseGpuOnMinimize: vs.autoPauseGpuOnMinimize,
                          ));
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Checkbox(
                        value: widget.visualSettings!.lowGpuMode,
                        onChanged: (v) {
                          final vs = widget.visualSettings!;
                          widget.onVisualSettingsChanged?.call(MediaVisualSettingsDto(
                            artworkPriority: vs.artworkPriority,
                            lyricsOffsetMs: vs.lyricsOffsetMs,
                            lowGpuMode: v ?? false,
                            autoPauseGpuOnMinimize: vs.autoPauseGpuOnMinimize,
                          ));
                        },
                      ),
                      const Text('Low-GPU / Background Game Mode'),
                      const SizedBox(width: 16),
                      Checkbox(
                        value: widget.visualSettings!.autoPauseGpuOnMinimize,
                        onChanged: (v) {
                          final vs = widget.visualSettings!;
                          widget.onVisualSettingsChanged?.call(MediaVisualSettingsDto(
                            artworkPriority: vs.artworkPriority,
                            lyricsOffsetMs: vs.lyricsOffsetMs,
                            lowGpuMode: vs.lowGpuMode,
                            autoPauseGpuOnMinimize: v ?? true,
                          ));
                        },
                      ),
                      const Text('Auto-pause GPU animations when minimized'),
                    ],
                  ),
                ],
              ),
            ),
          const SizedBox(height: 16),

          // API Health & Debug Log Panel
          _SectionCard(
            tokens: tk,
            telemetry: widget.bridge.telemetry,
            title: 'API Health & Debug Logs',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: _checkingHealth
                          ? null
                          : () async {
                              setState(() => _checkingHealth = true);
                              final res = await widget.bridge.checkApiHealth();
                              if (mounted) {
                                setState(() {
                                  _health = res;
                                  _logs = widget.bridge.getDebugLogs();
                                  _checkingHealth = false;
                                });
                              }
                            },
                      icon: const Icon(Icons.health_and_safety_rounded, size: 18),
                      label: Text(_checkingHealth ? 'Checking...' : 'Check API Health'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () => setState(() => _logs = widget.bridge.getDebugLogs()),
                      child: const Text('Refresh Logs'),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () {
                        widget.bridge.clearDebugLogs();
                        setState(() => _logs = []);
                      },
                      child: const Text('Clear Logs'),
                    ),
                  ],
                ),
                if (_health.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: _health
                        .map((h) => Chip(
                              avatar: Icon(
                                h.online ? Icons.check_circle : Icons.error_outline,
                                size: 16,
                                color: h.online ? Colors.greenAccent : Colors.redAccent,
                              ),
                              label: Text('${h.name} (${h.latencyMs}ms)'),
                            ))
                        .toList(),
                  ),
                ],
                const SizedBox(height: 12),
                Container(
                  height: 140,
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: tk.bgBase,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tk.borderSubtle),
                  ),
                  child: _logs.isEmpty
                      ? Text('No debug log entries yet.',
                          style: TextStyle(fontSize: 12, color: tk.textSecondary))
                      : ListView.builder(
                          itemCount: _logs.length,
                          itemBuilder: (_, i) {
                            final e = _logs[_logs.length - 1 - i];
                            return Text(
                              '[${e.timestamp}] ${e.level} (${e.component}): ${e.message}',
                              style: TextStyle(fontSize: 11.5, color: tk.textSecondary),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final ObTokens tokens;
  final TelemetryNotifier? telemetry;
  final String title;
  final Widget child;

  const _SectionCard({
    required this.tokens,
    this.telemetry,
    required this.title,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return LiquidGlassSurface(
      tokens: tokens,
      telemetry: telemetry,
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      borderRadius: 14,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 14,
                color: tokens.textPrimary,
              )),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}
