import 'dart:async';

bool isDecodeError(String message) =>
    RegExp(r'decod|codec', caseSensitive: false).hasMatch(message);

/// mpv emits recoverable frame errors on its error stream too. Playback progress,
/// rather than a single log line, decides whether recovery is necessary.
class PlaybackRecovery {
  PlaybackRecovery({
    required this.recover,
    required this.onFailure,
    required this.onNotice,
    required this.wantsPlayback,
    this.onInterrupted,
    this.onReconnectFailed,
    this.hasMediaInfo,
    this.grace = const Duration(seconds: 3),
    this.recoveryGrace = const Duration(seconds: 10),
    this.stallTimeout = const Duration(seconds: 12),
  });
  final Future<void> Function() recover;
  final void Function(Duration position)? onInterrupted;
  final bool Function(Duration position)? onReconnectFailed;
  final void Function(String) onFailure;
  final void Function(String?) onNotice;
  final bool Function() wantsPlayback;
  final bool Function()? hasMediaInfo;
  final Duration grace, recoveryGrace, stallTimeout;
  Timer? _timer, _stall;
  int _epoch = 0, _advances = 0, _baseline = 0;
  Duration _position = Duration.zero;
  Duration _checkpoint = Duration.zero, _healthy = Duration.zero;
  Duration get checkpoint => _checkpoint;
  bool _retried = false;
  bool _enabled = false,
      _usedFallback = false,
      _recovering = false,
      _failed = false;
  bool get pending => _timer != null || _recovering;
  void _fail(String message) {
    _stall?.cancel();
    _failed = true;
    _baseline = _advances;
    onFailure(message);
  }

  void begin({
    bool software = false,
    Duration start = Duration.zero,
    bool reconnecting = false,
  }) {
    cancel();
    _enabled = true;
    _usedFallback = software;
    _failed = false;
    _advances = 0;
    _position = _checkpoint = start;
    _retried = reconnecting;
    _healthy = Duration.zero;
    _watchProgress();
  }

  // mpv may silently stall before the first frame or on a missing segment.
  void _watchProgress({bool extraTime = false}) {
    if (onInterrupted == null) return;
    _stall?.cancel();
    _stall = Timer(extraTime ? grace : stallTimeout, () {
      _stall = null;
      if (!_enabled || _failed || pending || !wantsPlayback()) return;
      // The player may know the duration before the video surface is ready.
      if (!extraTime && _advances == 0 && hasMediaInfo?.call() == true) {
        _watchProgress(extraTime: true);
        return;
      }
      _interrupt();
    });
  }

  void _interrupt([String? status]) {
    final reconnect = onInterrupted;
    if (_retried && onReconnectFailed?.call(_checkpoint) == true) return;
    if (reconnect == null || _checkpoint <= Duration.zero || _retried) {
      _fail(
        status != null
            ? '当前线路无法加载视频（HTTP $status），请重试或切换线路'
            : _retried
            ? '重连后仍无法播放，请重试或切换线路'
            : '媒体加载失败，可重试或切换片源',
      );
      return;
    }
    cancel();
    reconnect(_checkpoint);
  }

  /// A truncated HTTP stream can report EOF far before the actual end.
  bool completed(Duration duration) {
    if (!_enabled || _failed || !wantsPlayback()) return false;
    if (_advances == 0 || duration - _checkpoint > const Duration(seconds: 5)) {
      error('Unexpected end of stream');
      return false;
    }
    if (pending && duration <= Duration.zero) return false;
    cancel();
    return true;
  }

  void progress(Duration value) {
    if (!_enabled) return;
    // A failed open or stop can send a final zero. Keep the last useful
    // checkpoint, but follow intentional backward seeks as playback resumes.
    if (value <= Duration.zero) return;
    final step = value - _position;
    if (step > const Duration(milliseconds: 80)) {
      _advances++;
      _position = value;
      // A seek or a single resumed frame must not rearm an endless retry loop.
      if (_retried && step <= const Duration(seconds: 2)) {
        _healthy += step;
        if (_healthy >= const Duration(seconds: 30)) _retried = false;
      }
    } else if (step.isNegative) {
      _position = value;
    }
    if (_stall == null ||
        _checkpoint == Duration.zero ||
        value.inSeconds != _checkpoint.inSeconds) {
      _watchProgress();
    }
    _checkpoint = value;
    if ((_timer != null || _failed) && _advances - _baseline >= 2) {
      _timer?.cancel();
      _timer = null;
      _failed = false;
      onNotice(null);
    }
  }

  // HLS segment requests can fail repeatedly without a player error event.
  static final _httpError = RegExp(r'HTTP error (403|404|410)\b');
  void networkLog(String message) {
    final status = _httpError.firstMatch(message)?[1];
    if (status != null) error(message, status: status);
  }

  void error(String message, {String? status}) {
    if (!_enabled || _failed || pending || !wantsPlayback()) return;
    final decode = isDecodeError(message);
    _baseline = _advances;
    final epoch = _epoch;
    _timer = Timer(grace, () async {
      _timer = null;
      if (!_enabled || epoch != _epoch || !wantsPlayback()) return;
      if (_advances - _baseline >= 2) return;
      if (!decode) {
        _interrupt(status);
        return;
      }
      if (_usedFallback) {
        _fail('当前媒体仍无法解码，可重试或切换线路');
        return;
      }
      _usedFallback = true;
      _recovering = true;
      onNotice('正在切换兼容解码…');
      try {
        await recover();
        if (!_enabled || epoch != _epoch) return;
        _recovering = false;
        if (_advances - _baseline >= 2) {
          onNotice(null);
          return;
        }
        _baseline = _advances;
        _timer = Timer(recoveryGrace, () {
          _timer = null;
          if (!_enabled || epoch != _epoch || !wantsPlayback()) return;
          if (_advances - _baseline < 2) _fail('兼容解码未能恢复播放，请尝试其他线路或片源');
        });
      } catch (_) {
        if (_enabled && epoch == _epoch) {
          _recovering = false;
          _fail('无法恢复当前媒体，请重试或切换线路');
        }
      }
    });
  }

  void cancel() {
    _epoch++;
    _enabled = false;
    _recovering = false;
    _stall?.cancel();
    _stall = null;
    _timer?.cancel();
    _timer = null;
  }
}
