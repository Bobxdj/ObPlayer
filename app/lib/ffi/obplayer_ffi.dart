import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

const int kTelemetryLen = 36;

// --- C-ABI Native Signatures ---
typedef _InitNative = Pointer<Void> Function(Pointer<Utf8>);
typedef _InitDart = Pointer<Void> Function(Pointer<Utf8>);

typedef _ShutdownNative = Void Function(Pointer<Void>);
typedef _ShutdownDart = void Function(Pointer<Void>);

typedef _FreeStringNative = Void Function(Pointer<Utf8>);
typedef _FreeStringDart = void Function(Pointer<Utf8>);

typedef _FreeBytesNative = Void Function(Pointer<Uint8>, IntPtr);
typedef _FreeBytesDart = void Function(Pointer<Uint8>, int);

typedef _PollTelemetryNative = Void Function(Pointer<Void>, Pointer<Float>);
typedef _PollTelemetryDart = void Function(Pointer<Void>, Pointer<Float>);

typedef _GetStrNative = Pointer<Utf8> Function(Pointer<Void>);
typedef _GetStrDart = Pointer<Utf8> Function(Pointer<Void>);

typedef _ScanFolderNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _ScanFolderDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);

typedef _QueryTracksNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Int64, Int64);
typedef _QueryTracksDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int, int);

typedef _TrackCountNative = Int64 Function(Pointer<Void>);
typedef _TrackCountDart = int Function(Pointer<Void>);

typedef _LoadThumbNative = Pointer<Uint8> Function(Pointer<Utf8>, Uint32, Pointer<IntPtr>);
typedef _LoadThumbDart = Pointer<Uint8> Function(Pointer<Utf8>, int, Pointer<IntPtr>);

typedef _CmdJsonNative = Int32 Function(Pointer<Void>, Pointer<Utf8>);
typedef _CmdJsonDart = int Function(Pointer<Void>, Pointer<Utf8>);

typedef _SaveSessionNative = Int32 Function(Pointer<Void>);
typedef _SaveSessionDart = int Function(Pointer<Void>);

typedef _SaveDeviceEqNative = Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>);
typedef _SaveDeviceEqDart = int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>);

typedef _LoadDeviceEqNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _LoadDeviceEqDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);

typedef _PickFolderNative = Pointer<Utf8> Function();
typedef _PickFolderDart = Pointer<Utf8> Function();

DynamicLibrary _openObPlayerLib() {
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = [
    '$exeDir\\obplayer_ffi.dll',
    'd:\\obPlayer\\target\\release\\obplayer_ffi.dll',
    'd:\\obPlayer\\target\\debug\\obplayer_ffi.dll',
    'obplayer_ffi.dll',
  ];
  for (final path in candidates) {
    if (File(path).existsSync()) {
      return DynamicLibrary.open(path);
    }
  }
  return DynamicLibrary.open('obplayer_ffi.dll');
}

/// 60-120 Hz zero-allocation telemetry notifier driving CustomPainters without setState.
class TelemetryNotifier extends ChangeNotifier {
  final Float32List frame = Float32List(kTelemetryLen);

  double get position => frame[0];
  double get duration => frame[1];
  bool get isPlaying => frame[2] > 0.5;
  double get bass => frame[3];

  void updateFrom(Pointer<Float> ptr) {
    for (int i = 0; i < kTelemetryLen; i++) {
      frame[i] = ptr[i];
    }
    notifyListeners();
  }
}

// --- DTOs ---
class ReplayGainInfo {
  final double? trackGainDb;
  final double? albumGainDb;
  final double? trackPeak;
  final double? albumPeak;

  const ReplayGainInfo({
    this.trackGainDb,
    this.albumGainDb,
    this.trackPeak,
    this.albumPeak,
  });

