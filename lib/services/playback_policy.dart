import 'dart:math';

import "app_log.dart";

enum PlaybackResumeMode { saved, cloud, history }

/// Pure playback decisions. Device commands and actual listening accounting live
/// in PlayerService and UsageLedger, not in this policy.
class PlaybackSettings {
  const PlaybackSettings._({
    required this.speed,
    required this.skipIntroSeconds,
    required this.skipOutroSeconds,
    required this.seekBackwardSeconds,
    required this.seekForwardSeconds,
    required this.autoNext,
    required this.loopMode,
    required this.listenAndDownload,
    required this.volume,
    required this.masterVolume,
    required this.masterMuted,
  });

  final double speed;
  final int skipIntroSeconds;
  final int skipOutroSeconds;
  final int seekBackwardSeconds;
  final int seekForwardSeconds;
  final bool autoNext;
  final String loopMode;
  final bool listenAndDownload;
  final double volume;
  final double masterVolume;
  final bool masterMuted;
  double get outputVolume {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackSettings.outputVolume.get",
    );
    return masterMuted ? 0 : volume * masterVolume / 100;
  }

  factory PlaybackSettings.parse(Map values) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackSettings.factory:parse",
    );
    return resolve(values);
  }

  static PlaybackSettings resolve(Map global, [Map album = const {}]) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackSettings.resolve",
    );

    Object? value(String key, Object fallback) {
      AppLog.instance.trace(
        "lib/services/playback_policy.dart::PlaybackSettings.resolve.value",
      );
      return album.containsKey(key)
          ? album[key]
          : global.containsKey(key)
          ? global[key]
          : fallback;
    }

    double number(String key, double fallback, double min, double max) {
      AppLog.instance.trace(
        "lib/services/playback_policy.dart::PlaybackSettings.resolve.number",
      );

      final raw = value(key, fallback);
      if (raw is! num || !raw.isFinite || raw < min || raw > max) {
        throw FormatException('播放设置 $key 必须在 $min–$max 之间');
      }
      return raw.toDouble();
    }

    int seconds(String key, int fallback, int min, int max) {
      AppLog.instance.trace(
        "lib/services/playback_policy.dart::PlaybackSettings.resolve.seconds",
      );

      final raw = value(key, fallback);
      if (raw is! num ||
          !raw.isFinite ||
          raw < min ||
          raw > max ||
          raw != raw.truncateToDouble()) {
        throw FormatException('播放设置 $key 必须为 $min–$max 的整数');
      }
      return raw.toInt();
    }

    bool boolean(String key, bool fallback) {
      AppLog.instance.trace(
        "lib/services/playback_policy.dart::PlaybackSettings.resolve.boolean",
      );

      final raw = value(key, fallback);
      if (raw is! bool) throw FormatException('播放设置 $key 必须为开关值');
      return raw;
    }

    final loop = value('loopMode', 'off');
    if (!const {'off', 'single', 'all', 'shuffle'}.contains(loop)) {
      throw const FormatException('播放方式无效');
    }
    final masterVolume = global['masterVolume'] ?? 100;
    if (masterVolume is! num ||
        !masterVolume.isFinite ||
        masterVolume < 0 ||
        masterVolume > 100) {
      throw const FormatException('主音量必须在 0–100 之间');
    }
    final masterMuted = global['masterMuted'] ?? false;
    if (masterMuted is! bool) {
      throw const FormatException('主音量静音必须为开关值');
    }
    return PlaybackSettings._(
      speed: number('speed', 1, 0.5, 3),
      skipIntroSeconds: seconds('skipIntroSeconds', 0, 0, 3600),
      skipOutroSeconds: seconds('skipOutroSeconds', 0, 0, 3600),
      seekBackwardSeconds: seconds('seekBackwardSeconds', 15, 1, 300),
      seekForwardSeconds: seconds('seekForwardSeconds', 30, 1, 300),
      autoNext: boolean('autoNext', true),
      loopMode: loop as String,
      listenAndDownload: boolean('listenAndDownload', false),
      volume: number('volume', 100, 0, 100),
      masterVolume: masterVolume.toDouble(),
      masterMuted: masterMuted,
    );
  }

  Map<String, dynamic> toJson() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackSettings.toJson",
    );
    return {
      'speed': speed,
      'skipIntroSeconds': skipIntroSeconds,
      'skipOutroSeconds': skipOutroSeconds,
      'seekBackwardSeconds': seekBackwardSeconds,
      'seekForwardSeconds': seekForwardSeconds,
      'autoNext': autoNext,
      'loopMode': loopMode,
      'listenAndDownload': listenAndDownload,
      'volume': volume,
      'masterVolume': masterVolume,
      'masterMuted': masterMuted,
    };
  }
}

