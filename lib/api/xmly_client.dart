// Ported from xmly/client.py (AGPL-3.0-or-later). No automatic reward claims.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:synchronized/synchronized.dart';

import '../models/xmly_models.dart';
import '../services/app_log.dart';
import '../services/network_retry.dart';
import '../services/http_log_attempt.dart';
import 'xmly_crypto.dart';

class XmlyClient {
  static final Map<String, _BalanceChanges> _balanceChanges = {};
  static final _readPolicyKey = Object();
  static const mobile = 'https://mobile.ximalaya.com';
  static const passport = 'https://passport.ximalaya.com';
  static const _refreshTokenPath = '/user-http-app/v1/token/refresh';
  static const cachedAlbumOrigin = 'https://mobwsa.ximalaya.com';
  static const searchOrigin = 'https://www.ximalaya.com';
  static const pcOrigin = 'https://pc.ximalaya.com';
  static const hotWordsOrigin = 'https://search.ximalaya.com';
  static const collector = 'https://xdcs-collector.ximalaya.com';
  static const welfare = 'https://m.ximalaya.com';
  static const advertising = 'https://adse.ximalaya.com';
  static const mainAppVersion = '9.5.31.3';
  static const paidOrigin = 'https://mpaywsa.ximalaya.com';
  static const _albumTracksPath = '/mobile/v1/album/track/v2';
  static const _maxResponse = 2 * 1024 * 1024;
  static const _qualities = ['m4a_128', 'm4a_64', 'mp3_64', 'mp3_32', 'm4a_24'];
  static const _maxUrlCacheFile = 16 * 1024 * 1024;
  Credentials? _credentials;
  Credentials? get credentials {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.credentials.get",
    );
    return _credentials;
  }

  Future<void> Function(Credentials previous, Credentials renewed)?
  onCredentialsChanged;
  final Lock _credentialChanges = Lock();
  static final Map<String, Future<String?>> _tokenRefreshes = {};
  Future<bool>? _tokenRefresh;
  DateTime? _nextTokenRefresh;
  final String quality;
  final bool mainApp;
  final Future<Quota> Function(XmlyClient client)? quotaReader;
  final Future<Map<String, dynamic>> Function(XmlyClient client, String number)?
  trackReader;
  final Future<Quota> Function(
    XmlyClient client,
    int seconds,
    int balanceBefore,
    String trackId,
  )?
  usageReporter;

  bool quotaIsFree(Quota quota) {
    AppLog.instance.trace('lib/api/xmly_client.dart::XmlyClient.quotaIsFree');
    return mainApp
        ? quota.freeUntil?.isAfter(DateTime.now()) == true
        : quota.remainingSeconds > const Duration(hours: 20).inSeconds;
  }

  final Dio _dio;
  final Completer<void> _closeSignal = Completer<void>();
  final Lock _resolveLock = Lock();
  final Map<String, DateTime> _cooldowns = {};
  final Map<String, Track> _metadata = {};
  final Map<String, Album> _albums = {};
  final Map<String, _CachedAudioUrl> _urls = {};
  int _urlEpoch = 0;
  bool _expired = false, _closed = false;
  String? _urlCachePath;
  int _urlCacheRevision = 0;
  bool _urlCacheLoaded = false, _discardUrlCacheLoad = false;
  final Set<String> _urlLoadInvalidations = {};
  Future<void> _urlCacheWork = Future<void>.value();
  Future<void> _urlCacheReady = Future<void>.value();
  Quota? _quota;
  Future<Quota>? _quotaQuery;
  final Lock _activityLock = Lock();
  void invalidateQuota() {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.invalidateQuota",
    );

    _quota = null;
    _quotaQuery = null;
  }

  XmlyClient({
    Credentials? credentials,
    Dio? dio,
    this.quality = 'auto',
    this.mainApp = false,
    this.quotaReader,
    this.trackReader,
    this.usageReporter,
    String? urlCacheDirectory,
  }) : _credentials = credentials,
       _dio = dio ?? Dio() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.new");

    if (quality != 'auto' && !_qualities.contains(quality))
      throw const XmlyException('invalid_quality', '音质设置无效', definitive: true);
    // This client has no shared cookie jar or redirect interceptor.
    _dio.interceptors.clear();
    _dio.options.headers.clear();
    _dio.options.connectTimeout = const Duration(seconds: 10);
    if (urlCacheDirectory != null) attachUrlCache(urlCacheDirectory);
  }
  String get identity {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.identity.get");
    return credentials?.identity ?? 'anonymous';
  }

  String get cacheIdentity {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.cacheIdentity.get",
    );
    return credentials?.cacheIdentity ?? 'anonymous';
  }

  /// Serializes balance mutations for one account/device, including clients
  /// using refreshed credentials. Callers acquire account/ledger locks first.
  Future<T> withBalanceChange<T>(Future<T> Function() action) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.withBalanceChange",
    );

    final key = _requireAccount().identity;
    final changes = _balanceChanges.putIfAbsent(key, _BalanceChanges.new);
    changes.users++;
    try {
      return await changes.lock.synchronized(action);
    } finally {
      if (--changes.users == 0) _balanceChanges.remove(key);
    }
  }

  bool get accountAvailable {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.accountAvailable.get",
    );
    return credentials != null && !_expired;
  }

  Map<String, String> context() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.context");

    final value = _requireAccount();
    return {
      'uid': value.uid,
      'token': value.token.split('&').skip(1).join('&'),
      'device': 'android',
      'deviceId': value.deviceId,
      'version': '3.4.10',
      'channel': 'and-f5',
      'impl': 'com.ximalaya.ting.lite',
    };
  }

  Credentials _requireAccount() {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._requireAccount",
    );

    if (credentials == null)
      throw const XmlyException(
        'login_required',
        '请先导入极速版登录信息',
        definitive: true,
      );
    if (_expired)
      throw const XmlyException(
        'login_expired',
        '登录信息已失效，请重新登录',
        definitive: true,
      );
    return credentials!;
  }

  static List<int> _hiddenSessionResponse() {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._hiddenSessionResponse",
    );
    return utf8.encode('Session credentials omitted');
  }

  Future<void> adoptCredentials(Credentials renewed) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.adoptCredentials",
    );
    final current = credentials;
    if (current == null || current.identity != renewed.identity) {
      throw const XmlyException('account_mismatch', '请使用原账号续期登录');
    }
    if (current.token == renewed.token) return;
    final cachePath = _urlCachePath;
    await clearUrlCache();
    _credentials = renewed;
    _expired = false;
    invalidateQuota();
    if (cachePath != null) {
      _urlCachePath = p.join(p.dirname(cachePath), 'urls.$cacheIdentity');
    }
  }

  Future<bool> _acceptToken(Credentials sent, String token) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._acceptToken");
    return _credentialChanges.synchronized(() async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._acceptToken.closure#1",
      );
      if (_closed || credentials?.token != sent.token) return false;
      final renewed = Credentials(token: token, deviceId: sent.deviceId);
      if (renewed.uid != sent.uid) {
        throw const XmlyException('account_mismatch', '登录续期返回的账号已变化');
      }
      if (renewed.token == sent.token) return false;
      await onCredentialsChanged?.call(sent, renewed);
      if (_closed || credentials?.token != sent.token) return false;
      await adoptCredentials(renewed);
      return true;
    });
  }

  Future<void> _receiveLoginCookie(Headers headers, Credentials sent) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._receiveLoginCookie",
    );
    for (final value
        in headers[HttpHeaders.setCookieHeader] ?? const <String>[]) {
      final Cookie cookie;
      try {
        cookie = Cookie.fromSetCookieValue(value);
      } on FormatException {
        continue;
      }
      if (cookie.name == '1&_token' &&
          cookie.value.isNotEmpty &&
          (cookie.maxAge == null || cookie.maxAge! > 0)) {
        await _acceptToken(sent, cookie.value);
      }
    }
  }

  Future<bool> refreshSession({bool force = false}) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.refreshSession",
    );
    final current = _tokenRefresh;
    if (current != null) return current;
    final sent = credentials;
    if (sent == null ||
        (!force &&
            _nextTokenRefresh?.isAfter(DateTime.now()) == true &&
            !_tokenRefreshes.containsKey(sent.token))) {
      return Future.value(false);
    }
    late final Future<bool> refresh;
    refresh = _refreshSessionOnce(sent).whenComplete(() {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.refreshSession.closure#1",
      );
      if (identical(_tokenRefresh, refresh)) _tokenRefresh = null;
    });
    _tokenRefresh = refresh;
    return refresh;
  }

  Future<bool> _refreshSessionOnce(Credentials sent) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._refreshSessionOnce",
    );
    _nextTokenRefresh = DateTime.now().add(const Duration(minutes: 5));
    var pending = _tokenRefreshes[sent.token];
    if (pending == null) {
      late final Future<String?> shared;
      shared = _fetchSessionToken(sent).whenComplete(() {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient._refreshSessionOnce.closure#1",
        );
        if (identical(_tokenRefreshes[sent.token], shared)) {
          _tokenRefreshes.remove(sent.token);
        }
      });
      _tokenRefreshes[sent.token] = shared;
      pending = shared;
    }
    final token = await pending;
    if (token != null) await _acceptToken(sent, token);
    _nextTokenRefresh = DateTime.now().add(const Duration(hours: 24));
    return credentials?.token != sent.token;
  }

  Future<String?> _fetchSessionToken(Credentials sent) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._fetchSessionToken",
    );
    final response = await request(
      'POST',
      passport,
      _refreshTokenPath,
      form: true,
    );
    final data = xmlyMap(response['data']);
    if (credentials?.token != sent.token) return credentials?.token;
    if (data['refreshable'] == true) {
      final oldToken = data['oldToken'];
      final newToken = data['newToken'];
      final rawToken = sent.token.substring(sent.token.indexOf('&') + 1);
      if (oldToken == rawToken && newToken is String && newToken.isNotEmpty) {
        return '${sent.uid}&$newToken';
      }
    }
    return null;
  }

  static bool _playpageEndpoint(String method, String origin, String path) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._playpageEndpoint',
    );
    return method == 'GET' &&
        origin == mobile &&
        RegExp(
          r'^/fmobile-track/fmobile/track/playpage/[1-9][0-9]{0,18}/ts-[0-9]+$',
        ).hasMatch(path);
  }

  static bool _officialTrackEndpoint(
    String method,
    String origin,
    String path,
  ) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._officialTrackEndpoint',
    );
    return method == 'GET' &&
        origin == mobile &&
        RegExp(r'^/mobile-playpage/track/v3/baseInfo/[0-9]+$').hasMatch(path);
  }

  static bool _albumOverviewEndpoint(
    String method,
    String origin,
    String path,
  ) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._albumOverviewEndpoint',
    );
    return method == 'GET' &&
        origin == mobile &&
        RegExp(r'^/mobile-album/album/plant/grass/ts-[0-9]+$').hasMatch(path);
  }

  static bool _albumSearchEndpoint(String method, String origin, String path) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._albumSearchEndpoint',
    );
    return method == 'POST' &&
        origin == hotWordsOrigin &&
        path == '/front-vertical';
  }

  static bool _endpoint(String method, String origin, String path) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._endpoint");

    if (origin == passport) {
      return method == 'POST' && path == _refreshTokenPath;
    }
    if (origin == advertising) {
      return (method == 'POST' && path == '/subapp/common') ||
          (method == 'POST' && path == '/adx/ad') ||
          (method == 'POST' && path == '/adx/init') ||
          (method == 'GET' &&
              RegExp(r'^/ting/incentive/ts-[0-9]+$').hasMatch(path)) ||
          (method == 'GET' &&
              RegExp(
                r'^/incentive/ting/(?:durationConfig|currentDuration|recAlbumInfo)/ts-[0-9]+$',
              ).hasMatch(path)) ||
          (method == 'POST' &&
              RegExp(
                r'^/incentive/ting/(?:rewardDuration|decreaseDuration)/ts-[0-9]+$',
              ).hasMatch(path));
    }
    if (origin == cachedAlbumOrigin)
      return method == 'GET' && path == '/nyx/v1/history/query/android';
    if (origin == paidOrigin)
      return method == 'GET' &&
          RegExp(r'^/mobile/track/pay/[1-9][0-9]{0,18}/ts-[0-9]+$')
              .hasMatch(path);
    if (origin == searchOrigin)
      return _webAccountEndpoint(method, path) ||
          (method == 'GET' &&
              const {
                '/revision/search',
                '/revision/track/simple',
                '/revision/comment/queryReplies',
                '/revision/user/basic',
                '/revision/user/pub',
                '/revision/user/track',
                '/revision/user/following',
                '/revision/album/v1/simple',
                '/revision/category/v2/allCategory',
                '/revision/category/v2/albums',
                '/revision/rank/v3/cluster',
                '/revision/rank/v3/element',
              }.contains(path));
    if (origin == pcOrigin)
      return method == 'GET' &&
          const {
            '/simple-revision-for-pc/user/basic',
            '/simple-revision-for-pc/user/pub',
            '/simple-revision-for-pc/user/track',
            '/simple-revision-for-pc/metadata/v2/group/all',
            '/simple-revision-for-pc/metadata/v2/group/channels',
            '/simple-revision-for-pc/metadata/v2/channel/info',
            '/simple-revision-for-pc/metadata/v2/channel/albums',
            '/simple-revision-for-pc/rank/v4/rankTabs',
            '/simple-revision-for-pc/rank/v4/element',
            '/simple-revision-for-pc/play/v1/show',
          }.contains(path);
    if (origin == hotWordsOrigin)
      return _albumSearchEndpoint(method, origin, path) ||
          (method == 'GET' && path == '/hotWordBillboard/list/2.0');
    if (origin == collector)
      return method == 'POST' && path == '/nyx/v1/history/merge/android';
    if (origin == welfare)
      return _publicAnchorTrackEndpoint(method, origin, path) ||
          (method == 'GET' &&
              RegExp(
                r'^/lite-earn/ting/welfare/queryVipDurationTask/ts-[0-9]+$',
              ).hasMatch(path)) ||
          (method == 'POST' &&
              RegExp(r'^/lite-earn/ting/welfare/rewardDuration/ts-[0-9]+$')
                  .hasMatch(path));
    if (origin != mobile) return false;
    if (method == 'POST')
      return const [
            '/mobile-album/album/replaceConfig',
            '/fmobile-track/fmobile/track/v2/baseInfo',
            '/lite-mobile/audi/func/v1/config',
            '/lite-mobile/audi/func/v1/report',
            '/favourite-business/favorite/track',
            '/lite-mobile/like/v1/like',
            '/lite-mobile/like/v1/dislike',
            '/subscribe/album/subscribe/delete',
            '/subscribe/album-subscribe/and/ask-anchor-info',
            '/comment-mobile/like',
            '/comment-mobile/v1/create',
            '/fans/follow',
          ].contains(path) ||
          RegExp(r'^/mobile/comment/delete/[0-9]+$').hasMatch(path);
    return method == 'GET' &&
        (const [
              '/mobile/v1/album/info',
              _albumTracksPath,
              '/mobile-album/album/plant/detail',
              '/lite-mobile/like/v1/user-likes',
            ].contains(path) ||
            _playpageEndpoint(method, origin, path) ||
            _officialTrackEndpoint(method, origin, path) ||
            _albumOverviewEndpoint(method, origin, path) ||
            RegExp(r'^/mobile/track/[1-9][0-9]{0,18}$').hasMatch(path) ||
            RegExp(r'^/mobile/v1/album/track/v3/ts-[0-9]+$').hasMatch(path) ||
            RegExp(
              r'^/album-mobile/album/similar/querySimilarAlbumList/ts-[0-9]+$',
            ).hasMatch(path) ||
            RegExp(r'^/fmobile-album/album/rec/detail/ts-[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/comment-mobile/v1/track/comment/[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/album-comment-mobile/album/comment/list/query/[0-9]+$')
                .hasMatch(path) ||
            RegExp(
              r'^/album-comment-mobile/ipad/album/comment/reply/list/query/[0-9]+$',
            ).hasMatch(path) ||
            RegExp(r'^/mobile-settings/v1/skipsegment/get/[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/fmobile-user/homePage/ts-[0-9]+$').hasMatch(path) ||
            RegExp(r'^/mobile-user/v3/artist/(?:homepage|album)/ts-[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/lite-mobile/index/v1/(?:subPages|modules)/[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/fsubscribe-web/subscribe/comprehensive/rank/[0-9]+$')
                .hasMatch(path) ||
            RegExp(r'^/track-feed/v1/track-feed/dynamic/ts-[0-9]+$')
                .hasMatch(path));
  }

  static bool _webAccountEndpoint(String method, String path) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._webAccountEndpoint",
    );
    return method == 'GET' && path == '/revision/user/basic';
  }

  static bool _publicAnchorTrackEndpoint(
    String method,
    String origin,
    String path,
  ) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._publicAnchorTrackEndpoint",
    );
    return method == 'GET' &&
        origin == welfare &&
        path == '/m-revision/common/anchor/queryAnchorTracksByPage';
  }

  static Duration _retryAfter(String? value) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._retryAfter");
    return serverRetryAfter(value) ?? const Duration(seconds: 30);
  }

  Never _rateLimit(String origin, Duration delay) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._rateLimit");

    _cooldowns[origin] = DateTime.fromMillisecondsSinceEpoch(
      min(
        DateTime.now().millisecondsSinceEpoch + delay.inMilliseconds,
        8640000000000000,
      ),
    );
    throw XmlyException(
      'rate_limited',
      '请求过于频繁，请在 ${delay.inSeconds + (delay.inMilliseconds % 1000 == 0 ? 0 : 1)} 秒后重试',
      retryAfter: delay,
      definitive: true,
    );
  }

  Never _authenticationFailure(Credentials? sent) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._authenticationFailure",
    );
    if (sent != null && credentials?.token != sent.token) {
      throw const XmlyException('session_changed', '登录已续期，正在更新请求');
    }
    if (sent != null) _expire();
    throw const XmlyException(
      'login_expired',
      '登录信息已失效，请重新登录',
      definitive: true,
    );
  }

  void _expire() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._expire");

    if (_closed) return;
    _expired = true;
    _quota = null;
    unawaited(clearUrlCache());
  }

  /// Retry/cancellation belongs to this operation, not the shared account client.
  /// Only semantically read-only requests inherit it; writes are never replayed.
  Future<T> withReadPolicy<T>(
    Future<T> Function() action, {
    required int rateLimitRetries,
    Duration minimumRateLimitDelay = Duration.zero,
    Future<void>? cancelled,
    Future<void> Function()? checkpoint,
  }) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.withReadPolicy",
    );

    if (rateLimitRetries < 0 ||
        rateLimitRetries > 1000 ||
        minimumRateLimitDelay.isNegative) {
      throw const XmlyException('invalid_retry', '限流重试设置无效');
    }
    return runZoned(
      action,
      zoneValues: {
        _readPolicyKey: _ReadPolicy(
          rateLimitRetries,
          minimumRateLimitDelay,
          cancelled,
          checkpoint,
        ),
      },
    );
  }

  Future<void> _checkRead(_ReadPolicy? policy) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._checkRead");

    await policy?.checkpoint?.call();
    if (_closed) {
      throw const XmlyException('client_closed', '连接已关闭', definitive: true);
    }
    if (policy?.stopped == true) {
      throw const XmlyException('request_cancelled', '请求已停止', definitive: true);
    }
  }

  Future<T> _readAttempt<T>(
    Future<T> action,
    CancelToken cancel,
    _ReadPolicy? policy,
  ) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._readAttempt");

    try {
      final result = await Future.any<T>([
        action,
        _closeSignal.future.then<T>((_) {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._readAttempt.closure#1",
          );

          cancel.cancel();
          throw const XmlyException('client_closed', '连接已关闭', definitive: true);
        }),
        if (policy?.cancelled != null)
          policy!.cancelled!.then<T>((_) async {
            AppLog.instance.trace(
              "lib/api/xmly_client.dart::XmlyClient._readAttempt.closure#2",
            );

            cancel.cancel();
            await _checkRead(policy);
            throw const XmlyException(
              'request_cancelled',
              '请求已停止',
              definitive: true,
            );
          }),
      ]);
      await _checkRead(policy);
      return result;
    } finally {
      cancel.cancel();
    }
  }

  Future<void> _retryWait(Duration delay, [_ReadPolicy? policy]) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._retryWait");

    await _checkRead(policy);
    try {
      await waitToRetry(
        delay,
        closed: Future.any<void>([
          _closeSignal.future,
          if (policy?.cancelled != null) policy!.cancelled!,
        ]),
        checkpoint: () {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._retryWait.closure#1",
          );
          return _checkRead(policy);
        },
      );
    } catch (_) {
      // Preserve the caller's typed stop exception rather than leaking the
      // shared wait helper's generic close error into a paused download.
      await _checkRead(policy);
      rethrow;
    }
    await _checkRead(policy);
  }

  Future<Map<String, dynamic>> request(
    String method,
    String origin,
    String path, {
    Map<String, dynamic>? query,
    Map<String, dynamic>? data,
    bool account = true,
    bool signed = false,
    bool form = false,
  }) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.request");
    if (AppLog.instance.level == AppLogLevel.debug) {
      AppLog.instance.write(
        AppLogLevel.debug,
        'api',
        'XmlyClient.request parameters',
        localOnly: true,
        data: {
          'method': method,
          'origin': origin,
          'path': path,
          'query': query,
          'data': data,
        },
      );
    }
    return HttpLogOperation.run('api_request', () async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.request.closure#1",
      );

      if (_closed)
        throw const XmlyException('client_closed', '连接已关闭', definitive: true);
      method = method.toUpperCase();
      if (!_endpoint(method, origin, path) ||
          (account && _publicAnchorTrackEndpoint(method, origin, path)) ||
          (account && origin == pcOrigin) ||
          (account &&
              origin == hotWordsOrigin &&
              !_albumSearchEndpoint(method, origin, path)) ||
          (account &&
              origin == searchOrigin &&
              !_webAccountEndpoint(method, path)))
        throw const XmlyException(
          'invalid_endpoint',
          '请求地址不受支持',
          definitive: true,
        );
      if (signed &&
          !((method == 'POST' &&
                  origin == mobile &&
                  const {
                    '/fmobile-track/fmobile/track/v2/baseInfo',
                    '/fans/follow',
                  }.contains(path)) ||
              _playpageEndpoint(method, origin, path) ||
              _officialTrackEndpoint(method, origin, path) ||
              _albumOverviewEndpoint(method, origin, path)))
        throw const XmlyException(
          'invalid_endpoint',
          '签名请求地址不受支持',
          definitive: true,
        );
      final authenticated = account && credentials != null;
      final tokenRefresh = origin == passport && path == _refreshTokenPath;
      if (authenticated && !tokenRefresh && onCredentialsChanged != null) {
        try {
          await _readAttempt(
            refreshSession(),
            CancelToken(),
            Zone.current[_readPolicyKey] as _ReadPolicy?,
          );
        } on XmlyException catch (error, stack) {
          AppLog.instance.write(
            AppLogLevel.warning,
            'account',
            'Session refresh failed; continuing with saved credentials',
            error: error,
            stackTrace: stack,
            promptUser: false,
          );
        }
      }
      if (authenticated && !tokenRefresh) _requireAccount();
      if (signed && !authenticated)
        throw const XmlyException(
          'login_required',
          '签名请求需要登录',
          definitive: true,
        );
      final readOnly =
          method == 'GET' ||
          _albumSearchEndpoint(method, origin, path) ||
          (origin == mobile &&
              method == 'POST' &&
              const [
                '/fmobile-track/fmobile/track/v2/baseInfo',
                '/lite-mobile/audi/func/v1/config',
              ].contains(path));
      final policy = readOnly
          ? Zone.current[_readPolicyKey] as _ReadPolicy?
          : null;
      var failures = 0, rateRetries = 0;
      var refreshedAfterExpiry = false;
      while (true) {
        await _checkRead(policy);
        Duration? rateDelay;
        final until = _cooldowns[origin];
        if (until != null && until.isAfter(DateTime.now())) {
          final delay = until.difference(DateTime.now());
          if (externallyRetried || policy?.rateLimitRetries == 0) {
            throw XmlyException(
              'rate_limited',
              '请求过于频繁，请稍后重试',
              retryAfter: delay,
            );
          }
          await _retryWait(delay, policy);
        }
        await _checkRead(policy);
        final cancel = CancelToken();
        final diagnostic = HttpLogAttempt(
          account: identity,
          method: method,
          url: '$origin$path',
        );
        try {
          final action = _attempt(
            method,
            origin,
            path,
            query,
            data,
            authenticated,
            signed,
            form,
            cancel,
            diagnostic,
          );
          final attempt = readOnly
              ? _readAttempt(action, cancel, policy)
              : action;
          return await attempt.timeout(
            const Duration(seconds: 25),
            onTimeout: () {
              AppLog.instance.trace(
                "lib/api/xmly_client.dart::XmlyClient.request.closure#1.closure#1",
              );

              final error = TimeoutException('request');
              unawaited(diagnostic.fail(error, StackTrace.current));
              cancel.cancel();
              throw error;
            },
          );
        } on _RetryableStatus catch (error) {
          if (!readOnly || externallyRetried || failures++ >= 4) {
            final failure = XmlyException(
              readOnly ? 'network' : 'uncertain',
              readOnly ? '喜马拉雅服务暂时不可用' : '请求结果未知，请核对后重试',
            );
            AppLog.instance.linkError(failure, error);
            throw failure;
          }
        } on DioException catch (error) {
          await _checkRead(policy);
          if (error.error case final XmlyException limit
              when limit.code == 'response_too_large') {
            AppLog.instance.linkError(limit, error);
            throw limit;
          }
          if (cancel.cancelError?.error case final XmlyException limit
              when limit.code == 'response_too_large') {
            AppLog.instance.linkError(limit, error);
            throw limit;
          }
          if (!readOnly || externallyRetried || failures++ >= 4) {
            final failure = XmlyException(
              readOnly ? 'network' : 'uncertain',
              readOnly ? '请求失败或超时' : '请求结果未知，请核对后重试',
            );
            AppLog.instance.linkError(failure, error);
            throw failure;
          }
        } on TimeoutException catch (error) {
          if (!readOnly || externallyRetried || failures++ >= 4) {
            final failure = XmlyException(
              readOnly ? 'network' : 'uncertain',
              readOnly ? '请求失败或超时' : '请求结果未知，请核对后重试',
            );
            AppLog.instance.linkError(failure, error);
            throw failure;
          }
        } on IOException catch (error) {
          if (!readOnly || externallyRetried || failures++ >= 4) {
            final failure = XmlyException(
              readOnly ? 'network' : 'uncertain',
              readOnly ? '请求失败或超时' : '请求结果未知，请核对后重试',
            );
            AppLog.instance.linkError(failure, error);
            throw failure;
          }
        } on XmlyException catch (error) {
          if (error.code == 'session_changed' &&
              readOnly &&
              !refreshedAfterExpiry) {
            refreshedAfterExpiry = true;
            continue;
          }
          if (error.code == 'login_expired' &&
              readOnly &&
              authenticated &&
              !tokenRefresh &&
              !refreshedAfterExpiry &&
              onCredentialsChanged != null) {
            refreshedAfterExpiry = true;
            if (await _readAttempt(
              refreshSession(force: true),
              CancelToken(),
              policy,
            ))
              continue;
          }
          if (_closed || policy?.stopped == true) diagnostic.cancelled(error);
          if (!readOnly || externallyRetried || error.code != 'rate_limited')
            rethrow;
          if (policy != null) {
            if (rateRetries++ >= policy.rateLimitRetries) rethrow;
            final server = error.retryAfter ?? Duration.zero;
            rateDelay = server > policy.minimumRateLimitDelay
                ? server
                : policy.minimumRateLimitDelay;
          } else if (failures++ >= 4) {
            rethrow;
          }
        }
        final backoff = Duration(seconds: 1 << max(0, min(failures - 1, 4)));
        final cooldown = _cooldowns[origin]?.difference(DateTime.now());
        var delay = cooldown != null && cooldown > backoff ? cooldown : backoff;
        if (rateDelay != null && rateDelay > delay) delay = rateDelay;
        await _retryWait(delay, policy);
      }
    });
  }

  Future<Map<String, dynamic>> _attempt(
    String method,
    String origin,
    String path,
    Map<String, dynamic>? query,
    Map<String, dynamic>? data,
    bool authenticated,
    bool signed,
    bool form,
    CancelToken cancel,
    HttpLogAttempt diagnostic,
  ) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._attempt");

    final sentCredentials = credentials;
    const responseLimit = _maxResponse;
    late final limitError = XmlyException(
      'response_too_large',
      '响应超过 ${responseLimit ~/ (1024 * 1024)} MiB 上限',
    );
    final mainListening =
        (origin == advertising && path != '/subapp/common') ||
        (origin == mobile && path == '/mobile-album/album/replaceConfig') ||
        (mainApp && (origin == mobile || origin == paidOrigin));
    final liteListening =
        (origin == advertising && path == '/subapp/common') ||
        (origin == welfare && path.startsWith('/lite-earn/ting/welfare/'));
    final headers = <String, String>{
      'Accept': origin == collector ? '*/*' : 'application/json',
      if (origin == collector || _albumOverviewEndpoint(method, origin, path))
        'User-Agent': 'ting_3.4.10.3(Android,30)',
      if (mainListening) 'User-Agent': 'ting_$mainAppVersion(Android,30)',
      if (liteListening) 'User-Agent': 'ting_3.5.15.3(Android,29)',
      // Review lists drop most rows unless a current main-app version is sent.
      if (!authenticated &&
          path.startsWith('/album-comment-mobile/album/comment/list/query/'))
        'Cookie': '1&_device=android&&$mainAppVersion',
      if (authenticated)
        'Cookie': mainListening
            ? '1&_token=${credentials!.token}; 1&_device=android&${credentials!.deviceId}&$mainAppVersion; impl=com.ximalaya.ting.android; appid=0; osversion=29; sdkJarVersion=12044; sdkJarChannel=ximalaya_main_app_no_shell'
            : liteListening
            ? '1&_token=${credentials!.token}; 1&_device=android&${credentials!.deviceId}&3.5.15.3; channel=and-f5; impl=com.ximalaya.ting.lite; appid=1463'
            : credentials!.cookie,
      if (authenticated && origin == searchOrigin) ...{
        'Origin': searchOrigin,
        'Referer': '$searchOrigin/',
      },
      if (signed)
        'x-tk': XmlyCrypto.freshTicket(
          credentials!,
          mainApp: mainApp,
          attributes: mainApp
              ? 'b=playTrack&s=play&u=${credentials!.uid}'
              : _playpageEndpoint(method, origin, path)
              ? 'b=lite&s=play&u=${credentials!.uid}'
              : null,
        ),
    };
    final options =
        Options(
          method: method,
          headers: headers,
          responseType: ResponseType.stream,
          followRedirects: false,
          maxRedirects: 0,
          validateStatus: (_) {
            AppLog.instance.trace(
              "lib/api/xmly_client.dart::XmlyClient._attempt.closure#1",
            );
            return true;
          },
          receiveTimeout: const Duration(seconds: 25),
          sendTimeout: const Duration(seconds: 25),
          contentType: form
              ? Headers.formUrlEncodedContentType
              : Headers.jsonContentType,
        ).compose(
          _dio.options,
          '$origin$path',
          queryParameters: query,
          data: data,
          cancelToken: cancel,
          onReceiveProgress: (received, _) {
            AppLog.instance.trace(
              "lib/api/xmly_client.dart::XmlyClient._attempt.closure#2",
            );

            if (received > responseLimit) cancel.cancel(limitError);
          },
        );
    diagnostic.url = options.uri.toString();
    diagnostic.requestHeaders = options.headers;
    diagnostic.requestBodyCapture = () {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._attempt.closure#3",
      );
      return data == null
          ? '(无请求体)'
          : form
          ? Transformer.urlEncodeMap(data, ListFormat.multi)
          : jsonEncode(data);
    };
    final bytes = BytesBuilder(copy: false);
    diagnostic.responseBytes = origin == passport
        ? _hiddenSessionResponse
        : bytes.toBytes;
    try {
      diagnostic.started();
      final response = await _dio.fetch<ResponseBody>(options);
      final body = response.data;
      final status = response.statusCode ?? 0;
      diagnostic.status = status;
      diagnostic.responseHeaders = response.headers.map;
      final length = int.tryParse(
        response.headers.value('content-length') ?? '',
      );
      if (body != null) {
        diagnostic.completeness = '响应体未接收完整（接收中或传输中断）';
        if (length != null && length > responseLimit) {
          diagnostic.completeness =
              '未读取响应体：声明长度 $length 超过 $responseLimit 字节上限';
          await body.stream.listen((_) {
            AppLog.instance.trace(
              "lib/api/xmly_client.dart::XmlyClient._attempt.closure#4",
            );
          }).cancel();
          if (status == 200) throw limitError;
        } else {
          try {
            await for (final chunk in body.stream) {
              final remaining = responseLimit - bytes.length;
              if (chunk.length > remaining) {
                if (remaining > 0)
                  bytes.add(Uint8List.sublistView(chunk, 0, remaining));
                diagnostic.completeness = '响应体已截断：$responseLimit 字节上限';
                cancel.cancel(limitError);
                throw limitError;
              }
              bytes.add(chunk);
            }
            diagnostic.completeness = length != null && length != bytes.length
                ? '响应体不完整：声明 $length 字节，收到 ${bytes.length} 字节'
                : '完整（HTTP 客户端解码后的响应体）';
          } catch (error, stack) {
            diagnostic.transportError = '$error';
            if (_closed ||
                (Zone.current[_readPolicyKey] as _ReadPolicy?)?.stopped ==
                    true) {
              diagnostic.cancelled(error);
            } else {
              await diagnostic.fail(error, stack);
            }
            if (status == 200) rethrow;
          }
        }
      }
      if (status != 200) {
        if (status == 429)
          _rateLimit(
            origin,
            _retryAfter(response.headers.value('retry-after')),
          );
        if (status == 401) {
          _authenticationFailure(authenticated ? sentCredentials : null);
        }
        if (status == 403) {
          throw const XmlyException(
            'permission_denied',
            '本次请求暂无访问权限，请稍后重试',
            definitive: true,
          );
        }
        if (status >= 500 && status <= 599) throw _RetryableStatus();
        throw XmlyException(
          status >= 400 && status < 500 ? 'rejected' : 'protocol',
          '接口返回 HTTP $status',
          definitive: status >= 400 && status < 500,
        );
      }
      if (body == null) throw const XmlyException('invalid_json', '接口响应为空');
      final responseBytes = bytes.takeBytes();
      diagnostic.responseBytes = () {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient._attempt.closure#5",
        );
        return origin == passport ? _hiddenSessionResponse() : responseBytes;
      };
      if (authenticated && sentCredentials != null) {
        await _receiveLoginCookie(response.headers, sentCredentials);
      }
      Map<String, dynamic> payload;
      try {
        final decoded = jsonDecode(
          utf8.decode(responseBytes, allowMalformed: false),
        );
        if (decoded is! Map<String, dynamic>) throw const FormatException();
        payload = decoded;
      } catch (error, stack) {
        await diagnostic.fail(error, stack);
        final failure = XmlyException('invalid_json', '接口返回无效 JSON');
        AppLog.instance.linkError(failure, error);
        throw failure;
      }
      if (origin == passport && path == _refreshTokenPath) {
        final sanitized = <String, dynamic>{
          ...payload,
          'data': {
            ...xmlyMap(payload['data']),
            'oldToken': '[REDACTED]',
            'newToken': '[REDACTED]',
          },
        };
        diagnostic.responseBytes = () {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._attempt.closure#6",
          );
          return Uint8List.fromList(utf8.encode(jsonEncode(sanitized)));
        };
      }
      diagnostic.succeeded();
      final libraryMutation =
          method == 'POST' &&
          origin == mobile &&
          const {
            '/favourite-business/favorite/track',
            '/lite-mobile/like/v1/like',
            '/lite-mobile/like/v1/dislike',
            '/subscribe/album-subscribe/and/ask-anchor-info',
            '/subscribe/album/subscribe/delete',
            '/fans/follow',
          }.contains(path);
      // These mutations require an explicit server result. Preserve the raw ret
      // even when it confirms the requested state was already applied.
      final structuredAlbumSearch =
          _albumSearchEndpoint(method, origin, path) &&
          payload['response'] is Map;
      final code =
          '${payload['ret'] ?? payload['status'] ?? (structuredAlbumSearch
                  ? 200
                  : libraryMutation
                  ? null
                  : 0)}';
      diagnostic.apiCode = int.tryParse(code);
      final alreadyApplied =
          libraryMutation &&
          switch (path) {
            '/favourite-business/favorite/track' =>
              (code == '111' && data?['favorite'] == 'true') ||
                  (code == '-1' && data?['favorite'] == 'false'),
            '/subscribe/album-subscribe/and/ask-anchor-info' => code == '791',
            _ => false,
          };
      if (alreadyApplied) {
        AppLog.instance.write(
          AppLogLevel.info,
          'api',
          'Requested state already applied',
          requestId: diagnostic.requestId,
          localOnly: true,
          data: {'path': path, 'apiCode': code, 'message': payload['msg']},
        );
      }
      final successCode =
          origin == searchOrigin ||
              origin == pcOrigin ||
              _albumSearchEndpoint(method, origin, path)
          ? '200'
          : '0';
      if (code != successCode && !alreadyApplied) {
        diagnostic.apiRejected = true;
        try {
          if (origin == mobile &&
              path == '/lite-mobile/audi/func/v1/config' &&
              code == '-101') {
            throw const XmlyException(
              'quota_query_repeated',
              '听时查询正在处理中，请稍后重试',
            );
          }
          if (code == '429') _rateLimit(origin, const Duration(seconds: 30));
          if (code == '401') {
            _authenticationFailure(authenticated ? sentCredentials : null);
          }
          if (origin == mobile && code == '924')
            throw const XmlyException(
              'content_removed',
              '该内容已下架',
              definitive: true,
            );
          if (['5', '403', '726'].contains(code))
            throw const XmlyException(
              'permission_denied',
              '未获得本次请求的完整权限，请检查账号、听时和版权限制',
              definitive: true,
            );
          if (mainListening) {
            throw XmlyException(
              'reward_rejected',
              '${payload['msg'] ?? payload['message'] ?? '领时请求未成功'}',
              definitive: true,
            );
          }
          throw const XmlyException('rejected', '喜马拉雅拒绝了请求', definitive: true);
        } on XmlyException catch (error, stack) {
          if (origin != paidOrigin ||
              method != 'GET' ||
              !RegExp(r'^/mobile/track/pay/[1-9][0-9]{0,18}/ts-[0-9]+$')
                  .hasMatch(path)) {
            rethrow;
          }
          Error.throwWithStackTrace(
            _paidAuthorizationFailure(
              error,
              payload,
              stage: 'api_ret',
              trackId: path.split('/')[4],
            ),
            stack,
          );
        }
      }
      return payload;
    } catch (error, stack) {
      if (_closed ||
          (Zone.current[_readPolicyKey] as _ReadPolicy?)?.stopped == true) {
        diagnostic.cancelled(error);
      } else {
        await diagnostic.fail(
          error,
          stack,
          promptUser:
              !(error is XmlyException &&
                  const {
                    'login_required',
                    'login_expired',
                    'permission_denied',
                    'content_removed',
                    'rate_limited',
                    'quota_query_repeated',
                  }.contains(error.code)),
        );
      }
      rethrow;
    }
  }

  static void _paging(int page, int pageSize, {int maxPageSize = 50}) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._paging");

    if (page < 1 ||
        page > xmlyMaxPage ||
        pageSize < 1 ||
        pageSize > maxPageSize)
      throw XmlyException(
        'invalid_page',
        '页码范围为 1..$xmlyMaxPage，每页 1..$maxPageSize',
        definitive: true,
      );
  }

  static int _total(Object? value) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._total");

    if (value is! num ||
        !value.isFinite ||
        value < 0 ||
        value != value.truncateToDouble())
      throw const XmlyException('invalid_page', '服务端分页总数无效');
    return value.toInt();
  }

  void _remember(Track value) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._remember");

    _metadata[value.number] = value;
    while (_metadata.length > 512) {
      _metadata.remove(_metadata.keys.first);
    }
  }

  Future<SearchPage> search(
    String query, {
    String kind = 'track',
    int page = 1,
    int pageSize = 20,
  }) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.search");

    if (query.trim().isEmpty ||
        query.length > 200 ||
        !const ['all', 'track', 'album', 'user'].contains(kind))
      throw const XmlyException(
        'invalid_search',
        '请输入 1..200 字的关键词',
        definitive: true,
      );
    _paging(page, pageSize);
    // Endpoint contract: qilishidai/ximalaya-API, Search_API.md; see NOTICE.
    final response = await request(
      'GET',
      searchOrigin,
      '/revision/search',
      account: false,
      signed: false,
      query: {
        'kw': query.trim(),
        'core': kind,
        'page': page,
        'rows': pageSize,
        'device': 'iPhone',
        'condition': 'relation',
        'spellchecker': 'true',
      },
    );
    final result = xmlyMap(xmlyMap(response['data'])['result']);
    final tracks = <Track>[], albums = <Album>[];
    final anchors = <AnchorSearchResult>[];
    final totals = <String, int>{};
    for (final section
        in kind == 'all' ? const ['album', 'track', 'user'] : [kind]) {
      final values = xmlyMap(result[kind == 'all' ? section : 'response']);
      if (values['docs'] is! List) {
        throw const XmlyException('invalid_catalogue', '搜索结果无效');
      }
      totals[section] = _total(values['numFound'] ?? 0);
      final known = <String>{};
      for (final raw in (values['docs'] as List).take(pageSize)) {
        if (raw is! Map) {
          throw const XmlyException('invalid_catalogue', '搜索结果无效');
        }
        if (section == 'album') {
          final item = Album.fromApi(xmlyMap(raw));
          if (!known.add(item.id)) continue;
          albums.add(item);
          _albums[item.id] = item;
          while (_albums.length > 512) {
            _albums.remove(_albums.keys.first);
          }
        } else if (section == 'user') {
          final item = AnchorSearchResult.fromApi(xmlyMap(raw));
          if (known.add(item.uid)) anchors.add(item);
        } else {
          final item = Track.fromApi(xmlyMap(raw));
          if (!known.add(item.id)) continue;
          tracks.add(item);
          _remember(item);
        }
      }
    }
    return SearchPage(
      tracks: tracks,
      albums: albums,
      anchors: anchors,
      totals: Map.unmodifiable(totals),
      page: page,
      pageSize: pageSize,
      total: totals.values.fold(0, (sum, total) {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient.search.closure#1",
        );
        return sum + total;
      }),
      kind: kind,
    );
  }

  Future<SearchPage> searchAlbum(
    String albumId,
    String query, {
    int page = 1,
    int pageSize = 10,
  }) async {
    AppLog.instance.trace('lib/api/xmly_client.dart::XmlyClient.searchAlbum');
    final number = xmlyIdentifier(albumId);
    if (query.trim().isEmpty || query.length > 200)
      throw const XmlyException(
        'invalid_search',
        '请输入 1..200 字的关键词',
        definitive: true,
      );
    _paging(page, pageSize);
    final response = await request(
      'POST',
      hotWordsOrigin,
      '/front-vertical',
      data: {
        'core': 'track',
        'condition': 'relation',
        'paidFilter': 'false',
        'recall': 'title',
        'page': '$page',
        'rows': '$pageSize',
        'fq': 'albumId:$number',
        'kw': Uri.encodeComponent(query),
        'device': 'android',
      },
    );
    if (response['response'] is! Map)
      throw const XmlyException('invalid_search', '专辑搜索结果无效');
    final result = xmlyMap(response['response']);
    final total = _total(result['numFound']);
    final totalPages = _total(result['totalPage']);
    final offset = (page - 1) * pageSize;
    if (_total(result['start']) != offset ||
        result['docs'] is! List ||
        (result['docs'] as List).length > pageSize)
      throw const XmlyException('invalid_search', '专辑搜索分页无效');
    final tracks = <Track>[];
    final identifiers = <String>{};
    for (final raw in result['docs'] as List) {
      if (raw is! Map) throw const XmlyException('invalid_search', '专辑搜索声音无效');
      final value = xmlyMap(raw);
      for (final key in ['album_id', 'albumId']) {
        if (value[key] != null && xmlyIdentifier('${value[key]}') != number)
          throw const XmlyException('id_mismatch', '搜索结果包含其他专辑的声音');
      }
      final track = Track.fromApi(value);
      if (track.albumId != number)
        throw const XmlyException('id_mismatch', '搜索结果缺少匹配的专辑信息');
      if (!identifiers.add(track.id))
        throw const XmlyException('duplicate_page', '专辑搜索声音重复，请刷新重试');
      tracks.add(track);
    }
    for (final track in tracks) {
      _remember(track);
    }
    return SearchPage(
      tracks: tracks,
      totals: {'track': total},
      page: page,
      pageSize: pageSize,
      total: total,
      totalPages: totalPages,
      kind: 'track',
    );
  }

  Future<bool> _albumDefaultDescending(String number) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._albumDefaultDescending",
    );

    final cached = _albums[number]?.raw['isRecordDesc'];
    if (cached is bool) return cached;
    final info = await request(
      'GET',
      mobile,
      '/mobile/v1/album/info',
      query: {'albumId': number, 'device': 'android'},
      account: false,
    );
    info['isRecordDesc'] = info['isRecordDesc'] == true;
    final album = Album.fromApi(info);
    if (album.id != number) throw const XmlyException('id_mismatch', '专辑信息不匹配');
    _albums[number] = album;
    while (_albums.length > 512) {
      _albums.remove(_albums.keys.first);
    }
    return info['isRecordDesc'] as bool;
  }

  /// Account-private, in-memory overview; never add this data to Album.raw/cache.
  Future<Map<String, dynamic>> albumOverview(String albumId) async {
    AppLog.instance.trace('lib/api/xmly_client.dart::XmlyClient.albumOverview');
    final number = xmlyIdentifier(albumId);
    _requireAccount();
    final response = await request(
      'GET',
      mobile,
      '/mobile-album/album/plant/grass/ts-${DateTime.now().millisecondsSinceEpoch}',
      query: {
        'albumId': number,
        'device': 'android',
        'identity': 'podcast',
        'isAsc': 'true',
        'isVideoAsc': 'true',
        'pageSize': 50,
        'supportWebp': 'true',
      },
      account: true,
      signed: true,
    );
    if (response['data'] is! Map)
      throw const XmlyException('invalid_album', '专辑概览无效');
    final data = xmlyMap(response['data']);
    final base = xmlyMap(xmlyMap(data['album'])['baseAlbum']);
    if (xmlyIdentifier('${base['albumId'] ?? ''}') != number)
      throw const XmlyException('id_mismatch', '专辑概览不匹配');
    if (data['tabs'] != null && data['tabs'] is! List)
      throw const XmlyException('invalid_album', '专辑概览标签无效');
    for (final raw in data['tabs'] as List? ?? const []) {
      if (raw is! Map) throw const XmlyException('invalid_album', '专辑概览标签无效');
      final autoTrack = xmlyMap(raw['data'])['autoTrack'];
      if (autoTrack == null) continue;
      if (autoTrack is! Map)
        throw const XmlyException('invalid_album', '专辑续播信息无效');
      xmlyIdentifier('${autoTrack['playTrackId'] ?? ''}');
    }
    return data;
  }

  Future<AlbumPage> album(
    String albumId, {
    int page = 1,
    int pageSize = xmlyAlbumPageSize,
    bool ascending = true,
  }) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.album");

    final number = xmlyIdentifier(albumId);
    _paging(page, pageSize, maxPageSize: xmlyAlbumPageSize);
    final defaultDescending = await _albumDefaultDescending(number);
    final query = <String, dynamic>{
      'albumId': number,
      'pageId': page,
      'pageSize': pageSize,
      // The official route follows the album's default order, not absolute ASC.
      'isAsc': '${ascending != defaultDescending}',
      'device': 'android',
    };
    Map<String, dynamic> response;
    var authenticated = accountAvailable;
    var useV3 = false;
    while (true) {
      try {
        response = await request(
          'GET',
          mobile,
          _albumTrackPath(useV3),
          query: query,
          account: authenticated,
        );
        break;
      } on XmlyException catch (error) {
        // Some available albums return 924 only on the legacy catalogue route.
        // Keep the account and ordering unchanged when trying the official v3.
        if (error.code == 'content_removed' && !useV3) {
          useV3 = true;
          continue;
        }
        // Expiry still allows public listening; permission/risk failures do not.
        if (error.code == 'login_expired' && authenticated) {
          authenticated = false;
          continue;
        }
        rethrow;
      }
    }
    return _readAlbumPage(
      response,
      number,
      page: page,
      pageSize: pageSize,
      ascending: ascending,
      query: query,
      authenticated: authenticated,
      useV3: useV3,
    );
  }

  String _albumTrackPath(bool useV3) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._albumTrackPath',
    );
    return useV3
        ? '/mobile/v1/album/track/v3/ts-${DateTime.now().millisecondsSinceEpoch}'
        : _albumTracksPath;
  }

  Map<String, dynamic> _albumPageData(
    Map<String, dynamic> response,
    String number,
    int page,
    int pageSize,
  ) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._albumPageData",
    );

    if (response['data'] is! Map)
      throw const XmlyException('invalid_catalogue', '专辑列表无效');
    final data = xmlyMap(response['data']);
    final total = _total(data['totalCount']);
    if (_total(data['pageId']) != page ||
        _total(data['pageSize']) != pageSize ||
        (total > 0
            ? _total(data['maxPageId']) != (total + pageSize - 1) ~/ pageSize
            : _total(data['maxPageId']) > 1)) {
      throw const XmlyException('invalid_catalogue', '专辑分页无效');
    }
    if (data['list'] is! List ||
        (data['list'] as List).length > pageSize ||
        (data['list'] as List).length >
            (total - (page - 1) * pageSize).clamp(0, pageSize))
      throw const XmlyException('invalid_catalogue', '专辑列表无效');
    for (final source in [xmlyMap(response['album']), data]) {
      for (final key in ['albumId', if (!identical(source, data)) 'id']) {
        if (source[key] != null && xmlyIdentifier('${source[key]}') != number)
          throw const XmlyException('id_mismatch', '专辑信息不匹配');
      }
    }
    final identifiers = <String>{};
    for (final raw in data['list'] as List) {
      if (raw is! Map)
        throw const XmlyException('invalid_catalogue', '专辑声音信息无效');
      for (final key in ['albumId', 'album_id']) {
        if (raw[key] != null && xmlyIdentifier('${raw[key]}') != number)
          throw const XmlyException('id_mismatch', '专辑包含其他专辑的声音');
      }
      final id = xmlyIdentifier('${raw['trackId'] ?? raw['id'] ?? ''}');
      if (!identifiers.add(id))
        throw const XmlyException('duplicate_page', '专辑声音重复，请刷新重试');
    }
    return data;
  }

  Future<List<Map<String, dynamic>>> _resolveAlbumPage(
    Map<String, dynamic> data,
    String number, {
    required int page,
    required int pageSize,
    required bool ascending,
    required Map<String, dynamic> query,
    required bool authenticated,
    required bool useV3,
  }) async {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._resolveAlbumPage',
    );
    final total = _total(data['totalCount']);
    final first = (page - 1) * pageSize + 1;
    final last = min(page * pageSize, total);
    final values = data['list'] as List;
    if (values.length == max(0, last - first + 1)) {
      return [
        for (var index = 0; index < values.length; index++)
          {
            ...xmlyMap(values[index]),
            'officialPosition': ascending
                ? first + index
                : total - first - index + 1,
          },
      ];
    }
    // A zero-row singleton proves an unavailable source slot. Server orderNo
    // is request-relative after filtering, so only full child spans prove slots.
    if (pageSize == 1) return const [];
    var childSize = pageSize ~/ 2;
    while (pageSize % childSize != 0) {
      childSize--;
    }
    final resolved = <Map<String, dynamic>>[];
    for (var offset = first; offset <= last; offset += childSize) {
      final childPage = (offset - 1) ~/ childSize + 1;
      final response = await request(
        'GET',
        mobile,
        _albumTrackPath(useV3),
        query: {...query, 'pageId': childPage, 'pageSize': childSize},
        account: authenticated,
      );
      final child = _albumPageData(response, number, childPage, childSize);
      if (_total(child['totalCount']) != total)
        throw const XmlyException('catalogue_changed', '专辑总数已变化，请刷新重试');
      final rows = await _resolveAlbumPage(
        child,
        number,
        page: childPage,
        pageSize: childSize,
        ascending: ascending,
        query: query,
        authenticated: authenticated,
        useV3: useV3,
      );
      for (final row in rows) {
        if (resolved.length >= values.length)
          throw const XmlyException('catalogue_changed', '专辑声音顺序已变化，请刷新重试');
        final original = xmlyMap(values[resolved.length]);
        if ('${row['trackId'] ?? row['id']}' !=
            '${original['trackId'] ?? original['id']}')
          throw const XmlyException('catalogue_changed', '专辑声音顺序已变化，请刷新重试');
        resolved.add(row);
      }
    }
    if (resolved.length != values.length)
      throw const XmlyException('catalogue_changed', '专辑声音列表已变化，请刷新重试');
    return resolved;
  }

  Future<AlbumPage> _readAlbumPage(
    Map<String, dynamic> response,
    String number, {
    required int page,
    required int pageSize,
    required bool ascending,
    required Map<String, dynamic> query,
    required bool authenticated,
    required bool useV3,
  }) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._readAlbumPage",
    );

    final data = _albumPageData(response, number, page, pageSize);
    final total = _total(data['totalCount']);
    // v3 can return an empty catalogue for unsupported album types. That does
    // not recover the legacy 924, so retain its unavailable-content result.
    if (useV3 && total == 0)
      throw const XmlyException('content_removed', '该内容已下架', definitive: true);
    final sparse =
        (data['list'] as List).length !=
        (total - (page - 1) * pageSize).clamp(0, pageSize);
    if (sparse) {
      data['list'] = await _resolveAlbumPage(
        data,
        number,
        page: page,
        pageSize: pageSize,
        ascending: ascending,
        query: query,
        authenticated: authenticated,
        useV3: useV3,
      );
    }
    final albumData = xmlyMap(response['album']);
    var album = Album.fromApi({
      ...?_albums[number]?.raw,
      ...albumData,
      'albumId': number,
      'tracks': total,
      'totalCount': total,
      'total': total,
    });
    if (album.title.isEmpty && (data['list'] as List).isNotEmpty) {
      final first = xmlyMap((data['list'] as List).first);
      final title = first['albumTitle'] ?? first['album_title'];
      if (title is String && title.isNotEmpty)
        album = Album.fromApi({...album.raw, 'title': title});
    }
    if (album.title.isEmpty &&
        !_albums.containsKey(number) &&
        (data['list'] as List).isNotEmpty) {
      final first = xmlyMap((data['list'] as List).first);
      final firstId = xmlyIdentifier(
        '${first['trackId'] ?? first['id'] ?? ''}',
      );
      final info = await _info(firstId);
      _matchingId(info, firstId);
      final firstTrack = Track.fromApi(info);
      if (firstTrack.albumId.isNotEmpty && firstTrack.albumId != number)
        throw const XmlyException('id_mismatch', '专辑与声音信息不匹配');
      album = Album(
        id: number,
        title: firstTrack.album,
        artist: album.artist.isEmpty ? firstTrack.artist : album.artist,
        intro: album.intro,
        coverUrl: album.coverUrl ?? firstTrack.coverUrl,
        total: total,
        raw: {
          ...album.raw,
          'title': firstTrack.album,
          'nickname': album.artist.isEmpty ? firstTrack.artist : album.artist,
          'cover_url': (album.coverUrl ?? firstTrack.coverUrl)?.toString(),
        },
      );
    }
    final tracks = <Track>[];
    for (final raw in data['list'] as List) {
      final row = xmlyMap(raw);
      final offset = (page - 1) * pageSize + tracks.length + 1;
      final position = sparse
          ? xmlyPositive(row['officialPosition'])
          : (ascending ? offset : total - offset + 1);
      if (position == null)
        throw const XmlyException('invalid_catalogue', '专辑声音缺少已验证的序号');
      final value = Track.fromApi(
        {...row, if (total > 0) 'totalCount': total},
        album: album,
        position: position,
      );
      tracks.add(value);
    }
    _albums[number] = album;
    while (_albums.length > 512) {
      _albums.remove(_albums.keys.first);
    }
    for (final value in tracks) {
      _remember(value);
    }
    return AlbumPage(
      ascending: ascending,
      album: album,
      tracks: tracks,
      page: page,
      pageSize: pageSize,
      total: total,
    );
  }

  Future<Quota> _activity(String name, [int? seconds]) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._activity");
    return _activityLock.synchronized(() async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._activity.closure#1",
      );
      for (var attempt = 0; ; attempt++) {
        try {
          return await _activityOnce(name, seconds);
        } on XmlyException catch (error) {
          if (name != 'config' ||
              error.code != 'quota_query_repeated' ||
              attempt >= 3) {
            rethrow;
          }
          await _retryWait(
            Duration(seconds: 1 << attempt),
            Zone.current[_readPolicyKey] as _ReadPolicy?,
          );
        }
      }
    });
  }

  Future<Quota> _activityOnce(String name, int? seconds) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._activityOnce");
    final value = _requireAccount();
    final params = <String, String>{
      'deviceId': value.deviceId,
      'timestamp': '${DateTime.now().millisecondsSinceEpoch}',
      'uid': value.uid,
      if (seconds != null) 'duration': '$seconds',
    };
    final signature = XmlyCrypto.activitySignature(params);
    params.remove('uid');
    params['signature'] = signature;
    final result = await request(
      'POST',
      mobile,
      '/lite-mobile/audi/func/v1/$name',
      data: params,
    );
    final data = xmlyMap(result['data']);
    String decode(String field) {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._activityOnce.decode",
      );

      try {
        if (data[field] is! String) throw const FormatException();
        final plaintext = XmlyCrypto.decrypt(
          data[field] as String,
          XmlyCrypto.durationKey,
        );
        final divider = plaintext.lastIndexOf('|');
        if (divider < 0) throw const FormatException();
        final stamp = int.parse(plaintext.substring(divider + 1));
        if ((DateTime.now().millisecondsSinceEpoch - stamp).abs() >= 180000)
          throw const FormatException();
        return plaintext.substring(0, divider);
      } catch (error) {
        final failure = XmlyException('invalid_quota', '听时信息缺失或已过期');
        AppLog.instance.linkError(failure, error);
        throw failure;
      }
    }

    var newDevice = _quota?.newDevice ?? false;
    if (name == 'config') {
      final flag = decode('newDevice');
      if (!['true', 'false'].contains(flag))
        throw const XmlyException('invalid_quota', '设备授权信息无效');
      newDevice = flag == 'true';
    }
    final remaining = newDevice && !data.containsKey('availableListenDuration')
        ? 0
        : int.tryParse(decode('availableListenDuration'));
    if (remaining == null || remaining < 0)
      throw const XmlyException('invalid_quota', '听时余额无效');
    return _quota = Quota(
      remainingSeconds: remaining,
      newDevice: newDevice,
      checkedAt: DateTime.now(),
    );
  }

  Future<Quota> queryQuota() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.queryQuota");
    final policy = Zone.current[_readPolicyKey] as _ReadPolicy?;
    var query = _quotaQuery;
    if (query == null) {
      late final Future<Quota> shared;
      shared =
          runZoned(
            () {
              AppLog.instance.trace(
                "lib/api/xmly_client.dart::XmlyClient.queryQuota.closure#1",
              );
              return quotaReader?.call(this) ?? _activity('config');
            },
            zoneValues: {
              _readPolicyKey: policy == null
                  ? null
                  : _ReadPolicy(
                      policy.rateLimitRetries,
                      policy.minimumRateLimitDelay,
                      null,
                      null,
                    ),
            },
          ).whenComplete(() {
            AppLog.instance.trace(
              "lib/api/xmly_client.dart::XmlyClient.queryQuota.closure#2",
            );
            if (identical(_quotaQuery, shared)) _quotaQuery = null;
          });
      _quotaQuery = shared;
      query = shared;
    }
    return _readAttempt(query, CancelToken(), policy);
  }

  Future<Quota> debitSeconds(
    int seconds, {
    int? balanceBefore,
    String trackId = '',
  }) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.debitSeconds");

    if (seconds < 1 || seconds > 2147483647)
      throw const XmlyException(
        'invalid_duration',
        '听时必须为正整数秒',
        definitive: true,
      );
    return usageReporter?.call(this, seconds, balanceBefore!, trackId) ??
        _activity('report', seconds);
  }

  Future<Map<String, dynamic>> _info(String number, [Quota? reward]) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._info");

    if (accountAvailable && trackReader != null) {
      return trackReader!(this, number);
    }
    if (accountAvailable) {
      final params = <String, dynamic>{'device': 'android', 'trackId': number};
      if (reward != null)
        params.addAll({
          'a1': reward.newDevice ? '1' : '${reward.remainingSeconds}',
          'a2': '${DateTime.now().millisecondsSinceEpoch}',
          'a3': '0',
        });
      Map<String, dynamic> result;
      try {
        result = await request(
          'POST',
          mobile,
          '/fmobile-track/fmobile/track/v2/baseInfo',
          data: {'data': XmlyCrypto.encrypt(params, XmlyCrypto.playKey)},
          signed: true,
        );
      } on XmlyException catch (error) {
        if (error.code != 'login_expired' || reward != null) rethrow;
        return request(
          'GET',
          mobile,
          '/mobile/track/$number',
          account: false,
          query: {'device': 'android'},
        );
      }
      try {
        final decoded = jsonDecode(
          XmlyCrypto.decrypt(result['data'] as String, XmlyCrypto.playKey),
        );
        var info = decoded is Map ? decoded['trackInfo'] : null;
        if (info is String) info = jsonDecode(info);
        if (info is! Map) throw const FormatException();
        return xmlyMap(info);
      } catch (error) {
        final failure = XmlyException('invalid_authorization', '授权声音信息无效');
        AppLog.instance.linkError(failure, error);
        throw failure;
      }
    }
    return request(
      'GET',
      mobile,
      '/mobile/track/$number',
      account: false,
      query: {'device': 'android'},
    );
  }

  static void _matchingId(Map<String, dynamic> info, String number) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._matchingId");

    if ('${info['trackId'] ?? info['id'] ?? ''}' != number)
      throw const XmlyException(
        'id_mismatch',
        '返回的声音 ID 不匹配',
        definitive: true,
      );
  }

  Track _withCatalogueMetadata(Track value) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._withCatalogueMetadata",
    );

    final previous = _metadata[value.number];
    final sameAlbum =
        value.albumId.isNotEmpty && previous?.albumId == value.albumId;
    final total =
        xmlyPositive(value.raw['totalCount']) ??
        (sameAlbum ? xmlyPositive(previous!.raw['totalCount']) : null);
    final position =
        value.officialPosition ??
        (sameAlbum ? previous!.officialPosition : null);
    return Track.fromJson({
      ...value.toJson(),
      if (position != null) 'order_no': position,
      'raw': {
        ...value.raw,
        if (total != null) 'totalCount': total,
        if (position != null) 'officialPosition': position,
      },
    });
  }

  /// Official sound manuscript only, never the track's promotional introduction.
  /// Public web reads must not carry this client's mobile account credentials.
  Future<String?> fetchManuscript(String trackId) async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.fetchManuscript",
    );

    final number = xmlyIdentifier(trackId);
    final response = await request(
      'GET',
      searchOrigin,
      '/revision/track/simple',
      account: false,
      query: {'trackId': number},
    );
    final data = response['data'];
    final info = data is Map ? data['trackInfo'] : null;
    if (info is! Map) {
      throw const XmlyException('protocol', '文稿响应格式无效');
    }
    final track = xmlyMap(info);
    if (track.containsKey('trackId') || track.containsKey('id')) {
      _matchingId(track, number);
    }
    final lyric = track['lyric'], draft = track['draft'];
    if ((lyric != null && lyric is! String) ||
        (draft != null && draft is! String)) {
      throw const XmlyException('protocol', '文稿内容格式无效');
    }
    if (lyric is String && lyric.trim().isNotEmpty) return lyric;
    return draft is String && draft.trim().isNotEmpty ? draft : null;
  }

  Future<Track> track(String trackId, {bool force = false}) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.track");

    final number = xmlyIdentifier(trackId);
    final cached = _metadata[number];
    if (!force && cached != null) return cached;
    final info = await _info(number);
    _matchingId(info, number);
    final value = _withCatalogueMetadata(Track.fromApi(info));
    _remember(value);
    return value;
  }

  /// Validate a full paid authorization before it can enter the normal media
  /// probe/cache path. Sample metadata may coexist with an authorized full file.
  static ({Uri uri, String quality}) paidAudio(
    Map<String, dynamic> metadata, {
    required String trackId,
    required String albumId,
    required String uid,
  }) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.paidAudio");
    if (AppLog.instance.level == AppLogLevel.debug) {
      AppLog.instance.write(
        AppLogLevel.debug,
        'api',
        'XmlyClient.paidAudio parameters',
        localOnly: true,
        data: {'trackId': trackId},
      );
    }

    var stage = 'ret';
    try {
      if (metadata['ret'] != 0)
        throw const XmlyException(
          'permission_denied',
          '未获得付费声音的完整权限',
          definitive: true,
        );
      stage = 'track_id';
      _matchingId(metadata, xmlyIdentifier(trackId));
      stage = 'album_id';
      if ('${metadata['albumId'] ?? ''}' != xmlyIdentifier(albumId))
        throw const XmlyException(
          'id_mismatch',
          '返回的专辑 ID 不匹配',
          definitive: true,
        );
      stage = 'is_authorized';
      if (metadata['isAuthorized'] != true)
        throw const XmlyException(
          'permission_denied',
          '未获得付费声音的完整权限',
          definitive: true,
        );
      stage = 'preview_flags';
      if (metadata['isPreview'] == true || metadata['isTrial'] == true)
        throw const XmlyException(
          'preview_only',
          '仅获得试听音频，不能下载完整声音',
          definitive: true,
        );
      stage = 'paid_media_url';
      final url = XmlyCrypto.paidMediaUrl(metadata, uid: uid);
      stage = 'media_uri';
      final uri = mediaUri(url);
      stage = 'preview_path';
      if (uri.path.toLowerCase().contains('_preview_'))
        throw const XmlyException(
          'preview_only',
          '仅获得试听音频，不能下载完整声音',
          definitive: true,
        );
      // Official parseChargeJsonAndGetUrl selects the default 64-kbit resource,
      // not the requested quality or highestQualityLevel (which is only a ceiling).
      return (
        uri: uri,
        quality: uri.path.endsWith('.m4a') ? 'm4a_64' : 'mp3_64',
      );
    } on XmlyException catch (error, stack) {
      Error.throwWithStackTrace(
        _paidAuthorizationFailure(
          error,
          metadata,
          stage: stage,
          trackId: trackId,
          albumId: albumId,
        ),
        stack,
      );
    }
  }

  static XmlyException _paidAuthorizationFailure(
    XmlyException error,
    Map<String, dynamic> metadata, {
    required String stage,
    String? trackId,
    String? albumId,
  }) {
    AppLog.instance.trace(
      'lib/api/xmly_client.dart::XmlyClient._paidAuthorizationFailure',
    );

    Map<String, Object?> field(String key) {
      AppLog.instance.trace(
        'lib/api/xmly_client.dart::XmlyClient._paidAuthorizationFailure.field',
      );
      final value = metadata[key];
      return {
        'present': metadata.containsKey(key),
        'type': value.runtimeType.toString(),
        'isNull': value == null,
        if (value is String) 'length': value.length,
        if (value is String) 'empty': value.isEmpty,
        if (value is List) 'empty': value.isEmpty,
        if (value is Map) 'empty': value.isEmpty,
        if (key == 'duration')
          'valid':
              value is num &&
              value.isFinite &&
              value > 0 &&
              value <= 2147483647 &&
              value == value.toInt(),
        if (key == 'ret' &&
            (value is bool ||
                (value is num && value.isFinite && value.abs() <= 2147483647) ||
                (value is String &&
                    value.length <= 11 &&
                    RegExp(r'^-?[0-9]+$').hasMatch(value) &&
                    (int.tryParse(value)?.abs() ?? 2147483648) <= 2147483647)))
          'value': value,
        if (const ['isAuthorized', 'isPreview', 'isTrial'].contains(key) &&
            (value is bool ||
                (value is num && (value == 0 || value == 1)) ||
                (value is String &&
                    const ['true', 'false', '0', '1'].contains(value))))
          'value': value,
      };
    }

    bool? matches(Object? value, String? requested) {
      AppLog.instance.trace(
        'lib/api/xmly_client.dart::XmlyClient._paidAuthorizationFailure.matches',
      );
      if (requested == null) return null;
      final expected = requested.startsWith('xmly:')
          ? requested.substring(5)
          : requested;
      return (value is String || value is num) && '$value' == expected;
    }

    final failure = XmlyException(
      error.code,
      error.message,
      retryAfter: error.retryAfter,
      definitive: error.definitive,
      fingerprint: error.fingerprint,
      diagnostics: {
        ...?error.diagnostics,
        'paidAuthorization': {
          'method': 'GET',
          'endpoint': '/mobile/track/pay/{trackId}/ts-{timestamp}',
          'httpStatus': 200,
          'stage': stage,
          'trackMatches': matches(
            metadata['trackId'] ?? metadata['id'],
            trackId,
          ),
          'albumMatches': matches(metadata['albumId'], albumId),
          'fields': {
            for (final key in const [
              'ret',
              'isAuthorized',
              'isPreview',
              'isTrial',
              'trackId',
              'id',
              'albumId',
              'domain',
              'apiVersion',
              'fileId',
              'ep',
              'duration',
            ])
              key: field(key),
          },
        },
      },
    );
    AppLog.instance.linkError(failure, error);
    return failure;
  }

  static final _mediaRedirectPath = RegExp(
    r'^/mobile/redirect/free/play/[1-9][0-9]{0,18}(?:/[01])?$',
  );
  static Uri mediaUri(Object? value) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.mediaUri");

    if (value is! String ||
        value.length > 16384 ||
        RegExp(r'[\x00-\x1f]').hasMatch(value))
      throw const XmlyException('invalid_media', '音频地址无效');
    try {
      final uri = Uri.parse(value);
      final host = uri.host.toLowerCase();
      if (!['http', 'https'].contains(uri.scheme) ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          (uri.port != 80 && uri.port != 443))
        throw const FormatException();
      if (host == 'xmcdn.com' || host.endsWith('.xmcdn.com')) return uri;
      // The observed official media gateway has no query and must use HTTPS's default port.
      if (host == 'mobile.ximalaya.com' &&
          !uri.hasQuery &&
          _mediaRedirectPath.hasMatch(uri.path)) {
        return uri.replace(scheme: 'https', port: 443);
      }
      throw const FormatException();
    } on FormatException catch (error) {
      final failure = XmlyException(
        'invalid_media',
        '不受支持的音频来源',
        definitive: true,
      );
      AppLog.instance.linkError(failure, error);
      throw failure;
    }
  }

  static String _urlKey(String number, String quality) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._urlKey");
    return '$number:$quality';
  }

  /// Attach only after a credential transaction commits. Failed candidates must
  /// never load, write or revoke another mounted client's namespace.
  void attachUrlCache(String directory) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.attachUrlCache",
    );

    if (_closed || _expired || _urlCachePath != null) return;
    _urlCachePath = p.join(
      p.normalize(p.absolute(directory)),
      'urls.$cacheIdentity',
    );
    _urlCacheReady = _queueUrlCache(() async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.attachUrlCache.closure#1",
      );

      try {
        await _loadUrlCache();
      } finally {
        _urlCacheLoaded = true;
        _urlLoadInvalidations.clear();
      }
    });
    if (_discardUrlCacheLoad || _urlLoadInvalidations.isNotEmpty) {
      _saveUrlCache(revoke: true);
    } else if (_urls.values.any((entry) {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.attachUrlCache.closure#2",
      );
      return entry.verified;
    })) {
      _saveUrlCache();
    }
  }

  Future<void> _queueUrlCache(Future<void> Function() operation) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._queueUrlCache",
    );

    return _urlCacheWork = _urlCacheWork.then((_) async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._queueUrlCache.closure#1",
      );

      try {
        await operation();
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'url_cache',
          'URL cache operation failed',
          error: error,
          stackTrace: stack,
        );
        // Signed URLs are regenerable. Cache I/O must not damage app state or
        // turn an authorized download into a failed payment/playback operation.
      }
    });
  }

  /// Await pending local reads/writes before handing off a namespace or its lock.
  Future<void> flushUrlCache() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.flushUrlCache");
    return _urlCacheWork;
  }

  /// Explicit revocation, unlike close(). Safe to await after closing the client.
  Future<void> clearUrlCache() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.clearUrlCache");

    _invalidateUrls(null);
    return flushUrlCache();
  }

  File _urlCacheFile(int slot) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._urlCacheFile");
    return File('$_urlCachePath.$slot.json');
  }

  Future<void> _loadUrlCache() async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._loadUrlCache");

    Map<String, _CachedAudioUrl>? latest;
    var revision = 0;
    final now = DateTime.now();
    for (var slot = 0; slot < 2; slot++) {
      try {
        final file = _urlCacheFile(slot);
        if (!await file.exists() || await file.length() > _maxUrlCacheFile)
          continue;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in file.openRead(0, _maxUrlCacheFile + 1)) {
          bytes.add(chunk);
        }
        if (bytes.length > _maxUrlCacheFile) continue;
        final value = jsonDecode(utf8.decode(bytes.takeBytes()));
        if (value is! Map<String, dynamic> ||
            value['version'] != 1 ||
            value['namespace'] != cacheIdentity ||
            value['revision'] is! int ||
            (value['revision'] as int) < 0 ||
            value['entries'] is! List ||
            (value['entries'] as List).length > 512)
          continue;
        final entries = <String, _CachedAudioUrl>{};
        final seen = <String>{};
        for (final row in value['entries'] as List) {
          if (row is! Map ||
              row['track'] is! String ||
              row['quality'] is! String ||
              !_qualities.contains(row['quality']) ||
              !row.containsKey('deadline')) {
            throw const FormatException();
          }
          final number = xmlyIdentifier(row['track'] as String);
          if (number != row['track']) throw const FormatException();
          final quality = row['quality'] as String;
          final key = _urlKey(number, quality);
          if (!seen.add(key)) throw const FormatException();
          final uri = mediaUri(row['uri']);
          final expiry = row['deadline'];
          if (expiry != null &&
              (expiry is! int || expiry < 0 || expiry > 8640000000000000)) {
            throw const FormatException();
          }
          final deadline = _urlDeadline(
            uri,
            expiry == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(expiry as int),
          );
          Track? authorizedTrack;
          bool? requiresReward;
          if (row['authorizedTrack'] is Map && row['requiresReward'] is bool) {
            authorizedTrack = Track.fromJson(xmlyMap(row['authorizedTrack']));
            if (authorizedTrack.number != number) throw const FormatException();
            requiresReward = row['requiresReward'] as bool;
          }
          if (deadline == null || deadline.isAfter(now)) {
            entries[key] = _CachedAudioUrl(
              number,
              quality,
              uri,
              deadline,
              verified: true,
              authorizedTrack: authorizedTrack,
              requiresReward: requiresReward,
            );
          }
        }
        if (latest == null || (value['revision'] as int) > revision) {
          latest = entries;
          revision = value['revision'] as int;
        }
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'url_cache',
          'URL cache slot unavailable',
          error: error,
          stackTrace: stack,
        );
        /* Ignore either corrupt/unreadable slot independently. */
      }
    }
    _urlCacheRevision = revision;
    if (_closed || _expired || _discardUrlCacheLoad || latest == null) return;
    for (final entry in latest.entries) {
      // Track/lease invalidations issued while this read was pending win over
      // disk. Unrelated tracks survive a concurrent force refresh.
      if (!_urlLoadInvalidations.contains(entry.key))
        _urls.putIfAbsent(entry.key, () {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._loadUrlCache.closure#1",
          );
          return entry.value;
        });
    }
    while (_urls.length > 512) {
      _urls.remove(_urls.keys.first);
    }
  }

  void _saveUrlCache({bool revoke = false}) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._saveUrlCache");

    if (_urlCachePath == null) return;
    unawaited(
      _queueUrlCache(() async {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient._saveUrlCache.closure#1",
        );

        var removed = true;
        if (revoke) {
          // Both generations must lose revoked leases; otherwise a corrupt newest
          // slot could resurrect one from the previous generation on restart.
          for (var slot = 0; slot < 2; slot++) {
            for (final file in [
              _urlCacheFile(slot),
              File('${_urlCacheFile(slot).path}.tmp'),
            ]) {
              try {
                if (await file.exists()) await file.delete();
              } catch (error, stack) {
                AppLog.instance.write(
                  AppLogLevel.warning,
                  'url_cache',
                  'URL cache cleanup failed',
                  error: error,
                  stackTrace: stack,
                );
                removed = false;
              }
            }
          }
        }
        if (revoke &&
            removed &&
            _urls.values.every((entry) {
              AppLog.instance.trace(
                "lib/api/xmly_client.dart::XmlyClient._saveUrlCache.closure#1.closure#1",
              );
              return !entry.verified;
            }))
          return;
        // On failed deletion, empty/clean generations are also best-effort
        // tombstones. Nothing here is an entitlement or part of the usage ledger.
        for (var count = 0; count < (revoke ? 2 : 1); count++) {
          try {
            await _writeUrlCache();
          } catch (error, stack) {
            AppLog.instance.write(
              AppLogLevel.warning,
              'url_cache',
              'URL cache write failed',
              error: error,
              stackTrace: stack,
            );
            /* Keep the last readable slot. */
          }
        }
      }),
    );
  }

  Future<void> _writeUrlCache() async {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._writeUrlCache",
    );

    final revision = _urlCacheRevision + 1;
    final now = DateTime.now();
    final bytes = utf8.encode(
      jsonEncode({
        'version': 1,
        'namespace': cacheIdentity,
        'revision': revision,
        'entries': [
          for (final entry in _urls.values)
            if (entry.verified &&
                (entry.deadline == null || entry.deadline!.isAfter(now)))
              {
                'track': entry.number,
                'quality': entry.quality,
                'uri': entry.uri.toString(),
                'deadline': entry.deadline?.millisecondsSinceEpoch,
                if (entry.authorizedTrack != null &&
                    entry.requiresReward != null)
                  'authorizedTrack': entry.authorizedTrack!.toJson(),
                if (entry.authorizedTrack != null &&
                    entry.requiresReward != null)
                  'requiresReward': entry.requiresReward,
              },
        ],
      }),
    );
    if (bytes.length > _maxUrlCacheFile) return;
    final target = _urlCacheFile(revision % 2);
    await target.parent.create(recursive: true);
    final temporary = File('${target.path}.tmp');
    await temporary.writeAsBytes(bytes, flush: true);
    if (await target.exists()) await target.delete();
    await temporary.rename(target.path);
    _urlCacheRevision = revision;
  }

  static DateTime? _urlDeadline(Uri uri, [DateTime? deadline]) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._urlDeadline");

    for (final entry in uri.queryParametersAll.entries) {
      if (![
        'expires',
        'expire',
        'expiration',
        'deadline',
        'e',
      ].contains(entry.key.toLowerCase()))
        continue;
      for (final value in entry.value) {
        var expires = double.tryParse(value);
        if (expires == null || !expires.isFinite) continue;
        if (expires > 1000000000000) expires /= 1000;
        if (expires > 1000000000) {
          final expiry = DateTime.fromMillisecondsSinceEpoch(
            min(expires * 1000 - 5000, 8640000000000000).toInt(),
          );
          if (deadline == null || expiry.isBefore(deadline)) deadline = expiry;
        }
      }
    }
    return deadline;
  }

  Future<ResolvedAudio> resolve(
    String trackId, {
    bool force = false,
    bool preferCached = false,
    String? quality,
    int mediaAuthRetries = 3,
    bool Function()? isActive,
  }) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.resolve");
    if (AppLog.instance.level == AppLogLevel.debug) {
      AppLog.instance.write(
        AppLogLevel.debug,
        'api',
        'XmlyClient.resolve parameters',
        localOnly: true,
        data: {
          'trackId': trackId,
          'quality': quality ?? this.quality,
          'force': force,
          'preferCached': preferCached,
        },
      );
    }
    return HttpLogOperation.run('audio_resolve', () {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.resolve.closure#1",
      );
      return _resolveLock.synchronized(() async {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient.resolve.closure#1.closure#1",
        );

        if (mediaAuthRetries < 0 || mediaAuthRetries > 3)
          throw const XmlyException('invalid_retry', '音频授权重试次数无效');
        var sessionRetries = 0;
        for (var attempt = 0; ; attempt++) {
          if (isActive != null && !isActive())
            throw const XmlyException('cache_source_changed', '音频来源已变化');
          final token = credentials?.token;
          try {
            return await _resolveOnce(
              trackId,
              force: force || attempt > 0,
              preferCached: preferCached && attempt == 0,
              quality: quality,
            );
          } on XmlyException catch (error) {
            final sessionChanged =
                error.code == 'cache_source_changed' &&
                credentials?.token != token;
            if (sessionChanged && sessionRetries++ == 0) {
              attempt--;
              continue;
            }
            if (externallyRetried ||
                error.code != 'media_unauthorized' ||
                attempt >= mediaAuthRetries)
              rethrow;
          }
        }
      });
    }, context: {'trackId': trackId, 'quality': quality ?? this.quality});
  }

  /// Only for a task with a matching, confirmed, non-historical debit receipt.
  /// Reuses an already verified lease; never obtains a new authorization.
  Future<ResolvedAudio?> cachedPrepaidAudio(String trackId, {String? quality}) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient.cachedPrepaidAudio",
    );
    return HttpLogOperation.run('cached_audio', () {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient.cachedPrepaidAudio.closure#1",
      );
      return _resolveLock.synchronized(() async {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient.cachedPrepaidAudio.closure#1.closure#1",
        );

        final requestedQuality = quality ?? this.quality;
        if (requestedQuality != 'auto' &&
            !_qualities.contains(requestedQuality)) {
          throw const XmlyException(
            'invalid_quality',
            '音质设置无效',
            definitive: true,
          );
        }
        final number = xmlyIdentifier(trackId);
        final epoch = _urlEpoch;
        final token = credentials?.token;
        await _urlCacheReady;
        if (_closed || !accountAvailable || epoch != _urlEpoch) return null;
        for (final candidateQuality
            in requestedQuality == 'auto' ? _qualities : [requestedQuality]) {
          final key = _urlKey(number, candidateQuality);
          final entry = _urls[key];
          if (entry == null ||
              !entry.verified ||
              entry.authorizedTrack == null ||
              entry.requiresReward != true ||
              (entry.deadline != null &&
                  !entry.deadline!.isAfter(DateTime.now()))) {
            continue;
          }
          final track = entry.authorizedTrack!;
          final ResolvedAudio audio;
          try {
            audio = await _resolvedAudio(entry, track, true);
          } on XmlyException catch (error) {
            if (error.code == 'media_unauthorized' ||
                (error.code == 'cache_source_changed' &&
                    credentials?.token != token))
              return null;
            rethrow;
          }
          if (_closed ||
              !accountAvailable ||
              epoch != _urlEpoch ||
              !identical(_urls[key], entry) ||
              (entry.deadline != null &&
                  !entry.deadline!.isAfter(DateTime.now()))) {
            return null;
          }
          _remember(track);
          return audio;
        }
        return null;
      });
    }, context: {'trackId': trackId, 'quality': quality ?? this.quality});
  }

  Future<ResolvedAudio> _resolveOnce(
    String trackId, {
    required bool force,
    required bool preferCached,
    String? quality,
  }) async {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient._resolveOnce");

    if (_closed)
      throw const XmlyException('client_closed', '连接已关闭', definitive: true);
    final requestedQuality = quality ?? this.quality;
    if (requestedQuality != 'auto' && !_qualities.contains(requestedQuality)) {
      throw const XmlyException('invalid_quality', '音质设置无效', definitive: true);
    }
    final number = xmlyIdentifier(trackId);
    if (force) {
      _invalidateUrls(
        number,
        quality: requestedQuality == 'auto' ? null : requestedQuality,
      );
      await flushUrlCache();
    }
    await _checkRead(Zone.current[_readPolicyKey] as _ReadPolicy?);
    final epoch = _urlEpoch;
    await _urlCacheReady;
    if (_closed)
      throw const XmlyException('client_closed', '连接已关闭', definitive: true);
    if (preferCached &&
        !force &&
        !_expired &&
        (credentials == null || accountAvailable) &&
        epoch == _urlEpoch) {
      for (final candidateQuality
          in requestedQuality == 'auto' ? _qualities : [requestedQuality]) {
        final key = _urlKey(number, candidateQuality);
        final entry = _urls[key];
        if (entry == null ||
            !entry.verified ||
            entry.authorizedTrack == null ||
            entry.requiresReward == null ||
            (entry.deadline != null &&
                !entry.deadline!.isAfter(DateTime.now())))
          continue;
        final track = entry.authorizedTrack!;
        if ((credentials == null && entry.requiresReward!) ||
            (!entry.requiresReward! &&
                track.isPaid != false &&
                track.isAuthorized != true))
          continue;
        if (entry.requiresReward!) {
          _requireAccount();
          final quota = await queryQuota();
          if (!quota.newDevice &&
              !quotaIsFree(quota) &&
              quota.remainingSeconds <= 0)
            throw const XmlyException(
              'insufficient_quota',
              '听时不足，请前往官方 App 获取听时',
              definitive: true,
            );
        }
        // Revocation/expiry while awaiting quota must win over this lease.
        if (_closed ||
            _expired ||
            (credentials != null && !accountAvailable) ||
            epoch != _urlEpoch ||
            !identical(_urls[key], entry) ||
            (entry.deadline != null &&
                !entry.deadline!.isAfter(DateTime.now())))
          break;
        _remember(track);
        return await _resolvedAudio(entry, track, entry.requiresReward!);
      }
    }
    var info = await _info(number);
    _matchingId(info, number);
    Quota? reward;
    if (((info['isPaid'] ?? info['is_paid']) != false &&
            info['isAuthorized'] != true) ||
        (mainApp && '${info['permissionSource']}' == '107')) {
      _requireAccount();
      reward = await queryQuota();
      if (!reward.newDevice &&
          !quotaIsFree(reward) &&
          reward.remainingSeconds <= 0)
        throw const XmlyException(
          'insufficient_quota',
          '听时不足，请前往官方 App 获取听时',
          definitive: true,
        );
      info = await _info(number, reward);
      _matchingId(info, number);
    }
    if (info['isPreview'] == true || info['isTrial'] == true)
      throw const XmlyException(
        'preview_only',
        '仅获得试听音频，不能下载完整声音',
        definitive: true,
      );
    final track = _withCatalogueMetadata(Track.fromApi(info));
    final candidates = <String, Uri>{};
    void add(
      String type,
      Object? value, {
      bool encrypted = false,
      Object? version,
    }) {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._resolveOnce.add",
      );

      if (value is! String || value.isEmpty || candidates.containsKey(type))
        return;
      final decoded =
          encrypted &&
              !value.startsWith('https://') &&
              !value.startsWith('http://')
          ? XmlyCrypto.playUrl(value, version, mainApp: mainApp)
          : value;
      candidates[type] = mediaUri(decoded);
    }

    add('mp3_64', info['playUrl64']);
    add('mp3_32', info['playUrl32']);
    if (credentials != null) {
      Object? urls = info['playUrlList'];
      if (urls is String) {
        try {
          urls = jsonDecode(urls);
        } catch (error) {
          final failure = XmlyException('invalid_media', '音频列表格式无效');
          AppLog.instance.linkError(failure, error);
          throw failure;
        }
      }
      if (urls != null && urls is! List)
        throw const XmlyException('invalid_media', '音频列表格式无效');
      if (urls is List) {
        for (final item in urls) {
          if (item is Map &&
              item['type'] is String &&
              _qualities.contains((item['type'] as String).toLowerCase()))
            add(
              (item['type'] as String).toLowerCase(),
              item['url'],
              encrypted: true,
              version: item['version'],
            );
        }
      }
    }
    if (candidates.isEmpty &&
        accountAvailable &&
        (info['isPaid'] ?? info['is_paid']) != false) {
      final metadata = await request(
        'GET',
        paidOrigin,
        '/mobile/track/pay/$number/ts-${DateTime.now().millisecondsSinceEpoch}',
        query: {'device': 'android'},
      );
      final paid = paidAudio(
        metadata,
        trackId: number,
        albumId: track.albumId,
        uid: _requireAccount().uid,
      );
      candidates[paid.quality] = paid.uri;
    }
    if (candidates.isEmpty)
      throw const XmlyException(
        'permission_denied',
        '当前没有获得完整音频地址，请检查听时与版权权限',
        definitive: true,
      );
    final chosen =
        requestedQuality != 'auto' && candidates.containsKey(requestedQuality)
        ? requestedQuality
        : _qualities.firstWhere(candidates.containsKey);
    final uri = candidates[chosen]!;
    final key = _urlKey(number, chosen);
    final cached = _urls[key];
    // We have just obtained fresh authority. Only the explicit preferCached
    // branch may select an old lease; its URL cannot override this response.
    final entry = _CachedAudioUrl(number, chosen, uri, _urlDeadline(uri));
    // An invalidation during authorization must not repopulate the session cache.
    if (!_closed &&
        !_expired &&
        epoch == _urlEpoch &&
        !identical(cached, entry)) {
      _urls[key] = entry;
      var evictedVerified = false;
      while (_urls.length > 512) {
        evictedVerified =
            _urls.remove(_urls.keys.first)!.verified || evictedVerified;
      }
      if (evictedVerified || cached?.verified == true) _saveUrlCache();
    }
    _remember(track);
    if (!_closed &&
        !_expired &&
        epoch == _urlEpoch &&
        identical(_urls[key], entry)) {
      entry.authorizedTrack = track;
      entry.requiresReward = reward != null;
      if (entry.verified) _saveUrlCache();
    }
    return await _resolvedAudio(entry, track, reward != null);
  }

  Future<ResolvedAudio> _resolvedAudio(
    _CachedAudioUrl entry,
    Track track,
    bool requiresReward,
  ) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._resolvedAudio",
    );
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1",
      );

      final key = _urlKey(entry.number, entry.quality);
      final audio = ResolvedAudio(
        uri: entry.uri,
        expiresAt: entry.deadline,
        requiresReward: requiresReward,
        track: track,
        actualQuality: entry.quality,
        accountIdentity: identity,
        cacheFinalUri: (finalUri) {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#1",
          );

          final validated = mediaUri(finalUri.toString());
          final deadline = _urlDeadline(validated, entry.deadline);
          if (!_closed && !_expired && identical(_urls[key], entry)) {
            if (deadline != null && !deadline.isAfter(DateTime.now())) {
              _invalidateLease(key, entry);
            } else if (!entry.verified ||
                entry.uri != validated ||
                entry.deadline != deadline) {
              entry.uri = validated;
              entry.deadline = deadline;
              entry.verified = true;
              _saveUrlCache();
            }
          }
          return deadline;
        },
        invalidateCachedUri: () {
          AppLog.instance.trace(
            "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#2",
          );

          _invalidateLease(key, entry);
        },
      );
      final host = audio.uri.host.toLowerCase();
      if (!host.startsWith('audiopay') || !host.endsWith('.xmcdn.com'))
        return audio;
      final policy = Zone.current[_readPolicyKey] as _ReadPolicy?;
      await _checkRead(policy);
      var uri = audio.uri;
      final epoch = _urlEpoch;
      var redirects = 0, rateRetries = 0;
      while (true) {
        final cancel = CancelToken();
        final diagnostic = HttpLogAttempt(
          account: identity,
          method: 'GET',
          url: uri.toString(),
        );
        try {
          final next = await _readAttempt(
            Future.any<Uri?>([
              (() async {
                AppLog.instance.trace(
                  "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#3",
                );

                uri = mediaUri(uri.toString());
                final options = Options(
                  method: 'GET',
                  headers: const {
                    'User-Agent': 'XMPlus/1.0',
                    'Accept': 'audio/*, application/octet-stream',
                    'Accept-Encoding': 'identity',
                    'Range': 'bytes=0-11',
                  },
                  responseType: ResponseType.stream,
                  followRedirects: false,
                  maxRedirects: 0,
                  validateStatus: (_) {
                    AppLog.instance.trace(
                      "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#3.closure#1",
                    );
                    return true;
                  },
                  receiveTimeout: const Duration(seconds: 10),
                  sendTimeout: const Duration(seconds: 10),
                ).compose(_dio.options, uri.toString(), cancelToken: cancel);
                // Never reuse API cookies, tickets, or caller-supplied media headers.
                diagnostic.requestHeaders = options.headers;
                diagnostic.started();
                final response = await _dio.fetch<ResponseBody>(options);
                final status = response.statusCode ?? 0;
                diagnostic.status = status;
                diagnostic.responseHeaders = response.headers.map;
                diagnostic.completeness = '仅探测音频前缀，未下载完整响应体';
                diagnostic.responseIsBinary = true;
                diagnostic.responseByteCount = 0;
                if ([301, 302, 303, 307, 308].contains(status)) {
                  final location = response.headers.value('location');
                  if (location == null || location.isEmpty || redirects >= 5)
                    throw const XmlyException('invalid_media', '音频重定向过多或无效');
                  try {
                    final next = mediaUri(uri.resolve(location).toString());
                    diagnostic.succeeded();
                    return next;
                  } on FormatException catch (error, stack) {
                    await diagnostic.fail(error, stack);
                    final failure = XmlyException('invalid_media', '音频重定向地址无效');
                    AppLog.instance.linkError(failure, error);
                    throw failure;
                  }
                }
                final bytes = BytesBuilder(copy: false);
                diagnostic.responseBytes = bytes.toBytes;
                final successful = status == 200 || status == 206;
                final limit = successful ? 12 : 4096;
                final body = response.data;
                if (body != null) {
                  await for (final chunk in body.stream) {
                    final count = min(chunk.length, limit - bytes.length);
                    if (count > 0)
                      bytes.add(Uint8List.sublistView(chunk, 0, count));
                    if (bytes.length == limit) break;
                  }
                }
                if (status == 429) {
                  _rateLimit(
                    uri.origin,
                    _retryAfter(response.headers.value('retry-after')),
                  );
                }
                if (!successful)
                  throw XmlyException(
                    status == 401 || status == 403
                        ? 'media_unauthorized'
                        : 'media_http',
                    status == 401 || status == 403
                        ? '音频授权已失效，请重新获取'
                        : '音频请求返回 HTTP $status',
                  );
                final type = (response.headers.value('content-type') ?? '')
                    .split(';')
                    .first
                    .trim()
                    .toLowerCase();
                if (!(type.startsWith('audio/') ||
                    type.startsWith('video/') ||
                    type == 'application/octet-stream' ||
                    type == 'binary/octet-stream' ||
                    type == 'application/ogg' ||
                    type.isEmpty))
                  throw const XmlyException('invalid_media', '响应不是音频，未缓存错误页面');
                final prefix = bytes.takeBytes();
                diagnostic.responseBytes = () {
                  AppLog.instance.trace(
                    "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#3.closure#2",
                  );
                  return prefix;
                };
                diagnostic.responseByteCount = prefix.length;
                bool text(int offset, String value) {
                  AppLog.instance.trace(
                    "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#3.text",
                  );

                  if (prefix.length < offset + value.length) return false;
                  for (var i = 0; i < value.length; i++) {
                    if (prefix[offset + i] != value.codeUnitAt(i)) return false;
                  }
                  return true;
                }

                if (!(text(0, 'ID3') ||
                    text(0, 'fLaC') ||
                    text(0, 'OggS') ||
                    (text(0, 'RIFF') && text(8, 'WAVE')) ||
                    text(4, 'ftyp') ||
                    (prefix.length >= 4 &&
                        prefix[0] == 0xff &&
                        (((prefix[1] & 0xe0) == 0xe0 &&
                                (prefix[1] & 0x06) != 0 &&
                                (prefix[2] & 0xf0) != 0xf0 &&
                                (prefix[2] & 0xf0) != 0 &&
                                (prefix[2] & 0x0c) != 0x0c) ||
                            ((prefix[1] & 0xf6) == 0xf0 &&
                                (prefix[2] & 0x3c) != 0x3c)))))
                  throw const XmlyException(
                    'invalid_media',
                    '响应不是可识别的音频，未缓存错误页面',
                  );
                if (status == 206 &&
                    !RegExp(
                      r'^bytes 0-[0-9]+/(?:[0-9]+|\*)$',
                    ).hasMatch(response.headers.value('content-range') ?? ''))
                  throw const XmlyException('invalid_media', '音频范围响应无效');
                diagnostic.succeeded();
                return null;
              })(),
              _closeSignal.future.then<Uri?>((_) {
                AppLog.instance.trace(
                  "lib/api/xmly_client.dart::XmlyClient._resolvedAudio.closure#1.closure#4",
                );

                throw const XmlyException(
                  'client_closed',
                  '连接已关闭',
                  definitive: true,
                );
              }),
            ]),
            cancel,
            policy,
          ).timeout(const Duration(seconds: 25));
          if (_closed)
            throw const XmlyException(
              'client_closed',
              '连接已关闭',
              definitive: true,
            );
          if (_expired || epoch != _urlEpoch || !identical(_urls[key], entry))
            throw const XmlyException('cache_source_changed', '音频来源已变化，请重新获取');
          if (next != null) {
            redirects++;
            uri = next;
            continue;
          }
          audio.rememberFinalUri(uri);
          return audio;
        } catch (error, stack) {
          cancel.cancel();
          if (error is XmlyException &&
              error.code == 'media_unauthorized' &&
              identical(_urls[key], entry)) {
            // A rejected track authorization cannot fall back to a cached
            // sibling quality. Revoke even if the caller stopped the probe.
            _invalidateUrls(entry.number);
          }
          if (_closed || policy?.stopped == true) {
            diagnostic.cancelled(error);
            await _checkRead(policy);
          }
          if (error is XmlyException && error.code == 'rate_limited') {
            await diagnostic.fail(error, stack, promptUser: false);
            if (externallyRetried ||
                rateRetries++ >= (policy?.rateLimitRetries ?? 4))
              rethrow;
            final server = error.retryAfter ?? Duration.zero;
            final minimum = policy?.minimumRateLimitDelay ?? Duration.zero;
            await _retryWait(server > minimum ? server : minimum, policy);
            continue;
          }
          _invalidateLease(key, entry);
          if (error is! XmlyException) diagnostic.transportError = '$error';
          await diagnostic.fail(
            error,
            stack,
            promptUser:
                !(error is XmlyException && error.code == 'media_unauthorized'),
          );
          await _checkRead(policy);
          if (error is XmlyException) rethrow;
          final failure = XmlyException('network', '音频地址请求失败或超时');
          AppLog.instance.linkError(failure, error);
          throw failure;
        } finally {
          // Dio's stream wrapper must also cancel its underlying HTTP response.
          cancel.cancel();
        }
      }
    });
  }

  void _invalidateLease(String key, _CachedAudioUrl entry) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._invalidateLease",
    );

    if (_closed || !identical(_urls[key], entry)) return;
    _urlEpoch++;
    _urls.remove(key);
    if (!_urlCacheLoaded) _urlLoadInvalidations.add(key);
    _saveUrlCache(revoke: true);
  }

  void _invalidateUrls(String? number, {String? quality}) {
    AppLog.instance.trace(
      "lib/api/xmly_client.dart::XmlyClient._invalidateUrls",
    );

    _urlEpoch++;
    if (number == null) {
      _urls.clear();
      _discardUrlCacheLoad = true;
      _urlLoadInvalidations.clear();
    } else {
      _urls.removeWhere((_, entry) {
        AppLog.instance.trace(
          "lib/api/xmly_client.dart::XmlyClient._invalidateUrls.closure#1",
        );
        return entry.number == number &&
            (quality == null || entry.quality == quality);
      });
      if (!_urlCacheLoaded) {
        for (final candidate in quality == null ? _qualities : [quality]) {
          _urlLoadInvalidations.add(_urlKey(number, candidate));
        }
      }
    }
    _saveUrlCache(revoke: true);
  }

  void invalidate([String? trackId]) {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.invalidate");

    if (_closed) return;
    _invalidateUrls(
      trackId == null || trackId.isEmpty ? null : xmlyIdentifier(trackId),
    );
  }

  void close() {
    AppLog.instance.trace("lib/api/xmly_client.dart::XmlyClient.close");

    if (_closed) return;
    _closed = true;
    if (!_closeSignal.isCompleted) _closeSignal.complete();
    _urlEpoch++;
    _dio.close(force: true);
    _metadata.clear();
    _albums.clear();
    // Keep the last validated leases for queued writes; callers drain before
    // releasing AppStorage's lock. Old callbacks cannot write after close.
  }
}