  factory ReplayGainInfo.fromJson(Map<String, dynamic> j) => ReplayGainInfo(
        trackGainDb: (j['track_gain_db'] as num?)?.toDouble(),
        albumGainDb: (j['album_gain_db'] as num?)?.toDouble(),
        trackPeak: (j['track_peak'] as num?)?.toDouble(),
        albumPeak: (j['album_peak'] as num?)?.toDouble(),
      );

  Map<String, dynamic> toJson() => {
        'track_gain_db': trackGainDb,
        'album_gain_db': albumGainDb,
        'track_peak': trackPeak,
        'album_peak': albumPeak,
      };
}

class TrackDto {
  final int id;
  final String path;
  final String title;
  final String artist;
  final String album;
  final String albumArtist;
  final String genre;
  final int? year;
  final int? trackNumber;
  final int? discNumber;
  final double durationSecs;
  final int? sampleRate;
  final int? bitDepth;
  final int? bitrateKbps;
  final String format;
  final ReplayGainInfo replayGain;

  const TrackDto({
    required this.id,
    required this.path,
    required this.title,
    required this.artist,
    required this.album,
    required this.albumArtist,
    required this.genre,
    this.year,
    this.trackNumber,
    this.discNumber,
    required this.durationSecs,
    this.sampleRate,
    this.bitDepth,
    this.bitrateKbps,
    required this.format,
    required this.replayGain,
  });

  factory TrackDto.fromJson(Map<String, dynamic> j) => TrackDto(
        id: (j['id'] as num?)?.toInt() ?? 0,
        path: j['path'] as String? ?? '',
        title: j['title'] as String? ?? 'Unknown',
        artist: j['artist'] as String? ?? 'Unknown Artist',
        album: j['album'] as String? ?? 'Unknown Album',
        albumArtist: j['album_artist'] as String? ?? '',
        genre: j['genre'] as String? ?? '',
        year: (j['year'] as num?)?.toInt(),
        trackNumber: (j['track_number'] as num?)?.toInt(),
        discNumber: (j['disc_number'] as num?)?.toInt(),
        durationSecs: (j['duration_secs'] as num?)?.toDouble() ?? 0.0,
        sampleRate: (j['sample_rate'] as num?)?.toInt(),
        bitDepth: (j['bit_depth'] as num?)?.toInt(),
        bitrateKbps: (j['bitrate_kbps'] as num?)?.toInt(),
        format: j['format'] as String? ?? '',
        replayGain: j['replay_gain'] is Map<String, dynamic>
            ? ReplayGainInfo.fromJson(j['replay_gain'] as Map<String, dynamic>)
            : const ReplayGainInfo(),
      );

  Map<String, dynamic> toQueuedJson() => {
        'id': id,
        'path': path,
        'title': title,
        'artist': artist,
        'album': album,
        'album_artist': albumArtist,
        'track_number': trackNumber,
        'disc_number': discNumber,
        'duration_secs': durationSecs,
        'replay_gain': replayGain.toJson(),
      };
}

class EqConfig {
  final bool enabled;
  final double preampDb;
  final List<double> bandsDb;
  final List<double> qFactors;

  EqConfig({
    this.enabled = false,
    this.preampDb = 0.0,
    List<double>? bandsDb,
    List<double>? qFactors,
  })  : bandsDb = bandsDb ?? List<double>.filled(10, 0.0),
        qFactors = qFactors ?? List<double>.filled(10, 1.414);

  factory EqConfig.fromJson(Map<String, dynamic> j) => EqConfig(
        enabled: j['enabled'] as bool? ?? false,
        preampDb: (j['preamp_db'] as num?)?.toDouble() ?? 0.0,
        bandsDb: (j['bands_db'] as List<dynamic>?)
                ?.map((e) => (e as num).toDouble())
                .toList() ??
            List<double>.filled(10, 0.0),
        qFactors: (j['q_factors'] as List<dynamic>?)
                ?.map((e) => (e as num).toDouble())
                .toList() ??
            List<double>.filled(10, 1.414),
      );

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'preamp_db': preampDb,
        'bands_db': bandsDb,
        'q_factors': qFactors,
      };
}

