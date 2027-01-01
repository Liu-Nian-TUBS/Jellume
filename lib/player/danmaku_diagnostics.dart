import 'dart:async';
import 'dart:ui' show FontFeature, FrameTiming;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Optional on-screen counters for diagnosing danmaku stutter on a TV.
/// Everything is recorded only while the overlay is shown.
class DanmakuDiagnostics {
  DanmakuDiagnostics._();
  static final instance = DanmakuDiagnostics._();

  static const window = Duration(seconds: 5);
  final _clock = Stopwatch()..start();
  bool enabled = false;

  int get _now => _clock.elapsedMicroseconds;

  final _frames = <(int, double, double, double)>[];
  final _samples = <(int, double, double)>[];
  final _events = <String, List<int>>{};
  int _lastSampleAt = 0;
  int visible = 0;
  final _visible = <(int, int)>[];

  String backend = '-';
  String interpolation = '-';
  double rate = 0;
  double refreshHz = 0;

  void _event(String name) {
    if (!enabled) return;
    (_events[name] ??= []).add(_now);
  }

  void frames(List<FrameTiming> timings) {
    if (!enabled) return;
    final now = _now;
    for (final t in timings) {
      _frames.add((
        now,
        t.buildDuration.inMicroseconds / 1000,
        t.rasterDuration.inMicroseconds / 1000,
        t.totalSpan.inMicroseconds / 1000,
      ));
    }
  }

  /// A new media-clock sample reached the danmaku layer.
  void sample({required double errorSeconds, required String kind}) {
    if (!enabled) return;
    final now = _now;
    final gap = _lastSampleAt == 0 ? 0.0 : (now - _lastSampleAt) / 1000;
    _lastSampleAt = now;
    _samples.add((now, gap, errorSeconds.abs() * 1000));
    _event(kind);
  }

  void raster() => _event('raster');
  void vector() => _event('vector');
  void interpolationOff() => _event('interpOff');

  void painted(int count) {
    if (!enabled) return;
    visible = count;
    _visible.add((_now, count));
  }

  void _prune() {
    final limit = _now - window.inMicroseconds;
    _frames.removeWhere((f) => f.$1 < limit);
    _samples.removeWhere((s) => s.$1 < limit);
    _visible.removeWhere((v) => v.$1 < limit);
    for (final list in _events.values) {
      list.removeWhere((t) => t < limit);
    }
  }

  int count(String name) => _events[name]?.length ?? 0;

  List<String> lines() {
    _prune();
    final seconds = window.inSeconds;
    final budget = refreshHz > 0 ? 1000 / refreshHz : 1000 / 60;
    final janky = _frames.where((f) => f.$4 > budget * 1.5).length;
    double maxOf(Iterable<double> values) =>
        values.isEmpty ? 0 : values.reduce((a, b) => a > b ? a : b);
    final gaps = _samples.map((s) => s.$2).where((g) => g > 0).toList();
    final avgGap = gaps.isEmpty
        ? 0
        : gaps.reduce((a, b) => a + b) / gaps.length;
    final maxVisible = _visible.isEmpty
        ? 0
        : _visible.map((v) => v.$2).reduce((a, b) => a > b ? a : b);
    String ms(double v) => v.toStringAsFixed(0);
    return [
      '刷新率 ${refreshHz.toStringAsFixed(0)}Hz · 播放器 $backend · 倍速 ${rate.toStringAsFixed(2)}',
      '画面 ${(_frames.length / seconds).toStringAsFixed(0)}fps · 掉帧 $janky · 最慢 构建${ms(maxOf(_frames.map((f) => f.$2)))}ms 光栅${ms(maxOf(_frames.map((f) => f.$3)))}ms',
      '进度 间隔 平均${ms(avgGap.toDouble())} 最大${ms(maxOf(gaps))}ms · 误差 最大${ms(maxOf(_samples.map((s) => s.$3)))}ms',
      '同步 平滑${count('smooth')} 硬跳${count('snap')} 停顿${count('stall')} 重置${count('reset')} · 插值 $interpolation 关闭${count('interpOff')}次',
      '弹幕 屏上$visible 最多$maxVisible · 新栅格${count('raster')} 矢量${count('vector')}',
      '（最近 $seconds 秒）',
    ];
  }
}

class DanmakuDiagnosticsOverlay extends StatefulWidget {
  const DanmakuDiagnosticsOverlay({super.key});
  @override
  State<DanmakuDiagnosticsOverlay> createState() =>
      _DanmakuDiagnosticsOverlayState();
}

class _DanmakuDiagnosticsOverlayState extends State<DanmakuDiagnosticsOverlay> {
  final diagnostics = DanmakuDiagnostics.instance;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    diagnostics.enabled = true;
    SchedulerBinding.instance.addTimingsCallback(diagnostics.frames);
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    SchedulerBinding.instance.removeTimingsCallback(diagnostics.frames);
    diagnostics.enabled = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    diagnostics.refreshHz = View.of(context).display.refreshRate;
    return IgnorePointer(
      child: Align(
        alignment: Alignment.topLeft,
        child: Container(
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          color: const Color(0xb0000000),
          child: Text(
            diagnostics.lines().join('\n'),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              height: 1.35,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}
