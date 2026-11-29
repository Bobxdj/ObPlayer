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

// Milestone 2 FFI signatures
typedef _TwoStrNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _TwoStrDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);

typedef _IntOneStrNative = Int32 Function(Pointer<Void>, Pointer<Utf8>);
typedef _IntOneStrDart = int Function(Pointer<Void>, Pointer<Utf8>);

typedef _SpotifyConnectNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>);
typedef _SpotifyConnectDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>);

typedef _UpsertHifiNative = Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Bool);
typedef _UpsertHifiDart = int Function(Pointer<Void>, Pointer<Utf8>, int, bool);

typedef _CacheBytesNative = Int64 Function(Pointer<Void>);
typedef _CacheBytesDart = int Function(Pointer<Void>);

typedef _ClearCacheNative = Int32 Function(Pointer<Void>);
typedef _ClearCacheDart = int Function(Pointer<Void>);

// Milestone 3 FFI signatures
typedef _PollFrameNative = Pointer<Uint8> Function(Pointer<Void>, Pointer<IntPtr>);
typedef _PollFrameDart = Pointer<Uint8> Function(Pointer<Void>, Pointer<IntPtr>);

typedef _SetPausedNative = Int32 Function(Pointer<Void>, Bool);
typedef _SetPausedDart = int Function(Pointer<Void>, bool);

// Milestone 4 FFI signatures
typedef _OpenFilesNative = Int32 Function(Pointer<Void>, Pointer<Utf8>, Bool);
typedef _OpenFilesDart = int Function(Pointer<Void>, Pointer<Utf8>, bool);

typedef _RateTrackNative = Int32 Function(Pointer<Void>, Int64, Int32);
typedef _RateTrackDart = int Function(Pointer<Void>, int, int);

typedef _UpdateResumeNative = Int32 Function(Pointer<Void>, Int64, Double);
typedef _UpdateResumeDart = int Function(Pointer<Void>, int, double);

typedef _SetPodcastNative = Int32 Function(Pointer<Void>, Int64, Bool);
typedef _SetPodcastDart = int Function(Pointer<Void>, int, bool);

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
  final String source;
  final String? isrc;
  final String? spotifyUri;
  final String? ytVideoId;
  final String? coverUrl;
  final bool isPodcast;
  final double resumeSecs;
  final bool cachedLocally;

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
    this.source = 'local',
    this.isrc,
    this.spotifyUri,
    this.ytVideoId,
    this.coverUrl,
    this.isPodcast = false,
    this.resumeSecs = 0.0,
    this.cachedLocally = false,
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
        source: j['source'] as String? ?? 'local',
        isrc: j['isrc'] as String?,
        spotifyUri: j['spotify_uri'] as String?,
        ytVideoId: j['yt_video_id'] as String?,
        coverUrl: j['cover_url'] as String?,
        isPodcast: j['is_podcast'] as bool? ?? false,
        resumeSecs: (j['resume_secs'] as num?)?.toDouble() ?? 0.0,
        cachedLocally: j['cached_locally'] as bool? ?? false,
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
        'source': source,
        'isrc': isrc,
        'spotify_uri': spotifyUri,
        'yt_video_id': ytVideoId,
        'is_podcast': isPodcast,
      };
}

class HifiInstanceDto {
  final int id;
  final String url;
  final int priority;
  final bool enabled;

  const HifiInstanceDto({
    required this.id,
    required this.url,
    required this.priority,
    required this.enabled,
  });

  factory HifiInstanceDto.fromJson(Map<String, dynamic> j) => HifiInstanceDto(
        id: (j['id'] as num?)?.toInt() ?? 0,
        url: j['url'] as String? ?? '',
        priority: (j['priority'] as num?)?.toInt() ?? 0,
        enabled: j['enabled'] as bool? ?? true,
      );
}

class OnlineSettingsDto {
  final String streamQuality; // 'hi_res_flac' | 'high' | 'data_saver'
  final double cacheMaxGb;
  final bool offlineMode;
  final bool sponsorblockEnabled;

  const OnlineSettingsDto({
    this.streamQuality = 'hi_res_flac',
    this.cacheMaxGb = 5.0,
    this.offlineMode = false,
    this.sponsorblockEnabled = true,
  });

  factory OnlineSettingsDto.fromJson(Map<String, dynamic> j) =>
      OnlineSettingsDto(
        streamQuality: j['stream_quality'] as String? ?? 'hi_res_flac',
        cacheMaxGb: (j['cache_max_gb'] as num?)?.toDouble() ?? 5.0,
        offlineMode: j['offline_mode'] as bool? ?? false,
        sponsorblockEnabled: j['sponsorblock_enabled'] as bool? ?? true,
      );

  Map<String, dynamic> toJson() => {
        'stream_quality': streamQuality,
        'cache_max_gb': cacheMaxGb,
        'offline_mode': offlineMode,
        'sponsorblock_enabled': sponsorblockEnabled,
      };
}

class SmartPlaylistRule {
  final String field;
  final String op;
  final String value;

  const SmartPlaylistRule({
    required this.field,
    required this.op,
    required this.value,
  });

  factory SmartPlaylistRule.fromJson(Map<String, dynamic> j) =>
      SmartPlaylistRule(
        field: j['field'] as String? ?? 'genre',
        op: j['op'] as String? ?? 'contains',
        value: j['value'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'field': field,
        'op': op,
        'value': value,
      };
}

class SmartPlaylistDto {
  final int id;
  final String name;
  final bool matchAll;
  final List<SmartPlaylistRule> rules;

  const SmartPlaylistDto({
    this.id = 0,
    required this.name,
    this.matchAll = true,
    required this.rules,
  });

