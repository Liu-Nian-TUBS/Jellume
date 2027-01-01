import 'dart:async';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'client_identity.dart';
import 'http_transport.dart';
import 'models.dart';

/// Plex Media Server protocol adapter that maps Plex REST API responses into
/// the unified [MediaItem] / [MediaPage] / Jellyfin-like JSON structures used
/// across Jellume.
class PlexAdapter {
  PlexAdapter(this.api);

  final MediaApi api;

  Server get server => api.server;
  ClientIdentity get identity => api.identity;

  String get _platformName => switch (defaultTargetPlatform) {
    TargetPlatform.iOS => 'tvOS',
    TargetPlatform.android => 'Android',
    TargetPlatform.macOS => 'macOS',
    _ => 'Flutter',
  };

  Map<String, String> get headers => {
    'Accept': 'application/json',
    'Content-Type': 'application/json',
    'User-Agent': api.userAgent,
    'X-Plex-Product': identity.client,
    'X-Plex-Version': identity.version,
    'X-Plex-Client-Identifier': server.deviceId,
    'X-Plex-Device': identity.device,
    'X-Plex-Platform': _platformName,
    if (server.token.isNotEmpty) 'X-Plex-Token': server.token,
  };

  Uri resolveMedia(String input, {bool authenticate = true}) {
    final parsed = Uri.parse(input);
    final resolved = (parsed.hasScheme || input.startsWith('//'))
        ? api.base.resolve(input)
        : api.url(parsed.path).replace(query: parsed.query);
    if (!['http', 'https'].contains(resolved.scheme) ||
        resolved.host.isEmpty ||
        resolved.userInfo.isNotEmpty) {
      throw const FormatException('媒体地址协议无效');
    }
    if (authenticate &&
        resolved.origin == api.base.origin &&
        server.token.isNotEmpty &&
        !resolved.queryParameters.keys.any(
          (k) => k.toLowerCase() == 'x-plex-token',
        )) {
      final token = Uri.encodeQueryComponent(server.token);
      return resolved.replace(
        query:
            '${resolved.query.isEmpty ? '' : '${resolved.query}&'}X-Plex-Token=$token',
      );
    }
    return resolved;
  }

