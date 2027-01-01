import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../core/client_identity.dart';
import '../core/plex_link.dart';
import '../l10n/strings.dart';
import 'components.dart';
import 'link_qr.dart';
import 'tv_mode.dart';

typedef PlexLinkResult = ({String name, String address, String token});

/// Sign in with plex.tv (PIN or QR code), pick a server and find an address
/// that answers. The caller saves it through the normal Plex token login.
Future<PlexLinkResult?> showPlexLinkDialog(
  BuildContext context,
  ClientIdentity identity,
) => showDialog<PlexLinkResult>(
  context: context,
  barrierDismissible: false,
  animationStyle: TvMode.animationStyleOf(context),
  builder: (_) => _PlexLinkDialog(identity),
);

class _PlexLinkDialog extends StatefulWidget {
  const _PlexLinkDialog(this.identity);
  final ClientIdentity identity;
  @override
  State<_PlexLinkDialog> createState() => _PlexLinkDialogState();
}

class _PlexLinkDialogState extends State<_PlexLinkDialog> {
  late final PlexLink link = PlexLink(widget.identity, const Uuid().v4());
  PlexPin? shortPin, strongPin;
  Timer? poll;
  bool polling = false, closed = false;
  String? status;
  Object? error;
  List<PlexServerResource>? servers;
  String? token;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    closed = true;
    poll?.cancel();
    link.close();
    super.dispose();
  }

  void _update(VoidCallback change) {
    if (!closed && mounted) setState(change);
  }

  Future<void> _start() async {
    poll?.cancel();
    _update(() {
      error = null;
      status = null;
      servers = null;
      shortPin = null;
      strongPin = null;
    });
    try {
      final pins = await Future.wait([
        link.createPin(strong: false),
        link.createPin(strong: true),
      ]);
      if (closed) return;
      _update(() {
        shortPin = pins[0];
        strongPin = pins[1];
      });
      poll = Timer.periodic(const Duration(seconds: 2), (_) => _check());
    } catch (e) {
      _update(() => error = e);
    }
  }

  Future<void> _check() async {
    if (polling || closed || token != null) return;
    polling = true;
    try {
      for (final pin in [shortPin, strongPin]) {
        if (pin == null) continue;
        final found = await link.checkPin(pin);
        if (found != null && !closed && token == null) {
          token = found;
          poll?.cancel();
          await _loadServers(found);
          return;
        }
      }
    } on PlexLinkException catch (e) {
      // An expired PIN is removed by plex.tv. Show a fresh code.
      if (e.status == 404 && !closed) unawaited(_start());
    } catch (_) {
      // A transient network error retries on the next tick.
    } finally {
      polling = false;
    }
  }

  Future<void> _loadServers(String account) async {
    _update(() => status = '已登录，正在读取服务器列表…');
    try {
      final found = await link.servers(account);
      if (closed) return;
      if (found.isEmpty) {
        _update(() {
          status = null;
          error = const FormatException('此 Plex 账号下没有可用的服务器');
        });
      } else if (found.length == 1) {
        await _choose(found.single);
      } else {
        _update(() {
          status = null;
          servers = found;
        });
      }
    } catch (e) {
      _update(() {
        status = null;
        error = e;
      });
    }
  }

  Future<void> _choose(PlexServerResource server) async {
    _update(() {
      error = null;
      status = '正在连接「${server.name}」…';
    });
    final address = await link.reachable(server, cancelled: () => closed);
    if (closed || !mounted) return;
    if (address == null) {
      _update(() {
        status = null;
        error = FormatException('连不上「${server.name}」，已尝试内网、外网和中转地址');
      });
      return;
    }
    Navigator.pop<PlexLinkResult>(context, (
      name: server.name,
      address: address,
      token: server.accessToken,
    ));
  }

  Widget _pinView(BuildContext context) {
    final theme = Theme.of(context);
    final short = shortPin, strong = strongPin;
    if (short == null || strong == null) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final qr = CustomPaint(
      size: const Size.square(200),
      painter: LinkQr(link.authUrl(strong).toString()),
    );
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(context.tr('方式一：用手机扫描左侧二维码，登录 Plex 后点允许。')),
        const SizedBox(height: 16),
        Text(context.tr('方式二：在手机或电脑打开 plex.tv/link，输入下面的代码：')),
        const SizedBox(height: 8),
        SelectableText(
          short.code,
          style: theme.textTheme.displaySmall?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: 8,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          context.tr('登录后这里会自动继续，不需要在电视上输入密码。'),
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth >= 520
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                qr,
                const SizedBox(width: 28),
                Expanded(child: text),
              ],
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [qr, const SizedBox(height: 16), text],
            ),
    );
  }

  Widget _serverList(BuildContext context, List<PlexServerResource> list) =>
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(context.tr('选择要连接的服务器：')),
          const SizedBox(height: 12),
          for (final (i, server) in list.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GlassActionButton(
                autofocus: i == 0,
                onPressed: status == null ? () => _choose(server) : null,
                label: Text(
                  server.owned
                      ? server.name
                      : context.tr('{0}（共享）', [server.name]),
                ),
              ),
            ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final list = servers;
    final Widget body;
    if (status != null) {
      body = Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Row(
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 16),
            Expanded(child: Text(context.tr(status!))),
          ],
        ),
      );
    } else if (list != null) {
      body = _serverList(context, list);
    } else if (error == null) {
      body = _pinView(context);
    } else {
      body = const SizedBox.shrink();
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: GlassConfirmation(
          scrollAll: true,
          title: Text(context.tr('用 Plex 账号登录')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              body,
              if (error case final e?)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    e is FormatException ? context.tr(e.message) : '$e',
                    style: const TextStyle(color: Colors.red),
                  ),
                ),
            ],
          ),
          actions: [
            if (error != null)
              GlassActionButton(
                autofocus: true,
                onPressed: () {
                  token = null;
                  unawaited(_start());
                },
                label: Text(context.tr('重新获取')),
              ),
            GlassActionButton(
              autofocus: error == null && list == null,
              onPressed: () => Navigator.pop(context),
              label: Text(context.tr('取消')),
            ),
          ],
        ),
      ),
    );
  }
}