  factory SmartPlaylistDto.fromJson(Map<String, dynamic> j) => SmartPlaylistDto(
        id: (j['id'] as num?)?.toInt() ?? 0,
        name: j['name'] as String? ?? '',
        matchAll: j['match_all'] as bool? ?? true,
        rules: (j['rules'] as List<dynamic>?)
                ?.map((e) => SmartPlaylistRule.fromJson(e as Map<String, dynamic>))
                .toList() ??
            const [],
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'match_all': matchAll,
        'rules': rules.map((e) => e.toJson()).toList(),
      };
}

class PlaylistDto {
  final int id;
  final String name;
  final String source;
  final String? externalId;
  final int trackCount;

  const PlaylistDto({
    required this.id,
    required this.name,
    required this.source,
    this.externalId,
    required this.trackCount,
  });

  factory PlaylistDto.fromJson(Map<String, dynamic> j) => PlaylistDto(
        id: (j['id'] as num?)?.toInt() ?? 0,
        name: j['name'] as String? ?? '',
        source: j['source'] as String? ?? 'local',
        externalId: j['external_id'] as String?,
        trackCount: (j['track_count'] as num?)?.toInt() ?? 0,
      );
}

// --- Milestone 3 DTOs ---
class LyricWord {
  final int startMs;
  final int endMs;
  final String text;

  const LyricWord({required this.startMs, required this.endMs, required this.text});

  factory LyricWord.fromJson(Map<String, dynamic> j) => LyricWord(
        startMs: (j['start_ms'] as num?)?.toInt() ?? 0,
        endMs: (j['end_ms'] as num?)?.toInt() ?? 0,
        text: j['text'] as String? ?? '',
      );
}

class LyricLine {
  final int startMs;
  final int endMs;
  final String text;
  final List<LyricWord> words;

  const LyricLine({
    required this.startMs,
    required this.endMs,
    required this.text,
    required this.words,
  });

  factory LyricLine.fromJson(Map<String, dynamic> j) => LyricLine(
        startMs: (j['start_ms'] as num?)?.toInt() ?? 0,
        endMs: (j['end_ms'] as num?)?.toInt() ?? 0,
        text: j['text'] as String? ?? '',
        words: (j['words'] as List<dynamic>?)
                ?.map((e) => LyricWord.fromJson(e as Map<String, dynamic>))
                .toList() ??
            const [],
      );
}

class LyricsDocument {
  final String provider;
  final bool isWordSynced;
  final bool isLineSynced;
  final List<LyricLine> lines;

  const LyricsDocument({
    required this.provider,
    required this.isWordSynced,
    required this.isLineSynced,
    required this.lines,
  });

  factory LyricsDocument.fromJson(Map<String, dynamic> j) => LyricsDocument(
        provider: j['provider'] as String? ?? '',
        isWordSynced: j['is_word_synced'] as bool? ?? false,
        isLineSynced: j['is_line_synced'] as bool? ?? false,
        lines: (j['lines'] as List<dynamic>?)
                ?.map((e) => LyricLine.fromJson(e as Map<String, dynamic>))
                .toList() ??
            const [],
      );
}

class ResolvedArtworkDto {
  final String? activeVideoUrl;
  final String? activeVideoKind;
  final String? appleAnimatedUrl;
  final String? spotifyCanvasUrl;
  final String? staticCoverUrl;

  const ResolvedArtworkDto({
    this.activeVideoUrl,
    this.activeVideoKind,
    this.appleAnimatedUrl,
    this.spotifyCanvasUrl,
    this.staticCoverUrl,
  });

  factory ResolvedArtworkDto.fromJson(Map<String, dynamic> j) => ResolvedArtworkDto(
        activeVideoUrl: j['active_video_url'] as String?,
        activeVideoKind: j['active_video_kind'] as String?,
        appleAnimatedUrl: j['apple_animated_url'] as String?,
        spotifyCanvasUrl: j['spotify_canvas_url'] as String?,
        staticCoverUrl: j['static_cover_url'] as String?,
      );
}

class MediaVisualSettingsDto {
  final String artworkPriority; // 'spotify_canvas_first' | 'apple_music_first'
  final int lyricsOffsetMs;
  final bool lowGpuMode;
  final bool autoPauseGpuOnMinimize;
  final String lyricsAlignment; // 'right' | 'left' | 'center'
  final String theaterVisualizer; // 'off' | 'milkdrop' | 'spectrum'
  final String coverQuality; // 'low' | 'medium' | 'high'

  const MediaVisualSettingsDto({
    this.artworkPriority = 'spotify_canvas_first',
    this.lyricsOffsetMs = 0,
    this.lowGpuMode = false,
    this.autoPauseGpuOnMinimize = true,
    this.lyricsAlignment = 'right',
    this.theaterVisualizer = 'off',
    this.coverQuality = 'medium',
  });

  MediaVisualSettingsDto copyWith({
    String? artworkPriority,
    int? lyricsOffsetMs,
    bool? lowGpuMode,
    bool? autoPauseGpuOnMinimize,
    String? lyricsAlignment,
    String? theaterVisualizer,
    String? coverQuality,
  }) {
    return MediaVisualSettingsDto(
      artworkPriority: artworkPriority ?? this.artworkPriority,
      lyricsOffsetMs: lyricsOffsetMs ?? this.lyricsOffsetMs,
      lowGpuMode: lowGpuMode ?? this.lowGpuMode,
      autoPauseGpuOnMinimize: autoPauseGpuOnMinimize ?? this.autoPauseGpuOnMinimize,
      lyricsAlignment: lyricsAlignment ?? this.lyricsAlignment,
      theaterVisualizer: theaterVisualizer ?? this.theaterVisualizer,
      coverQuality: coverQuality ?? this.coverQuality,
    );
  }