class AudioDeviceInfo {
  final String id;
  final String name;
  final bool isDefault;

  const AudioDeviceInfo({
    required this.id,
    required this.name,
    required this.isDefault,
  });

  factory AudioDeviceInfo.fromJson(Map<String, dynamic> j) => AudioDeviceInfo(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        isDefault: j['is_default'] as bool? ?? false,
      );
}

class PlaybackStateDto {
  final bool isPlaying;
  final double positionSecs;
  final double durationSecs;
  final double volume;
  final bool muted;
  final TrackDto? currentTrack;
  final List<TrackDto> queue;
  final int? queueIndex;
  final String outputMode;
  final String? selectedDevice;
  final String replayGainMode;
  final double replayGainPreampDb;
  final double crossfadeSecs;
  final bool smartCrossfade;
  final EqConfig eq;
  final bool sleepTimerActive;
  final double? sleepTimerRemainingSecs;
  final bool sleepTimerEndOfTrack;
  final int sampleRate;
  final int channels;
  final String? statusMessage;

  PlaybackStateDto({
    this.isPlaying = false,
    this.positionSecs = 0.0,
    this.durationSecs = 0.0,
    this.volume = 0.85,
    this.muted = false,
    this.currentTrack,
    this.queue = const [],
    this.queueIndex,
    this.outputMode = 'shared',
    this.selectedDevice,
    this.replayGainMode = 'track',
    this.replayGainPreampDb = 0.0,
    this.crossfadeSecs = 0.0,
    this.smartCrossfade = true,
    EqConfig? eq,
    this.sleepTimerActive = false,
    this.sleepTimerRemainingSecs,
    this.sleepTimerEndOfTrack = false,
    this.sampleRate = 0,
    this.channels = 0,
    this.statusMessage,
  }) : eq = eq ?? EqConfig();

  factory PlaybackStateDto.fromJson(Map<String, dynamic> j) => PlaybackStateDto(
        isPlaying: j['is_playing'] as bool? ?? false,
        positionSecs: (j['position_secs'] as num?)?.toDouble() ?? 0.0,
        durationSecs: (j['duration_secs'] as num?)?.toDouble() ?? 0.0,
        volume: (j['volume'] as num?)?.toDouble() ?? 0.85,
        muted: j['muted'] as bool? ?? false,
        currentTrack: j['current_track'] is Map<String, dynamic>
            ? TrackDto.fromJson(j['current_track'] as Map<String, dynamic>)
            : null,
        queue: (j['queue'] as List<dynamic>?)
                ?.map((e) => TrackDto.fromJson(e as Map<String, dynamic>))
                .toList() ??
            const [],
        queueIndex: (j['queue_index'] as num?)?.toInt(),
        outputMode: j['output_mode'] as String? ?? 'shared',
        selectedDevice: j['selected_device'] as String?,
        replayGainMode: j['replay_gain_mode'] as String? ?? 'track',
        replayGainPreampDb:
            (j['replay_gain_preamp_db'] as num?)?.toDouble() ?? 0.0,
        crossfadeSecs: (j['crossfade_secs'] as num?)?.toDouble() ?? 0.0,
        smartCrossfade: j['smart_crossfade'] as bool? ?? true,
        eq: j['eq'] is Map<String, dynamic>
            ? EqConfig.fromJson(j['eq'] as Map<String, dynamic>)
            : EqConfig(),
        sleepTimerActive: j['sleep_timer_active'] as bool? ?? false,
        sleepTimerRemainingSecs:
            (j['sleep_timer_remaining_secs'] as num?)?.toDouble(),
        sleepTimerEndOfTrack: j['sleep_timer_end_of_track'] as bool? ?? false,
        sampleRate: (j['sample_rate'] as num?)?.toInt() ?? 0,
        channels: (j['channels'] as num?)?.toInt() ?? 0,
        statusMessage: j['status_message'] as String?,
      );
}

