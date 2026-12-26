import 'dart:collection';

import '../protocol/protocol.dart' show Limits, monotonicClock;

final class SendPace {
  SendPace({
    this._clock = monotonicClock,
    this._window = const Duration(minutes: 1),
    this._burst = Limits.queueBurst,
    this._perWindow = Limits.queueSendsPerMinute,
    this._retryDelay = Limits.queueRetryDelay,
    this._maxRetries = Limits.queueMaxRetries,
  });

  final Duration Function() _clock;
  final Duration _window;
  final int _burst;
  final int _perWindow;
  final Duration _retryDelay;
  final int _maxRetries;
  final Map<String, ListQueue<Duration>> _sent = {};
  final Map<String, ({int count, Duration until})> _refusals = {};

  bool refused(String fingerprint) {
    final count = (_refusals[fingerprint]?.count ?? 0) + 1;
    if (count > _maxRetries) {
      _refusals.remove(fingerprint);
      return false;
    }
    _refusals[fingerprint] = (count: count, until: _clock() + _retryDelay);
    return true;
  }

  void accepted(String fingerprint) => _refusals.remove(fingerprint);

  void note(String fingerprint) {
    _sent.putIfAbsent(fingerprint, ListQueue.new).add(_clock());
  }

  Duration waitBefore(String fingerprint, int pending) {
    final held = _refusals[fingerprint];
    if (held != null) {
      final left = held.until - _clock();
      if (left > Duration.zero) return left;
    }
    final sent = _sent[fingerprint];
    if (sent == null) return Duration.zero;
    final now = _clock();
    while (sent.isNotEmpty && now - sent.first >= _window) {
      sent.removeFirst();
    }
    if (sent.isEmpty) {
      _sent.remove(fingerprint);
      return Duration.zero;
    }
    final untilRoom = sent.first + _window - now;
    final room = _perWindow - sent.length;
    if (room <= 0) return untilRoom;
    if (sent.length < _burst || pending <= room) return Duration.zero;
    final left = sent.last + untilRoom ~/ (room + 1) - now;
    return left.isNegative ? Duration.zero : left;
  }
}