class _ReadPolicy {
  _ReadPolicy(
    this.rateLimitRetries,
    this.minimumRateLimitDelay,
    Future<void>? cancelled,
    this.checkpoint,
  ) {
    AppLog.instance.trace("lib/api/xmly_client.dart::_ReadPolicy.new");

    this.cancelled = cancelled?.then((_) {
      AppLog.instance.trace(
        "lib/api/xmly_client.dart::_ReadPolicy.new.closure#1",
      );

      stopped = true;
    });
  }
  final int rateLimitRetries;
  final Duration minimumRateLimitDelay;
  late final Future<void>? cancelled;
  final Future<void> Function()? checkpoint;
  bool stopped = false;
}

class _BalanceChanges {
  final lock = Lock();
  int users = 0;
}

class _CachedAudioUrl {
  Uri uri;
  DateTime? deadline;
  final String number, quality;
  bool verified;
  Track? authorizedTrack;
  bool? requiresReward;
  _CachedAudioUrl(
    this.number,
    this.quality,
    this.uri,
    this.deadline, {
    this.verified = false,
    this.authorizedTrack,
    this.requiresReward,
  }) {
    AppLog.instance.trace("lib/api/xmly_client.dart::_CachedAudioUrl.new");
  }
}

class _RetryableStatus implements Exception {}
