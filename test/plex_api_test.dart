import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_jellyfin_client/core/api.dart';
import 'package:my_jellyfin_client/core/models.dart';
import 'package:my_jellyfin_client/core/playback_quality.dart';
import 'package:my_jellyfin_client/core/tvos_playback.dart';
import 'package:my_jellyfin_client/player/playback_reporter.dart';

void main() {
  Server plexServer({String token = 'plex-secret-token'}) => Server(
    id: 'plex-1',
    name: 'My Plex',
    address: 'http://192.168.1.10:32400',
    protocol: 'plex',
    userId: 'user-1',
    userName: 'Tester',
    token: token,
    deviceId: 'device-1',
  );

  test('Plex token login verifies against local PMS root', () async {
    final requests = <http.Request>[];
    final client = MockClient((req) async {
      requests.add(req);
      if (req.url.path == '/') {
        return http.Response(
          jsonEncode({
            'MediaContainer': {
              'machineIdentifier': 'machine-abc',
              'friendlyName': 'Living Room Plex',
              'version': '1.41.0.8994',
              'myPlexUsername': 'nian',
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('Not Found', 404);
    });

    final api = MediaApi(plexServer(token: ''), client: client);
    final result = await api.login('', 'my-token-123', RequestScope());
    expect(result['AccessToken'], 'my-token-123');
    expect(result['ServerId'], 'machine-abc');
    expect(result['ServerName'], 'Living Room Plex');
    expect(result['User'], {'Id': 'machine-abc', 'Name': 'nian'});
    expect(requests.single.headers['X-Plex-Token'], 'my-token-123');
  });

  test('Plex views, item metadata, artwork and resolveMedia work', () async {
    final client = MockClient((req) async {
      if (req.url.path == '/library/sections') {
        return http.Response(
          jsonEncode({
            'MediaContainer': {
              'Directory': [
                {
                  'key': '1',
                  'title': 'Movies',
                  'type': 'movie',
                  'thumb': '/:/resources/movie.png',
                },
                {
                  'key': '2',
                  'title': 'TV Shows',
                  'type': 'show',
                },
              ],
            },
          }),
          200,
        );
      }
      if (req.url.path == '/library/metadata/101') {
        return http.Response(
          jsonEncode({
            'MediaContainer': {
              'Metadata': [
                {
                  'ratingKey': '101',
                  'title': 'Dune: Part Two',
                  'type': 'movie',
                  'summary': 'Sci-fi epic',
                  'year': 2024,
                  'duration': 9960000,
                  'viewOffset': 120000,
                  'viewCount': 1,
                  'thumb': '/library/metadata/101/thumb/1700',
                  'art': '/library/metadata/101/art/1700',
                  'Genre': [
                    {'tag': 'Sci-Fi'},
                  ],
                  'Guid': [
                    {'id': 'tmdb://693134'},
                  ],
                  'Chapter': [
                    {'tag': 'Opening', 'startTimeOffset': 0},
                  ],
                  'Marker': [
                    {
                      'type': 'intro',
                      'startTimeOffset': 10000,
                      'endTimeOffset': 90000,
                    },
                  ],
                  'Media': [
                    {
                      'id': '500',
                      'container': 'mkv',
                      'videoCodec': 'hevc',
                      'videoResolution': '4k',
                      'bitrate': 45000,
                      'Part': [
                        {
                          'id': '501',
                          'key': '/library/parts/501/1700/file.mkv',
                          'file': '/media/movies/Dune.mkv',
                          'container': 'mkv',
                          'size': 20000000000,
                          'Stream': [
                            {
                              'id': 1,
                              'streamType': 1,
                              'index': 0,
                              'codec': 'hevc',
                              'width': 3840,
                              'height': 2160,
                              'DOVIPresent': true,
                              'DOVIProfile': 8,
                            },
                            {
                              'id': 2,
                              'streamType': 2,
                              'index': 1,
                              'codec': 'eac3',
                              'languageCode': 'eng',
                              'channels': 6,
                              'default': true,
                            },
                            {
                              'id': 3,
                              'streamType': 3,
                              'index': 2,
                              'codec': 'srt',
                              'languageCode': 'chi',
                              'key': '/library/streams/3',
                            },
                          ],
                        },
                      ],
                    },
                  ],
                },
              ],
            },
          }),
          200,
        );
      }
      return http.Response('Not Found', 404);
    });

    final api = MediaApi(plexServer(), client: client);
    final views = await api.views(RequestScope());
    expect(views.items.length, 2);
    expect(views.items[0].collectionType, 'movies');
    expect(views.items[1].collectionType, 'tvshows');

    final item = await api.item('101', RequestScope());
    expect(item.name, 'Dune: Part Two');
    expect(item.type, 'Movie');
    expect(item.year, 2024);
    expect(item.played, true);
    expect(item.sources.length, 1);
    expect(item.sources.first['PlexPartKey'], '/library/parts/501/1700/file.mkv');
    expect(item.chapters.length, 1);
    expect((item.data['MediaSegments'] as List).length, 1);

    final artUrl = api.artwork(item, 'Primary', 600);
    expect(artUrl, contains('/photo/:/transcode'));

    final directUri = originalPlaybackUri(
      api,
      item.id,
      item.sources.first,
      'sess-1',
    );
    expect(directUri.path, '/library/parts/501/1700/file.mkv');
    expect(directUri.queryParameters['X-Plex-Token'], 'plex-secret-token');

    final tvPlan = await negotiateTvPlayback(
      api: api,
      itemId: '101',
      scope: RequestScope(),
      maxBitrate: 20000000,
      capabilities: {'hevcHardware': true, 'hdr10': true, 'dolbyVision': true},
    );
    expect(tvPlan.stage, TvPlaybackStage.transcode);
    expect(tvPlan.uri.path, '/video/:/transcode/universal/start.m3u8');
    expect(tvPlan.uri.queryParameters['maxVideoBitrate'], '20000');
  });

  test('Plex PlaybackReporter sends /:/timeline and stops transcode', () async {
    final calls = <Uri>[];
    final client = MockClient((req) async {
      calls.add(req.url);
      return http.Response('', 200);
    });
    final api = MediaApi(plexServer(), client: client);
    final reporter = PlaybackReporter(api);
    reporter.start(() => {
      'ItemId': '101',
      'PlaySessionId': 'plex-sess-1',
      'PositionTicks': 50000000,
      'DurationTicks': 100000000,
      'IsPaused': false,
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await reporter.finish({
      'ItemId': '101',
      'PlaySessionId': 'plex-sess-1',
      'PositionTicks': 60000000,
      'DurationTicks': 100000000,
    }, encoded: true);

    expect(calls.any((u) => u.path == '/:/timeline' && u.queryParameters['state'] == 'playing'), true);
    expect(calls.any((u) => u.path == '/:/timeline' && u.queryParameters['state'] == 'stopped'), true);
    expect(calls.any((u) => u.path == '/video/:/transcode/universal/stop'), true);
  });
}