  factory MediaVisualSettingsDto.fromJson(Map<String, dynamic> j) => MediaVisualSettingsDto(
        artworkPriority: j['artwork_priority'] as String? ?? 'spotify_canvas_first',
        lyricsOffsetMs: (j['lyrics_offset_ms'] as num?)?.toInt() ?? 0,
        lowGpuMode: j['low_gpu_mode'] as bool? ?? false,
        autoPauseGpuOnMinimize: j['auto_pause_gpu_on_minimize'] as bool? ?? true,
        lyricsAlignment: j['lyrics_alignment'] as String? ?? 'right',
        theaterVisualizer: j['theater_visualizer'] as String? ?? 'off',
        coverQuality: j['cover_quality'] as String? ?? 'medium',
      );

  Map<String, dynamic> toJson() => {
        'artwork_priority': artworkPriority,
        'lyrics_offset_ms': lyricsOffsetMs,
        'low_gpu_mode': lowGpuMode,
        'auto_pause_gpu_on_minimize': autoPauseGpuOnMinimize,
        'lyrics_alignment': lyricsAlignment,
        'theater_visualizer': theaterVisualizer,
        'cover_quality': coverQuality,
      };
}

class ApiHealthItem {
  final String name;
  final String url;
  final bool online;
  final int latencyMs;
  final int? statusCode;
  final String? detail;

  const ApiHealthItem({
    required this.name,
    required this.url,
    required this.online,
    required this.latencyMs,
    this.statusCode,
    this.detail,
  });

  factory ApiHealthItem.fromJson(Map<String, dynamic> j) => ApiHealthItem(
        name: j['name'] as String? ?? '',
        url: j['url'] as String? ?? '',
        online: j['online'] as bool? ?? false,
        latencyMs: (j['latency_ms'] as num?)?.toInt() ?? 0,
        statusCode: (j['status_code'] as num?)?.toInt(),
        detail: j['detail'] as String?,
      );
}

class DebugLogEntry {
  final String timestamp;
  final String level;
  final String component;
  final String message;

  const DebugLogEntry({
    required this.timestamp,
    required this.level,
    required this.component,
    required this.message,
  });

  factory DebugLogEntry.fromJson(Map<String, dynamic> j) => DebugLogEntry(
        timestamp: j['timestamp'] as String? ?? '',
        level: j['level'] as String? ?? 'INFO',
        component: j['component'] as String? ?? '',
        message: j['message'] as String? ?? '',
      );
}

// --- Milestone 4 DTOs ---
class DesktopSettingsDto {
  final bool minimizeToTray;
  final bool autoPauseOnLock;
  final bool trackChangeToast;
  final bool startWithWindows;
  final bool globalHotkeysEnabled;
  final bool discordRpcEnabled;
  final String discordAppId;
  final bool listenbrainzEnabled;
  final String listenbrainzToken;
  final bool lastfmEnabled;
  final String lastfmApiKey;
  final String lastfmApiSecret;
  final String lastfmSessionKey;

  const DesktopSettingsDto({
    this.minimizeToTray = true,
    this.autoPauseOnLock = true,
    this.trackChangeToast = true,
    this.startWithWindows = false,
    this.globalHotkeysEnabled = true,
    this.discordRpcEnabled = false,
    this.discordAppId = '1300000000000000000',
    this.listenbrainzEnabled = false,
    this.listenbrainzToken = '',
    this.lastfmEnabled = false,
    this.lastfmApiKey = '',
    this.lastfmApiSecret = '',
    this.lastfmSessionKey = '',
  });

  DesktopSettingsDto copyWith({
    bool? minimizeToTray,
    bool? autoPauseOnLock,
    bool? trackChangeToast,
    bool? startWithWindows,
    bool? globalHotkeysEnabled,
    bool? discordRpcEnabled,
    String? discordAppId,
    bool? listenbrainzEnabled,
    String? listenbrainzToken,
    bool? lastfmEnabled,
    String? lastfmApiKey,
    String? lastfmApiSecret,
    String? lastfmSessionKey,
  }) {
    return DesktopSettingsDto(
      minimizeToTray: minimizeToTray ?? this.minimizeToTray,
      autoPauseOnLock: autoPauseOnLock ?? this.autoPauseOnLock,
      trackChangeToast: trackChangeToast ?? this.trackChangeToast,
      startWithWindows: startWithWindows ?? this.startWithWindows,
      globalHotkeysEnabled: globalHotkeysEnabled ?? this.globalHotkeysEnabled,
      discordRpcEnabled: discordRpcEnabled ?? this.discordRpcEnabled,
      discordAppId: discordAppId ?? this.discordAppId,
      listenbrainzEnabled: listenbrainzEnabled ?? this.listenbrainzEnabled,
      listenbrainzToken: listenbrainzToken ?? this.listenbrainzToken,
      lastfmEnabled: lastfmEnabled ?? this.lastfmEnabled,
      lastfmApiKey: lastfmApiKey ?? this.lastfmApiKey,
      lastfmApiSecret: lastfmApiSecret ?? this.lastfmApiSecret,
      lastfmSessionKey: lastfmSessionKey ?? this.lastfmSessionKey,
    );
  }