  /// Authenticate either directly with a Plex Token (when [username] is empty)
  /// or via plex.tv account credentials, then verify access to the target PMS.
  Future<Json> login(
    String username,
    String password,
    RequestScope scope,
  ) async {
    var token = password.trim();
    var resolvedUser = username.trim();
    var userId = '';

    if (resolvedUser.isNotEmpty) {
      if (token.isEmpty) {
        throw const LoginException(401);
      }
      // Sign in against plex.tv to obtain an authToken.
      final signInUri = Uri.parse('https://plex.tv/api/v2/users/signin');
      final Json authResult;
      try {
        final bytes = await readHttpBytes(
          api.client,
          signInUri,
          method: 'POST',
          headers: {
            'Accept': 'application/json',
            'Content-Type': 'application/x-www-form-urlencoded',
            'User-Agent': api.userAgent,
            'X-Plex-Product': identity.client,
            'X-Plex-Version': identity.version,
            'X-Plex-Client-Identifier': server.deviceId,
            'X-Plex-Device': identity.device,
            'X-Plex-Platform': _platformName,
          },
          body:
              'login=${Uri.encodeQueryComponent(resolvedUser)}&password=${Uri.encodeQueryComponent(password)}',
          scope: scope,
          limit: 1024 * 1024,
          sizeError: '服务器响应过大',
          addressError: '服务器重定向过多',
          apiRedirectErrors: true,
        );
        authResult = object(api.decodeJsonBytes(bytes));
      } on ApiException catch (error) {
        if (const {401, 403, 429}.contains(error.status)) {
          throw LoginException(error.status);
        }
        rethrow;
      }
      final authToken = string(authResult['authToken']).trim();
      if (authToken.isEmpty) {
        throw const FormatException('Plex 登录响应无效');
      }
      token = authToken;
      userId = '${authResult['id'] ?? ''}';
      final accountName = string(authResult['username']).trim();
      if (accountName.isNotEmpty) resolvedUser = accountName;
    } else if (token.isEmpty) {
      throw const FormatException('请输入 Plex Token 或用户名和密码');
    }

    // Verify token against the target Plex Media Server.
    final Json rootInfo;
    try {
      final bytes = await readHttpBytes(
        api.client,
        api.url('/'),
        approvedServer: api.approvedHttpServer,
        method: 'GET',
        headers: {...headers, 'X-Plex-Token': token},
        scope: scope,
        limit: 4 * 1024 * 1024,
        sizeError: '服务器响应过大',
        addressError: '服务器重定向过多',
        apiRedirectErrors: true,
      );
      rootInfo = object(object(api.decodeJsonBytes(bytes))['MediaContainer']);
    } on ApiException catch (error) {
      if (const {401, 403, 429}.contains(error.status)) {
        throw LoginException(error.status);
      }
      rethrow;
    }

    final machineId = string(rootInfo['machineIdentifier']).trim();
    final friendlyName = string(rootInfo['friendlyName']).trim();
    final serverVersion = string(rootInfo['version']).trim();
    final myPlexUser = string(rootInfo['myPlexUsername']).trim();
    if (resolvedUser.isEmpty) {
      resolvedUser = myPlexUser.isNotEmpty ? myPlexUser : 'Plex';
    }
    if (userId.isEmpty) {
      userId = machineId.isNotEmpty ? machineId : resolvedUser;
    }

    return {
      'AccessToken': token,
      'ServerId': machineId,
      'ServerName': friendlyName,
      'ServerVersion': serverVersion,
      'User': {'Id': userId, 'Name': resolvedUser},
    };
  }

  Future<MediaPage> views(RequestScope scope) async {
    final raw = object(await api.get('/library/sections', scope: scope));
    final container = object(raw['MediaContainer']);
    final dirs = objects(container['Directory']);
    final items = dirs.map((dir) {
      final key = string(dir['key']);
      final title = string(dir['title']);
      final plexType = string(dir['type']).toLowerCase();
      final collectionType = switch (plexType) {
        'movie' => 'movies',
        'show' => 'tvshows',
        'artist' => 'music',
        _ => 'homevideos',
      };
      final thumb = string(dir['thumb']);
      final art = string(dir['art']);
      return MediaItem({
        'Id': key,
        'Name': title,
        'Type': 'CollectionFolder',
        'CollectionType': collectionType,
        if (thumb.isNotEmpty) 'ImageTags': {'Primary': thumb},
        if (art.isNotEmpty) 'BackdropImageTags': [art],
      });
    }).toList();
    return MediaPage(items, items.length, hasMore: false);
  }