/// Shuffle without immediate repeats, with history for previous/next controls.
class PlaybackShuffle {
  PlaybackShuffle({Random? random}) : _random = random ?? Random() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackShuffle.new",
    );
  }
  final Random _random;
  List<String> _items = [], _remaining = [], _history = [];
  int _cursor = 0;

  void reset() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackShuffle.reset",
    );

    _items = [];
    _remaining = [];
    _history = [];
    _cursor = 0;
  }

  String pick(List<String> items, String current, {bool previous = false}) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackShuffle.pick",
    );

    if (items.isEmpty || !items.contains(current)) {
      throw ArgumentError('当前声音不在播放列表中');
    }
    var same = items.length == _items.length;
    for (var i = 0; same && i < items.length; i++) {
      same = items[i] == _items[i];
    }
    if (!same || _history.isEmpty || _history[_cursor] != current) {
      _items = List.of(items);
      _history = [current];
      _cursor = 0;
      _remaining = items.where((id) {
        AppLog.instance.trace(
          "lib/services/playback_policy.dart::PlaybackShuffle.pick.closure#1",
        );
        return id != current;
      }).toList()..shuffle(_random);
    }
    if (previous) return _history[_cursor > 0 ? --_cursor : _cursor];
    if (_cursor + 1 < _history.length) return _history[++_cursor];
    if (_remaining.isEmpty) {
      _remaining = items.where((id) {
        AppLog.instance.trace(
          "lib/services/playback_policy.dart::PlaybackShuffle.pick.closure#2",
        );
        return id != current;
      }).toList()..shuffle(_random);
    }
    final next = _remaining.isEmpty ? current : _remaining.removeLast();
    _history.add(next);
    _cursor++;
    if (_history.length > 5000) {
      _history.removeAt(0);
      _cursor--;
    }
    return next;
  }
}

enum SleepAction { pause, exit }

enum SleepMode { afterDuration, endOfTrack }

/// Persist this preset only; an armed deadline belongs to the current process.
class SleepRequest {
  SleepRequest({
    this.mode = SleepMode.afterDuration,
    this.action = SleepAction.pause,
    this.minutes = 30,
    this.waitForEnd = false,
  }) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::SleepRequest.new",
    );

    if (minutes < 1 || minutes > 1440) {
      throw const FormatException('定时分钟数必须在 1–1440 之间');
    }
  }

  final SleepMode mode;
  final SleepAction action;
  final int minutes;
  final bool waitForEnd;

  factory SleepRequest.fromJson(Map values) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::SleepRequest.factory:fromJson",
    );

    final minutes = values.containsKey('minutes') ? values['minutes'] : 30;
    final wait = values.containsKey('waitForEnd')
        ? values['waitForEnd']
        : false;
    final mode = values.containsKey('mode') ? values['mode'] : 'afterDuration';
    final action = values.containsKey('action') ? values['action'] : 'pause';
    if (minutes is! int ||
        wait is! bool ||
        !SleepMode.values.any((value) {
          AppLog.instance.trace(
            "lib/services/playback_policy.dart::SleepRequest.factory:fromJson.closure#1",
          );
          return value.name == mode;
        }) ||
        !SleepAction.values.any((value) {
          AppLog.instance.trace(
            "lib/services/playback_policy.dart::SleepRequest.factory:fromJson.closure#2",
          );
          return value.name == action;
        })) {
      throw const FormatException('定时设置格式不正确');
    }
    return SleepRequest(
      mode: SleepMode.values.firstWhere((value) {
        AppLog.instance.trace(
          "lib/services/playback_policy.dart::SleepRequest.factory:fromJson.closure#3",
        );
        return value.name == mode;
      }),
      action: SleepAction.values.firstWhere((value) {
        AppLog.instance.trace(
          "lib/services/playback_policy.dart::SleepRequest.factory:fromJson.closure#4",
        );
        return value.name == action;
      }),
      minutes: minutes,
      waitForEnd: wait,
    );
  }

  Map<String, dynamic> toJson() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::SleepRequest.toJson",
    );
    return {
      'minutes': minutes,
      'action': action.name,
      'mode': mode.name,
      'waitForEnd': waitForEnd,
    };
  }
}

class PlaybackPolicy {
  PlaybackPolicy({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.new",
    );
  }

  final DateTime Function() _clock;
  PlaybackSettings _settings = PlaybackSettings.resolve(const {});
  double _duration = 0;
  bool _started = false;
  bool _manual = false;
  bool _finished = false;
  SleepRequest? _sleepRequest;
  DateTime? _deadline;
  bool _sleepWaitingForEnd = false;

