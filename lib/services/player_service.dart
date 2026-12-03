import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

import '../api/xmly_client.dart';
import '../api/xmly_catalogue.dart';
import '../api/xmly_history.dart';
import '../models/xmly_models.dart';
import '../storage/app_storage.dart';
import 'account_service.dart';
import 'app_log.dart';
import 'audio_cache.dart';
import 'audio_driver.dart';
import 'ios_audio_stream.dart';
import 'ios_platform.dart';
import 'close_sequence.dart';
import 'download_service.dart';
import 'media_pipeline.dart';
import 'official_progress.dart';
import 'playback_policy.dart';
import 'usage_ledger.dart';

export 'audio_driver.dart';
export 'playback_policy.dart';

/// An admitted local source, never an upstream authorization URL. The callback
/// releases its cache lease after the device has stopped reading it.
class PlaybackSource {
  PlaybackSource({
    required this.uri,
    required this.identity,
    required this.kind,
    this.requiresReward = false,
    this.wallet = 'lite',
    this.taskId,
    this.release,
    bool supportsRanges = true,
    this.cache,
  }) : _supportsRanges = supportsRanges {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlaybackSource.new",
    );

    requireLocalAudio(uri);
    if (!const {'online', 'local', 'prepaid'}.contains(kind)) {
      throw ArgumentError('无效播放来源');
    }
  }
  final Uri uri;
  final String identity, kind, wallet;
  final bool requiresReward, _supportsRanges;
  final AudioCache? cache;
  bool get supportsRanges {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlaybackSource.supportsRanges.get",
    );
    return cache?.supportsRanges ?? _supportsRanges;
  }

  final String? taskId;
  final Future<void> Function()? release;
}

/// A declined charge is a user decision, not a failed playback operation.
class _DownloadDeclined extends DownloadStopped {
  const _DownloadDeclined();
}