  Future<MediaPage> query(Json params, RequestScope scope) async {
    final searchTerm = string(params['SearchTerm']).trim();
    final start = _intParam(params['StartIndex']) ?? 0;
    final limit = _intParam(params['Limit']) ?? 24;
    final parentId = string(params['ParentId']).trim();
    final idsParam = string(params['Ids']).trim();

    if (idsParam.isNotEmpty) {
      final raw = object(
        await api.get('/library/metadata/$idsParam', scope: scope),
      );
      return _parseMetadataPage(raw, offset: 0, limit: limit);
    }

    if (searchTerm.isNotEmpty) {
      final raw = object(
        await api.get(
          '/hubs/search',
          params: {'query': searchTerm, 'limit': limit},
          scope: scope,
        ),
      );
      final container = object(raw['MediaContainer']);
      final hubs = objects(container['Hub']);
      final items = <MediaItem>[];
      final seen = <String>{};
      final allowedTypes = _allowedJellyfinTypes(
        string(params['IncludeItemTypes']),
      );
      for (final hub in hubs) {
        for (final meta in objects(hub['Metadata'])) {
          final item = _metadataToMediaItem(meta);
          if (item.id.isEmpty || !seen.add(item.id)) continue;
          if (allowedTypes != null && !allowedTypes.contains(item.type)) {
            continue;
          }
          items.add(item);
        }
      }
      final paged = items.skip(start).take(limit).toList();
      return MediaPage(
        paged,
        items.length,
        rawCount: paged.length,
        hasMore: start + paged.length < items.length,
      );
    }

    final queryParams = <String, dynamic>{
      'X-Plex-Container-Start': start,
      'X-Plex-Container-Size': limit,
    };

    final plexType = _plexTypeParam(string(params['IncludeItemTypes']));
    if (plexType != null && plexType.isNotEmpty) {
      queryParams['type'] = plexType;
    }

    final filters = string(params['Filters']);
    if (filters.contains('IsPlayed')) {
      queryParams['viewCount>'] = 0;
    } else if (filters.contains('IsUnplayed')) {
      queryParams['unwatched'] = 1;
    }

    final genres = string(params['Genres']).trim();
    if (genres.isNotEmpty) queryParams['genre'] = genres;
    final years = string(params['Years']).trim();
    if (years.isNotEmpty) queryParams['year'] = years;
    final tags = string(params['Tags']).trim();
    if (tags.isNotEmpty) queryParams['label'] = tags;

    final sort = _plexSortParam(
      string(params['SortBy']),
      string(params['SortOrder']),
    );
    if (sort != null) queryParams['sort'] = sort;

    String path;
    if (parentId.isNotEmpty) {
      // Distinguish library section IDs (small numeric section keys or 'all')
      // from metadata container IDs (collections, albums, etc.).
      final isCollectionOrItem =
          string(params['IncludeItemTypes']).contains('Audio') ||
          params['IsCollectionChild'] == true;
      if (isCollectionOrItem) {
        path = '/library/metadata/${Uri.encodeComponent(parentId)}/children';
      } else {
        try {
          final raw = object(
            await api.get(
              '/library/sections/${Uri.encodeComponent(parentId)}/all',
              params: queryParams,
              scope: scope,
            ),
          );
          return _parseMetadataPage(raw, offset: start, limit: limit);
        } on ApiException catch (e) {
          if (e.status != 404) rethrow;
          path = '/library/metadata/${Uri.encodeComponent(parentId)}/children';
        }
      }
    } else {
      path = '/library/all';
    }

    final raw = object(
      await api.get(path, params: queryParams, scope: scope),
    );
    return _parseMetadataPage(raw, offset: start, limit: limit);
  }

  Future<MediaPage> resume(int start, RequestScope scope) async {
    try {
      final raw = object(
        await api.get(
          '/hubs/continueWatching/items',
          params: {'X-Plex-Container-Start': start, 'X-Plex-Container-Size': 24},
          scope: scope,
        ),
      );
      return _parseMetadataPage(raw, offset: start, limit: 24);
    } on ApiException catch (e) {
      if (e.status != 404) rethrow;
      final raw = object(
        await api.get(
          '/library/onDeck',
          params: {'X-Plex-Container-Start': start, 'X-Plex-Container-Size': 24},
          scope: scope,
        ),
      );
      return _parseMetadataPage(raw, offset: start, limit: 24);
    }
  }

  Future<MediaPage> nextUp(int start, RequestScope scope) async {
    final raw = object(
      await api.get(
        '/library/onDeck',
        params: {'X-Plex-Container-Start': start, 'X-Plex-Container-Size': 24},
        scope: scope,
      ),
    );
    return _parseMetadataPage(raw, offset: start, limit: 24);
  }