// --- Persistent Background Workers (_dbWorker / _thumbWorker) ---
class _WorkerReq {
  final int id;
  final String op;
  final Map<String, dynamic> args;
  final SendPort reply;
  _WorkerReq(this.id, this.op, this.args, this.reply);
}

class _FfiWorker {
  final SendPort _port;
  final Isolate _isolate;
  int _nextId = 1;
  final Map<int, Completer<dynamic>> _pending = {};
  final ReceivePort _rx = ReceivePort();

  _FfiWorker._(this._port, this._isolate) {
    _rx.listen((msg) {
      if (msg is List && msg.length == 2) {
        final id = msg[0] as int;
        final val = msg[1];
        _pending.remove(id)?.complete(val);
      }
    });
  }

  static Future<_FfiWorker> spawn(int handleAddr) async {
    final ready = ReceivePort();
    final iso = await Isolate.spawn(_workerEntry, [ready.sendPort, handleAddr]);
    final sendPort = await ready.first as SendPort;
    ready.close();
    return _FfiWorker._(sendPort, iso);
  }

  Future<dynamic> call(String op, Map<String, dynamic> args) {
    final id = _nextId++;
    final c = Completer<dynamic>();
    _pending[id] = c;
    _port.send(_WorkerReq(id, op, args, _rx.sendPort));
    return c.future;
  }

  void dispose() {
    _rx.close();
    _isolate.kill(priority: Isolate.immediate);
  }

  static void _workerEntry(List<dynamic> init) {
    final SendPort parentReady = init[0] as SendPort;
    final int handleAddr = init[1] as int;
    final handle = Pointer<Void>.fromAddress(handleAddr);

    final lib = _openObPlayerLib();
    final freeStr = lib.lookupFunction<_FreeStringNative, _FreeStringDart>('obplayer_free_string');
    final freeBytes = lib.lookupFunction<_FreeBytesNative, _FreeBytesDart>('obplayer_free_bytes');
    final scanFolder = lib.lookupFunction<_ScanFolderNative, _ScanFolderDart>('obplayer_scan_folder');
    final queryTracks = lib.lookupFunction<_QueryTracksNative, _QueryTracksDart>('obplayer_query_tracks_json');
    final loadThumb = lib.lookupFunction<_LoadThumbNative, _LoadThumbDart>('obplayer_load_thumbnail');

    final rx = ReceivePort();
    parentReady.send(rx.sendPort);

    rx.listen((msg) {
      if (msg is! _WorkerReq) return;
      try {
        switch (msg.op) {
          case 'scan_folder':
            final folderPtr = (msg.args['folder'] as String).toNativeUtf8();
            Pointer<Utf8> resPtr = nullptr;
            try {
              resPtr = scanFolder(handle, folderPtr);
              final res = resPtr == nullptr ? '{}' : resPtr.toDartString();
              msg.reply.send([msg.id, res]);
            } finally {
              calloc.free(folderPtr);
              if (resPtr != nullptr) freeStr(resPtr);
            }
            break;
          case 'query_tracks':
            final searchPtr = (msg.args['search'] as String).toNativeUtf8();
            final limit = msg.args['limit'] as int;
            final offset = msg.args['offset'] as int;
            Pointer<Utf8> resPtr = nullptr;
            try {
              resPtr = queryTracks(handle, searchPtr, limit, offset);
              final res = resPtr == nullptr ? '[]' : resPtr.toDartString();
              msg.reply.send([msg.id, res]);
            } finally {
              calloc.free(searchPtr);
              if (resPtr != nullptr) freeStr(resPtr);
            }
            break;
          case 'load_thumb':
            final pathPtr = (msg.args['path'] as String).toNativeUtf8();
            final maxDim = msg.args['max_dim'] as int;
            final lenPtr = calloc<IntPtr>();
            Pointer<Uint8> bytesPtr = nullptr;
            try {
              bytesPtr = loadThumb(pathPtr, maxDim, lenPtr);
              final len = lenPtr.value;
              if (bytesPtr == nullptr || len <= 0) {
                msg.reply.send([msg.id, null]);
              } else {
                final copy = Uint8List.fromList(bytesPtr.asTypedList(len));
                msg.reply.send([msg.id, copy]);
              }
            } finally {
              calloc.free(pathPtr);
              calloc.free(lenPtr);
              if (bytesPtr != nullptr) freeBytes(bytesPtr, lenPtr.value);
            }
            break;
          default:
            msg.reply.send([msg.id, null]);
        }
      } catch (_) {
        msg.reply.send([msg.id, null]);
      }
    });
  }
}