  factory DesktopSettingsDto.fromJson(Map<String, dynamic> j) => DesktopSettingsDto(
        minimizeToTray: j['minimize_to_tray'] as bool? ?? true,
        autoPauseOnLock: j['auto_pause_on_lock'] as bool? ?? true,
        trackChangeToast: j['track_change_toast'] as bool? ?? true,
        startWithWindows: j['start_with_windows'] as bool? ?? false,
        globalHotkeysEnabled: j['global_hotkeys_enabled'] as bool? ?? true,
        discordRpcEnabled: j['discord_rpc_enabled'] as bool? ?? false,
        discordAppId: j['discord_app_id'] as String? ?? '1300000000000000000',
        listenbrainzEnabled: j['listenbrainz_enabled'] as bool? ?? false,
        listenbrainzToken: j['listenbrainz_token'] as String? ?? '',
        lastfmEnabled: j['lastfm_enabled'] as bool? ?? false,
        lastfmApiKey: j['lastfm_api_key'] as String? ?? '',
        lastfmApiSecret: j['lastfm_api_secret'] as String? ?? '',
        lastfmSessionKey: j['lastfm_session_key'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'minimize_to_tray': minimizeToTray,
        'auto_pause_on_lock': autoPauseOnLock,
        'track_change_toast': trackChangeToast,
        'start_with_windows': startWithWindows,
        'global_hotkeys_enabled': globalHotkeysEnabled,
        'discord_rpc_enabled': discordRpcEnabled,
        'discord_app_id': discordAppId,
        'listenbrainz_enabled': listenbrainzEnabled,
        'listenbrainz_token': listenbrainzToken,
        'lastfm_enabled': lastfmEnabled,
        'lastfm_api_key': lastfmApiKey,
        'lastfm_api_secret': lastfmApiSecret,
        'lastfm_session_key': lastfmSessionKey,
      };
}

class NativeEventDto {
  final String kind;
  final List<String> paths;

  const NativeEventDto({required this.kind, required this.paths});