  Future<MediaPage> watchHistory(
    int offset,
    int limit,
    RequestScope scope, {
    String? seriesId,
  }) async {
    if (seriesId != null) {
      final raw = object(
        await api.get(
          '/library/metadata/${Uri.encodeComponent(seriesId)}/allLeaves',
          scope: scope,
        ),
      );
      final container = object(raw['MediaContainer']);
      final watched = objects(container['Metadata'])
          .map(_metadataToMediaItem)
          .where((item) => item.played)
          .toList()
        ..sort((a, b) {
          final da =
              DateTime.tryParse(string(a.userData['LastPlayedDate'])) ??
              DateTime.fromMillisecondsSinceEpoch(0);
          final db =
              DateTime.tryParse(string(b.userData['LastPlayedDate'])) ??
              DateTime.fromMillisecondsSinceEpoch(0);
          return db.compareTo(da);
        });
      final paged = watched.skip(offset).take(limit).toList();
      return MediaPage(
        paged,
        watched.length,
        rawCount: paged.length,
        hasMore: offset + paged.length < watched.length,
      );
    }

    final raw = object(
      await api.get(
        '/status/sessions/history/all',
        params: {
          'sort': 'viewedAt:desc',
          'X-Plex-Container-Start': offset,
          'X-Plex-Container-Size': limit,
        },
        scope: scope,
      ),
    );
    final container = object(raw['MediaContainer']);
    final total = _intParam(container['totalSize']);
    final rows = objects(container['Metadata']);
    final items = <MediaItem>[];
    for (final row in rows) {
      final type = string(row['type']).toLowerCase();
      if (type == 'episode') {
        final seriesKey = string(row['grandparentRatingKey']);
        final thumb = string(row['grandparentThumb'], string(row['thumb']));
        items.add(
          MediaItem(
            {
              'Id': seriesKey.isNotEmpty ? seriesKey : string(row['ratingKey']),
              'Type': 'Series',
              'Name': string(row['grandparentTitle'], string(row['title'])),
              if (thumb.isNotEmpty) 'ImageTags': {'Primary': thumb},
            },
            latestWatchedEpisode: (
              season: _intParam(row['parentIndex']),
              episode: _intParam(row['index']),
            ),
          ),
        );
      } else if (type == 'movie') {
        items.add(_metadataToMediaItem(row));
      }
    }
    return MediaPage(
      items,
      total,
      rawCount: rows.length,
      hasMore: total != null ? offset + rows.length < total : rows.length >= limit,
    );
  }

  Future<MediaItem> item(String id, RequestScope scope) async {
    final raw = object(
      await api.get(
        '/library/metadata/${Uri.encodeComponent(id)}',
        params: {'includeMarkers': 1, 'includeChapters': 1},
        scope: scope,
      ),
    );
    final container = object(raw['MediaContainer']);
    final list = objects(container['Metadata']);
    if (list.isEmpty) throw const FormatException('未找到请求的媒体条目');
    return _metadataToMediaItem(list.first);
  }

  Future<MediaPage> seasons(String id, RequestScope scope) async {
    final raw = object(
      await api.get(
        '/library/metadata/${Uri.encodeComponent(id)}/children',
        scope: scope,
      ),
    );
    return _parseMetadataPage(raw, offset: 0, limit: 200);
  }

  Future<MediaPage> episodes(
    String id,
    String? season,
    int offset,
    RequestScope scope,
  ) async {
    final targetId = (season != null && season.isNotEmpty) ? season : id;
    final path = (season != null && season.isNotEmpty)
        ? '/library/metadata/${Uri.encodeComponent(targetId)}/children'
        : '/library/metadata/${Uri.encodeComponent(targetId)}/allLeaves';
    final raw = object(
      await api.get(
        path,
        params: {
          'X-Plex-Container-Start': offset,
          'X-Plex-Container-Size': MediaApi.episodePageSize,
        },
        scope: scope,
      ),
    );
    return _parseMetadataPage(
      raw,
      offset: offset,
      limit: MediaApi.episodePageSize,
    );
  }

  Future<MediaPage> queueEpisodes(
    String id,
    int offset,
    RequestScope scope,
  ) async {
    final raw = object(
      await api.get(
        '/library/metadata/${Uri.encodeComponent(id)}/allLeaves',
        params: {'X-Plex-Container-Start': offset, 'X-Plex-Container-Size': 100},
        scope: scope,
      ),
    );
    return _parseMetadataPage(raw, offset: offset, limit: 100);
  }