class ObPlayerBridge {
  final DynamicLibrary _lib;
  final Pointer<Void> _handle;
  final Pointer<Float> _telemetryScratch;
  final TelemetryNotifier telemetry = TelemetryNotifier();

  late final _ShutdownDart _shutdown;
  late final _FreeStringDart _freeString;
  late final _PollTelemetryDart _pollTelemetry;
  late final _GetStrDart _getStateJson;
  late final _GetStrDart _listDevicesJson;
  late final _GetStrDart _listFoldersJson;
  late final _TrackCountDart _trackCount;
  late final _CmdJsonDart _commandJson;
  late final _SaveSessionDart _saveSession;
  late final _SaveDeviceEqDart _saveDeviceEq;
  late final _LoadDeviceEqDart _loadDeviceEq;
  late final _PickFolderDart _pickFolder;

  _FfiWorker? _dbWorker;
  _FfiWorker? _thumbWorker;
  final Map<String, Uint8List?> _thumbCache = {};

  ObPlayerBridge._(this._lib, this._handle)
      : _telemetryScratch = calloc<Float>(kTelemetryLen) {
    _shutdown = _lib.lookupFunction<_ShutdownNative, _ShutdownDart>('obplayer_shutdown');
    _freeString = _lib.lookupFunction<_FreeStringNative, _FreeStringDart>('obplayer_free_string');
    _pollTelemetry = _lib.lookupFunction<_PollTelemetryNative, _PollTelemetryDart>('obplayer_poll_telemetry');
    _getStateJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_state_json');
    _listDevicesJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_devices_json');
    _listFoldersJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_folders_json');
    _trackCount = _lib.lookupFunction<_TrackCountNative, _TrackCountDart>('obplayer_track_count');
    _commandJson = _lib.lookupFunction<_CmdJsonNative, _CmdJsonDart>('obplayer_command_json');
    _saveSession = _lib.lookupFunction<_SaveSessionNative, _SaveSessionDart>('obplayer_save_session');
    _saveDeviceEq = _lib.lookupFunction<_SaveDeviceEqNative, _SaveDeviceEqDart>('obplayer_save_device_eq');
    _loadDeviceEq = _lib.lookupFunction<_LoadDeviceEqNative, _LoadDeviceEqDart>('obplayer_load_device_eq');
    _pickFolder = _lib.lookupFunction<_PickFolderNative, _PickFolderDart>('obplayer_pick_folder');
  }

  static Future<ObPlayerBridge> open({String? dataDir}) async {
    final lib = _openObPlayerLib();
    final initFn = lib.lookupFunction<_InitNative, _InitDart>('obplayer_init');
    final dirPtr = (dataDir ?? '').toNativeUtf8();
    late Pointer<Void> handle;
    try {
      handle = initFn(dirPtr);
    } finally {
      calloc.free(dirPtr);
    }
    if (handle == nullptr) {
      throw StateError('Failed to initialize obplayer_ffi');
    }
    final bridge = ObPlayerBridge._(lib, handle);
    bridge._dbWorker = await _FfiWorker.spawn(handle.address);
    bridge._thumbWorker = await _FfiWorker.spawn(handle.address);
    return bridge;
  }

