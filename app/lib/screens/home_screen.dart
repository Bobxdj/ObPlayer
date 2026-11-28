import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';
import '../widgets/spring_button.dart';

/// Apple Music-inspired Home screen matching the Figma `3:2` design:
/// Top Picks featured cards, Recently Played album grid, and Made For You mix tiles,
/// all driven by real local/online library tracks and embedded thumbnails.
class HomeScreen extends StatefulWidget {
  final ObPlayerBridge bridge;
  final PlaybackStateDto state;
  final ObTokens tokens;
  final VoidCallback onOpenLibrary;
  final VoidCallback onOpenPlaylists;
  final VoidCallback onOpenNowPlaying;

  const HomeScreen({
    super.key,
    required this.bridge,
    required this.state,
    required this.tokens,
    required this.onOpenLibrary,
    required this.onOpenPlaylists,
    required this.onOpenNowPlaying,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<TrackDto> _tracks = [];
  List<PlaylistDto> _playlists = [];
  final Map<String, Uint8List?> _thumbs = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final tracks = await widget.bridge.queryTracks(limit: 120, offset: 0);
    final playlists = widget.bridge.listPlaylists();
    if (!mounted) return;
    setState(() {
      _tracks = tracks;
      _playlists = playlists;
      _loading = false;
    });

    // Preload cover art for unique albums + current track
    final pathsToLoad = <String>{};
    if (widget.state.currentTrack != null) {
      pathsToLoad.add(widget.state.currentTrack!.path);
    }
    for (final t in tracks.take(24)) {
      pathsToLoad.add(t.path);
    }
    for (final p in pathsToLoad) {
      if (_thumbs.containsKey(p)) continue;
      final bytes = await widget.bridge.loadThumbnail(p, maxDim: 384);
      if (!mounted) return;
      setState(() => _thumbs[p] = bytes);
    }
  }

  List<TrackDto> _distinctAlbums() {
    final seen = <String>{};
    final out = <TrackDto>[];
    if (widget.state.currentTrack != null) {
      final cur = widget.state.currentTrack!;
      final key = '${cur.album.toLowerCase()}::${cur.artist.toLowerCase()}';
      if (seen.add(key)) out.add(cur);
    }
    for (final t in _tracks) {
      final key = '${t.album.toLowerCase()}::${t.artist.toLowerCase()}';
      if (seen.add(key)) out.add(t);
      if (out.length >= 10) break;
    }
    return out;
  }

  void _playCollection(List<TrackDto> queue, {int index = 0}) {
    if (queue.isEmpty) {
      widget.onOpenLibrary();
      return;
    }
    widget.bridge.resolveAndPlay(queue[index], queue: queue, queueIndex: index);
  }

  void _playAlbum(TrackDto seed) {
    final sameAlbum = _tracks
        .where((t) => t.album.toLowerCase() == seed.album.toLowerCase())
        .toList();
    if (sameAlbum.isNotEmpty) {
      _playCollection(sameAlbum, index: 0);
    } else {
      _playCollection([seed], index: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final albums = _distinctAlbums();
    final heroPrimary = albums.isNotEmpty ? albums.first : widget.state.currentTrack;
    final heroSecondary = albums.length > 1 ? albums[1] : heroPrimary;
    final recentFive = albums.take(5).toList();
    final roseAccent = const Color(0xFFFA6577);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(44, 18, 44, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header: Home + tagline
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              const Text(
                'Home',
                style: TextStyle(
                  fontSize: 34,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: Color(0xFFF5F3F1),
                ),
              ),
              const Spacer(),
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Text(
                  'A soundtrack for every side of you.',
                  style: TextStyle(
                    fontSize: 13.5,
                    color: Color(0xFFA89B93),
                    letterSpacing: -0.2,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Text(
            'TOP PICKS FOR YOU',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.0,
              color: Color(0xFFA89B93),
            ),
          ),
          const SizedBox(height: 12),

          // 2 Hero Featured Cards
          Row(
            children: [
              Expanded(
                child: _HeroFeaturedCard(
                  eyebrow: 'YOUR EVENING, REIMAGINED',
                  title: _playlists.isNotEmpty
                      ? _playlists.first.name
                      : (heroPrimary?.album.isNotEmpty == true ? heroPrimary!.album : 'After\nhours'),
                  subtitle: heroPrimary != null
                      ? '${heroPrimary.artist} • Slow-burning sounds for the late hours.'
                      : 'Slow-burning sounds for the late hours.',
                  gradientStart: const Color(0xFF41251E),
                  coverBytes: heroPrimary != null ? _thumbs[heroPrimary.path] : null,
                  onTap: () {
                    if (heroPrimary != null) {
                      _playAlbum(heroPrimary);
                    } else if (_playlists.isNotEmpty) {
                      widget.onOpenPlaylists();
                    } else {
                      widget.onOpenLibrary();
                    }
                  },
                ),
              ),
              const SizedBox(width: 24),
              Expanded(
                child: _HeroFeaturedCard(
                  eyebrow: 'FRESH FINDS, JUST FOR YOU',
                  title: 'Your next\nfavorite',
                  subtitle: 'A new wave of artists. A familiar feeling.',
                  gradientStart: const Color(0xFF182A43),
                  coverBytes: heroSecondary != null ? _thumbs[heroSecondary.path] : null,
                  onTap: () {
                    if (_tracks.isNotEmpty) {
                      final shuffled = List<TrackDto>.from(_tracks)..shuffle();
                      _playCollection(shuffled.take(30).toList());
                    } else {
                      widget.onOpenLibrary();
                    }
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 34),

          // Recently Played Section Header
          Row(
            children: [
              const Text(
                'Recently played',
                style: TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: Color(0xFFF5F3F1),
                ),
              ),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: widget.onOpenLibrary,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'See all',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: roseAccent,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.chevron_right_rounded, size: 17, color: roseAccent),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // 5 Square Album Cards
          if (_loading)
            const SizedBox(
              height: 220,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (recentFive.isEmpty)
            Container(
              height: 160,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0xFF272323),
                borderRadius: BorderRadius.circular(10),
              ),
              child: TextButton.icon(
                onPressed: widget.onOpenLibrary,
                icon: const Icon(Icons.folder_open_rounded),
                label: const Text('Scan a local music folder or search online to populate Home'),
              ),
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (int i = 0; i < 5; i++) ...[
                  Expanded(
                    child: i < recentFive.length
                        ? _AlbumGridCard(
                            track: recentFive[i],
                            thumb: _thumbs[recentFive[i].path],
                            isPlayingCurrent: widget.state.currentTrack?.album == recentFive[i].album &&
                                widget.state.isPlaying,
                            onTap: () => _playAlbum(recentFive[i]),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (i < 4) const SizedBox(width: 22),
                ],
              ],
            ),
          const SizedBox(height: 30),

          // Made For You Section
          Row(
            children: const [
              Text(
                'Made for you',
                style: TextStyle(
                  fontSize: 21,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: Color(0xFFF5F3F1),
                ),
              ),
              Spacer(),
              Text(
                'Updated for your listening',
                style: TextStyle(
                  fontSize: 13,
                  color: Color(0xFFAFA29A),
                  letterSpacing: -0.2,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _MadeForYouTile(
                  title: 'Favorites mix',
                  subtitle: 'The songs you come back to',
                  thumb: recentFive.isNotEmpty ? _thumbs[recentFive.first.path] : null,
                  onTap: () {
                    final favs = _tracks.take(25).toList();
                    _playCollection(favs);
                  },
                ),
              ),
              const SizedBox(width: 22),
              Expanded(
                child: _MadeForYouTile(
                  title: 'Discovery mix',
                  subtitle: 'Something new to love',
                  thumb: recentFive.length > 1 ? _thumbs[recentFive[1].path] : null,
                  onTap: () {
                    final list = List<TrackDto>.from(_tracks)..shuffle();
                    _playCollection(list.take(25).toList());
                  },
                ),
              ),
              const SizedBox(width: 22),
              Expanded(
                child: _MadeForYouTile(
                  title: 'Chill mix',
                  subtitle: 'A softer kind of sound',
                  thumb: recentFive.length > 2 ? _thumbs[recentFive[2].path] : null,
                  onTap: () {
                    final list = List<TrackDto>.from(_tracks.reversed).take(25).toList();
                    _playCollection(list);
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HeroFeaturedCard extends StatelessWidget {
  final String eyebrow;
  final String title;
  final String subtitle;
  final Color gradientStart;
  final Uint8List? coverBytes;
  final VoidCallback onTap;

  const _HeroFeaturedCard({
    required this.eyebrow,
    required this.title,
    required this.subtitle,
    required this.gradientStart,
    required this.coverBytes,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return SpringButton(
      pressedScale: 0.985,
      hoverScale: 1.01,
      onPressed: onTap,
      child: Container(
        height: 238,
        decoration: BoxDecoration(
          color: gradientStart,
          borderRadius: BorderRadius.circular(10),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.28),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (coverBytes != null)
              Image.memory(coverBytes!, fit: BoxFit.cover)
            else
              Container(color: gradientStart),
            Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  stops: const [0.0, 0.52, 1.0],
                  colors: [
                    gradientStart.withValues(alpha: 0.98),
                    gradientStart.withValues(alpha: 0.74),
                    gradientStart.withValues(alpha: 0.08),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(26, 24, 24, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    eyebrow,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.0,
                      color: Color(0xFFE9D5C9),
                    ),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: 240,
                    child: Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 32,
                        height: 1.12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: 290,
                    child: Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xFFE5D5CE),
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                  const Spacer(),
                  Row(
                    children: [
                      Container(
                        width: 30,
                        height: 30,
                        decoration: const BoxDecoration(
                          color: Color(0xFFF8EFEB),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(Icons.play_arrow_rounded, size: 19, color: gradientStart),
                      ),
                      const SizedBox(width: 10),
                      const Text(
                        'Listen now',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AlbumGridCard extends StatelessWidget {
  final TrackDto track;
  final Uint8List? thumb;
  final bool isPlayingCurrent;
  final VoidCallback onTap;

  const _AlbumGridCard({
    required this.track,
    required this.thumb,
    required this.isPlayingCurrent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF2B2726),
                borderRadius: BorderRadius.circular(7),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.24),
                    blurRadius: 10,
                    offset: const Offset(0, 5),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (thumb != null)
                    Image.memory(thumb!, fit: BoxFit.cover)
                  else
                    const Center(
                      child: Icon(Icons.album_rounded, size: 54, color: Colors.white24),
                    ),
                  if (isPlayingCurrent)
                    Positioned(
                      right: 10,
                      bottom: 10,
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: const BoxDecoration(
                          color: Color(0xFF251C17),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.graphic_eq_rounded,
                          size: 17,
                          color: Colors.white,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 11),
          Text(
            track.album.isNotEmpty ? track.album : track.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w500,
              color: Color(0xFFF0EAE6),
              letterSpacing: -0.25,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            track.artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              color: Color(0xFFAFA29A),
              letterSpacing: -0.2,
            ),
          ),
        ],
      ),
    );
  }
}

class _MadeForYouTile extends StatelessWidget {
  final String title;
  final String subtitle;
  final Uint8List? thumb;
  final VoidCallback onTap;

  const _MadeForYouTile({
    required this.title,
    required this.subtitle,
    required this.thumb,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF272323),
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 54,
          child: Row(
            children: [
              Container(
                width: 54,
                height: 54,
                color: const Color(0xFF332D2C),
                child: thumb != null
                    ? Image.memory(thumb!, fit: BoxFit.cover)
                    : const Icon(Icons.music_note_rounded, size: 22, color: Colors.white38),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFF0EAE6),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFAFA29A),
                      ),
                    ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.only(right: 12),
                child: Icon(Icons.play_arrow_rounded, size: 18, color: Color(0xFFF0EAE6)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