  factory NativeEventDto.fromJson(Map<String, dynamic> j) => NativeEventDto(
        kind: j['kind'] as String? ?? '',
        paths: (j['paths'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [],
      );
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

/// Repeat mode sent to the engine via `{'cmd': 'set_repeat', 'mode': ...}`.
class RepeatMode {
  static const off = 'off';
  static const all = 'all';
  static const one = 'one';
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
  final int queueVersion;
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
  final double playbackSpeed;
  final String repeatMode;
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
    this.queueVersion = 0,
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
    this.playbackSpeed = 1.0,
    this.repeatMode = RepeatMode.off,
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
        queueVersion: (j['queue_version'] as num?)?.toInt() ?? 0,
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
        playbackSpeed: (j['playback_speed'] as num?)?.toDouble() ?? 1.0,
        repeatMode: j['repeat_mode'] as String? ?? RepeatMode.off,
        statusMessage: j['status_message'] as String?,
      );

  PlaybackStateDto copyWithQueue(List<TrackDto> nextQueue) => PlaybackStateDto(
        isPlaying: isPlaying,
        positionSecs: positionSecs,
        durationSecs: durationSecs,
        volume: volume,
        muted: muted,
        currentTrack: currentTrack,
        queue: nextQueue,
        queueIndex: queueIndex,
        queueVersion: queueVersion,
        outputMode: outputMode,
        selectedDevice: selectedDevice,
        replayGainMode: replayGainMode,
        replayGainPreampDb: replayGainPreampDb,
        crossfadeSecs: crossfadeSecs,
        smartCrossfade: smartCrossfade,
        eq: eq,
        sleepTimerActive: sleepTimerActive,
        sleepTimerRemainingSecs: sleepTimerRemainingSecs,
        sleepTimerEndOfTrack: sleepTimerEndOfTrack,
        sampleRate: sampleRate,
        channels: channels,
        playbackSpeed: playbackSpeed,
        repeatMode: repeatMode,
        statusMessage: statusMessage,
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
    final resolvePlay = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_resolve_and_play_json');
    final searchHifi = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_search_hifi_json');
    final searchYtm = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_search_ytm_json');
    final importYtm = lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_import_ytm_query');
    final downloadFlac = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_download_hifi_flac');
    final spotifyConnect = lib.lookupFunction<_SpotifyConnectNative, _SpotifyConnectDart>('obplayer_spotify_connect');
    final spotifySync = lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_spotify_sync');
    final spotifyImportUrl = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_spotify_import_url');
    final fetchLyrics = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_fetch_lyrics_json');
    final resolveArtwork = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_resolve_artwork_json');
    final checkApiHealth = lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_check_api_health_json');
    final autoTag = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_auto_tag_json');
    final startAutoDj = lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_start_auto_dj');
    final organizeTrack = lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_organize_track_json');
    final importYtmHome = lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_import_ytm_home');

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
            if (msg.op == 'resolve_and_play' ||
                msg.op == 'search_hifi' ||
                msg.op == 'search_ytm' ||
                msg.op == 'download_flac' ||
                msg.op == 'fetch_lyrics' ||
                msg.op == 'resolve_artwork' ||
                msg.op == 'auto_tag' ||
                msg.op == 'organize_track' ||
                msg.op == 'spotify_import_url') {
              final argPtr = (msg.args['arg'] as String).toNativeUtf8();
              Pointer<Utf8> resPtr = nullptr;
              try {
                resPtr = switch (msg.op) {
                  'resolve_and_play' => resolvePlay(handle, argPtr),
                  'search_hifi' => searchHifi(handle, argPtr),
                  'search_ytm' => searchYtm(handle, argPtr),
                  'download_flac' => downloadFlac(handle, argPtr),
                  'fetch_lyrics' => fetchLyrics(handle, argPtr),
                  'resolve_artwork' => resolveArtwork(handle, argPtr),
                  'auto_tag' => autoTag(handle, argPtr),
                  'organize_track' => organizeTrack(handle, argPtr),
                  _ => spotifyImportUrl(handle, argPtr),
                };
                msg.reply.send([msg.id, resPtr == nullptr ? '{}' : resPtr.toDartString()]);
              } finally {
                calloc.free(argPtr);
                if (resPtr != nullptr) freeStr(resPtr);
              }
            } else if (msg.op == 'import_ytm' || msg.op == 'start_auto_dj') {
              final argPtr = (msg.args['arg'] as String).toNativeUtf8();
              try {
                final res = msg.op == 'start_auto_dj'
                    ? startAutoDj(handle, argPtr)
                    : importYtm(handle, argPtr);
                msg.reply.send([msg.id, res]);
              } finally {
                calloc.free(argPtr);
              }
            } else if (msg.op == 'spotify_connect') {
              final cidPtr = (msg.args['cid'] as String).toNativeUtf8();
              final uriPtr = (msg.args['uri'] as String).toNativeUtf8();
              Pointer<Utf8> resPtr = nullptr;
              try {
                resPtr = spotifyConnect(handle, cidPtr, uriPtr);
                msg.reply.send([msg.id, resPtr == nullptr ? '{}' : resPtr.toDartString()]);
              } finally {
                calloc.free(cidPtr);
                calloc.free(uriPtr);
                if (resPtr != nullptr) freeStr(resPtr);
              }
            } else if (msg.op == 'spotify_sync') {
              Pointer<Utf8> resPtr = nullptr;
              try {
                resPtr = spotifySync(handle);
                msg.reply.send([msg.id, resPtr == nullptr ? '{}' : resPtr.toDartString()]);
              } finally {
                if (resPtr != nullptr) freeStr(resPtr);
              }
            } else if (msg.op == 'check_api_health') {
              Pointer<Utf8> resPtr = nullptr;
              try {
                resPtr = checkApiHealth(handle);
                msg.reply.send([msg.id, resPtr == nullptr ? '[]' : resPtr.toDartString()]);
              } finally {
                if (resPtr != nullptr) freeStr(resPtr);
              }
            } else if (msg.op == 'import_ytm_home') {
              msg.reply.send([msg.id, importYtmHome(handle)]);
            } else {
              msg.reply.send([msg.id, null]);
            }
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
  late final _GetStrDart _getStateSummaryJson;
  late final _GetStrDart _listDevicesJson;
  late final _GetStrDart _listFoldersJson;
  late final _TrackCountDart _trackCount;
  late final _CmdJsonDart _commandJson;
  late final _SaveSessionDart _saveSession;
  late final _SaveDeviceEqDart _saveDeviceEq;
  late final _LoadDeviceEqDart _loadDeviceEq;
  late final _PickFolderDart _pickFolder;
  late final _IntOneStrDart _saveOverride;
  late final _GetStrDart _hifiInstancesJson;
  late final _UpsertHifiDart _upsertHifi;
  late final _IntOneStrDart _removeHifi;
  late final _GetStrDart _getOnlineSettings;
  late final _IntOneStrDart _saveOnlineSettings;
  late final _CacheBytesDart _cacheBytes;
  late final _ClearCacheDart _clearCache;
  late final _GetStrDart _listPlaylists;
  late final _GetStrDart _listSmartPlaylists;
  late final _IntOneStrDart _saveSmartPlaylist;
  late final _TwoStrDart _evalSmartPlaylist;
  late final _FreeBytesDart _freeBytes;
  late final _PollFrameDart _pollFrame;
  late final _SetPausedDart _setAnimPaused;
  late final _GetStrDart _getVisualSettings;
  late final _IntOneStrDart _saveVisualSettings;
  late final _GetStrDart _getDebugLogs;
  late final _ClearCacheDart _clearDebugLogs;
  late final _GetStrDart _getDesktopSettings;
  late final _IntOneStrDart _saveDesktopSettings;
  late final _SetPausedDart _notifyPlaybackStatus;
  late final _ClearCacheDart _scrobbleCurrent;
  late final _RateTrackDart _rateTrack;
  late final _OpenFilesDart _openLocalFiles;
  late final _GetStrDart _regWinAssoc;
  late final _GetStrDart _pollNativeEvents;
  late final _SetPausedDart _setMiniPlayer;
  late final _ClearCacheDart _hideToTray;
  late final _ClearCacheDart _showMainWindow;
  late final _TwoStrDart _exportPlaylist;
  late final _UpdateResumeDart _updatePodcastResume;
  late final _IntOneStrDart _updateTags;
  late final _SetPodcastDart _setTrackPodcast;

  _FfiWorker? _dbWorker;
  _FfiWorker? _thumbWorker;
  final Map<String, Uint8List?> _thumbCache = {};
  final List<String> _bigThumbKeys = [];
  int _cachedQueueVersion = -1;
  List<TrackDto> _cachedQueue = const [];

  ObPlayerBridge._(this._lib, this._handle)
      : _telemetryScratch = calloc<Float>(kTelemetryLen) {
    _shutdown = _lib.lookupFunction<_ShutdownNative, _ShutdownDart>('obplayer_shutdown');
    _freeString = _lib.lookupFunction<_FreeStringNative, _FreeStringDart>('obplayer_free_string');
    _pollTelemetry = _lib.lookupFunction<_PollTelemetryNative, _PollTelemetryDart>('obplayer_poll_telemetry');
    _getStateJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_state_json');
    _getStateSummaryJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_state_summary_json');
    _listDevicesJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_devices_json');
    _listFoldersJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_folders_json');
    _trackCount = _lib.lookupFunction<_TrackCountNative, _TrackCountDart>('obplayer_track_count');
    _commandJson = _lib.lookupFunction<_CmdJsonNative, _CmdJsonDart>('obplayer_command_json');
    _saveSession = _lib.lookupFunction<_SaveSessionNative, _SaveSessionDart>('obplayer_save_session');
    _saveDeviceEq = _lib.lookupFunction<_SaveDeviceEqNative, _SaveDeviceEqDart>('obplayer_save_device_eq');
    _loadDeviceEq = _lib.lookupFunction<_LoadDeviceEqNative, _LoadDeviceEqDart>('obplayer_load_device_eq');
    _pickFolder = _lib.lookupFunction<_PickFolderNative, _PickFolderDart>('obplayer_pick_folder');
    _saveOverride = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_save_override_json');
    _hifiInstancesJson = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_hifi_instances_json');
    _upsertHifi = _lib.lookupFunction<_UpsertHifiNative, _UpsertHifiDart>('obplayer_upsert_hifi_instance');
    _removeHifi = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_remove_hifi_instance');
    _getOnlineSettings = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_online_settings_json');
    _saveOnlineSettings = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_save_online_settings_json');
    _cacheBytes = _lib.lookupFunction<_CacheBytesNative, _CacheBytesDart>('obplayer_cache_bytes');
    _clearCache = _lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_clear_cache');
    _listPlaylists = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_playlists_json');
    _listSmartPlaylists = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_list_smart_playlists_json');
    _saveSmartPlaylist = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_save_smart_playlist_json');
    _evalSmartPlaylist = _lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_eval_smart_playlist_json');
    _freeBytes = _lib.lookupFunction<_FreeBytesNative, _FreeBytesDart>('obplayer_free_bytes');
    _pollFrame = _lib.lookupFunction<_PollFrameNative, _PollFrameDart>('obplayer_poll_animated_cover_frame');
    _setAnimPaused = _lib.lookupFunction<_SetPausedNative, _SetPausedDart>('obplayer_set_animated_cover_paused');
    _getVisualSettings = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_visual_settings_json');
    _saveVisualSettings = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_save_visual_settings_json');
    _getDebugLogs = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_debug_logs_json');
    _clearDebugLogs = _lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_clear_debug_logs');
    _getDesktopSettings = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_get_desktop_settings_json');
    _saveDesktopSettings = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_save_desktop_settings_json');
    _notifyPlaybackStatus = _lib.lookupFunction<_SetPausedNative, _SetPausedDart>('obplayer_notify_playback_status');
    _scrobbleCurrent = _lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_scrobble_current');
    _rateTrack = _lib.lookupFunction<_RateTrackNative, _RateTrackDart>('obplayer_rate_track');
    _openLocalFiles = _lib.lookupFunction<_OpenFilesNative, _OpenFilesDart>('obplayer_open_local_files_json');
    _regWinAssoc = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_register_windows_associations');
    _pollNativeEvents = _lib.lookupFunction<_GetStrNative, _GetStrDart>('obplayer_poll_native_events_json');
    _setMiniPlayer = _lib.lookupFunction<_SetPausedNative, _SetPausedDart>('obplayer_set_mini_player');
    _hideToTray = _lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_hide_to_tray');
    _showMainWindow = _lib.lookupFunction<_ClearCacheNative, _ClearCacheDart>('obplayer_show_main_window');
    _exportPlaylist = _lib.lookupFunction<_TwoStrNative, _TwoStrDart>('obplayer_export_playlist_json');
    _updatePodcastResume = _lib.lookupFunction<_UpdateResumeNative, _UpdateResumeDart>('obplayer_update_podcast_resume');
    _updateTags = _lib.lookupFunction<_IntOneStrNative, _IntOneStrDart>('obplayer_update_tags_json');
    _setTrackPodcast = _lib.lookupFunction<_SetPodcastNative, _SetPodcastDart>('obplayer_set_track_podcast');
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

  PlaybackStateDto getStateSummary() {
    final jsonStr = _takeString(_getStateSummaryJson(_handle), fallback: '{}');
    return PlaybackStateDto.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
  }

  PlaybackStateDto getState() {
    final summary = getStateSummary();
    if (_cachedQueueVersion >= 0 && summary.queueVersion == _cachedQueueVersion) {
      return summary.copyWithQueue(_cachedQueue);
    }
    final jsonStr = _takeString(_getStateJson(_handle), fallback: '{}');
    final full = PlaybackStateDto.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
    _cachedQueueVersion = full.queueVersion;
    _cachedQueue = full.queue;
    return full;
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
    final key = '$path@$maxDim';
    if (_thumbCache.containsKey(key)) return _thumbCache[key];
    final bytes = await _thumbWorker!.call('load_thumb', {
      'path': path,
      'max_dim': maxDim,
    }) as Uint8List?;
    if (maxDim > 1024) {
      _bigThumbKeys.remove(key);
      _bigThumbKeys.add(key);
      while (_bigThumbKeys.length > 20) {
        final oldest = _bigThumbKeys.removeAt(0);
        _thumbCache.remove(oldest);
      }
    } else if (_thumbCache.length > 250) {
      _thumbCache.clear();
      _bigThumbKeys.clear();
    }
    _thumbCache[key] = bytes;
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

  // --- Milestone 2 Async & Sync APIs ---
  Future<Map<String, dynamic>> resolveAndPlay(
    TrackDto track, {
    List<TrackDto>? queue,
    int? queueIndex,
  }) async {
    final payload = jsonEncode({
      'track': track.toQueuedJson(),
      'queue': queue?.map((e) => e.toQueuedJson()).toList(),
      'queue_index': queueIndex,
    });
    final res = await _dbWorker!.call('resolve_and_play', {'arg': payload}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> searchHifi(String query) async {
    final res = await _dbWorker!.call('search_hifi', {'arg': query}) as String?;
    if (res == null) return [];
    return (jsonDecode(res) as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<List<Map<String, dynamic>>> searchYtm(String query) async {
    final res = await _dbWorker!.call('search_ytm', {'arg': query}) as String?;
    if (res == null) return [];
    return (jsonDecode(res) as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<int> importYtmQuery(String query) async {
    return (await _dbWorker!.call('import_ytm', {'arg': query}) as int?) ?? 0;
  }

  Future<Map<String, dynamic>> downloadHifiFlac({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    String? coverUrl,
  }) async {
    final payload = jsonEncode({
      'track_id': trackId,
      'title': title,
      'artist': artist,
      'album': album,
      'cover_url': coverUrl,
    });
    final res = await _dbWorker!.call('download_flac', {'arg': payload}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> spotifyConnect(String clientId,
      {String redirectUri = 'http://127.0.0.1:43821/callback'}) async {
    final res = await _dbWorker!.call('spotify_connect', {
      'cid': clientId,
      'uri': redirectUri,
    }) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> spotifySync() async {
    final res = await _dbWorker!.call('spotify_sync', {}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> spotifyImportUrl(String url) async {
    final res = await _dbWorker!.call('spotify_import_url', {'arg': url}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  void saveOverride({
    required String trackKey,
    required String provider,
    required String streamId,
    required String matchedTitle,
    required String matchedArtist,
  }) {
    final ptr = jsonEncode({
      'track_key': trackKey,
      'provider': provider,
      'stream_id': streamId,
      'matched_title': matchedTitle,
      'matched_artist': matchedArtist,
    }).toNativeUtf8();
    try {
      _saveOverride(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  List<HifiInstanceDto> listHifiInstances() {
    final str = _takeString(_hifiInstancesJson(_handle), fallback: '[]');
    return (jsonDecode(str) as List<dynamic>)
        .map((e) => HifiInstanceDto.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  void upsertHifiInstance(String url, {int priority = 0, bool enabled = true}) {
    final ptr = url.toNativeUtf8();
    try {
      _upsertHifi(_handle, ptr, priority, enabled);
    } finally {
      calloc.free(ptr);
    }
  }

  void removeHifiInstance(String url) {
    final ptr = url.toNativeUtf8();
    try {
      _removeHifi(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  OnlineSettingsDto getOnlineSettings() {
    final str = _takeString(_getOnlineSettings(_handle), fallback: '{}');
    return OnlineSettingsDto.fromJson(jsonDecode(str) as Map<String, dynamic>);
  }

  void saveOnlineSettings(OnlineSettingsDto s) {
    final ptr = jsonEncode(s.toJson()).toNativeUtf8();
    try {
      _saveOnlineSettings(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  int cacheBytes() => _cacheBytes(_handle);
  void clearCache() => _clearCache(_handle);

  List<PlaylistDto> listPlaylists() {
    final str = _takeString(_listPlaylists(_handle), fallback: '[]');
    return (jsonDecode(str) as List<dynamic>)
        .map((e) => PlaylistDto.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  List<SmartPlaylistDto> listSmartPlaylists() {
    final str = _takeString(_listSmartPlaylists(_handle), fallback: '[]');
    return (jsonDecode(str) as List<dynamic>)
        .map((e) => SmartPlaylistDto.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  void saveSmartPlaylist(SmartPlaylistDto sp) {
    final ptr = jsonEncode(sp.toJson()).toNativeUtf8();
    try {
      _saveSmartPlaylist(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  List<TrackDto> evaluateSmartPlaylist(SmartPlaylistDto sp) {
    final ptr = jsonEncode(sp.toJson()).toNativeUtf8();
    Pointer<Utf8> resPtr = nullptr;
    try {
      resPtr = _evalSmartPlaylist(_handle, ptr);
      if (resPtr == nullptr) return [];
      final list = jsonDecode(resPtr.toDartString()) as List<dynamic>;
      return list.map((e) => TrackDto.fromJson(e as Map<String, dynamic>)).toList();
    } finally {
      calloc.free(ptr);
      if (resPtr != nullptr) _freeString(resPtr);
    }
  }

  // --- Milestone 3 Async & Sync APIs ---
  Future<LyricsDocument?> fetchLyrics(TrackDto track) async {
    final payload = jsonEncode({
      'track_key': track.path,
      'title': track.title,
      'artist': track.artist,
      'album': track.album,
      'duration_secs': track.durationSecs,
      'yt_video_id': track.ytVideoId,
    });
    final res = await _dbWorker!.call('fetch_lyrics', {'arg': payload}) as String?;
    if (res == null || res == '{}' || res.isEmpty) return null;
    final map = jsonDecode(res) as Map<String, dynamic>;
    if (!map.containsKey('lines')) return null;
    return LyricsDocument.fromJson(map);
  }

  Future<ResolvedArtworkDto> resolveArtwork(TrackDto track) async {
    final payload = jsonEncode({
      'track_key': track.path,
      'title': track.title,
      'artist': track.artist,
      'album': track.album,
      'spotify_uri': track.spotifyUri,
      'fallback_cover_url': track.coverUrl,
    });
    final res = await _dbWorker!.call('resolve_artwork', {'arg': payload}) as String?;
    if (res == null || res.isEmpty) return const ResolvedArtworkDto();
    return ResolvedArtworkDto.fromJson(jsonDecode(res) as Map<String, dynamic>);
  }

  Uint8List? pollAnimatedCoverFrame() {
    final lenPtr = calloc<IntPtr>();
    Pointer<Uint8> ptr = nullptr;
    try {
      ptr = _pollFrame(_handle, lenPtr);
      final len = lenPtr.value;
      if (ptr == nullptr || len <= 0) return null;
      return Uint8List.fromList(ptr.asTypedList(len));
    } finally {
      if (ptr != nullptr && lenPtr.value > 0) {
        _freeBytes(ptr, lenPtr.value);
      }
      calloc.free(lenPtr);
    }
  }

  void setAnimatedCoverPaused(bool paused) => _setAnimPaused(_handle, paused);

  MediaVisualSettingsDto getVisualSettings() {
    final str = _takeString(_getVisualSettings(_handle), fallback: '{}');
    return MediaVisualSettingsDto.fromJson(jsonDecode(str) as Map<String, dynamic>);
  }

  void saveVisualSettings(MediaVisualSettingsDto s) {
    final ptr = jsonEncode(s.toJson()).toNativeUtf8();
    try {
      _saveVisualSettings(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  Future<List<ApiHealthItem>> checkApiHealth() async {
    final res = await _dbWorker!.call('check_api_health', {}) as String?;
    if (res == null) return [];
    return (jsonDecode(res) as List<dynamic>)
        .map((e) => ApiHealthItem.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  List<DebugLogEntry> getDebugLogs() {
    final str = _takeString(_getDebugLogs(_handle), fallback: '[]');
    return (jsonDecode(str) as List<dynamic>)
        .map((e) => DebugLogEntry.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  void clearDebugLogs() => _clearDebugLogs(_handle);

  // --- Milestone 4 Native Windows & Scrobbling APIs ---
  DesktopSettingsDto getDesktopSettings() {
    final str = _takeString(_getDesktopSettings(_handle), fallback: '{}');
    return DesktopSettingsDto.fromJson(jsonDecode(str) as Map<String, dynamic>);
  }

  void saveDesktopSettings(DesktopSettingsDto s) {
    final ptr = jsonEncode(s.toJson()).toNativeUtf8();
    try {
      _saveDesktopSettings(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  void notifyPlaybackStatus({bool showToast = false}) =>
      _notifyPlaybackStatus(_handle, showToast);

  void scrobbleCurrent() => _scrobbleCurrent(_handle);

  void rateTrack(int trackId, int rating) => _rateTrack(_handle, trackId, rating);

  int openLocalFiles(List<String> paths, {bool enqueueOnly = false}) {
    final ptr = jsonEncode(paths).toNativeUtf8();
    try {
      return _openLocalFiles(_handle, ptr, enqueueOnly);
    } finally {
      calloc.free(ptr);
    }
  }

  Map<String, dynamic> registerWindowsAssociations() {
    final str = _takeString(_regWinAssoc(_handle), fallback: '{}');
    return jsonDecode(str) as Map<String, dynamic>;
  }

  List<NativeEventDto> pollNativeEvents() {
    final str = _takeString(_pollNativeEvents(_handle), fallback: '[]');
    return (jsonDecode(str) as List<dynamic>)
        .map((e) => NativeEventDto.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  void setMiniPlayer(bool mini) => _setMiniPlayer(_handle, mini);
  void hideToTray() => _hideToTray(_handle);
  void showMainWindow() => _showMainWindow(_handle);

  Map<String, dynamic> exportPlaylist(int playlistId, String name, String format) {
    final ptr = jsonEncode({
      'playlist_id': playlistId,
      'name': name,
      'format': format,
    }).toNativeUtf8();
    try {
      final str = _takeString(_exportPlaylist(_handle, ptr), fallback: '{}');
      return jsonDecode(str) as Map<String, dynamic>;
    } finally {
      calloc.free(ptr);
    }
  }

  Future<Map<String, dynamic>> autoTagTrack(TrackDto track) async {
    final payload = jsonEncode({
      'path': track.path,
      'artist': track.artist,
      'title': track.title,
    });
    final res = await _dbWorker!.call('auto_tag', {'arg': payload}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<int> startAutoDjRadio(String videoId) async {
    return (await _dbWorker!.call('start_auto_dj', {'arg': videoId}) as int?) ?? 0;
  }

  void updatePodcastResume(int trackId, double secs) =>
      _updatePodcastResume(_handle, trackId, secs);

  bool updateTrackTags({
    required String path,
    required String title,
    required String artist,
    required String album,
    required String genre,
    int? year,
    int? trackNumber,
  }) {
    final ptr = jsonEncode({
      'path': path,
      'title': title,
      'artist': artist,
      'album': album,
      'genre': genre,
      'year': year,
      'track_number': trackNumber,
    }).toNativeUtf8();
    try {
      return _updateTags(_handle, ptr) == 0;
    } finally {
      calloc.free(ptr);
    }
  }

  Future<Map<String, dynamic>> organizeTrack({
    required TrackDto track,
    required String baseDir,
  }) async {
    final payload = jsonEncode({
      'old_path': track.path,
      'base_dir': baseDir,
      'artist': track.artist,
      'album': track.album,
      'track_number': track.trackNumber,
      'title': track.title,
    });
    final res = await _dbWorker!.call('organize_track', {'arg': payload}) as String?;
    return res == null ? {} : jsonDecode(res) as Map<String, dynamic>;
  }

  Future<int> importYtmHome() async {
    return (await _dbWorker!.call('import_ytm_home', {}) as int?) ?? 0;
  }

  void setTrackPodcast(int trackId, bool isPodcast) =>
      _setTrackPodcast(_handle, trackId, isPodcast);

  void dispose() {
    _dbWorker?.dispose();
    _thumbWorker?.dispose();
    _shutdown(_handle);
    calloc.free(_telemetryScratch);
  }
}
