import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'client_identity.dart';
import 'models.dart';
import 'network_proxy.dart';

/// A plex.tv PIN. [code] is either the 4-character code for plex.tv/link or
/// the long code used by the app.plex.tv auth page.
class PlexPin {
  const PlexPin(this.id, this.code);
  final int id;
  final String code;
}

class PlexConnection {
  const PlexConnection({
    required this.uri,
    required this.address,
    required this.port,
    required this.protocol,
    required this.local,
    required this.relay,
  });
  final String uri, address, protocol;
  final int port;
  final bool local, relay;
}

class PlexServerResource {
  const PlexServerResource({
    required this.name,
    required this.clientIdentifier,
    required this.accessToken,
    required this.owned,
    required this.connections,
  });
  final String name, clientIdentifier, accessToken;
  final bool owned;
  final List<PlexConnection> connections;
}

/// plex.tv account linking and server discovery, used before a Plex server
/// is saved. The resulting server still goes through the normal token login.
class PlexLink {
  PlexLink(this.identity, this.clientId, {http.Client? client})
    : _client = client ?? AppNetwork.client();

  final ClientIdentity identity;
  final String clientId;
  final http.Client _client;

  void close() => _client.close();

  Map<String, String> _headers([String? token]) => {
    'Accept': 'application/json',
    'User-Agent': identity.userAgent,
    'X-Plex-Product': identity.client,
    'X-Plex-Version': identity.version,
    'X-Plex-Client-Identifier': clientId,
    'X-Plex-Device': identity.device,
    'X-Plex-Device-Name': identity.device,
    'X-Plex-Platform': 'tvOS',
    'X-Plex-Token': ?token,
  };

  Future<Object?> _json(http.Response response) async {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw PlexLinkException(response.statusCode);
    }
    return response.body.isEmpty ? null : jsonDecode(response.body);
  }

  Future<PlexPin> createPin({required bool strong}) async {
    final result = object(
      await _json(
        await _client
            .post(
              Uri.parse('https://plex.tv/api/v2/pins?strong=$strong'),
              headers: _headers(),
            )
            .timeout(const Duration(seconds: 15)),
      ),
    );
    final id = result['id'];
    final code = string(result['code']);
    if (id is! int || code.isEmpty) {
      throw const FormatException('Plex 配对码获取失败');
    }
    return PlexPin(id, code);
  }

  /// Returns the account token once the PIN has been linked, otherwise null.
  Future<String?> checkPin(PlexPin pin) async {
    final result = object(
      await _json(
        await _client
            .get(
              Uri.parse('https://plex.tv/api/v2/pins/${pin.id}'),
              headers: _headers(),
            )
            .timeout(const Duration(seconds: 15)),
      ),
    );
    final token = string(result['authToken']).trim();
    return token.isEmpty ? null : token;
  }

  /// The page a phone opens after scanning the QR code.
  Uri authUrl(PlexPin strongPin) => Uri.parse(
    'https://app.plex.tv/auth#?'
    'clientID=${Uri.encodeQueryComponent(clientId)}'
    '&code=${Uri.encodeQueryComponent(strongPin.code)}'
    '&context%5Bdevice%5D%5Bproduct%5D=${Uri.encodeQueryComponent(identity.client)}',
  );

  Future<List<PlexServerResource>> servers(String token) async {
    final raw = await _json(
      await _client
          .get(
            Uri.parse(
              'https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1',
            ),
            headers: _headers(token),
          )
          .timeout(const Duration(seconds: 20)),
    );
    final rows = raw is List ? objects(raw) : const <Json>[];
    return [
      for (final row in rows)
        if (string(row['provides']).split(',').contains('server'))
          PlexServerResource(
            name: string(row['name'], 'Plex'),
            clientIdentifier: string(row['clientIdentifier']),
            accessToken: string(row['accessToken'], token),
            owned: row['owned'] == true,
            connections: [
              for (final c in objects(row['connections']))
                if (string(c['uri']).isNotEmpty)
                  PlexConnection(
                    uri: string(c['uri']),
                    address: string(c['address']),
                    port: c['port'] is int ? c['port'] : 32400,
                    protocol: string(c['protocol'], 'https'),
                    local: c['local'] == true,
                    relay: c['relay'] == true,
                  ),
            ],
          ),
    ];
  }

  /// Local address first, then the remote address, then Plex Relay.
  static List<String> candidates(PlexServerResource server) {
    final result = <String>[];
    void add(String value) {
      final trimmed = value.replaceAll(RegExp(r'/+$'), '');
      if (trimmed.isNotEmpty && !result.contains(trimmed)) result.add(trimmed);
    }

    final direct = server.connections.where((c) => !c.relay);
    for (final c in direct.where((c) => c.local)) {
      add(c.uri);
      if (c.address.isNotEmpty && !c.address.contains(':')) {
        add('http://${c.address}:${c.port}');
      }
    }
    for (final c in direct.where((c) => !c.local)) {
      add(c.uri);
    }
    for (final c in server.connections.where((c) => c.relay)) {
      add(c.uri);
    }
    return result;
  }

  /// The first address that answers /identity. This request carries no token.
  Future<String?> reachable(
    PlexServerResource server, {
    bool Function()? cancelled,
  }) async {
    for (final address in candidates(server)) {
      if (cancelled?.call() == true) return null;
      try {
        final response = await _client
            .get(
              Uri.parse('$address/identity'),
              headers: {'Accept': 'application/json'},
            )
            .timeout(const Duration(seconds: 4));
        if (response.statusCode == 200) return address;
      } catch (_) {
        // Try the next connection.
      }
    }
    return null;
  }
}

final class PlexLinkException implements Exception {
  const PlexLinkException(this.status);
  final int status;
  @override
  String toString() => 'Plex 账号请求失败（HTTP $status）';
}