class PlayerService {
  PlayerService({
    required this.storage,
    required this.accounts,
    required this.ledger,
    required this.officialLedger,
    required this.downloads,
    required this.pipeline,
    required this.anonymous,
    AudioDriver? driver,
    this.prepareDownload,
    this.confirmDownload,
    this.exitApplication,
    DateTime Function()? clock,
  }) : _driver = driver ?? MediaKitAudioDriver(),
       _clock = clock ?? DateTime.now,
       policy = PlaybackPolicy(clock: clock) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.new",
    );

    _driverEvents = _driver.snapshots.listen((snapshot) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.new.closure#1",
      );

      final request = _request;
      final seekRevision = _seekRevision, advanceIntent = _advanceIntent;
      final recorded =
          !_closed &&
          _source != null &&
          snapshot.epoch == _epoch &&
          snapshot.error == null &&
          snapshot.position.isFinite &&
          snapshot.position >= 0 &&
          snapshot.duration.isFinite &&
          snapshot.duration >= 0;
      if (recorded) {
        // Device time boundaries must not wait behind quota/debit requests.
        // Only the in-memory sample changes here; journal writes stay serialized.
        _playbackLedger.recordPlaybackState(
          playing: snapshot.playing,
          buffering: snapshot.buffering,
          speed: rate,
        );
      }
      _background(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#1.closure#1",
        );
        return _commands.synchronized(() {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.new.closure#1.closure#1.closure#1",
          );
          return _observe(
            snapshot,
            request: request,
            seekRevision: seekRevision,
            advanceIntent: advanceIntent,
            stateAlreadyRecorded: recorded,
          );
        });
      }, snapshot: snapshot);
    });
    _downloadEvents = downloads.changes.listen((_) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.new.closure#2",
      );

      _background(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#2.closure#1",
        );
        return _commands.synchronized(_downloadChanged);
      });
    });
    _official = OfficialProgress(
      client: () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#3",
        );
        return _historyClient;
      },
      readPending: (identity) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#4",
        );
        return xmlyMap((storage.state['officialProgress'] as Map)[identity]);
      },
      savePending: (identity, pending) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#5",
        );
        return storage.transaction((state) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.new.closure#5.closure#1",
          );

          (state['officialProgress'] as Map)[identity] = pending;
        });
      },
      enabled: () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.new.closure#6",
        );
        return _syncHistory;
      },
      clock: _clock,
    );
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.new.closure#7",
      );
      _background(tick);
    });
  }

  final AppStorage storage;
  final AccountService accounts;
  final UsageLedger ledger;
  final UsageLedger officialLedger;
  UsageLedger get _playbackLedger {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._playbackLedger.get',
    );
    return _source?.wallet == 'official' ? officialLedger : ledger;
  }

  final DownloadService downloads;
  final MediaPipeline pipeline;
  final XmlyClient anonymous;
  final AudioDriver _driver;
  final Future<DownloadBatch> Function(List<Track>, {String? accountIdentity})?
  prepareDownload;
  final Future<bool> Function(DownloadBatch)? confirmDownload;
  final Future<void> Function()? exitApplication;
  final DateTime Function() _clock;
  final PlaybackPolicy policy;
  final Lock _commands = Lock();
  final _changes = StreamController<void>.broadcast();
  late final OfficialProgress _official;
  late final StreamSubscription<AudioSnapshot> _driverEvents;
  late final StreamSubscription<void> _downloadEvents;
  Timer? _timer;
  int _sleepRevision = 0;
  // A queued expiry blocks advancement, but cancellation can still revoke it.
  int? _pendingSleepRevision;
  AudioProxy? _proxy;
  Future<AudioProxy>? _proxyOpening;
  PlaybackSource? _source;
  List<Track> _queue = [];
  Map<String, String> _queueAccountIdentities = {};
  final PlaybackShuffle _shuffle = PlaybackShuffle();
  String _appliedLoopMode = 'off';
  int? _orderLoadingRequest;
  Completer<void> _requestChanged = Completer<void>();
  int? _downloadConfirmationRequest;
  int cursor = -1, generation = 0;
  int _request = 0, _epoch = 0, _advanceIntent = 0;
  String sourceAlbumId = '';
  int? albumPage, albumTotal, albumPageSize;
  String queueSource = 'custom';
  String get queueSourceLabel {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.queueSourceLabel.get",
    );
    return queueSource == 'updates'
        ? '听更新'
        : queueSource == 'album'
        ? '专辑 $sourceAlbumId'
        : '自选队列';
  }

  String get queueOrderLabel {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.queueOrderLabel.get",
    );
    return queueSource == 'updates' ? '由旧到新' : '队列顺序';
  }

  bool playing = false, buffering = false;
  double position = 0, duration = 0, rate = 1, volume = 100;
  double? _startSeekPosition;
  String? _restoredTrackId;
  double? _restoredPosition;
  double _observedPosition = 0;
  double? _endSeekPosition;
  int? _endAdvanceIntent;
  int _observedAt = 0;
  String? error, status;
  String? _sourceWarning;
  bool _closed = false, _loaded = false, _actual = false;
  String? _completedTrackId;
  CloseSequence? _closeSteps;
  double? _pendingDurationPosition;
  PlaybackResumeMode _pendingResumeMode = PlaybackResumeMode.saved;
  bool _manualChapterPosition = false;
  bool _sleepStopped = false, _manualPaused = false;
  int _savedAt = 0;
  Future<void>? _tailFlight;
  int? _tailGeneration, _tailRequest;
  final Set<int> _checkedEpochs = {};
  Future<void>? _prefetchFlight;
  int _prefetchEpoch = -1, _prefetchGeneration = -1;
  bool _loading = false;
  int _seekRevision = 0;
  int? _cloudResumeEpoch;
  int _playbackRecoveryRevision = 0;
  final _recoveryTimes = <DateTime>[];

  Stream<void> get changes {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.changes.get",
    );
    return _changes.stream;
  }

  bool get _sleepStopping {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._sleepStopping.get",
    );
    return _sleepStopped || _pendingSleepRevision != null;
  }

  List<Track> get queue {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.queue.get",
    );
    return List.unmodifiable(_queue);
  }

  Track? get current {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.current.get",
    );
    return cursor >= 0 && cursor < _queue.length ? _queue[cursor] : null;
  }

  bool get _atEnd {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._atEnd.get",
    );
    return _completedTrackId != null && _completedTrackId == current?.id;
  }

  String get sourceKind {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.sourceKind.get",
    );
    return _source?.kind ?? '';
  }

  bool get loading {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.loading.get",
    );
    return _loading || _orderLoadingRequest != null;
  }

  // Policy warnings describe the current settings/duration. Do not retain one
  // after its condition clears or while a new source is still being prepared.
  String? get warning {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.warning.get",
    );
    return (_source != null && !_loading ? policy.warning : null) ??
        _sourceWarning;
  }

  int get seekRevision {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.seekRevision.get",
    );
    return _seekRevision;
  }

  int get playbackEpoch {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playbackEpoch.get",
    );
    return _epoch;
  }

  int get playbackRecoveryRevision {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playbackRecoveryRevision.get",
    );
    return _playbackRecoveryRevision;
  }

  String? get currentTaskId {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.currentTaskId.get",
    );
    return _source?.taskId;
  }

  String get libraryIdentity {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.libraryIdentity.get",
    );
    return _queueAccountIdentities[current?.id] ??
        accounts.activeClient?.identity ??
        'anonymous';
  }

  XmlyClient get currentClient {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.currentClient.get",
    );

    final identity = _queueAccountIdentities[current?.id];
    if (identity == null) return accounts.activeClient ?? anonymous;
    if (identity == 'anonymous') return anonymous;
    try {
      return accounts.clientFor(identity);
    } on AccountException {
      return anonymous;
    }
  }

  XmlyClient _clientForIdentity(String? identity) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._clientForIdentity",
    );

    return identity == null
        ? accounts.activeClient ?? anonymous
        : identity == 'anonymous'
        ? anonymous
        : accounts.clientFor(identity);
  }

  String get playbackIdentity {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playbackIdentity.get",
    );
    return _source?.identity ?? libraryIdentity;
  }

  XmlyClient? get _historyClient {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._historyClient.get",
    );

    final identity = _source?.identity ?? libraryIdentity;
    if (identity == 'anonymous') return null;
    try {
      return accounts.clientFor(identity);
    } catch (_) {
      return null;
    }
  }

  Map get _settings {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._settings.get",
    );
    return storage.state['settings'] as Map;
  }

  bool get _syncHistory {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._syncHistory.get",
    );
    return (_settings['playback'] as Map?)?['syncHistory'] == true;
  }

  PlaybackSettings get effectiveSettings {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.effectiveSettings.get",
    );
    return PlaybackSettings.resolve(
      _settings['playback'] as Map? ?? const {},
      (_settings['albumOverrides'] as Map?)?[current?.albumId] as Map? ??
          const {},
    );
  }

  void _notify() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._notify",
    );

    if (!_changes.isClosed) _changes.add(null);
  }

  void _setPlaying(bool value) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._setPlaying",
    );

    if (playing == value) return;
    playing = value;
    AppLog.instance.write(
      AppLogLevel.info,
      'player',
      value ? 'Playback playing' : 'Playback paused',
      data: {'trackId': current?.id, 'epoch': _epoch},
    );
  }

  void _command(String command, [Map<String, Object?>? parameters]) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._command",
    );

    if (AppLog.instance.level != AppLogLevel.debug) return;
    AppLog.instance.write(
      AppLogLevel.debug,
      'player',
      'Playback command',
      data: {
        'command': command,
        'trackId': current?.id,
        'albumId': current?.albumId,
        'account': libraryIdentity,
        'taskId': currentTaskId,
        'position': position,
        'speed': rate,
        'volume': volume,
        'quality': (_settings['download'] as Map?)?['quality'],
        'loopMode': (_settings['playback'] as Map?)?['loopMode'],
        'autoNext': (_settings['playback'] as Map?)?['autoNext'],
        'listenAndDownload':
            (_settings['playback'] as Map?)?['listenAndDownload'],
        ...?parameters,
      },
    );
  }

  void _background(Future<void> Function() action, {AudioSnapshot? snapshot}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._background",
    );

    if (_closed) return;
    unawaited(
      AppLog.instance.runWithErrorScope(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._background.closure#1",
        );

        try {
          await action();
        } catch (failure, stack) {
          if (failure is DownloadStopped || _closed) return;
          final fromSnapshot =
              snapshot != null && identical(failure, snapshot.failure);
          if (!fromSnapshot || !snapshot.failureRecorded) {
            // _observe already decided whether this snapshot warrants a prompt.
            _recordFailure(failure, stack, promptUser: !fromSnapshot);
          }
          error = _message(failure);
          // Recovery must not replace the fault that stopped playback.
          try {
            await _driver.pause();
          } catch (pauseFailure, pauseStack) {
            _recordFailure(pauseFailure, pauseStack);
          }
          _setPlaying(false);
          _notify();
        }
      }),
    );
  }

  void _recordFailure(
    Object failure,
    StackTrace stack, {
    bool promptUser = true,
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._recordFailure",
    );

    final expected =
        failure is DownloadStopped ||
        failure is ArgumentError ||
        failure is FormatException ||
        failure is XmlyException &&
            const {
              'cancelled',
              'download_stopped',
              'client_closed',
              'login_required',
              'login_expired',
              'confirmation_required',
              'usage_uncertain',
              'insufficient_quota',
              'invalid_album',
              'invalid_page',
              'invalid_feed',
              'missing_track',
              'catalogue_limit',
              'duplicate_page',
              'catalogue_changed',
              'queue_full',
              'queue_changed',
            }.contains(failure.code);
    if (expected) return;
    // Connectivity faults are user-environment conditions, not bug reports.
    promptUser = promptUser && !isAudioNetworkFailure(failure);
    if (promptUser) AppLog.instance.requestUploadPrompt();
    if (AppLog.instance.errorWasRecorded(failure)) return;
    AppLog.instance.write(
      AppLogLevel.error,
      'player',
      'Playback operation failed',
      data: {
        'trackId': current?.id,
        'account': libraryIdentity,
        'taskId': currentTaskId,
        'epoch': _epoch,
      },
      error: failure,
      stackTrace: stack,
      promptUser: promptUser,
    );
  }

  static String _message(Object failure) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._message",
    );

    if (failure is SocketException ||
        failure is TimeoutException ||
        failure is HttpException) {
      return '音频连接失败，请检查网络后重试';
    }
    if (failure is FileSystemException) {
      return '音频缓存读写失败，请检查可用存储空间';
    }
    if (failure is XmlyException) {
      switch (failure.code) {
        case 'audio_stream_unavailable':
          return '音频初始化失败，请退出应用后重新打开';
        case 'audio_output_failed':
          return '无法启用音频输出，请检查音频设备后重试';
        case 'audio_decode_failed':
          return '音频无法读取，请重试或重新下载';
        case 'network':
        case 'network_error':
          return '音频连接失败，请检查网络后重试';
        case 'cache_source_changed':
          return '音频来源已更新，请重新播放';
        case 'cache_range':
          return '音频缓存不完整，请重新播放';
        case 'invalid_media':
          return '未取得有效音频，请重新播放或更换音质';
        case 'media_unauthorized':
          return '音频授权已失效，请重新打开这集声音';
        case 'permission_denied':
        case 'unauthorized':
        case 'purchase_required':
        case 'vip_required':
          return '当前账号暂无播放权限，请在官方 App 确认权益';
        case 'login_expired':
        case 'auth_required':
          return '登录已失效，请重新登录后播放';
        case 'file_missing':
          return '音频文件已丢失，请重新下载';
        case 'usage_uncertain':
          return '请先核对未确认的听时扣除';
        case 'insufficient_quota':
          return '听时不足，请在官方 App 获取听时';
        case 'rate_limited':
          return '请求过于频繁，请稍后重试';
        case 'confirmation_required':
          return '请先确认边听边下的整集听时';
        case 'invalid_album':
        case 'invalid_page':
        case 'missing_track':
        case 'catalogue_limit':
        case 'duplicate_page':
        case 'catalogue_changed':
          return failure.message;
      }
    }
    return '播放操作未完成，请重试';
  }

  int _newRequest({bool keepStartPosition = false}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._newRequest",
    );

    if (!keepStartPosition) {
      _startSeekPosition = null;
      _restoredTrackId = null;
      _restoredPosition = null;
    }
    ++_advanceIntent;
    final previous = _requestChanged;
    _requestChanged = Completer<void>();
    ++_request;
    previous.complete();
    return _request;
  }

  /// Account switching can hold its mutex while quiescing playback. Never keep
  /// the command lock waiting on an admission queued behind that same mutex.
  Future<T> _admission<T>(
    int request,
    Future<T> Function() action, {
    Future<void> Function(T)? discard,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._admission",
    );

    if (request != _request) throw const DownloadStopped();
    final cancelled = _requestChanged.future;
    final result = action().then((value) async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._admission.closure#1",
      );

      if (request != _request) {
        await discard?.call(value);
        throw const DownloadStopped();
      }
      return value;
    });
    // Future.any observes late errors too; a cancelled admission is not replayed.
    return Future.any([
      result,
      cancelled.then<T>((_) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._admission.closure#2",
        );
        return throw const DownloadStopped();
      }),
    ]);
  }

  Future<void> _run(Future<void> Function() operation) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._run",
    );
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._run.closure#1",
      );

      if (_closed) throw StateError('播放器已关闭');
      try {
        await operation();
      } catch (failure, stack) {
        if (failure is DownloadStopped) return;
        _recordFailure(failure, stack);
        error = _message(failure);
        _notify();
        rethrow;
      }
    });
  }

  Future<void> load() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.load",
    );

    if (_loaded) return;
    final restored = PlaybackQueue.fromJson(storage.state['queue']);
    if (restored.needsRepair) {
      await storage.transaction((state) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.load.closure#1",
        );
        state['queue'] = restored.toJson();
      });
    }
    final previousTrackId = current?.id;
    _queue = restored.tracks;
    _queueAccountIdentities = restored.accountIdentities;
    cursor = restored.cursor;
    sourceAlbumId = restored.sourceAlbumId;
    queueSource = restored.source;
    albumPage = restored.albumPage;
    albumTotal = restored.albumTotal;
    albumPageSize = restored.albumPageSize;
    _setPlaying(false);
    buffering = false;
    _actual = false;
    _completedTrackId = null;
    _endSeekPosition = null;
    _startSeekPosition = null;
    _sleepStopped = false;
    duration = current?.duration ?? 0;
    final track = current;
    if (previousTrackId != track?.id) _recoveryTimes.clear();
    final progress = track == null ? null : _latestQueueProgress(track);
    _restoredTrackId = progress == null ? null : track!.id;
    _restoredPosition = progress?.position;
    position = duration > 0
        ? (_restoredPosition ?? 0).clamp(0, duration).toDouble()
        : _restoredPosition ?? 0;
    _loaded = true;
    await applySettings();
    _notify();
  }

  /// Restore has already atomically committed queue data. Do not save the old
  /// in-memory queue or touch media/network while reading that committed state.
  Future<void> reload() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.reload",
    );

    if (_closed || _source != null || playing) {
      throw StateError('请先暂停并释放播放来源');
    }
    _newRequest();
    ++generation;
    ++_epoch;
    _loaded = false;
    await load();
    error = null;
    _sourceWarning = null;
    status = null;
    _notify();
  }

  Future<AlbumPage> _albumPage(
    XmlyClient client,
    String album,
    int page,
  ) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._albumPage",
    );

    final result = await client.album(
      album,
      page: page,
      pageSize: xmlyAlbumPageSize,
      ascending: true,
    );
    if (result.total < 0) {
      throw const XmlyException('invalid_album', '专辑分页无效，请刷新重试');
    }
    final tracks = result.tracks, offset = (page - 1) * xmlyAlbumPageSize;
    final end = (offset + xmlyAlbumPageSize).clamp(0, result.total);
    if (result.page != page ||
        result.pageSize != xmlyAlbumPageSize ||
        result.album.id != album ||
        tracks.length > (end - offset).clamp(0, xmlyAlbumPageSize)) {
      throw const XmlyException('invalid_album', '专辑分页无效，请刷新重试');
    }
    final ids = <String>{};
    var previousPosition = offset;
    for (final track in tracks) {
      xmlyIdentifier(track.id);
      final position = track.officialPosition;
      if (track.albumId != album ||
          !ids.add(track.id) ||
          position == null ||
          position <= previousPosition ||
          position > end ||
          track.orderNo != position) {
        throw const XmlyException('invalid_album', '专辑分页顺序无效，请刷新重试');
      }
      previousPosition = position;
    }
    return result;
  }

  Future<void> _saveQueue(
    List<Track> tracks,
    int index,
    String album, {
    String? source,
    int? page,
    int? total,
    int pageSize = xmlyAlbumPageSize,
    Map<String, String>? accountIdentities,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._saveQueue",
    );

    var changed =
        cursor != index ||
        sourceAlbumId != album ||
        queueSource != (source ?? (album.isEmpty ? 'custom' : 'album')) ||
        _queue.length != tracks.length;
    if (!changed) {
      for (var i = 0; i < tracks.length; i++) {
        if (_queue[i].id != tracks[i].id) {
          changed = true;
          break;
        }
      }
    }
    final albumIdentity = album.isNotEmpty && sourceAlbumId == album
        ? _queueAccountIdentities[current?.id]
        : null;
    final owners =
        accountIdentities ??
        {
          for (final track in tracks)
            if (_queueAccountIdentities[track.id] ?? albumIdentity
                case final identity?)
              track.id: identity,
        };
    final next = PlaybackQueue(
      tracks: tracks,
      accountIdentities: owners,
      cursor: index,
      sourceAlbumId: album,
      source: source,
      albumPage: page,
      albumTotal: total,
      albumPageSize: page == null ? null : pageSize,
    );
    await storage.transaction((state) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._saveQueue.closure#1",
      );
      state['queue'] = next.toJson();
    });
    final nextTrackId = index < 0 ? null : tracks[index].id;
    if (current?.id != nextTrackId) _recoveryTimes.clear();
    _queueAccountIdentities = next.accountIdentities;
    queueSource = next.source;
    albumPage = next.albumPage;
    albumTotal = next.albumTotal;
    albumPageSize = next.albumPageSize;
    if (changed) {
      AppLog.instance.write(
        AppLogLevel.info,
        'player',
        'Playback queue changed',
        data: {
          'count': tracks.length,
          'cursor': index,
          'albumId': album,
          'source': next.source,
        },
      );
    }
  }

  Future<void> playAlbum(
    String albumId,
    String trackId, {
    int? page,
    String? accountIdentity,
    Track? track,
    double? resumePosition,
    ({double position, int updatedAt, bool fromCloud})? historyProgress,
    bool fromHistory = false,
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playAlbum",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playAlbum.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('playAlbum', {
          'albumId': albumId,
          'trackId': trackId,
          'page': page,
          'hintTrackId': track?.id,
          'resumePosition': resumePosition,
          'historyPosition': historyProgress?.position,
          'historyUpdatedAt': historyProgress?.updatedAt,
        });
      }
      final album = xmlyIdentifier(albumId),
          id = 'xmly:${xmlyIdentifier(trackId)}';
      final intent = ++generation, request = _newRequest();
      final client = _clientForIdentity(accountIdentity);
      int? ordinalFor(Track? hint) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playAlbum.closure#1.ordinalFor",
        );

        if (hint != null &&
            (hint.id != id ||
                hint.albumId.isNotEmpty && hint.albumId != album)) {
          throw const XmlyException('missing_track', '声音与专辑不匹配，请刷新重试');
        }
        return hint?.officialPosition ?? xmlyPositive(hint?.orderNo);
      }

      var ordinal = ordinalFor(track);
      if (page == null && ordinal == null) {
        ordinal = ordinalFor(
          await _admission(request, () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.playAlbum.closure#1.closure#1",
            );
            return client.track(id);
          }),
        );
      }
      final selectedPage =
          page ??
          (ordinal == null ? 1 : (ordinal - 1) ~/ xmlyAlbumPageSize + 1);
      final result = await _admission(request, () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playAlbum.closure#1.closure#2",
        );
        return _albumPage(client, album, selectedPage);
      });
      final tracks = result.tracks,
          index = result.tracks.indexWhere((track) {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.playAlbum.closure#1.closure#3",
            );
            return track.id == id;
          });
      if (index < 0) {
        throw const XmlyException('missing_track', '此页没有找到所选声音，请刷新专辑后重试');
      }
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playAlbum.closure#1.closure#4",
        );

        if (intent != generation ||
            request != _request ||
            accounts.admissionPaused ||
            !identical(client, _clientForIdentity(accountIdentity)))
          return;
        await _stopSource(localTarget: tracks[index]);
        await _saveQueue(
          tracks,
          index,
          album,
          page: selectedPage,
          total: result.total,
          accountIdentities: {
            if (accountIdentity != null)
              for (final track in tracks) track.id: accountIdentity,
          },
        );
        _queue = tracks;
        cursor = index;
        sourceAlbumId = album;
        await _openCurrent(
          request,
          resumePosition: resumePosition,
          historyProgress: historyProgress,
          fromHistory: fromHistory,
        );
      });
    });
  }

  /// The visible feed is newest-first. Reverse that exact snapshot, preserving
  /// timestamp ties and mixed-album order; never reload an album to build it.
  Future<void> playUpdates(
    List<Track> displayedLatestFirst,
    String trackId, {
    Map<String, String> accountIdentities = const {},
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playUpdates",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playUpdates.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('playUpdates', {
          'trackId': trackId,
          'count': displayedLatestFirst.length,
          'trackIds': [for (final track in displayedLatestFirst) track.id],
        });
      }
      final tracks = displayedLatestFirst.reversed.toList(growable: false);
      final id = 'xmly:${xmlyIdentifier(trackId)}';
      final index = tracks.indexWhere((track) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playUpdates.closure#1.closure#1",
        );
        return track.id == id;
      });
      if (tracks.isEmpty ||
          tracks.length > 5000 ||
          index < 0 ||
          tracks
                  .map((track) {
                    AppLog.instance.trace(
                      "lib/services/player_service.dart::PlayerService.playUpdates.closure#1.closure#2",
                    );
                    return track.id;
                  })
                  .toSet()
                  .length !=
              tracks.length) {
        throw const XmlyException('invalid_feed', '更新列表无效，请刷新后重试');
      }
      final request = _newRequest();
      ++generation;
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playUpdates.closure#1.closure#3",
        );

        if (request != _request) return;
        await _stopSource(localTarget: tracks[index]);
        await _saveQueue(
          tracks,
          index,
          '',
          source: 'updates',
          accountIdentities: accountIdentities,
        );
        _queue = tracks;
        cursor = index;
        sourceAlbumId = '';
        await _openCurrent(request);
      });
    });
  }

  Future<void> playTrack(
    Track track, {
    String? accountIdentity,
    double? resumePosition,
    ({double position, int updatedAt, bool fromCloud})? historyProgress,
    bool fromHistory = false,
    bool manualPosition = false,
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playTrack",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playTrack.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('playTrack', {
          'trackId': track.id,
          'albumId': track.albumId,
          'resumePosition': resumePosition,
          'historyPosition': historyProgress?.position,
          'historyUpdatedAt': historyProgress?.updatedAt,
          'manualPosition': manualPosition,
        });
      }
      final request = _newRequest();
      ++generation;
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playTrack.closure#1.closure#1",
        );

        if (request != _request) return;
        await _stopSource(localTarget: track);
        await _saveQueue(
          [track],
          0,
          '',
          accountIdentities: {
            if (accountIdentity != null) track.id: accountIdentity,
          },
        );
        _queue = [track];
        cursor = 0;
        sourceAlbumId = '';
        await _openCurrent(
          request,
          resumePosition: resumePosition,
          historyProgress: historyProgress,
          fromHistory: fromHistory,
          // Bookmarks bypass chapter skipping just like a manual seek.
          manualReplay: manualPosition,
        );
      });
    });
  }

  Future<void> playQueueItem(int index) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playQueueItem",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playQueueItem.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('playQueueItem', {
          'index': index,
          if (index >= 0 && index < _queue.length)
            'targetTrackId': _queue[index].id,
        });
      }
      RangeError.checkValidIndex(index, _queue);
      final trackId = _queue[index].id;
      final request = _newRequest();
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playQueueItem.closure#1.closure#1",
        );

        index = _queue.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.playQueueItem.closure#1.closure#1.closure#1",
          );
          return track.id == trackId;
        });
        if (index >= 0) await _select(index, request);
      });
    });
  }

  Future<void> _select(int index, int request) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._select",
    );

    if (request != _request) return;
    RangeError.checkValidIndex(index, _queue);
    await _stopSource(localTarget: _queue[index]);
    await _saveQueue(
      _queue,
      index,
      sourceAlbumId,
      source: queueSource,
      page: albumPage,
      total: albumTotal,
      pageSize: albumPageSize ?? xmlyAlbumPageSize,
    );
    cursor = index;
    await _openCurrent(request);
  }

  Future<void> playCurrent() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playCurrent",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playCurrent.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('playCurrent');
      final request = _newRequest(keepStartPosition: true);
      await _commands.synchronized(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playCurrent.closure#1.closure#1",
        );
        return _openCurrent(request);
      });
    });
  }

  Future<void> previous() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.previous",
    );
    final mode = effectiveSettings.loopMode;
    if (mode == 'shuffle' || mode == 'all') {
      return _advanceOrder(previous: true);
    }
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.previous.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('previous');
      if (cursor > 0) {
        await playQueueItem(cursor - 1);
        return;
      }
      final first = current;
      if (first == null) return;
      if (queueSource != 'album' ||
          sourceAlbumId.isEmpty ||
          first.officialPosition == 1) {
        await replay();
        return;
      }
      final candidate = first.officialPosition ?? xmlyPositive(first.orderNo);
      if (candidate == null) {
        throw const XmlyException('invalid_album', '队列缺少专辑页码，请从专辑页重新选择声音');
      }
      final request = _newRequest(), intent = _advanceIntent;
      final expectedGeneration = generation, epoch = _epoch;
      final album = sourceAlbumId, client = currentClient;
      final snapshot = _queue;
      bool active() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.previous.closure#1.active",
        );
        return !_closed &&
            request == _request &&
            intent == _advanceIntent &&
            expectedGeneration == generation &&
            epoch == _epoch &&
            cursor == 0 &&
            current?.id == first.id &&
            queueSource == 'album' &&
            sourceAlbumId == album &&
            !accounts.admissionPaused &&
            identical(client, currentClient);
      }

      Future<AlbumPage> loadPage(int page) async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.previous.closure#1.loadPage",
        );

        try {
          return await _admission(request, () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.previous.closure#1.loadPage.closure#1",
            );
            return _albumPage(client, album, page);
          });
        } catch (_) {
          if (!active()) throw const DownloadStopped();
          rethrow;
        }
      }

      // Locate the current head first, including queues restored with 50-row pages.
      final page = (candidate - 1) ~/ xmlyAlbumPageSize + 1;
      final anchorPage = await loadPage(page);
      if (!active()) return;
      final anchor = anchorPage.tracks.indexWhere((track) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.previous.closure#1.closure#1",
        );
        return track.id == first.id;
      });
      if (anchor < 0 ||
          (first.officialPosition != null &&
              anchorPage.tracks[anchor].officialPosition !=
                  first.officialPosition)) {
        throw const XmlyException('catalogue_changed', '专辑首页发生变化，请从专辑页重新选择声音');
      }
      final overlap = anchorPage.tracks
          .skip(anchor)
          .take(snapshot.length)
          .toList();
      for (var index = 0; index < overlap.length; index++) {
        if (overlap[index].id != snapshot[index].id) {
          throw const XmlyException('catalogue_changed', '专辑顺序已变化，请从专辑页重新选择声音');
        }
      }
      var added = anchorPage.tracks.take(anchor).toList();
      for (
        var precedingPage = page - 1;
        added.isEmpty && precedingPage >= 1;
        precedingPage--
      ) {
        final preceding = await loadPage(precedingPage);
        if (!active()) return;
        if (preceding.total != anchorPage.total) {
          throw const XmlyException('catalogue_changed', '专辑总集数已变化，请刷新后重试');
        }
        added = preceding.tracks;
      }
      if (added.isEmpty) {
        await replay();
        return;
      }
      final previousOrder = xmlyPositive(added.last.orderNo);
      final firstOrder = xmlyPositive(first.orderNo);
      if (added.last.officialPosition! >=
              anchorPage.tracks[anchor].officialPosition! ||
          (previousOrder != null &&
              firstOrder != null &&
              previousOrder >= firstOrder)) {
        throw const XmlyException('duplicate_page', '专辑分页重复或倒退，请刷新后重试');
      }
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.previous.closure#1.closure#2",
        );

        if (!active()) return;
        final known = _queue.map((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.previous.closure#1.closure#2.closure#1",
          );
          return track.id;
        }).toSet();
        if (added.any((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.previous.closure#1.closure#2.closure#2",
          );
          return !known.add(track.id);
        })) {
          throw const XmlyException('duplicate_page', '专辑分页重复，请刷新后重试');
        }
        // If the queue is full, keep the anchor page instead of rejecting a
        // valid earlier page. Its discarded successors can be paged in again.
        final trimmed = _queue.length + added.length > xmlyMaxQueueTracks;
        final next = [
          ...added,
          ...trimmed ? _queue.take(overlap.length) : _queue,
        ];
        ++generation;
        await _saveQueue(
          next,
          added.length,
          album,
          page: trimmed ? page : albumPage,
          total: trimmed ? anchorPage.total : albumTotal,
          pageSize: trimmed
              ? xmlyAlbumPageSize
              : albumPageSize ?? xmlyAlbumPageSize,
        );
        _queue = next;
        cursor = added.length;
        _notify();
        if (request == _request && intent == _advanceIntent) {
          await _select(cursor - 1, request);
        }
      });
    });
  }

  Future<void> next() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.next",
    );
    final mode = effectiveSettings.loopMode;
    if (mode == 'shuffle' || mode == 'all') {
      return _advanceOrder();
    }
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.next.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('next');
      if (cursor + 1 < _queue.length) {
        await playQueueItem(cursor + 1);
        return;
      }
      if (current == null) return;
      if (queueSource != 'album' || sourceAlbumId.isEmpty) {
        await pause();
        status = '已听到最新一集';
        _notify();
        return;
      }
      final intent = ++_advanceIntent,
          expectedGeneration = generation,
          epoch = _epoch;
      final id = current!.id, album = sourceAlbumId;
      // The tail commits under _commands; never join its network work under that lock.
      await refreshAlbumTail(album);
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.next.closure#1.closure#1",
        );

        // A later sleep changes _advanceIntent; a consumed earlier sleep must not
        // suppress this explicit next command after its catalogue request returns.
        if (intent != _advanceIntent ||
            expectedGeneration != generation ||
            epoch != _epoch ||
            current?.id != id)
          return;
        // Fetching the next page is not a chapter-completion event. Match the
        // in-page manual next path while still honoring an elapsed countdown.
        final sleep = policy.pollSleep();
        if (sleep != null) {
          await _sleep(sleep);
          return;
        }
        if (cursor + 1 < _queue.length)
          await _select(cursor + 1, _newRequest());
        else {
          await _pause();
          status = '已听到最新一集';
          _notify();
        }
      });
    });
  }

  bool get _completeAlbumQueue {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._completeAlbumQueue.get",
    );

    if (queueSource != 'album') return true;
    final total = albumTotal, page = albumPage, size = albumPageSize;
    if (_queue.isEmpty ||
        total == null ||
        total > xmlyMaxQueueTracks ||
        page == null ||
        size == null ||
        page * size < total ||
        (_queue.first.officialPosition ?? size + 1) > size) {
      return false;
    }
    var previous = 0;
    for (final track in _queue) {
      final position = track.officialPosition;
      if (position == null ||
          position <= previous ||
          position > total ||
          track.orderNo != position ||
          track.albumId != sourceAlbumId)
        return false;
      previous = position;
    }
    return true;
  }

  Future<void> _advanceOrder({
    bool previous = false,
    bool automatic = false,
    int? expectedEpoch,
    int? expectedIntent,
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._advanceOrder",
    );

    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1",
      );

      final currentTrack = current;
      if (currentTrack == null ||
          (expectedEpoch != null && expectedEpoch != _epoch) ||
          (expectedIntent != null && expectedIntent != _advanceIntent))
        return;
      final request = automatic ? _request : _newRequest();
      final epoch = _epoch, intent = _advanceIntent, version = generation;
      final mode = effectiveSettings.loopMode;
      final album = sourceAlbumId, source = queueSource;
      final client = currentClient;
      bool active({bool stopped = false}) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.active",
        );

        return !_closed &&
            (stopped ? epoch + 1 : epoch) == _epoch &&
            intent == _advanceIntent &&
            request == _request &&
            version == generation &&
            current?.id == currentTrack.id &&
            sourceAlbumId == album &&
            queueSource == source &&
            identical(client, currentClient) &&
            effectiveSettings.loopMode == mode &&
            !accounts.admissionPaused &&
            (!automatic ||
                (_atEnd &&
                    !_manualPaused &&
                    !_sleepStopping &&
                    effectiveSettings.autoNext));
      }

      if (!active()) return;
      var tracks = _queue;
      var complete = _completeAlbumQueue;
      var fetched = false;
      var total = albumTotal;
      if (!complete &&
          (mode == 'shuffle' ||
              (previous ? cursor == 0 : cursor + 1 >= _queue.length))) {
        _orderLoadingRequest = request;
        status = '正在加载完整专辑';
        _notify();
        try {
          tracks = await _admission(request, () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#1",
            );

            return client.withReadPolicy(
              () async {
                AppLog.instance.trace(
                  "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#1.closure#1",
                );
                final first = await _albumPage(client, album, 1);
                if (first.total > xmlyMaxQueueTracks) {
                  throw const XmlyException(
                    'catalogue_limit',
                    '此模式一次最多加载 $xmlyMaxQueueTracks 集，请使用顺序播放',
                  );
                }
                final values = <Track>[...first.tracks];
                final ids = {for (final track in values) track.id};
                total = first.total;
                for (
                  var page = 2;
                  (page - 1) * xmlyAlbumPageSize < first.total;
                  page++
                ) {
                  if (!active()) throw const DownloadStopped();
                  final result = await _albumPage(client, album, page);
                  if (result.total != first.total ||
                      result.tracks.any((track) {
                        AppLog.instance.trace(
                          "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#1.closure#1.closure#1",
                        );
                        return !ids.add(track.id);
                      })) {
                    throw const XmlyException(
                      'catalogue_changed',
                      '专辑内容已变化，请刷新重试',
                    );
                  }
                  values.addAll(result.tracks);
                }
                return values;
              },
              rateLimitRetries: 1,
              cancelled: _requestChanged.future,
              checkpoint: () async {
                AppLog.instance.trace(
                  "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#1.closure#2",
                );

                if (!active()) throw const DownloadStopped();
              },
            );
          });
        } catch (_) {
          if (!active()) return;
          rethrow;
        } finally {
          if (_orderLoadingRequest == request) {
            _orderLoadingRequest = null;
            if (status == '正在加载完整专辑') status = null;
            _notify();
          }
        }
        if (!active()) return;
        final located = tracks.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#2",
          );

          return track.id == currentTrack.id;
        });
        if (located < 0 ||
            (currentTrack.officialPosition != null &&
                tracks[located].officialPosition !=
                    currentTrack.officialPosition)) {
          throw const XmlyException('catalogue_changed', '专辑顺序已变化，请重新选择声音');
        }
        complete = true;
        fetched = true;
      }
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#3",
        );

        if (!active()) return;
        if (!fetched) {
          tracks = _queue;
          complete = _completeAlbumQueue;
          total = albumTotal;
        } else {
          final last = _queue.last;
          if (!tracks.any((track) {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#3.closure#1",
            );

            return track.id == last.id &&
                track.officialPosition == last.officialPosition;
          })) {
            throw const XmlyException('catalogue_changed', '专辑内容已更新，请重试');
          }
        }
        final sleep = policy.pollSleep();
        if (sleep != null) {
          await _sleep(sleep);
          return;
        }
        final currentIndex = tracks.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#3.closure#2",
          );

          return track.id == currentTrack.id;
        });
        if (currentIndex < 0) return;
        final target = mode == 'shuffle'
            ? _shuffle.pick(
                [for (final track in tracks) track.id],
                currentTrack.id,
                previous: previous,
              )
            : tracks[(currentIndex + (previous ? -1 : 1)) % tracks.length].id;
        final index = tracks.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._advanceOrder.closure#1.closure#3.closure#3",
          );
          return track.id == target;
        });
        await _stopSource(localTarget: tracks[index]);
        if (!active(stopped: true)) return;
        await _saveQueue(
          tracks,
          index,
          album,
          source: source,
          page: album.isEmpty
              ? null
              : complete
              ? (total! + xmlyAlbumPageSize - 1) ~/ xmlyAlbumPageSize
              : albumPage,
          total: album.isEmpty
              ? null
              : complete
              ? total
              : albumTotal,
          pageSize: complete
              ? xmlyAlbumPageSize
              : albumPageSize ?? xmlyAlbumPageSize,
        );
        _queue = tracks;
        cursor = index;
        ++generation;
        await _openCurrent(request, resumePosition: 0);
      });
    });
  }

  Future<void> setPlaybackMode(String mode) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.setPlaybackMode",
    );

    if (!const {'off', 'single', 'all', 'shuffle'}.contains(mode)) {
      throw const FormatException('播放方式无效');
    }
    if (_closed) throw StateError('播放器已关闭');
    final album = current?.albumId;
    ++_advanceIntent;
    await storage.transaction((state) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.setPlaybackMode.closure#1",
      );

      final settings = state['settings'] as Map;
      final global = settings.putIfAbsent('playback', () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.setPlaybackMode.closure#1.closure#1",
        );

        return <String, dynamic>{};
      }) as Map;
      global['loopMode'] = mode;
      global['autoNext'] = true;
      final overrides = settings['albumOverrides'] as Map?;
      final local = album == null ? null : overrides?[album] as Map?;
      local?.remove('loopMode');
      local?.remove('autoNext');
    });
    await applySettings(updateSource: false);
  }

  Future<void> setSkipSegments({
    required int introSeconds,
    required int outroSeconds,
    String? albumId,
    bool inherit = false,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.setSkipSegments",
    );

    if (_closed) throw StateError('播放器已关闭');
    if (introSeconds < 0 ||
        introSeconds > 3600 ||
        outroSeconds < 0 ||
        outroSeconds > 3600) {
      throw const FormatException('跳过时长必须在 0–3600 秒之间');
    }
    final album = albumId == null ? null : xmlyIdentifier(albumId);
    await storage.transaction((state) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.setSkipSegments.closure#1",
      );

      final settings = state['settings'] as Map;
      final global = settings.putIfAbsent('playback', () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.setSkipSegments.closure#1.closure#1",
        );

        return <String, dynamic>{};
      }) as Map;
      Map target = global;
      if (album != null) {
        final overrides = settings.putIfAbsent('albumOverrides', () {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.setSkipSegments.closure#1.closure#2",
          );

          return <String, dynamic>{};
        }) as Map;
        target = overrides.putIfAbsent(album, () {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.setSkipSegments.closure#1.closure#3",
          );

          return <String, dynamic>{};
        }) as Map;
      }
      if (inherit && album != null) {
        target.remove('skipIntroSeconds');
        target.remove('skipOutroSeconds');
      } else {
        target['skipIntroSeconds'] = introSeconds;
        target['skipOutroSeconds'] = outroSeconds;
      }
      PlaybackSettings.resolve(global, album == null ? const {} : target);
    });
    await applySettings(updateSource: false);
  }

  Future<void> replay() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.replay",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.replay.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('replay');
      final request = _newRequest();
      await _commands.synchronized(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.replay.closure#1.closure#1",
        );
        return _openCurrent(request, resumePosition: 0, manualReplay: true);
      });
    });
  }

  ({double position, int updatedAt})? _localProgress(
    Track track, {
    String? identity,
  }) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._localProgress",
    );

    final library =
        (storage.state['library'] as Map)[identity ?? playbackIdentity];
    final progress = library is Map ? library['playbackProgress'] : null;
    final entry = progress is Map ? progress[track.id] : null;
    if (entry is! Map) return null;
    final saved = entry['position'], updated = entry['updatedAt'];
    if (saved is! num ||
        !saved.isFinite ||
        saved < 0 ||
        saved > 2147483647 ||
        updated is! int ||
        updated < 0)
      return null;
    return (position: saved.toDouble(), updatedAt: updated);
  }

  ({double position, int updatedAt})? _latestQueueProgress(Track track) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._latestQueueProgress",
    );
    // The queue belongs to this device. Changing its default account must not
    // lose the last position heard on this device under the previous account.
    var latest = _localProgress(track);
    for (final identity
        in (storage.state['library'] as Map).keys.cast<String>()) {
      final progress = _localProgress(track, identity: identity);
      if (progress != null &&
          (latest == null || progress.updatedAt > latest.updatedAt))
        latest = progress;
    }
    return latest;
  }

  Future<void> _restoreCloudProgress(
    Track track,
    PlaybackSource source,
    int request,
    int epoch,
    ({double position, int updatedAt})? knownProgress, {
    required bool preservePosition,
    required PlaybackResumeMode resumeMode,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._restoreCloudProgress",
    );

    final client = _historyClient;
    if (client == null || !client.accountAvailable) return;
    final identity = client.cacheIdentity;
    final listener = currentClient;
    final revision = _seekRevision;
    bool sameSource() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._restoreCloudProgress.sameSource",
      );
      return !_closed && epoch == _epoch && identical(source, _source);
    }

    // Editing other queue entries does not replace this source or its progress.
    bool active() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._restoreCloudProgress.active",
      );
      return sameSource() &&
          request == _request &&
          current?.id == track.id &&
          revision == _seekRevision &&
          !accounts.admissionPaused &&
          identical(listener, currentClient) &&
          identical(client, _historyClient) &&
          identity == client.cacheIdentity;
    }

    // Local samples and billing continue, but the initial fallback must not
    // overwrite the remote position before this source's read has settled.
    _cloudResumeEpoch = epoch;
    Map<String, dynamic>? cloud;
    var failed = false;
    try {
      try {
        cloud = await XmlyHistory(client, clock: _clock).progress(
          albumId: track.albumId,
          trackId: track.id,
          timeout: const Duration(seconds: 2),
          isActive: active,
        );
      } catch (_) {
        failed = true;
      }
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._restoreCloudProgress.closure#1",
        );

        try {
          if (!active() || preservePosition || _atEnd) return;
          final remote = cloud;
          if (remote != null &&
              (knownProgress == null ||
                  (remote['updated_at'] as num) * 1000 >
                      knownProgress.updatedAt)) {
            final remotePosition = (remote['position'] as num).toDouble();
            if (_pendingDurationPosition != null) {
              _pendingDurationPosition = remotePosition;
              _pendingResumeMode = resumeMode;
            }
            if (resumeMode != PlaybackResumeMode.history || duration > 0) {
              final restored = policy.start(
                duration: duration,
                resumePosition: remotePosition,
                settings: effectiveSettings,
                resumeMode: resumeMode,
              );
              await _driver.seek(restored);
              if (!active()) return;
              ++_seekRevision;
              position = restored;
            }
            // Only a subsequent device observation may persist the restored
            // position; the pre-seek fallback is not an official observation.
            _actual = false;
            _observedAt = 0;
            if (remote['incomplete'] == true) {
              _sourceWarning = '云历史查询较慢，已使用本次查到的最新进度';
            }
          } else if (failed) {
            _sourceWarning = knownProgress == null
                ? '云进度暂不可用，继续当前播放'
                : '云进度暂不可用，已保留当前进度';
          }
          _notify();
        } finally {
          if (sameSource() && _cloudResumeEpoch == epoch) {
            _cloudResumeEpoch = null;
          }
        }
      });
    } catch (_) {
      // A background restore never fails or pauses an otherwise playable source.
      if (sameSource() && _cloudResumeEpoch == epoch) _cloudResumeEpoch = null;
    }
  }

  Future<void> _openCurrent(
    int request, {
    double? resumePosition,
    ({double position, int updatedAt, bool fromCloud})? historyProgress,
    bool fromHistory = false,
    bool manualReplay = false,
    bool forceOfficial = false,
    bool startPlaying = true,
    String? localTaskId,
    DownloadBatch? confirmedDownload,
    bool allowDownloadConfirmation = true,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._openCurrent",
    );

    if (current == null || request != _request) return;
    final selectedStart = _source == null && resumePosition == null
        ? _startSeekPosition
        : null;
    _loading = true;
    try {
      await _openCurrentSource(
        request,
        resumePosition: resumePosition ?? selectedStart,
        historyProgress: historyProgress,
        fromHistory: fromHistory,
        manualReplay: manualReplay || selectedStart != null,
        forceOfficial: forceOfficial,
        startPlaying: startPlaying,
        localTaskId: localTaskId,
        confirmedDownload: confirmedDownload,
        allowDownloadConfirmation: allowDownloadConfirmation,
      );
      if (request == _request && _source != null) {
        _startSeekPosition = null;
        _restoredTrackId = null;
        _restoredPosition = null;
      }
    } finally {
      _loading = false;
      _notify();
    }
  }

  Future<void> _openCurrentSource(
    int request, {
    double? resumePosition,
    ({double position, int updatedAt, bool fromCloud})? historyProgress,
    bool fromHistory = false,
    bool manualReplay = false,
    bool forceOfficial = false,
    bool startPlaying = true,
    String? localTaskId,
    DownloadBatch? confirmedDownload,
    bool allowDownloadConfirmation = true,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._openCurrentSource",
    );

    final track = current;
    if (track == null || request != _request) return;
    final saved =
        resumePosition ??
        (track.id == _restoredTrackId ? _restoredPosition : null);
    final previousTaskId = _source?.taskId;
    final preferredPrepaid =
        previousTaskId != null &&
            sourceKind == 'prepaid' &&
            downloads.task(previousTaskId).track.id == track.id
        ? previousTaskId
        : null;
    await _stopSource(localTarget: track);
    if (request != _request) return;
    // The queue has committed; a failed admission must not attach the previous
    // episode's position or observations to this newly selected track.
    position = 0;
    duration = track.duration;
    _observedPosition = 0;
    _observedAt = 0;
    status = '正在准备音频';
    error = null;
    _sourceWarning = null;
    _notify();
    final settings = effectiveSettings;
    final source = await _admission(
      request,
      () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._openCurrentSource.closure#1",
        );
        return localTaskId != null
            ? _local(downloads.task(localTaskId))
            : _prepare(
                track,
                settings.listenAndDownload,
                request,
                forceOfficial: forceOfficial,
                existingTaskId: preferredPrepaid,
                confirmedDownload: confirmedDownload,
                allowDownloadConfirmation: allowDownloadConfirmation,
              );
      },
      discard: (source) async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._openCurrentSource.closure#2",
        );

        await source.release?.call();
      },
    );
    if (request != _request || _closed) {
      await source.release?.call();
      return;
    }
    _source = source;
    var knownProgress = _localProgress(track);
    final cloudMode = fromHistory
        ? PlaybackResumeMode.history
        : PlaybackResumeMode.cloud;
    var resumeMode = fromHistory ? cloudMode : PlaybackResumeMode.saved;
    // Keep the album/history page's dated observation when a fresh cloud query
    // fails, without replacing newer local or remote progress.
    if (historyProgress != null &&
        historyProgress.position.isFinite &&
        historyProgress.position >= 0 &&
        historyProgress.position <= 2147483647 &&
        historyProgress.updatedAt >= 0 &&
        (knownProgress == null ||
            historyProgress.updatedAt > knownProgress.updatedAt)) {
      knownProgress = (
        position: historyProgress.position,
        updatedAt: historyProgress.updatedAt,
      );
      if (saved == null && historyProgress.fromCloud) resumeMode = cloudMode;
    }
    try {
      final resume = saved ?? knownProgress?.position ?? 0.0;
      try {
        await _playbackLedger.startWatch(
          identity: source.identity,
          trackId: track.id,
          requiresReward: source.requiresReward,
          prepaid: source.kind != 'online',
          speed: settings.speed,
        );
      } on XmlyException catch (failure) {
        if (failure.code != 'insufficient_quota' ||
            source.wallet != 'lite' ||
            source.kind != 'online')
          rethrow;
        await _driver.stop();
        await _release();
        await _openCurrentSource(
          request,
          resumePosition: saved,
          historyProgress: historyProgress,
          fromHistory: fromHistory,
          manualReplay: manualReplay,
          startPlaying: startPlaying,
          forceOfficial: true,
        );
        return;
      }
      _completedTrackId = null;
      _endSeekPosition = null;
      _actual = false;
      _observedAt = 0;
      _sleepStopped = false;
      _manualPaused = !startPlaying;
      _checkedEpochs.clear();
      final epoch = ++_epoch;
      duration = track.duration;
      _manualChapterPosition = manualReplay;
      position = policy.start(
        duration: duration,
        resumePosition: resume,
        settings: settings,
        manualReplay: manualReplay,
        resumeMode: resumeMode,
      );
      _pendingDurationPosition = duration <= 0 ? resume : null;
      _pendingResumeMode = resumeMode;
      rate = settings.speed;
      volume = settings.outputVolume;
      await _driver.open(source.uri, epoch: epoch, startPosition: position);
      await _driver.setRate(rate);
      await _driver.setVolume(volume);
      if (position > 0) {
        // Discard opening snapshots from before the load hook applies the start.
        ++_seekRevision;
      }
      if (request != _request) {
        await _stopSource();
        return;
      }
      _official.start('player', track, source.identity);
      unawaited(
        _restoreCloudProgress(
          track,
          source,
          request,
          epoch,
          knownProgress,
          preservePosition: saved != null || manualReplay,
          resumeMode: cloudMode,
        ),
      );
      final sleep = policy.pollSleep();
      if (sleep != null) {
        await _sleep(sleep);
        return;
      }
      if (startPlaying) {
        await _driver.play();
        ++_playbackRecoveryRevision;
      }
      status = source.supportsRanges ? null : '此音频暂不支持快速跳转，跳转时可能需要等待';
      AppLog.instance.write(
        AppLogLevel.info,
        'player',
        'Playback source opened',
        data: {
          'trackId': track.id,
          'account': source.identity,
          'taskId': source.taskId,
          'kind': source.kind,
          'epoch': epoch,
        },
      );
      _notify();
    } catch (failure, stack) {
      try {
        await _driver.stop();
      } catch (stopFailure, stopStack) {
        _recordFailure(stopFailure, stopStack);
      }
      try {
        await _release();
      } catch (releaseFailure, releaseStack) {
        _recordFailure(releaseFailure, releaseStack);
      }
      Error.throwWithStackTrace(failure, stack);
    }
  }

  Future<PlaybackSource> _local(DownloadTask task) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._local",
    );

    if (task.state != DownloadState.completed ||
        task.finalPath == null ||
        !await File(task.finalPath!).exists()) {
      throw const XmlyException('file_missing', '音频文件已丢失，请重新下载');
    }
    return PlaybackSource(
      uri: File(task.finalPath!).absolute.uri,
      // Complete files need no new billing authorization. Their listening
      // session belongs to the current listener; taskId retains download and
      // receipt ownership independently.
      identity: libraryIdentity,
      kind: 'local',
      taskId: task.id,
    );
  }

  Future<DownloadTask?> _downloaded(Track track) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._downloaded",
    );

    for (final task in downloads.tasks) {
      if (task.track.id == track.id &&
          task.state == DownloadState.completed &&
          task.finalPath != null &&
          await File(task.finalPath!).exists())
        return task;
    }
    return null;
  }

  Future<AudioProxy> _playbackProxy() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._playbackProxy",
    );

    if (_closed) throw const DownloadStopped();
    final ready = _proxy;
    if (ready != null) return Future.value(ready);
    // Cancelled admissions can still finish alongside a newer preparation.
    // Keep one owner for their shared listener, including during shutdown.
    return _proxyOpening ??= () async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._playbackProxy.closure#1",
      );

      try {
        final proxy = await AudioProxy.start();
        if (_closed) {
          await proxy.close();
          throw const DownloadStopped();
        }
        _proxy = proxy;
        return proxy;
      } finally {
        _proxyOpening = null;
      }
    }();
  }

  Future<Uri> _mountCache(AudioCache cache, int request) async {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._mountCache',
    );
    if (Platform.isIOS) {
      final uri = await IosAudioStream.instance.mount(cache);
      if (_closed || request != _request) {
        await IosAudioStream.instance.unmount(uri);
        throw const DownloadStopped();
      }
      return uri;
    }
    final proxy = await _playbackProxy();
    if (_closed || request != _request) throw const DownloadStopped();
    return proxy.mount(cache);
  }

  Future<void> _unmountCache(AudioCache cache, Uri uri) async {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._unmountCache',
    );
    if (uri.scheme == IosAudioStream.scheme) {
      await IosAudioStream.instance.unmount(uri);
    } else {
      await _proxy?.unmount(cache);
    }
  }

  Future<PlaybackSource> _prepare(
    Track track,
    bool save,
    int request, {
    bool forceOfficial = false,
    String? existingTaskId,
    DownloadBatch? confirmedDownload,
    bool allowDownloadConfirmation = true,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._prepare",
    );

    final identity = libraryIdentity;
    final local = await _downloaded(track);
    if (_closed || request != _request) throw const DownloadStopped();
    if (local != null) return _local(local);
    final missingDownload = downloads.tasks.any((task) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._prepare.closure#1",
      );
      return task.track.id == track.id && task.state == DownloadState.completed;
    });
    if (identity != 'anonymous') {
      await accounts.waitForLiteClaim(identity);
      if (_closed || request != _request) throw const DownloadStopped();
    }
    final quality = (_settings['download'] as Map?)?['quality'] as String?;
    Future<ResolvedAudio> resolve(XmlyClient client) {
      AppLog.instance.trace(
        'lib/services/player_service.dart::PlayerService._prepare.resolve',
      );
      return client.resolve(track.id, quality: quality, preferCached: true);
    }

    var wallet = 'lite';
    XmlyClient? officialClient;
    ResolvedAudio audio;
    try {
      if (forceOfficial) {
        throw const XmlyException('insufficient_quota', '极速版听时已用完');
      }
      if (!missingDownload && (save || existingTaskId != null)) {
        return await _prepareDownload(
          track,
          request,
          existingTaskId: existingTaskId,
          confirmedDownload: confirmedDownload,
          allowDownloadConfirmation: allowDownloadConfirmation,
        );
      }
      audio = identity == 'anonymous'
          ? await resolve(anonymous)
          : await accounts.runWithAccount(identity, resolve);
      if (audio.requiresReward && identity != 'anonymous') {
        await ledger.queryQuota(identity);
        if ((ledger.availableSeconds(identity) ?? 0) <= 0) {
          throw const XmlyException('insufficient_quota', '极速版听时已用完');
        }
      }
    } on XmlyException catch (failure) {
      if (failure.code != 'insufficient_quota' || identity == 'anonymous')
        rethrow;
      officialClient = await accounts.ensureOfficialClient(identity);
      await officialLedger.synchronize(identity);
      audio = await accounts.runWithAccount(identity, (_) {
        AppLog.instance.trace(
          'lib/services/player_service.dart::PlayerService._prepare.closure#2',
        );
        return resolve(officialClient!);
      });
      wallet = 'official';
    }
    if (_closed || request != _request) throw const DownloadStopped();
    final expectedIdentity = wallet == 'official'
        ? officialClient!.identity
        : identity;
    if (audio.accountIdentity != expectedIdentity ||
        audio.track.id != track.id) {
      throw const XmlyException('identity_mismatch', '请使用原账号获取声音授权');
    }
    final reward = audio.requiresReward;
    final directory = p.join(
      storage.directory,
      'playback-cache',
      identity,
      track.number,
      const Uuid().v4(),
    );
    final cache = await AudioCache.open(
      directory: directory,
      audio: audio,
      refresh: (isActive) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._prepare.closure#3",
        );

        Future<ResolvedAudio> refresh(XmlyClient client) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._prepare.closure#3.refresh",
          );

          // Pause/resume can supersede the opening request while retaining this
          // source. The cache lifetime decides whether a refresh is still valid.
          if (!isActive() || _closed) {
            throw const DownloadStopped();
          }
          return client.resolve(
            track.id,
            force: true,
            quality: quality,
            isActive: isActive,
          );
        }

        return identity == 'anonymous'
            ? refresh(anonymous)
            : accounts.runWithAccount(identity, (client) {
                AppLog.instance.trace(
                  'lib/services/player_service.dart::PlayerService._prepare.closure#3.closure#1',
                );
                return refresh(wallet == 'official' ? officialClient! : client);
              });
      },
    );
    try {
      final uri = await _mountCache(cache, request);
      return PlaybackSource(
        uri: uri,
        identity: identity,
        kind: 'online',
        requiresReward: reward,
        wallet: wallet,
        cache: cache,
        release: () async {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._prepare.closure#4",
          );

          await _unmountCache(cache, uri);
          await cache.close();
          final folder = Directory(directory);
          if (await folder.exists()) await folder.delete(recursive: true);
        },
      );
    } catch (failure, stack) {
      try {
        await cache.close();
      } catch (closeFailure, closeStack) {
        _recordFailure(closeFailure, closeStack);
      }
      Error.throwWithStackTrace(failure, stack);
    }
  }

  DownloadTask? _downloadTask(Track track) {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._downloadTask',
    );
    return downloads.tasks.where((item) {
      AppLog.instance.trace(
        'lib/services/player_service.dart::PlayerService._downloadTask.closure#1',
      );
      return item.accountIdentity == libraryIdentity &&
          item.track.id == track.id &&
          item.deduplicates;
    }).firstOrNull;
  }

  Future<DownloadBatch> _confirmDownload(Track track, int request) async {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._confirmDownload',
    );
    if (_closed ||
        request != _request ||
        !effectiveSettings.listenAndDownload) {
      throw const DownloadStopped();
    }
    final prepare = prepareDownload;
    final confirm = confirmDownload;
    if (prepare == null || confirm == null) {
      throw const XmlyException('confirmation_required', '请先确认边听边下');
    }
    _downloadConfirmationRequest = request;
    try {
      final batch = await prepare([
        track,
      ], accountIdentity: _queueAccountIdentities[track.id]);
      if (_closed ||
          request != _request ||
          !effectiveSettings.listenAndDownload) {
        throw const DownloadStopped();
      }
      final confirmed = await confirm(batch);
      // A late dialog result cannot authorize work for a superseded request.
      if (_closed ||
          request != _request ||
          !effectiveSettings.listenAndDownload) {
        throw const DownloadStopped();
      }
      if (!confirmed) {
        if (_source == null) {
          status = '已取消边听边下';
          _sourceWarning = null;
        }
        throw const _DownloadDeclined();
      }
      return batch;
    } finally {
      if (_downloadConfirmationRequest == request) {
        _downloadConfirmationRequest = null;
      }
    }
  }

  Future<PlaybackSource> _prepareDownload(
    Track track,
    int request, {
    String? existingTaskId,
    DownloadBatch? confirmedDownload,
    bool allowDownloadConfirmation = true,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._prepareDownload",
    );

    if (_closed || request != _request) throw const DownloadStopped();

    String? retained;
    try {
      var task = existingTaskId != null
          ? downloads.task(existingTaskId)
          : _downloadTask(track);
      if (task == null) {
        // Settings already confirmed while the original source was intact.
        // If its reusable download disappeared, require a fresh user action
        // rather than showing a second dialog after stopping that source.
        if (confirmedDownload == null && !allowDownloadConfirmation) {
          throw const XmlyException(
            'confirmation_required',
            '下载任务已变化，请重新开启边听边下',
          );
        }
        final batch =
            confirmedDownload ?? await _confirmDownload(track, request);
        if (_closed ||
            request != _request ||
            !effectiveSettings.listenAndDownload) {
          throw const DownloadStopped();
        }
        _sourceWarning = '边听边下按整集预扣听时，已产生的在线听时不会抵扣';
        _notify();
        await downloads.enqueue(
          batch,
          confirmed: true,
          beforeStart: (items) async {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService._prepareDownload.closure#1",
            );

            if (_closed ||
                request != _request ||
                !effectiveSettings.listenAndDownload) {
              throw const DownloadStopped();
            }
            final selected = items.where((item) {
              AppLog.instance.trace(
                "lib/services/player_service.dart::PlayerService._prepareDownload.closure#1.closure#1",
              );
              return item.track.id == track.id;
            }).firstOrNull;
            if (selected != null) {
              retained = selected.id;
              pipeline.retainTask(selected.id);
            }
          },
        );
        if (_closed || request != _request) throw const DownloadStopped();
        // Preview polling may select a different account for this track.
        final selectedIdentity =
            batch.items
                .where((item) {
                  AppLog.instance.trace(
                    "lib/services/player_service.dart::PlayerService._prepareDownload.closure#2",
                  );
                  return item.track.id == track.id;
                })
                .firstOrNull
                ?.accountIdentity ??
            batch.accountIdentity;
        task = retained != null
            ? downloads.task(retained!)
            : downloads.tasks.where((item) {
                AppLog.instance.trace(
                  "lib/services/player_service.dart::PlayerService._prepareDownload.closure#3",
                );
                return item.accountIdentity == selectedIdentity &&
                    item.track.id == track.id &&
                    item.deduplicates;
              }).firstOrNull;
      }
      if (task == null) throw const XmlyException('task_missing', '没有可用的下载任务');
      if (retained == null) {
        retained = task.id;
        pipeline.retainTask(task.id);
      }
      if (task.state == DownloadState.completed) {
        final source = await _local(task);
        await pipeline.releaseTask(retained!);
        retained = null;
        return source;
      }
      downloads.prioritize(task.id);
      if (!task.active) {
        await downloads.resume(
          task.id,
          isActive: () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService._prepareDownload.closure#4",
            );
            return !_closed && request == _request;
          },
        );
      }
      AudioCache? cache;
      while ((cache = pipeline.taskCache(task.id)) == null) {
        if (request != _request || _closed) throw const DownloadStopped();
        final latest = downloads.task(task.id);
        if (latest.state == DownloadState.completed) {
          final source = await _local(latest);
          await pipeline.releaseTask(retained!);
          retained = null;
          return source;
        }
        if (!latest.active)
          throw const XmlyException('download_stopped', '下载尚未就绪，请检查任务');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      final mounted = cache!;
      final uri = await _mountCache(mounted, request);
      final leased = retained!;
      final source = PlaybackSource(
        uri: uri,
        // The task may have rotated accounts while this request awaited a cache.
        identity: mounted.accountIdentity,
        kind: 'prepaid',
        taskId: task.id,
        cache: mounted,
        release: () async {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._prepareDownload.closure#5",
          );

          await _unmountCache(mounted, uri);
          await pipeline.releaseTask(leased);
        },
      );
      retained = null;
      return source;
    } finally {
      if (retained != null) await pipeline.releaseTask(retained!);
    }
  }

  Future<void> playLocal(String taskId) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playLocal",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playLocal.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('playLocal', {'taskId': taskId});
      }
      final task = downloads.task(taskId);
      final request = _newRequest();
      // Check before replacing the user's queue.
      await _admission(request, () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playLocal.closure#1.closure#1",
        );
        return _local(task);
      });
      ++generation;
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playLocal.closure#1.closure#2",
        );

        if (request != _request) return;
        await _stopSource(localTarget: task.track);
        await _saveQueue([task.track], 0, '', accountIdentities: const {});
        _queue = [task.track];
        cursor = 0;
        sourceAlbumId = '';
        await _openCurrent(request, localTaskId: taskId);
      });
    });
  }

  Future<void> pause() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.pause",
    );

    if (AppLog.instance.level == AppLogLevel.debug) _command('pause');
    _newRequest();
    _manualPaused = true;
    return _run(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.pause.closure#1",
      );
      return _commands.synchronized(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.pause.closure#1.closure#1",
        );
        return _pause();
      });
    });
  }

  Future<void> _pause({bool sleep = false}) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._pause",
    );

    await _driver.pause();
    _setPlaying(false);
    await _playbackLedger.observe(
      playing: false,
      buffering: buffering,
      speed: rate,
    );
    await _saveProgress(terminal: true);
    final task = currentTaskId;
    final download = _settings['download'] as Map? ?? const {};
    if (task != null &&
        (sleep
            ? download['continueDownloadAfterSleep'] != true
            : download['pauseDownloadWithPlayback'] == true))
      await downloads.pause(task);
    _notify();
  }

  Future<void> resume() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.resume",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.resume.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('resume');
      final request = _newRequest(keepStartPosition: true);
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.resume.closure#1.closure#1",
        );

        if (request != _request) return;
        if (error != null && _source != null && !_atEnd) {
          await _openCurrent(
            request,
            resumePosition: position,
            manualReplay: _manualChapterPosition,
          );
          return;
        }
        if (_source == null || _atEnd) {
          final selectedPosition = _atEnd ? _endSeekPosition : null;
          await _openCurrent(
            request,
            // Completed chapters restart instead of restoring their end marker.
            resumePosition: _atEnd ? selectedPosition ?? 0 : null,
            manualReplay: selectedPosition != null,
          );
          return;
        }
        if (sourceKind != 'local' &&
            (_playbackLedger.needsRestart ||
                _source!.taskId != null ||
                await _admission(request, () {
                      AppLog.instance.trace(
                        "lib/services/player_service.dart::PlayerService.resume.closure#1.closure#1.closure#1",
                      );
                      return _downloaded(current!);
                    }) !=
                    null)) {
          final saved = position;
          await _openCurrent(
            request,
            resumePosition: saved,
            manualReplay: _manualChapterPosition,
          );
          return;
        }
        _official.start('player', current!, playbackIdentity);
        _sleepStopped = false;
        _manualPaused = false;
        await _driver.play();
        ++_playbackRecoveryRevision;
        error = null;
        _notify();
      });
    });
  }

  Future<void> seek(double seconds, {int? expectedEpoch}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.seek",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('seek', {'seconds': seconds, 'expectedEpoch': expectedEpoch});
    }
    return _seekTo(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.seek.closure#1",
      );
      return seconds;
    }, expectedEpoch: expectedEpoch);
  }

  Future<void> _seekTo(double Function() target, {int? expectedEpoch}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._seekTo",
    );

    if (expectedEpoch != null && expectedEpoch != _epoch) return Future.value();
    final request = _request, trackId = current?.id;
    ++_advanceIntent;
    return _run(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._seekTo.closure#1",
      );
      return _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._seekTo.closure#1.closure#1",
        );

        if (expectedEpoch != null && expectedEpoch != _epoch) return;
        if (request != _request || trackId != current?.id) return;
        final seconds = target();
        if (!seconds.isFinite || seconds < 0) throw ArgumentError('播放位置无效');
        if (_source == null) {
          final track = current;
          if (track == null) return;
          // A future start is a UI intent, never a listening observation.
          duration = track.duration;
          position = seconds
              .clamp(0, duration > 0 ? duration : double.infinity)
              .toDouble();
          _startSeekPosition = position;
          ++_seekRevision;
          _notify();
          return;
        }
        _manualChapterPosition = true;
        position = policy.manualSeek(seconds);
        if (_pendingDurationPosition != null) {
          _pendingDurationPosition = position;
          _pendingResumeMode = PlaybackResumeMode.saved;
        }
        await _driver.seek(position);
        if (_atEnd) {
          // Reopen a completed device at the user's selection on resume.
          // A new source epoch also rearms the chapter completion policy.
          _endSeekPosition = duration <= 0 || position < duration
              ? position
              : null;
        }
        ++_seekRevision;
        _cloudResumeEpoch = null;
        // Seeking itself is never an actual listening observation or history POST.
        _notify();
      });
    });
  }

  Future<void> seekBackward() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.seekBackward",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('seekBackward', {
        'position': position,
        'seconds': effectiveSettings.seekBackwardSeconds,
      });
    }
    return _seekTo(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.seekBackward.closure#1",
      );
      return (position - effectiveSettings.seekBackwardSeconds)
          .clamp(0, double.infinity)
          .toDouble();
    });
  }

  Future<void> seekForward() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.seekForward",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('seekForward', {
        'position': position,
        'seconds': effectiveSettings.seekForwardSeconds,
      });
    }
    return _seekTo(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.seekForward.closure#1",
      );
      return position + effectiveSettings.seekForwardSeconds;
    });
  }

  void _prefetchNext(AudioSnapshot snapshot) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._prefetchNext",
    );

    final source = _source;
    if (source == null ||
        _atEnd ||
        _sleepStopping ||
        !snapshot.playing ||
        snapshot.buffering ||
        snapshot.duration <= 0 ||
        snapshot.position / snapshot.duration <= 0.8 ||
        cursor < 0 ||
        !effectiveSettings.autoNext ||
        const {'single', 'shuffle'}.contains(effectiveSettings.loopMode) ||
        policy.sleepWaitingForEnd ||
        policy.sleepRequest?.mode == SleepMode.endOfTrack ||
        _prefetchFlight != null ||
        accounts.admissionPaused ||
        (_prefetchEpoch == _epoch && _prefetchGeneration == generation))
      return;
    final epoch = _epoch, expectedGeneration = generation, request = _request;
    final advanceIntent = _advanceIntent, mode = effectiveSettings.loopMode;
    final quality = (_settings['download'] as Map?)?['quality'] as String?;
    _prefetchEpoch = epoch;
    _prefetchGeneration = expectedGeneration;
    bool active() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._prefetchNext.active",
      );
      return !_closed &&
          !_atEnd &&
          !_sleepStopping &&
          playing &&
          request == _request &&
          epoch == _epoch &&
          advanceIntent == _advanceIntent &&
          expectedGeneration == generation &&
          effectiveSettings.loopMode == mode &&
          identical(_source, source) &&
          !accounts.admissionPaused;
    }

    final flight = () async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._prefetchNext.closure#1",
      );

      try {
        if (cursor + 1 >= _queue.length &&
            queueSource == 'album' &&
            sourceAlbumId == current?.albumId &&
            ((_tailFlight != null &&
                    _tailGeneration == generation &&
                    _tailRequest == request) ||
                _checkedEpochs.add(epoch))) {
          await refreshAlbumTail(sourceAlbumId, speculative: true);
        }
        if (!active() || cursor + 1 >= _queue.length) return;
        final next = _queue[cursor + 1];
        if (await _downloaded(next) != null || !active()) return;
        Future<void> resolve(XmlyClient client) async {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._prefetchNext.closure#1.resolve",
          );

          if (active())
            await client.resolve(next.id, quality: quality, preferCached: true);
        }

        final identity = libraryIdentity;
        if (identity == 'anonymous') {
          await resolve(anonymous);
        } else {
          await accounts.runWithAccount(identity, resolve);
        }
      } catch (_) {
        // A speculative page or authorization failure never pauses this chapter.
      }
    }();
    _prefetchFlight = flight;
    unawaited(
      flight.whenComplete(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._prefetchNext.closure#2",
        );

        if (identical(_prefetchFlight, flight)) _prefetchFlight = null;
      }),
    );
  }

  int? _reserveRecovery(Object? failure) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._reserveRecovery",
    );
    if (_source?.kind == 'local' || _manualPaused || _sleepStopping || _atEnd) {
      return null;
    }
    final recoverable = failure is XmlyException
        ? const {
            'audio_decode_failed',
            'cache_source_changed',
            'cache_range',
            'cache_closed',
            'network',
            'network_error',
            'media_unauthorized',
          }.contains(failure.code)
        : isAudioNetworkFailure(failure);
    if (!recoverable) return null;
    final now = _clock(), cutoff = now.subtract(const Duration(seconds: 120));
    _recoveryTimes.removeWhere((time) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._reserveRecovery.closure#1",
      );
      return time.isBefore(cutoff);
    });
    if (_recoveryTimes.length >= 3) return null;
    _recoveryTimes.add(now);
    return _recoveryTimes.length;
  }

  Future<void> _recoverPlayback(int attempt, Object failure) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._recoverPlayback",
    );
    final request = _newRequest(keepStartPosition: true);
    final epoch = _epoch, resume = position;
    buffering = true;
    error = null;
    _playbackLedger.recordPlaybackState(
      playing: false,
      buffering: true,
      speed: rate,
    );
    AppLog.instance.write(
      AppLogLevel.info,
      'player',
      'Playback recovering',
      data: {
        'trackId': current?.id,
        'epoch': epoch,
        'attempt': attempt,
        'position': resume,
        'code': failure is XmlyException
            ? failure.code
            : failure.runtimeType.toString(),
      },
    );
    await _playbackLedger.observe(
      playing: false,
      buffering: true,
      speed: rate,
      stateAlreadyRecorded: true,
    );
    _notify();
    _background(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._recoverPlayback.closure#1",
      );
      final delay = Duration(seconds: const [1, 3, 8][attempt - 1]);
      await Future<void>.delayed(delay);
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._recoverPlayback.closure#1.closure#1",
        );
        if (_closed || request != _request || epoch != _epoch || _manualPaused) {
          return;
        }
        await _openCurrent(
          request,
          resumePosition: position,
          manualReplay: _manualChapterPosition,
        );
      });
    });
  }

  Future<void> _observe(
    AudioSnapshot snapshot, {
    required int request,
    required int seekRevision,
    required int advanceIntent,
    bool stateAlreadyRecorded = false,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._observe",
    );

    if (_closed || _source == null || snapshot.epoch != _epoch) return;
    if (snapshot.error != null) {
      final failure = snapshot.failure;
      final attempt = request == _request ? _reserveRecovery(failure) : null;
      if (attempt != null) {
        await _recoverPlayback(attempt, failure!);
        return;
      }
      if (!isAudioNetworkFailure(failure)) AppLog.instance.requestUploadPrompt();
      if (failure != null) {
        Error.throwWithStackTrace(
          failure,
          snapshot.stackTrace ?? StackTrace.current,
        );
      }
      throw const XmlyException('audio_device', '音频播放失败');
    }
    // Billing captured the event at arrival; stale pre-seek positions must not
    // become fresh local/cloud progress when the command queue catches up.
    if (seekRevision != _seekRevision || advanceIntent != _advanceIntent)
      return;
    if (!snapshot.position.isFinite ||
        snapshot.position < 0 ||
        !snapshot.duration.isFinite ||
        snapshot.duration < 0)
      return;
    _setPlaying(snapshot.playing);
    buffering = snapshot.buffering;
    position = snapshot.position;
    if ((playing && !buffering) ||
        (_actual && snapshot.position != _observedPosition)) {
      _observedAt = _clock().millisecondsSinceEpoch;
    }
    _observedPosition = snapshot.position;
    if (snapshot.duration > 0) duration = snapshot.duration;
    final pendingPosition = _pendingDurationPosition;
    if (pendingPosition != null && duration > 0) {
      _pendingDurationPosition = null;
      final mode = _pendingResumeMode;
      // A history selection opens at zero until the duration can distinguish
      // a completed episode from a partial listen. Keep elapsed playback.
      final openedAt =
          mode == PlaybackResumeMode.history ? 0.0 : pendingPosition;
      final resume = position < openedAt ? openedAt : position;
      final initial = policy.start(
        duration: duration,
        resumePosition:
            mode == PlaybackResumeMode.saved ? resume : pendingPosition,
        settings: effectiveSettings,
        manualReplay: _manualChapterPosition,
        resumeMode: mode,
      );
      position =
          mode != PlaybackResumeMode.saved &&
              initial >= openedAt &&
              initial < resume
          ? resume
          : initial;
      if (position != resume) {
        await _driver.seek(position);
        ++_seekRevision;
        _actual = false;
        _observedAt = 0;
        _notify();
        return;
      }
    }
    if (playing && !buffering) _actual = true;
    await _playbackLedger.observe(
      playing: playing,
      buffering: buffering,
      speed: rate,
      stateAlreadyRecorded: stateAlreadyRecorded,
    );
    if (await _switchWalletIfNeeded()) return;
    if (_actual && _cloudResumeEpoch != _epoch)
      await _official.observe(
        'player',
        _observedPosition,
        actual: playing && !buffering,
      );
    final sleep = policy.pollSleep();
    if (sleep != null) {
      await _sleep(sleep);
      return;
    }
    if (seekRevision != _seekRevision || advanceIntent != _advanceIntent) {
      _notify();
      return;
    }
    // Opening/seeking can emit a paused position before the first real play.
    // Such a snapshot must not consume this chapter's completion event.
    final finished = policy.observe(
      position,
      duration: duration,
      completed: snapshot.completed,
      allowCompletion:
          _actual &&
          !_manualPaused &&
          !_sleepStopping &&
          (snapshot.playing || snapshot.completed),
    );
    if (finished && !_atEnd)
      await _finish();
    else
      _prefetchNext(snapshot);
    _notify();
  }

  /// Polls sleep deadlines and persists actual listening progress.
  Future<void> tick() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.tick",
    );

    if (_closed) return;
    // Authorization can be waiting inside _commands. Expiry must cancel that
    // admission now, so it cannot start audio before the queued sleep action.
    final expired = policy.pollSleep();
    if (expired != null) {
      final revision = _sleepRevision;
      _newRequest();
      _pendingSleepRevision = revision;
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.tick.closure#1",
        );

        if (_closed || revision != _sleepRevision) return;
        _pendingSleepRevision = null;
        await _sleep(expired, invalidateRequest: false);
      });
      return;
    }
    await _commands.synchronized(_tick);
  }

  Future<void> _tick() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._tick",
    );

    if (_closed) return;
    final oldStatus = status, oldError = error;
    final sleep = policy.pollSleep();
    if (sleep != null) {
      await _sleep(sleep);
      return;
    }
    if (_source != null) {
      if (!_source!.supportsRanges) status = '此音频暂不支持快速跳转，跳转时可能需要等待';
      await _playbackLedger.sampleCurrentState();
      if (await _switchWalletIfNeeded()) return;
      if (_actual && _clock().millisecondsSinceEpoch - _savedAt >= 5000) {
        await _saveProgress();
      }
    }
    if (playing ||
        buffering ||
        policy.sleepRequest != null ||
        status != oldStatus ||
        error != oldError) {
      _notify();
    }
  }

  Future<bool> _switchWalletIfNeeded() async {
    AppLog.instance.trace(
      'lib/services/player_service.dart::PlayerService._switchWalletIfNeeded',
    );
    final source = _source;
    if (source == null ||
        source.kind != 'online' ||
        !source.requiresReward ||
        !playing ||
        _manualPaused ||
        _atEnd ||
        (duration > 0 && position >= duration))
      return false;
    final activeLedger = _playbackLedger;
    final available = activeLedger.availableSeconds(source.identity);
    if (available == null || available > 0) return false;
    if (source.wallet == 'lite')
      await accounts.waitForLiteClaim(source.identity);
    await activeLedger.queryQuota(source.identity);
    if ((activeLedger.availableSeconds(source.identity) ?? 0) > 0) return false;
    final resume = position;
    await _openCurrent(
      _newRequest(),
      resumePosition: resume,
      manualReplay: true,
      forceOfficial: source.wallet == 'lite',
    );
    return true;
  }

  Future<void> _endAutomaticAdvance(String? work) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._endAutomaticAdvance",
    );
    try {
      await _driver.endTransition();
    } finally {
      if (work != null) await IosPlatform.endWork(work);
    }
  }

  Future<void> _finish() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._finish",
    );

    _completedTrackId = current?.id;
    // Completion owns advancement even when its page was prefetched before a seek.
    final intent = _advanceIntent;
    _endAdvanceIntent = intent;
    _endSeekPosition = null;
    final sleep = policy.onChapterEnd();
    if (sleep != null) {
      await _sleep(sleep);
      return;
    }
    final work = Platform.isIOS ? await IosPlatform.beginWork() : null;
    if (Platform.isIOS) _driver.beginTransition();
    var delegated = false;
    try {
      await _pause();
      if (_manualPaused || _sleepStopping || intent != _advanceIntent) return;
      if (effectiveSettings.loopMode == 'single') {
        await _openCurrent(_newRequest(), resumePosition: 0);
        return;
      }
      final mode = effectiveSettings.loopMode;
      if (effectiveSettings.autoNext && (mode == 'shuffle' || mode == 'all')) {
        final epoch = _epoch;
        delegated = true;
        _background(() async {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._finish.closure#1",
          );
          try {
            await _advanceOrder(
              automatic: true,
              expectedEpoch: epoch,
              expectedIntent: intent,
            );
          } finally {
            await _endAutomaticAdvance(work);
          }
        });
        return;
      }
      if (queueSource == 'album' &&
          cursor == _queue.length - 1 &&
          sourceAlbumId.isNotEmpty &&
          current?.albumId == sourceAlbumId) {
        final pending =
            _tailFlight != null &&
            _tailGeneration == generation &&
            _tailRequest == _request;
        if (pending || _checkedEpochs.add(_epoch)) {
          // _finish owns _commands; the tail takes that lock only to commit.
          final epoch = _epoch, request = _request;
          final expectedGeneration = generation, album = sourceAlbumId;
          delegated = true;
          unawaited(() async {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService._finish.closure#2",
            );
            try {
              await refreshAlbumTail(album);
            } catch (_) {
              // A still-running speculative failure gets one completion attempt.
              if (!pending ||
                  _closed ||
                  !_atEnd ||
                  _manualPaused ||
                  _sleepStopping ||
                  epoch != _epoch ||
                  request != _request ||
                  intent != _advanceIntent ||
                  expectedGeneration != generation ||
                  album != sourceAlbumId ||
                  _checkedEpochs.contains(epoch))
                return;
              try {
                await refreshAlbumTail(album);
              } catch (_) {
                // The final failure remains visible for an explicit retry.
              }
            } finally {
              await _endAutomaticAdvance(work);
            }
          }());
        }
        return;
      }
      if (effectiveSettings.autoNext && cursor + 1 < _queue.length) {
        await _select(cursor + 1, _newRequest());
      }
    } finally {
      if (!delegated) await _endAutomaticAdvance(work);
    }
  }

  Future<void> refreshAlbumTail(String albumId, {bool speculative = false}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.refreshAlbumTail",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('refreshAlbumTail', {
        'albumId': albumId,
        'speculative': speculative,
      });
    }
    final album = xmlyIdentifier(albumId),
        expectedGeneration = generation,
        request = _request;
    if (queueSource != 'album' || sourceAlbumId != album || _queue.isEmpty)
      return Future.value();
    if (_tailFlight != null &&
        _tailGeneration == expectedGeneration &&
        _tailRequest == request) {
      return _tailFlight!;
    }
    final endEpoch = _epoch, advanceIntent = _advanceIntent;
    final client = currentClient, snapshot = _queue;
    final savedPage = albumPage, savedTotal = albumTotal;
    final savedSize = albumPageSize;
    if (current?.id == snapshot.last.id) _checkedEpochs.add(endEpoch);
    bool active() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.refreshAlbumTail.active",
      );
      return !_closed &&
          generation == expectedGeneration &&
          request == _request &&
          queueSource == 'album' &&
          sourceAlbumId == album &&
          !accounts.admissionPaused &&
          identical(client, currentClient);
    }

    _tailGeneration = expectedGeneration;
    _tailRequest = request;
    var committed = false;
    final flight = AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1",
      );

      try {
        if (!active()) return;
        final last = snapshot.last;
        final officialPosition = last.officialPosition;
        final candidate = officialPosition ?? xmlyPositive(last.orderNo);
        if (candidate == null) {
          throw const XmlyException('invalid_album', '队列缺少专辑页码，请从专辑页重新选择声音');
        }
        void validateBoundary(int position) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.validateBoundary",
          );

          if ((savedPage != null &&
                  (savedSize == null || position > savedPage * savedSize)) ||
              snapshot.any((track) {
                AppLog.instance.trace(
                  "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.validateBoundary.closure#1",
                );
                return (track.officialPosition ?? 0) > position;
              })) {
            throw const XmlyException(
              'catalogue_changed',
              '队列顺序已变化，请从专辑页重新选择声音',
            );
          }
        }

        // A persisted 50-row page number is never a 200-row page number.
        if (officialPosition != null) validateBoundary(officialPosition);
        var loadedPage = (candidate - 1) ~/ xmlyAlbumPageSize + 1;
        final withinPage = (candidate - 1) % xmlyAlbumPageSize + 1;
        var total = savedTotal ?? 0;
        final known = snapshot.map((track) {
              AppLog.instance.trace(
                "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.closure#1",
              );
              return track.id;
            }).toSet(),
            added = <Track>[];
        var previousOrder = xmlyPositive(last.orderNo);
        var previousPosition = candidate;
        void append(AlbumPage result, {required bool samePage}) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.append",
          );

          var start = 0;
          if (samePage) {
            final anchor = result.tracks.indexWhere((track) {
              AppLog.instance.trace(
                "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.append.closure#1",
              );
              return track.id == last.id;
            });
            if (anchor < 0 ||
                (officialPosition != null &&
                    result.tracks[anchor].officialPosition !=
                        officialPosition)) {
              throw const XmlyException('catalogue_changed', '专辑末页发生变化，请刷新后重试');
            }
            previousPosition = result.tracks[anchor].officialPosition!;
            validateBoundary(previousPosition);
            final retained = snapshot.length < anchor + 1
                ? snapshot.length
                : anchor + 1;
            for (var index = 0; index < retained; index++) {
              final old = snapshot[snapshot.length - retained + index];
              final fresh = result.tracks[anchor + 1 - retained + index];
              if (old.id != fresh.id ||
                  (old.officialPosition != null &&
                      old.officialPosition != fresh.officialPosition)) {
                throw const XmlyException(
                  'catalogue_changed',
                  '专辑末页发生变化，请刷新后重试',
                );
              }
            }
            start = anchor + 1;
          }
          if (result.total < previousPosition) {
            throw const XmlyException('catalogue_changed', '专辑总集数已变化，请刷新重试');
          }
          for (final track in result.tracks.skip(start)) {
            final order = xmlyPositive(track.orderNo);
            if (!known.add(track.id) ||
                track.officialPosition! <= previousPosition ||
                (previousOrder != null &&
                    order != null &&
                    order <= previousOrder!)) {
              throw const XmlyException('duplicate_page', '专辑分页重复或倒退，请刷新后重试');
            }
            added.add(track);
            previousOrder = order ?? previousOrder;
            previousPosition = track.officialPosition!;
          }
          loadedPage = result.page;
          total = result.total;
        }

        // A queue may start mid-album; its length is not a catalogue position.
        // Without an official position, orderNo selects only a candidate page.
        final samePage =
            officialPosition == null ||
            withinPage < xmlyAlbumPageSize ||
            candidate >= total ||
            loadedPage == xmlyMaxPage;
        final page = samePage ? loadedPage : loadedPage + 1;
        final result = await _admission(request, () {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.closure#2",
          );
          return _albumPage(client, album, page);
        });
        if (!active()) return;
        append(result, samePage: samePage);
        while (loadedPage * xmlyAlbumPageSize < total &&
            (added.isEmpty || samePage && loadedPage == page)) {
          final nextPage = loadedPage + 1;
          final following = await _admission(request, () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.closure#3",
            );
            return _albumPage(client, album, nextPage);
          });
          if (!active()) return;
          if (following.total != total) {
            throw const XmlyException('catalogue_changed', '专辑总集数已变化，请刷新重试');
          }
          append(following, samePage: false);
        }
        await _commands.synchronized(() async {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.closure#4",
          );

          if (!active()) return;
          final drop = (snapshot.length + added.length - xmlyMaxQueueTracks)
              .clamp(0, snapshot.length);
          if (drop > cursor) {
            throw const XmlyException('queue_full', '队列已满，请播放到列表末尾后再加载');
          }
          final next = added.isEmpty
              ? snapshot
              : [...snapshot.skip(drop), ...added];
          if (added.isNotEmpty ||
              savedPage != loadedPage ||
              savedTotal != total ||
              savedSize != xmlyAlbumPageSize) {
            await _saveQueue(
              next,
              cursor - drop,
              album,
              page: loadedPage,
              total: total,
            );
          }
          _queue = next;
          cursor -= drop;
          committed = true;
          if (!speculative) error = null;
          status = added.isEmpty ? '已听到最新一集' : '已更新 ${added.length} 集';
          _notify();
          if (_atEnd &&
              active() &&
              _epoch == endEpoch &&
              _endAdvanceIntent == _advanceIntent &&
              current?.id == last.id &&
              cursor + 1 < _queue.length &&
              !_sleepStopping &&
              !_manualPaused &&
              effectiveSettings.autoNext &&
              effectiveSettings.loopMode == 'off') {
            final sleep = policy.onChapterEnd() ?? policy.pollSleep();
            if (sleep != null) {
              await _sleep(sleep);
              return;
            }
            await _run(() {
              AppLog.instance.trace(
                "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#1.closure#4.closure#1",
              );
              return _select(cursor + 1, _newRequest());
            });
          }
        });
      } catch (failure, stack) {
        if (_epoch == endEpoch &&
            _tailGeneration == expectedGeneration &&
            _tailRequest == request)
          _checkedEpochs.remove(endEpoch);
        if (failure is DownloadStopped || !active()) return;
        if (speculative &&
            (!_atEnd ||
                _manualPaused ||
                _sleepStopping ||
                endEpoch != _epoch ||
                advanceIntent != _advanceIntent))
          rethrow;
        _recordFailure(failure, stack);
        error = _message(failure);
        status = '检查更新失败，请重试';
        _notify();
        rethrow;
      } finally {
        // Cancellation can return normally after a page or while awaiting the
        // commit lock. Do not consume this epoch's later completion check.
        if (!committed &&
            _epoch == endEpoch &&
            _tailGeneration == expectedGeneration &&
            _tailRequest == request)
          _checkedEpochs.remove(endEpoch);
      }
    });
    _tailFlight = flight;
    unawaited(
      flight.then(
        (_) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#2",
          );

          if (identical(_tailFlight, flight)) _tailFlight = null;
        },
        onError: (Object _, StackTrace __) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.refreshAlbumTail.closure#3",
          );

          if (identical(_tailFlight, flight)) _tailFlight = null;
        },
      ),
    );
    return flight;
  }

  void setSleep(SleepRequest request) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.setSleep",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('setSleep', {
        'mode': request.mode.name,
        'minutes': request.minutes,
        'action': request.action.name,
      });
    }
    ++_sleepRevision;
    _pendingSleepRevision = null;
    policy.armSleep(request);
    _notify();
  }

  void cancelSleep() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.cancelSleep",
    );

    if (AppLog.instance.level == AppLogLevel.debug) _command('cancelSleep');
    ++_sleepRevision;
    _pendingSleepRevision = null;
    policy.cancelSleep();
    _notify();
  }

  Future<void> _sleep(
    SleepAction action, {
    bool invalidateRequest = true,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._sleep",
    );

    final revision = _sleepRevision;
    if (invalidateRequest) _newRequest();
    _sleepStopped = true;
    await _pause(sleep: true);
    // Cancellation or replacement revokes an expiry still saving its pause.
    if (revision != _sleepRevision) return;
    status = '定时已结束';
    _notify();
    if (action == SleepAction.exit) {
      // Called outside the command lock: normal application close quiesces us.
      final exit = exitApplication;
      if (exit == null) throw StateError('未配置应用退出处理');
      scheduleMicrotask(() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._sleep.closure#1",
        );
        if (revision == _sleepRevision) _background(exit);
      });
    }
  }

  Future<void> _saveProgress({bool terminal = false, bool sync = true}) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._saveProgress",
    );

    final track = current;
    if (track == null || _source == null || !_actual) return;
    final actualPosition = _observedPosition;
    final identity = playbackIdentity;
    final observedAt = _observedAt;
    final previous = _localProgress(track);
    if (actualPosition.isFinite &&
        actualPosition >= 0 &&
        actualPosition <= 2147483647 &&
        (previous?.position != actualPosition ||
            previous?.updatedAt != observedAt)) {
      await storage.transaction((state) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._saveProgress.closure#1",
        );

        final library = (state['library'] as Map).putIfAbsent(identity, () {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._saveProgress.closure#1.closure#1",
          );
          return <String, dynamic>{};
        }) as Map;
        final existing = library['playbackProgress'];
        final progress = existing is Map
            ? Map<String, dynamic>.from(existing)
            : <String, dynamic>{};
        // Keep recent positions bounded; replacing an entry moves it to the end.
        progress.remove(track.id);
        progress[track.id] = {
          'position': actualPosition,
          'updatedAt': observedAt,
        };
        while (progress.length > 5000) {
          progress.remove(progress.keys.first);
        }
        library['playbackProgress'] = progress;
      });
    }
    _savedAt = _clock().millisecondsSinceEpoch;
    if (sync && _cloudResumeEpoch != _epoch)
      await _official.observe('player', actualPosition, terminal: terminal);
  }

  Future<void> retryHistory() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.retryHistory",
    );

    try {
      await _official.flush(retry: true);
    } finally {
      _notify();
    }
  }

  Future<void> setMasterVolume(double value) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.setMasterVolume",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('setMasterVolume', {'volume': value});
    }
    return _updateMasterVolume(value: value, muted: false);
  }

  Future<void> setMasterMuted(bool value) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.setMasterMuted",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('setMasterMuted', {'muted': value});
    }
    return _updateMasterVolume(muted: value);
  }

  Future<void> _updateMasterVolume({double? value, required bool muted}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._updateMasterVolume",
    );
    return _commands.synchronized(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._updateMasterVolume.closure#1",
      );

      if (_closed) throw StateError('播放器已关闭');
      if (value != null && (!value.isFinite || value < 0 || value > 100)) {
        throw const FormatException('主音量必须在 0–100 之间');
      }
      await storage.transaction((state) {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._updateMasterVolume.closure#1.closure#1",
        );

        final settings = state['settings'] as Map;
        final playback = settings.putIfAbsent('playback', () {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService._updateMasterVolume.closure#1.closure#1.closure#1",
          );
          return <String, dynamic>{};
        }) as Map;
        if (value != null) playback['masterVolume'] = value;
        playback['masterMuted'] = muted;
      });
      final settings = effectiveSettings;
      policy.updateSettings(settings);
      final nextVolume = settings.outputVolume;
      await _driver.setVolume(nextVolume);
      volume = nextVolume;
      _notify();
    });
  }

  /// Returns false only when the current source-change confirmation is declined.
  Future<bool> applySettings({bool updateSource = true}) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.applySettings",
    );
    // A later setting must release the command lock held by an older dialog.
    if (updateSource && _downloadConfirmationRequest == _request) {
      _newRequest(keepStartPosition: true);
    }
    final request = _request;
    var accepted = true;
    await _run(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.applySettings.closure#1",
      );
      return _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.applySettings.closure#1.closure#1",
        );

        final settings = effectiveSettings;
        final switchSource =
            updateSource &&
            _source != null &&
            settings.listenAndDownload &&
            sourceKind == 'online';
        DownloadBatch? confirmedDownload;
        if (switchSource) {
          final track = current!;
          final local = await _admission(request, () {
            AppLog.instance.trace(
              'lib/services/player_service.dart::PlayerService.applySettings.closure#1.closure#1.closure#1',
            );
            return _downloaded(track);
          });
          final missingDownload = downloads.tasks.any((task) {
            AppLog.instance.trace(
              'lib/services/player_service.dart::PlayerService.applySettings.closure#1.closure#1.closure#2',
            );
            return task.track.id == track.id &&
                task.state == DownloadState.completed;
          });
          if (local == null &&
              !missingDownload &&
              _downloadTask(track) == null) {
            try {
              // Confirm before pausing, settling billing, or releasing the
              // online source. Declining leaves playback exactly as it was.
              confirmedDownload = await _admission(request, () {
                AppLog.instance.trace(
                  'lib/services/player_service.dart::PlayerService.applySettings.closure#1.closure#1.closure#3',
                );
                return _confirmDownload(track, request);
              });
            } on _DownloadDeclined {
              accepted = false;
              return;
            }
          }
          if (_closed || request != _request) throw const DownloadStopped();
        }
        if (_appliedLoopMode != settings.loopMode) {
          ++_advanceIntent;
          _shuffle.reset();
          _appliedLoopMode = settings.loopMode;
        }
        if (AppLog.instance.level == AppLogLevel.debug) {
          _command('applySettings', {
            'updateSource': updateSource,
            'speed': settings.speed,
            'volume': settings.outputVolume,
            'listenAndDownload': settings.listenAndDownload,
            'loopMode': settings.loopMode,
            'autoNext': settings.autoNext,
            'quality': (_settings['download'] as Map?)?['quality'],
          });
        }
        policy.updateSettings(settings);
        await _playbackLedger.sampleCurrentState();
        if (_source != null && !_atEnd) {
          final intro = policy.introSeekPosition(position);
          if (intro != null) {
            await _driver.seek(intro);
            position = intro;
            ++_seekRevision;
            _cloudResumeEpoch = null;
            if (_pendingDurationPosition != null)
              _pendingDurationPosition = intro;
          }
        }
        await _driver.setRate(settings.speed);
        rate = settings.speed;
        await _playbackLedger.sampleCurrentState(speed: rate);
        volume = settings.outputVolume;
        await _driver.setVolume(volume);
        if (switchSource) {
          if (_closed || request != _request) throw const DownloadStopped();
          final saved = position, wasPlaying = playing;
          await _pause();
          await _playbackLedger.stopWatch();
          await _openCurrent(
            request,
            resumePosition: saved,
            manualReplay: _manualChapterPosition,
            startPlaying: wasPlaying,
            confirmedDownload: confirmedDownload,
            allowDownloadConfirmation: false,
          );
        }
        _notify();
      });
    });
    return accepted;
  }

  Future<void> playNext(Track track, {String? accountIdentity}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.playNext",
    );
    return _run(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.playNext.closure#1",
      );
      return _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.playNext.closure#1.closure#1",
        );

        if (AppLog.instance.level == AppLogLevel.debug) {
          _command('playNext', {'trackId': track.id, 'albumId': track.albumId});
        }
        final selected = current?.id;
        if (track.id == selected) return;
        final next = List<Track>.from(_queue);
        final existing = next.indexWhere((item) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.playNext.closure#1.closure#1.closure#1",
          );
          return item.id == track.id;
        });
        if (existing < 0 && next.length >= xmlyMaxQueueTracks) {
          throw const XmlyException('queue_full', '队列最多 $xmlyMaxQueueTracks 集');
        }
        final target = existing < 0 ? track : next.removeAt(existing);
        final index = next.indexWhere((item) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.playNext.closure#1.closure#1.closure#2",
          );
          return item.id == selected;
        });
        next.insert(index + 1, target);
        final cursorIndex = index < 0 ? 0 : index;
        await _saveQueue(
          next,
          cursorIndex,
          '',
          accountIdentities: {
            ..._queueAccountIdentities,
            if (accountIdentity != null) track.id: accountIdentity,
          },
        );
        _queue = next;
        cursor = cursorIndex;
        if (selected == null) duration = current?.duration ?? 0;
        sourceAlbumId = '';
        ++generation;
        _notify();
      });
    });
  }

  Future<void> addToQueue(Track track, {String? accountIdentity}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.addToQueue",
    );
    return _run(() {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.addToQueue.closure#1",
      );
      return _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.addToQueue.closure#1.closure#1",
        );

        if (AppLog.instance.level == AppLogLevel.debug) {
          _command('addToQueue', {
            'trackId': track.id,
            'albumId': track.albumId,
          });
        }
        final selected = current?.id;
        if (_queue.any((item) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.addToQueue.closure#1.closure#1.closure#1",
          );
          return item.id == track.id;
        }))
          return;
        if (_queue.length >= xmlyMaxQueueTracks)
          throw const XmlyException('queue_full', '队列最多 $xmlyMaxQueueTracks 集');
        final next = [..._queue, track], index = cursor < 0 ? 0 : cursor;
        await _saveQueue(
          next,
          index,
          '',
          accountIdentities: {
            ..._queueAccountIdentities,
            if (accountIdentity != null) track.id: accountIdentity,
          },
        );
        _queue = next;
        cursor = index;
        if (selected == null) duration = current?.duration ?? 0;
        sourceAlbumId = '';
        ++generation;
        _notify();
      });
    });
  }

  Future<void> removeQueueItem(int index) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.removeQueueItem",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.removeQueueItem.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('removeQueueItem', {
          'index': index,
          if (index >= 0 && index < _queue.length)
            'targetTrackId': _queue[index].id,
        });
      }
      RangeError.checkValidIndex(index, _queue);
      final trackId = _queue[index].id;
      // Only removing the current track cancels its pending admission. Editing
      // another row must not abandon a valid automatic or manual track load.
      if (trackId == current?.id) _newRequest();
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.removeQueueItem.closure#1.closure#1",
        );

        index = _queue.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.removeQueueItem.closure#1.closure#1.closure#1",
          );
          return track.id == trackId;
        });
        if (index < 0) return;
        final next = List<Track>.from(_queue)..removeAt(index);
        final removedCurrent = index == cursor;
        var selected = cursor;
        if (removedCurrent) {
          await _stopSource();
          selected = index
              .clamp(0, next.length - 1 < 0 ? 0 : next.length - 1)
              .toInt();
        } else if (index < cursor) {
          selected--;
        }
        if (next.isEmpty) selected = -1;
        await _saveQueue(next, selected, '');
        _queue = next;
        cursor = selected;
        sourceAlbumId = '';
        if (removedCurrent) {
          _completedTrackId = null;
          position = 0;
          duration = current?.duration ?? 0;
        }
        ++generation;
        _notify();
      });
    });
  }

  Future<void> moveQueueItem(int from, int to) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.moveQueueItem",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        _command('moveQueueItem', {
          'from': from,
          'to': to,
          if (from >= 0 && from < _queue.length)
            'targetTrackId': _queue[from].id,
          if (to >= 0 && to < _queue.length) 'anchorTrackId': _queue[to].id,
        });
      }
      RangeError.checkValidIndex(from, _queue);
      RangeError.checkValidIndex(to, _queue);
      if (from == to) return;
      final trackId = _queue[from].id, anchorId = _queue[to].id;
      final insertAfter = from < to;
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1.closure#1",
        );

        from = _queue.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1.closure#1.closure#1",
          );
          return track.id == trackId;
        });
        if (from < 0 ||
            !_queue.any((track) {
              AppLog.instance.trace(
                "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1.closure#1.closure#2",
              );
              return track.id == anchorId;
            }))
          return;
        final selected = current?.id;
        final next = List<Track>.from(_queue);
        final moved = next.removeAt(from);
        final anchor = next.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1.closure#1.closure#3",
          );
          return track.id == anchorId;
        });
        next.insert(anchor + (insertAfter ? 1 : 0), moved);
        final index = next.indexWhere((item) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.moveQueueItem.closure#1.closure#1.closure#4",
          );
          return item.id == selected;
        });
        await _saveQueue(next, index, '');
        _queue = next;
        cursor = index;
        sourceAlbumId = '';
        ++generation;
        _notify();
      });
    });
  }

  Future<void> reverseQueue() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.reverseQueue",
    );

    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1",
      );

      if (_queue.isEmpty) return;
      final selected = current!;
      final version = generation, epoch = _epoch, request = _request;
      final advanceIntent = _advanceIntent;
      final client = currentClient, identity = libraryIdentity;
      final album = sourceAlbumId, source = queueSource;
      bool active() {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1.active",
        );

        return !_closed &&
            version == generation &&
            epoch == _epoch &&
            request == _request &&
            current?.id == selected.id &&
            sourceAlbumId == album &&
            queueSource == source &&
            identical(client, currentClient) &&
            !accounts.admissionPaused;
      }

      var tracks = _queue;
      if (!_completeAlbumQueue) {
        // Reversing a paged album must include chapters outside the loaded page.
        tracks = await client.withReadPolicy(
          () {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1.closure#1",
            );
            return XmlyCatalogue(client)
                .album(album, maxTracks: xmlyMaxQueueTracks);
          },
          rateLimitRetries: 0,
          cancelled: _requestChanged.future,
          checkpoint: () async {
            AppLog.instance.trace(
              "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1.closure#2",
            );

            if (!active()) throw const DownloadStopped();
          },
        );
      }
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1.closure#3",
        );

        if (!active()) {
          throw const XmlyException('queue_changed', '播放列表已变化，请重新排序');
        }
        final byId = {for (final track in tracks) track.id: track};
        for (final track in _queue) {
          final candidate = byId[track.id];
          if (candidate == null ||
              (source == 'album' &&
                  track.officialPosition != null &&
                  candidate.officialPosition != track.officialPosition)) {
            throw const XmlyException('catalogue_changed', '专辑内容已更新，请重试');
          }
        }
        final next = tracks.reversed.toList();
        final index = next.indexWhere((track) {
          AppLog.instance.trace(
            "lib/services/player_service.dart::PlayerService.reverseQueue.closure#1.closure#3.closure#1",
          );
          return track.id == selected.id;
        });
        final owners = {
          for (final track in next)
            if (_queueAccountIdentities[track.id] ??
                    (source == 'album' ? identity : null)
                case final owner?)
              track.id: owner,
        };
        // As with dragging, an explicit reorder becomes a complete custom queue.
        await _saveQueue(next, index, '', accountIdentities: owners);
        _queue = next;
        cursor = index;
        sourceAlbumId = '';
        // A newer playback request may arrive while storage commits the queue.
        if (generation == version) ++generation;
        if (_advanceIntent == advanceIntent) ++_advanceIntent;
        _shuffle.reset();
        _notify();
      });
    });
  }

  Future<void> clearQueue() {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.clearQueue",
    );
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.clearQueue.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) _command('clearQueue');
      _newRequest();
      await _commands.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.clearQueue.closure#1.closure#1",
        );

        await _stopSource();
        await _saveQueue([], -1, '');
        _queue = [];
        cursor = -1;
        sourceAlbumId = '';
        ++generation;
        _completedTrackId = null;
        position = 0;
        duration = 0;
        _notify();
      });
    });
  }

  Future<void> _library(void Function(Map library) update) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._library",
    );

    final identity = libraryIdentity;
    await storage.transaction((state) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService._library.closure#1",
      );

      final library = (state['library'] as Map).putIfAbsent(identity, () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService._library.closure#1.closure#1",
        );
        return <String, dynamic>{};
      }) as Map;
      update(library);
    });
    _notify();
  }

  Future<void> bookmark() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.bookmark",
    );

    final track = current;
    if (track == null) return;
    final savedPosition = position;
    await _library((library) {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.bookmark.closure#1",
      );

      (library.putIfAbsent('bookmarks', () {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.bookmark.closure#1.closure#1",
        );
        return <dynamic>[];
      }) as List).add({
        'track': track.toJson(),
        'position': savedPosition,
        'createdAt': _clock().millisecondsSinceEpoch,
      });
    });
  }

  Future<void> _downloadChanged() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._downloadChanged",
    );

    final id = currentTaskId;
    if (id == null || sourceKind == 'local') return;
    final task = downloads.task(id);
    if (task.state == DownloadState.cancelled) {
      await _stopSource();
      _notify();
      return;
    }
    // A failed attempt leaves its cache readable; the mounted reader keeps
    // retrying, so playback resumes when the network does.
    if (task.state == DownloadState.paused ||
        task.state == DownloadState.failed && _source?.cache == null) {
      await _driver.pause();
      _setPlaying(false);
      await _playbackLedger.observe(
        playing: false,
        buffering: buffering,
        speed: rate,
      );
      await _saveProgress(terminal: true);
      _notify();
    }
  }

  Future<void> _release() async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._release",
    );

    final source = _source;
    _source = null;
    _cloudResumeEpoch = null;
    await source?.release?.call();
  }

  Future<void> _stopSource({
    bool preserveUnknown = false,
    Track? localTarget,
  }) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService._stopSource",
    );

    _endSeekPosition = null;
    await _driver.pause();
    _setPlaying(false);
    if (preserveUnknown ||
        (_playbackLedger.needsRestart &&
            localTarget != null &&
            await _downloaded(localTarget) != null)) {
      await _playbackLedger.captureForRestore();
      await _saveProgress(terminal: true, sync: false);
    } else {
      try {
        await _playbackLedger.observe(
          playing: false,
          buffering: buffering,
          speed: rate,
        );
        await _saveProgress(terminal: true);
        await _playbackLedger.stopWatch();
      } on XmlyException catch (error) {
        if (!const {
              'usage_uncertain',
              'insufficient_quota',
            }.contains(error.code) ||
            localTarget == null ||
            await _downloaded(localTarget) == null) {
          rethrow;
        }
        // A verified local source needs no new debit. Save the watch without
        // changing any pending operation or receipt.
        await _playbackLedger.captureForRestore();
        await _saveProgress(terminal: true, sync: false);
      }
    }
    await _driver.stop();
    if (_source != null) {
      AppLog.instance.write(
        AppLogLevel.info,
        'player',
        'Playback stopped',
        data: {'trackId': current?.id, 'epoch': _epoch},
      );
    }
    ++_epoch;
    await _release();
    buffering = false;
    _actual = false;
    _pendingDurationPosition = null;
    _pendingResumeMode = PlaybackResumeMode.saved;
  }

  Future<void> stopTaskReference(String taskId) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.stopTaskReference",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('stopTaskReference', {'taskId': taskId});
    }
    if (currentTaskId != taskId) return;
    _newRequest();
    await _commands.synchronized(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.stopTaskReference.closure#1",
      );

      if (currentTaskId == taskId) {
        await _stopSource();
        _notify();
      }
    });
  }

  Future<void> quiesce({bool preserveUnknown = false}) async {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.quiesce",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('quiesce', {'preserveUnknown': preserveUnknown});
    }
    if (_closed) return;
    _newRequest();
    await _commands.synchronized(() async {
      AppLog.instance.trace(
        "lib/services/player_service.dart::PlayerService.quiesce.closure#1",
      );

      await _stopSource(preserveUnknown: preserveUnknown);
      _notify();
    });
  }

  Future<void> close({bool quiesced = false}) {
    AppLog.instance.trace(
      "lib/services/player_service.dart::PlayerService.close",
    );

    if (AppLog.instance.level == AppLogLevel.debug) {
      _command('close', {'quiesced': quiesced});
    }
    final steps = _closeSteps ??= CloseSequence([
      () async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.close.closure#1",
        );

        if (!quiesced) await quiesce();
        _timer?.cancel();
        await _official.close();
        _closed = true;
      },
      _driverEvents.cancel,
      _downloadEvents.cancel,
      _driver.close,
      () async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.close.closure#2",
        );

        try {
          await _proxyOpening;
        } catch (_) {
          // Preparation observes startup failures; no listener remains to close.
        }
        await _proxy?.close();
      },
      () async {
        AppLog.instance.trace(
          "lib/services/player_service.dart::PlayerService.close.closure#3",
        );

        await _changes.close();
      },
    ]);
    return steps.run();
  }
}