  String? get warning {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.warning.get",
    );
    return _duration > 0 &&
            _settings.skipIntroSeconds + _settings.skipOutroSeconds >= _duration
        ? '片头和片尾合计不小于本集时长，已关闭本集自动跳过'
        : null;
  }

  bool get _canSkip {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy._canSkip.get",
    );
    return !_manual && _duration > 0 && warning == null;
  }

  double start({
    required double duration,
    double resumePosition = 0,
    required PlaybackSettings settings,
    bool manualReplay = false,
    PlaybackResumeMode resumeMode = PlaybackResumeMode.saved,
  }) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.start",
    );

    _settings = settings;
    _duration = _knownDuration(duration);
    _started = true;
    _manual = manualReplay;
    _finished = false;
    var resume = _clamp(resumePosition);
    final canSkip = _canSkip;
    final end = _duration - (canSkip ? settings.skipOutroSeconds : 0);
    if (!manualReplay && resumeMode == PlaybackResumeMode.history) {
      // History uses whole seconds. Match the album's finished label and the
      // configured outro; a partial listen keeps its exact selected position.
      if (_duration == 0 || resume >= end || resume >= _duration - 1) return 0;
      return resume;
    }
    if (resumeMode == PlaybackResumeMode.cloud &&
        !manualReplay &&
        end > 0 &&
        resume > end * 0.95) {
      resume = 0;
    }
    return canSkip && resume < settings.skipIntroSeconds
        ? settings.skipIntroSeconds.toDouble()
        : resume;
  }

  void updateSettings(PlaybackSettings settings) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.updateSettings",
    );
    _settings = settings;
  }

  /// Applying a new intro setting may advance playback, but never overrides a
  /// position that the listener deliberately chose with seek or replay.
  double? introSeekPosition(double position) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.introSeekPosition",
    );

    if (!_started ||
        _finished ||
        !_canSkip ||
        !position.isFinite ||
        position < 0 ||
        position >= _settings.skipIntroSeconds) {
      return null;
    }
    return _settings.skipIntroSeconds.toDouble();
  }

  /// A single chapter epoch emits at most one completion, regardless of whether
  /// an outro threshold or the device's physical end event arrives first.
  bool observe(
    double actualPosition, {
    double? duration,
    bool completed = false,
    bool allowCompletion = true,
  }) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.observe",
    );

    if (!_started) return false;
    if (duration != null) _duration = _knownDuration(duration);
    if (_finished || !allowCompletion) return false;
    final atEnd =
        actualPosition.isFinite && _duration > 0 && actualPosition >= _duration;
    final atOutro =
        _canSkip &&
        _settings.skipOutroSeconds > 0 &&
        actualPosition.isFinite &&
        actualPosition >= _duration - _settings.skipOutroSeconds;
    if (!completed && !atEnd && !atOutro) return false;
    _finished = true;
    return true;
  }

  double manualSeek(double position) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.manualSeek",
    );

    _manual = true;
    return _clamp(position);
  }

  static double _knownDuration(double duration) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy._knownDuration",
    );
    return duration.isFinite && duration > 0 ? duration : 0;
  }

  double _clamp(double position) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy._clamp",
    );

    if (!position.isFinite || position < 0) return 0;
    return _duration > 0 && position > _duration ? _duration : position;
  }

  SleepRequest? get sleepRequest {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.sleepRequest.get",
    );
    return _sleepRequest;
  }

  DateTime? get deadline {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.deadline.get",
    );
    return _deadline;
  }

  bool get sleepWaitingForEnd {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.sleepWaitingForEnd.get",
    );
    return _sleepWaitingForEnd;
  }

  Duration? get remainingDuration {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.remainingDuration.get",
    );

    final end = _deadline;
    if (end == null) return null;
    final remaining = end.difference(_clock());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void armSleep(SleepRequest request) {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.armSleep",
    );

    _sleepRequest = request;
    _sleepWaitingForEnd = false;
    _deadline = request.mode == SleepMode.afterDuration
        ? _clock().add(Duration(minutes: request.minutes))
        : null;
  }

  void cancelSleep() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.cancelSleep",
    );

    _sleepRequest = null;
    _deadline = null;
    _sleepWaitingForEnd = false;
  }

  SleepAction _consumeSleep() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy._consumeSleep",
    );

    final action = _sleepRequest!.action;
    cancelSleep();
    return action;
  }

  SleepAction? pollSleep() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.pollSleep",
    );

    final request = _sleepRequest;
    if (request == null ||
        request.mode == SleepMode.endOfTrack ||
        _clock().isBefore(_deadline!))
      return null;
    if (request.waitForEnd) {
      _sleepWaitingForEnd = true;
      return null;
    }
    return _consumeSleep();
  }

  /// Call before deciding loop/next/tail actions, including when a timer tick
  /// and a chapter event arrive together. Consuming clears the pending request.
  SleepAction? onChapterEnd() {
    AppLog.instance.trace(
      "lib/services/playback_policy.dart::PlaybackPolicy.onChapterEnd",
    );

    final request = _sleepRequest;
    if (request == null) return null;
    if (request.mode == SleepMode.endOfTrack) return _consumeSleep();
    if (_sleepWaitingForEnd || !_clock().isBefore(_deadline!)) {
      return _consumeSleep();
    }
    return null;
  }
}