  Future<MediaPage> similar(
    String id,
    RequestScope scope, {
    int? limit,
  }) async {
    final raw = object(
      await api.get(
        '/library/metadata/${Uri.encodeComponent(id)}/similar',
        params: {'count': limit ?? 12},
        scope: scope,
      ),
    );
    return _parseMetadataPage(raw, offset: 0, limit: limit ?? 12);
  }

  Future<void> played(String id, bool value, RequestScope scope) async {
    final endpoint = value ? '/:/scrobble' : '/:/unscrobble';
    await api.get(
      endpoint,
      params: {'identifier': 'com.plexapp.plugins.library', 'key': id},
      scope: scope,
    );
  }

  Future<void> favorite(String id, bool value, RequestScope scope) async {
    await api.request(
      'PUT',
      '/:/rate',
      params: {
        'identifier': 'com.plexapp.plugins.library',
        'key': id,
        'rating': value ? 10 : -1,
      },
      scope: scope,
    );
  }

  Future<Json> filters(String parent, String types, RequestScope scope) async {
    Future<List<String>> fetchTags(String facet) async {
      try {
        final raw = object(
          await api.get(
            '/library/sections/${Uri.encodeComponent(parent)}/$facet',
            scope: scope,
          ),
        );
        final dirs = objects(object(raw['MediaContainer'])['Directory']);
        return dirs
            .map((d) => string(d['title']).trim())
            .where((s) => s.isNotEmpty)
            .toList();
      } on Cancelled {
        rethrow;
      } catch (_) {
        return const [];
      }
    }

    final results = await Future.wait([
      fetchTags('genre'),
      fetchTags('label'),
      fetchTags('year'),
    ]);
    return {
      'Genres': results[0],
      'Tags': results[1],
      'Years': results[2],
    };
  }

  String? artwork(MediaItem item, [String type = 'Primary', int width = 600]) {
    final tags = object(item.data['ImageTags']);
    String? plexPath;
    if (type == 'Backdrop') {
      final backdrops = item.data['BackdropImageTags'];
      if (backdrops is List && backdrops.isNotEmpty) {
        plexPath = '${backdrops.first}';
      } else {
        final parentArt = string(item.data['PlexParentArt']);
        if (parentArt.isNotEmpty) plexPath = parentArt;
      }
    } else if (type == 'Thumb') {
      if (item.isEpisode) {
        final primary = string(tags['Primary']);
        if (primary.isNotEmpty) plexPath = primary;
      }
      plexPath ??= artwork(item, 'Backdrop', width) != null
          ? null
          : string(tags['Primary']);
      if (plexPath == null) {
        return artwork(item, 'Backdrop', width) ??
            artwork(item, 'Primary', width);
      }
    } else {
      final tag = string(tags[type]);
      if (tag.isNotEmpty) {
        plexPath = tag;
      } else if (type == 'Primary') {
        final seriesTag = string(item.data['SeriesPrimaryImageTag']);
        if (seriesTag.isNotEmpty) plexPath = seriesTag;
      }
    }
    if (plexPath == null || plexPath.isEmpty) return null;
    if (plexPath.startsWith('http://') || plexPath.startsWith('https://')) {
      return plexPath;
    }
    return api
        .url('/photo/:/transcode', {
          'width': width,
          'height': width,
          'minSize': 1,
          'upscale': 1,
          'url': plexPath,
        })
        .toString();
  }

  Future<void> reportTimeline({
    required String itemId,
    required String state,
    required int positionMs,
    required int durationMs,
    String? playSessionId,
    required RequestScope scope,
  }) async {
    await api.get(
      '/:/timeline',
      params: {
        'ratingKey': itemId,
        'key': '/library/metadata/$itemId',
        'state': state,
        'time': positionMs,
        'duration': durationMs,
        if (playSessionId != null && playSessionId.isNotEmpty)
          'X-Plex-Session-Identifier': playSessionId,
      },
      scope: scope,
    );
  }

