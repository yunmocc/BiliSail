/// Pure recovery policies for the in-place repair paths.
///
/// These classes intentionally contain no MDK, Flutter or app types: the native
/// player only feeds observations in and acts on the returned decisions, which
/// keeps the policy unit-testable and portable to a future upstream player
/// port where the native glue around it will differ.
library;

/// Detects a playing pipeline whose presentation position stopped advancing.
///
/// A frozen demuxer or decoder does not necessarily report `buffering`, so the
/// caller supplies position samples and reopens only when progress has been
/// absent for [stallAfter]. Recovery is bounded by [cooldown] so a dead source
/// cannot turn into a reopen storm.
final class FvpStallRecoveryPolicy {
  FvpStallRecoveryPolicy({
    this.stallAfter = const Duration(seconds: 6),
    this.cooldown = const Duration(seconds: 30),
    this.progressEpsilon = const Duration(milliseconds: 250),
  });

  /// Continuous silence long enough to treat the pipeline as frozen.
  final Duration stallAfter;

  /// Minimum delay between two recoveries for the same playback session.
  final Duration cooldown;

  /// Smallest position advance that counts as live progress. It absorbs the
  /// sub-second jitter of the native presentation clock.
  final Duration progressEpsilon;

  Duration? _position;
  Duration? _lastProgressAt;
  Duration? _lastRecoveryAt;

  /// Forget the current baseline. Call whenever standing still is legitimate:
  /// paused, buffering, seeking, opening, ended or hidden.
  void suspend() {
    _position = null;
    _lastProgressAt = null;
  }

  /// Records one observation and reports whether the caller should reopen.
  ///
  /// A backward jump is a user seek, never a stall. While the cooldown runs the
  /// baseline is kept, so a still-frozen picture recovers on the first tick
  /// after the cooldown instead of being lost until the next state change.
  bool sample({required Duration position, required Duration now}) {
    final last = _position;
    if (last == null || position + progressEpsilon <= last) {
      _position = position;
      _lastProgressAt = now;
      return false;
    }
    if (position - last >= progressEpsilon) {
      _position = position;
      _lastProgressAt = now;
      return false;
    }
    final stalledSince = _lastProgressAt ??= now;
    if (now - stalledSince < stallAfter) return false;
    final recoveredAt = _lastRecoveryAt;
    if (recoveredAt != null && now - recoveredAt < cooldown) return false;
    _lastRecoveryAt = now;
    _position = position;
    _lastProgressAt = now;
    return true;
  }
}

/// Rotates through resolver-provided mirror lines in their preferred order.
///
/// Mirrors are consumed at most once, so an exhausted list is a definite
/// failure instead of an endless retry against the same host.
final class FvpSourceFailover {
  factory FvpSourceFailover(Iterable<Uri> mirrors) {
    final seen = <Uri>{};
    return FvpSourceFailover._(<Uri>[
      for (final uri in mirrors)
        if (seen.add(uri)) uri,
    ]);
  }

  FvpSourceFailover._(this._mirrors);

  final List<Uri> _mirrors;
  int _used = 0;

  int get remaining => _mirrors.length - _used;
  bool get hasNext => _used < _mirrors.length;

  /// Next unused mirror, or null when every candidate has been tried.
  Uri? next() => hasNext ? _mirrors[_used++] : null;
}
