import 'package:flutter_tvos/flutter_tvos.dart';

import '../core/apple_tv.dart';

/// Follows the Siri Remote touch surface. A swipe and a click near the edge
/// both arrive as the same arrow key, so the player asks here which one it
/// was: a click skips, a swipe only reveals or scrubs the timeline.
class TvRemoteTouch {
  TvRemoteTouch._();
  static final instance = TvRemoteTouch._();

  final _clock = Stopwatch()..start();
  bool _ready = false;
  bool _touching = false;
  double _lastX = 0, _travel = 0;
  int _lastMoveAt = -100000;

  /// Increases with every new finger contact.
  int touchId = 0;

  /// Horizontal finger movement, in touch-surface units (the pad is 2 wide).
  void Function(double dx)? onMove;

  bool get available => _ready;

  void init() {
    if (_ready || !isAppleTv) return;
    try {
      TvRemoteController.instance.init();
      TvRemoteController.instance.addRawListener(_raw);
      _ready = true;
    } catch (_) {
      // Without touch data every arrow is treated as a click.
    }
  }

  void _raw(TvRemoteTouchEvent event) {
    switch (event.phase) {
      case TvRemoteTouchPhase.started:
        touchId++;
        _touching = true;
        _lastX = event.x;
        _travel = 0;
      case TvRemoteTouchPhase.move:
        if (!_touching) {
          touchId++;
          _touching = true;
          _lastX = event.x;
          _travel = 0;
          return;
        }
        final dx = event.x - _lastX;
        _lastX = event.x;
        _travel += dx.abs();
        _lastMoveAt = _clock.elapsedMilliseconds;
        onMove?.call(dx);
      case TvRemoteTouchPhase.ended || TvRemoteTouchPhase.cancelled:
        _touching = false;
      default:
        break;
    }
  }

  /// Whether the arrow key being handled right now was made by a swipe.
  bool get swiping =>
      _ready &&
      _travel > .12 &&
      _clock.elapsedMilliseconds - _lastMoveAt < 250;
}