  void pollTelemetry() {
    _pollTelemetry(_handle, _telemetryScratch);
    telemetry.updateFrom(_telemetryScratch);
  }

  String _takeString(Pointer<Utf8> ptr, {String fallback = ''}) {
    if (ptr == nullptr) return fallback;
    try {
      return ptr.toDartString();
    } finally {
      _freeString(ptr);
    }
  }

  PlaybackStateDto getState() {
    final jsonStr = _takeString(_getStateJson(_handle), fallback: '{}');
    return PlaybackStateDto.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
  }

  List<AudioDeviceInfo> listDevices() {
    final jsonStr = _takeString(_listDevicesJson(_handle), fallback: '[]');
    final list = jsonDecode(jsonStr) as List<dynamic>;
    return list.map((e) => AudioDeviceInfo.fromJson(e as Map<String, dynamic>)).toList();
  }

  List<Map<String, dynamic>> listFolders() {
    final jsonStr = _takeString(_listFoldersJson(_handle), fallback: '[]');
    final list = jsonDecode(jsonStr) as List<dynamic>;
    return list.cast<Map<String, dynamic>>();
  }

  int trackCount() => _trackCount(_handle);

  void sendCommand(Map<String, dynamic> cmd) {
    final ptr = jsonEncode(cmd).toNativeUtf8();
    try {
      _commandJson(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  Future<Map<String, dynamic>> scanFolder(String folder) async {
    final res = await _dbWorker!.call('scan_folder', {'folder': folder}) as String?;
    if (res == null) return {};
    return jsonDecode(res) as Map<String, dynamic>;
  }

  Future<List<TrackDto>> queryTracks({String search = '', int limit = 500, int offset = 0}) async {
    final res = await _dbWorker!.call('query_tracks', {
      'search': search,
      'limit': limit,
      'offset': offset,
    }) as String?;
    if (res == null) return [];
    final list = jsonDecode(res) as List<dynamic>;
    return list.map((e) => TrackDto.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<Uint8List?> loadThumbnail(String path, {int maxDim = 256}) async {
    if (_thumbCache.containsKey(path)) return _thumbCache[path];
    final bytes = await _thumbWorker!.call('load_thumb', {
      'path': path,
      'max_dim': maxDim,
    }) as Uint8List?;
    if (_thumbCache.length > 250) {
      _thumbCache.clear();
    }
    _thumbCache[path] = bytes;
    return bytes;
  }

  void saveSession() => _saveSession(_handle);

  void saveDeviceEq(String device, EqConfig eq) {
    final dPtr = device.toNativeUtf8();
    final ePtr = jsonEncode(eq.toJson()).toNativeUtf8();
    try {
      _saveDeviceEq(_handle, dPtr, ePtr);
    } finally {
      calloc.free(dPtr);
      calloc.free(ePtr);
    }
  }

  EqConfig? loadDeviceEq(String device) {
    final dPtr = device.toNativeUtf8();
    Pointer<Utf8> resPtr = nullptr;
    try {
      resPtr = _loadDeviceEq(_handle, dPtr);
      if (resPtr == nullptr) return null;
      return EqConfig.fromJson(jsonDecode(resPtr.toDartString()) as Map<String, dynamic>);
    } finally {
      calloc.free(dPtr);
      if (resPtr != nullptr) _freeString(resPtr);
    }
  }

  String? pickFolder() {
    final ptr = _pickFolder();
    if (ptr == nullptr) return null;
    final path = _takeString(ptr);
    return path.isEmpty ? null : path;
  }

  void dispose() {
    _dbWorker?.dispose();
    _thumbWorker?.dispose();
    _shutdown(_handle);
    calloc.free(_telemetryScratch);
  }
}