  Future<void> stopTranscode(String playSessionId, RequestScope scope) async {
    await api.get(
      '/video/:/transcode/universal/stop',
      params: {'session': playSessionId},
      scope: scope,
    );
  }

  MediaPage _parseMetadataPage(
    Json raw, {
    required int offset,
    required int limit,
  }) {
    final container = object(raw['MediaContainer']);
    final list = objects(container['Metadata']);
    final items = list
        .map(_metadataToMediaItem)
        .where((x) => x.id.isNotEmpty)
        .toList();
    final total = _intParam(container['totalSize']);
    return MediaPage(
      items,
      total,
      rawCount: list.length,
      hasMore: total != null
          ? offset + list.length < total
          : list.length >= limit,
    );
  }

  MediaItem _metadataToMediaItem(Json meta) {
    final plexType = string(meta['type']).toLowerCase();
    final jellyfinType = switch (plexType) {
      'movie' => 'Movie',
      'show' => 'Series',
      'season' => 'Season',
      'episode' => 'Episode',
      'artist' => 'MusicArtist',
      'album' => 'MusicAlbum',
      'track' => 'Audio',
      'collection' => 'BoxSet',
      _ => 'Video',
    };

    final id = string(meta['ratingKey']);
    final durationMs = number(meta['duration']);
    final durationTicks = (durationMs * 10000).round();
    final offsetMs = number(meta['viewOffset']);
    final positionTicks = (offsetMs * 10000).round();
    final viewCount = _intParam(meta['viewCount']) ?? 0;
    final userRating = number(meta['userRating']);
    final lastViewedAt = _intParam(meta['lastViewedAt']);
    final addedAt = _intParam(meta['addedAt']);

    final thumb = string(meta['thumb']);
    final art = string(meta['art']);
    final parentArt = string(meta['parentArt'], string(meta['grandparentArt']));
    final seriesThumb = string(meta['grandparentThumb']);

    final mediaSources = <Json>[];
    final rawMediaList = objects(meta['Media']);
    for (var mIdx = 0; mIdx < rawMediaList.length; mIdx++) {
      final media = rawMediaList[mIdx];
      final parts = objects(media['Part']);
      if (parts.isEmpty) continue;
      final part = parts.first;
      final partKey = string(part['key']);
      final partId = string(part['id'], '$mIdx');
      final streams = objects(part['Stream']).map(_streamToJson).toList();
      final defaultAudio = streams
          .where((s) => s['Type'] == 'Audio' && s['IsDefault'] == true)
          .firstOrNull;
      final partDurationMs = number(part['duration'], durationMs);
      final bitrateKbps = number(media['bitrate']);
      final videoRes = string(media['videoResolution']);
      final displayName = [
        if (videoRes.isNotEmpty) videoRes.toUpperCase(),
        string(media['videoCodec']).toUpperCase(),
        string(media['container']).toUpperCase(),
      ].where((s) => s.isNotEmpty).join(' · ');

      mediaSources.add({
        'Id': '$id:$partId',
        'Name': displayName.isNotEmpty ? displayName : 'Source ${mIdx + 1}',
        'Path': string(part['file']),
        'Container': string(part['container'], string(media['container'])),
        'Size': part['size'],
        'Bitrate': (bitrateKbps * 1000).round(),
        'RunTimeTicks': (partDurationMs * 10000).round(),
        'SupportsDirectPlay': partKey.isNotEmpty,
        'SupportsTranscoding': true,
        'MediaStreams': streams,
        if (defaultAudio?['Index'] != null)
          'DefaultAudioStreamIndex': defaultAudio!['Index'],
        'PlexPartKey': partKey,
        'PlexPartId': partId,
        'PlexMediaIndex': mIdx,
      });
    }

    final chapters = objects(meta['Chapter']).map((ch) {
      final startMs = number(ch['startTimeOffset']);
      return {
        'Name': string(ch['tag']),
        'StartPositionTicks': (startMs * 10000).round(),
      };
    }).toList();

    final segments = <Json>[];
    for (final marker in objects(meta['Marker'])) {
      final mType = string(marker['type']).toLowerCase();
      final segType = switch (mType) {
        'intro' => 'Intro',
        'credits' => 'Outro',
        _ => null,
      };
      if (segType == null) continue;
      segments.add({
        'Type': segType,
        'StartTicks': (number(marker['startTimeOffset']) * 10000).round(),
        'EndTicks': (number(marker['endTimeOffset']) * 10000).round(),
      });
    }

    final people = objects(meta['Role']).map((role) {
      return {
        'Name': string(role['tag']),
        'Role': string(role['role']),
        'Type': 'Actor',
      };
    }).toList();

    final genres = objects(meta['Genre'])
        .map((g) => string(g['tag']).trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final providerIds = <String, String>{};
    for (final guid in objects(meta['Guid'])) {
      final rawGuid = string(guid['id']);
      final sep = rawGuid.indexOf('://');
      if (sep > 0) {
        final scheme = rawGuid.substring(0, sep).toLowerCase();
        final val = rawGuid.substring(sep + 3);
        if (val.isNotEmpty) {
          switch (scheme) {
            case 'imdb':
              providerIds['Imdb'] = val;
            case 'tmdb':
              providerIds['Tmdb'] = val;
            case 'tvdb':
              providerIds['Tvdb'] = val;
          }
        }
      }
    }

    return MediaItem({
      'Id': id,
      'Name': string(meta['title']),
      'Type': jellyfinType,
      'Overview': string(meta['summary']),
      if (meta['year'] != null) 'ProductionYear': meta['year'],
      if (meta['audienceRating'] ?? meta['rating'] case final num r)
        'CommunityRating': r.toDouble(),
      if (string(meta['originallyAvailableAt']).isNotEmpty)
        'PremiereDate': meta['originallyAvailableAt'],
      if (addedAt != null)
        'DateCreated': DateTime.fromMillisecondsSinceEpoch(
          addedAt * 1000,
          isUtc: true,
        ).toIso8601String(),
      'RunTimeTicks': durationTicks,
      if (string(meta['grandparentRatingKey']).isNotEmpty)
        'SeriesId': string(meta['grandparentRatingKey']),
      if (string(meta['grandparentTitle']).isNotEmpty)
        'SeriesName': string(meta['grandparentTitle']),
      if (string(meta['parentRatingKey']).isNotEmpty) ...{
        'SeasonId': string(meta['parentRatingKey']),
        'ParentId': string(meta['parentRatingKey']),
      },
      if (meta['index'] != null) 'IndexNumber': meta['index'],
      if (meta['parentIndex'] != null) 'ParentIndexNumber': meta['parentIndex'],
      if (meta['childCount'] != null) 'ChildCount': meta['childCount'],
      if (meta['leafCount'] != null) 'RecursiveItemCount': meta['leafCount'],
      if (thumb.isNotEmpty) 'ImageTags': {'Primary': thumb},
      if (art.isNotEmpty) 'BackdropImageTags': [art],
      if (parentArt.isNotEmpty) 'PlexParentArt': parentArt,
      if (seriesThumb.isNotEmpty) 'SeriesPrimaryImageTag': seriesThumb,
      'UserData': {
        'PlaybackPositionTicks': positionTicks,
        'Played': viewCount > 0,
        'IsFavorite': userRating >= 9,
        'PlayedPercentage': durationMs > 0
            ? (offsetMs / durationMs * 100).clamp(0, 100)
            : 0,
        if (lastViewedAt != null)
          'LastPlayedDate': DateTime.fromMillisecondsSinceEpoch(
            lastViewedAt * 1000,
            isUtc: true,
          ).toIso8601String(),
      },
      if (mediaSources.isNotEmpty) 'MediaSources': mediaSources,
      if (chapters.isNotEmpty) 'Chapters': chapters,
      if (segments.isNotEmpty) 'MediaSegments': segments,
      if (people.isNotEmpty) 'People': people,
      if (genres.isNotEmpty) 'Genres': genres,
      if (providerIds.isNotEmpty) 'ProviderIds': providerIds,
    });
  }

  Json _streamToJson(Json stream) {
    final streamType = _intParam(stream['streamType']);
    final type = switch (streamType) {
      1 => 'Video',
      2 => 'Audio',
      3 => 'Subtitle',
      _ => 'Unknown',
    };

    final doviPresent = stream['DOVIPresent'] == true;
    final doviProfile = _intParam(stream['DOVIProfile']);
    final colorTrc = string(stream['colorTrc']).toLowerCase();
    String videoRangeType = 'SDR';
    if (doviPresent) {
      videoRangeType = switch (doviProfile) {
        7 => 'DOVIWithEL',
        8 => 'DOVIWithHDR10',
        _ => 'DOVI',
      };
    } else if (colorTrc == 'smpte2084') {
      videoRangeType = 'HDR10';
    } else if (colorTrc == 'arib-std-b67') {
      videoRangeType = 'HLG';
    }

    final key = string(stream['key']);
    final isExternal = type == 'Subtitle' && key.isNotEmpty;

    return {
      'Type': type,
      if (stream['index'] != null) 'Index': stream['index'],
      'Codec': string(stream['codec']),
      'Language': string(stream['languageCode'], string(stream['language'])),
      'Title': string(stream['title'], string(stream['displayTitle'])),
      'DisplayTitle': string(
        stream['extendedDisplayTitle'],
        string(stream['displayTitle'], string(stream['title'])),
      ),
      'IsDefault': stream['default'] == true,
      'IsForced': stream['forced'] == true,
      'IsExternal': isExternal,
      if (isExternal) 'DeliveryUrl': key,
      if (stream['channels'] != null) 'Channels': stream['channels'],
      if (stream['width'] != null) 'Width': stream['width'],
      if (stream['height'] != null) 'Height': stream['height'],
      if (stream['bitrate'] != null)
        'BitRate': (number(stream['bitrate']) * 1000).round(),
      if (type == 'Video') ...{
        'VideoRange': doviPresent
            ? 'DOVI'
            : (videoRangeType == 'SDR' ? 'SDR' : 'HDR'),
        'VideoRangeType': videoRangeType,
        if (doviProfile != null) 'DvProfile': doviProfile,
      },
      if (stream['id'] != null) 'PlexStreamId': stream['id'],
    };
  }

  static int? _intParam(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static Set<String>? _allowedJellyfinTypes(String raw) {
    if (raw.trim().isEmpty) return null;
    return raw.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
  }

  static String? _plexTypeParam(String raw) {
    final types = _allowedJellyfinTypes(raw);
    if (types == null || types.isEmpty) return null;
    if (types.contains('Movie') && !types.contains('Series')) return '1';
    if (types.contains('Series') && !types.contains('Movie')) return '2';
    if (types.contains('Season')) return '3';
    if (types.contains('Episode')) return '4';
    if (types.contains('MusicAlbum')) return '9';
    if (types.contains('Audio')) return '10';
    if (types.contains('BoxSet')) return '18';
    return null;
  }

  static String? _plexSortParam(String sortBy, String sortOrder) {
    if (sortBy.isEmpty) return null;
    final desc = sortOrder.toLowerCase() == 'descending';
    final dir = desc ? 'desc' : 'asc';
    final primary = sortBy.split(',').first.trim();
    final field = switch (primary) {
      'DateCreated' => 'addedAt',
      'SortName' || 'Name' => 'titleSort',
      'CommunityRating' => 'rating',
      'PremiereDate' || 'ProductionYear' => 'originallyAvailableAt',
      'DatePlayed' => 'lastViewedAt',
      'Random' => 'random',
      _ => null,
    };
    return field == null ? null : '$field:$dir';
  }
}
