// Protocol constants ported from xmly/client.py (AGPL-3.0-or-later).
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as aes;

import '../models/xmly_models.dart';
import "../services/app_log.dart";

class XmlyCrypto {
  static final List<int> playKey = List.unmodifiable(
    _hex('bf56792c145e706d1dd26c04feba6a8c'),
  );
  static final List<int> durationKey = List.unmodifiable(
    ascii.encode('jkq1hsksjxg4mf2y'),
  );
  static final _ticketMaterial = _hex(
    'b0b1a8ac34e66efa95c7f4157cf8b6ba33dfc2075e41fb964f2e12dcaa',
  );
  static const _activityMaterial = 'q35435432sadks2i3546p2ndkcaqiwurhqfebt4kn';
  static List<int> _hex(String value) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto._hex");
    return [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
  }

  static aes.Encrypter _cipher(List<int> key) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto._cipher");
    return aes.Encrypter(
      aes.AES(
        aes.Key(Uint8List.fromList(key)),
        mode: aes.AESMode.ecb,
        padding: 'PKCS7',
      ),
    );
  }

  static String encrypt(Map<String, dynamic> value, List<int> key) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.encrypt");

    final raw = utf8.encode(jsonEncode(value));
    if (raw.length > 2 * 1024 * 1024)
      throw const XmlyException('invalid_encoding', '协议数据过大');
    final encoded = base64Url.encode(_cipher(key).encryptBytes(raw).bytes);
    return '${[for (var i = 0; i < encoded.length; i += 76) encoded.substring(i, min(i + 76, encoded.length))].join('\n')}\n';
  }

  static String decrypt(String value, List<int> key) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.decrypt");

    try {
      if (value.length > 4 * 1024 * 1024) throw const FormatException();
      final text = value.replaceAll('\r', '').replaceAll('\n', '');
      if (!RegExp(r'^[A-Za-z0-9+/_\-]*={0,2}$').hasMatch(text))
        throw const FormatException();
      final bytes = base64.decode(base64.normalize(text));
      if (bytes.isEmpty || bytes.length % 16 != 0)
        throw const FormatException();
      return utf8.decode(
        _cipher(key).decryptBytes(aes.Encrypted(bytes)),
        allowMalformed: false,
      );
    } catch (_) {
      throw const XmlyException('invalid_encoding', '喜马拉雅播放协议解码失败，可能需要更新客户端协议');
    }
  }

  // Official PlayUrlUtil: playUrlList version 2 uses libencrypt.so
  // cYWOoJESuO, other versions AES with the app's play_url_key.
  static final _mainPlayKey = List<int>.unmodifiable(
    _hex('5776f21b9e9911388aacfe448068f16a'),
  );
  static final _playUrlXor = _hex(
    '802246a09acfc6ac4f546b03257e04735a046e0a51540adcc4f1678d95b95f31',
  );
  static final _playUrlTable = _hex(
    '2eb9c9b8b136d3bc3fde7c4ea5b3dcc12c4f7b85bba91b1e549757ad1c4aa70f'
    '88b73ce8a3385e89288fac761d064098326d046ed9525b25eb8d9eae87932105'
    'da3d7ed6724d0366f6f7a0ab3ea8efccbfaf81496333b0ed83ec4362a1fa2a9c'
    'f54126753714cde16c64695f9948e7650e95b44723d5e3085642349f15177819'
    '7f9a1f5ac63b29b6a261d8f2ea44cff1f90bee0c2f531a6baac86fe4167782e0'
    '866a119bdd7a597110ca740024fe84fcd1df399df33a27f413fbc7075dbec47d'
    'c39073352b5179ff0d9692708e91678b5c4601d7e64b80dbcb0930bd60d2f00a'
    'a60255ba20e5e250c22db5cec0f84c4531b2d09412d42268a4c58afd18e98c58',
  );

  static String playUrl(String value, Object? version, {bool mainApp = false}) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.playUrl");

    if ('$version' == '2') {
      try {
        final text = value.replaceAll('\r', '').replaceAll('\n', '');
        final raw = base64.decode(base64.normalize(text));
        final size = raw.length - 16;
        if (size <= 0) throw const FormatException();
        final url = utf8.decode([
          for (var i = 0; i < size; i++)
            _playUrlTable[raw[i]] ^ _playUrlXor[i % 32] ^ raw[size + i % 16],
        ]);
        if (url.startsWith('http')) return url;
      } on FormatException catch (_) {}
    }
    if (!mainApp) return decrypt(value, playKey);
    try {
      return decrypt(value, _mainPlayKey);
    } on XmlyException catch (_) {
      // Keep the previous lite-key behaviour if the main key ever differs.
      return decrypt(value, playKey);
    }
  }

  // Lite EncryptUtil.decryptByKey2 / decryptRc4ByPublicKeyN. Unlike the
  // web protocol, mobile fileId is AES encrypted and seed is not used.
  static final _paidFileKey = List<int>.unmodifiable(
    _hex('6130516e6a54614139596963526a3748'),
  );
  static final _paidEpKey = List<int>.unmodifiable(
    ascii.encode('MZe3GV3txvMOKb1p'),
  );

  /// Reconstruct the official mobile paid-media URL; uid is the listening
  /// account, not the uploader uid in the paid metadata response.
  static String paidMediaUrl(
    Map<String, dynamic> metadata, {
    required String uid,
  }) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.paidMediaUrl");

    try {
      final fileId = metadata['fileId'], ep = metadata['ep'];
      final domain = metadata['domain'], version = metadata['apiVersion'];
      final duration = metadata['duration'];
      if (fileId is! String ||
          ep is! String ||
          domain is! String ||
          version is! String ||
          fileId.length > 16384 ||
          ep.length > 16384 ||
          domain.length > 1024 ||
          !RegExp(r'^[0-9]+\.[0-9]+\.[0-9]+$').hasMatch(version) ||
          duration is! num ||
          !duration.isFinite ||
          duration <= 0 ||
          duration > 2147483647 ||
          duration != duration.toInt()) {
        throw const FormatException();
      }
      final origin = Uri.parse(domain);
      if (!['http', 'https'].contains(origin.scheme) ||
          origin.host.isEmpty ||
          origin.userInfo.isNotEmpty ||
          origin.hasQuery ||
          origin.hasFragment ||
          (origin.path.isNotEmpty && origin.path != '/') ||
          (origin.port != 80 && origin.port != 443)) {
        throw const FormatException();
      }
      final filename = decrypt(fileId, _paidFileKey).trim();
      if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9/_.-]*\.(?:m4a|mp3)$')
              .hasMatch(filename) ||
          filename.split('/').any((part) {
            AppLog.instance.trace(
              "lib/api/xmly_crypto.dart::XmlyCrypto.paidMediaUrl.closure#1",
            );
            return part.isEmpty || part == '.' || part == '..';
          })) {
        throw const FormatException();
      }
      if (!RegExp(r'^[A-Za-z0-9+/_\-]*={0,2}$').hasMatch(ep))
        throw const FormatException();
      final bytes = base64.decode(base64.normalize(ep));
      if (bytes.isEmpty) throw const FormatException();
      final state = Uint8List(256);
      for (var i = 0; i < 256; i++) state[i] = i;
      var j = 0;
      for (var i = 0; i < 256; i++) {
        j = (j + state[i] + _paidEpKey[i % _paidEpKey.length]) & 255;
        final swap = state[i];
        state[i] = state[j];
        state[j] = swap;
      }
      var i = 0;
      j = 0;
      for (var n = 0; n < bytes.length; n++) {
        i = (i + 1) & 255;
        j = (j + state[i]) & 255;
        final swap = state[i];
        state[i] = state[j];
        state[j] = swap;
        bytes[n] ^= state[(state[i] + state[j]) & 255];
      }
      final parts = utf8.decode(bytes, allowMalformed: false).trim().split('-');
      if (parts.length != 4 ||
          parts.any((part) {
            AppLog.instance.trace(
              "lib/api/xmly_crypto.dart::XmlyCrypto.paidMediaUrl.closure#2",
            );
            return part.isEmpty;
          }) ||
          !RegExp(r'^[a-fA-F0-9]{32}$').hasMatch(parts[1]) ||
          !RegExp(r'^[0-9]{10,20}$').hasMatch(parts[3])) {
        throw const FormatException();
      }
      return origin
          .replace(
            path: '/download/$version/$filename',
            queryParameters: {
              'buy_key': parts[0],
              'duration': '${duration.toInt()}',
              'sign': parts[1],
              'timestamp': parts[3],
              'token': parts[2],
              'uid': xmlyIdentifier(uid),
              'is_charge': 'true',
            },
          )
          .toString();
    } catch (_) {
      throw const XmlyException('invalid_paid_media', '付费音频协议无效，可能需要更新客户端协议');
    }
  }

  static String activitySignature(Map<String, String> params) {
    AppLog.instance.trace(
      "lib/api/xmly_crypto.dart::XmlyCrypto.activitySignature",
    );

    final keys = params.keys.toList()..sort();
    final canonical =
        '${keys.map((key) {
          AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.activitySignature.closure#1");
          return '$key=${params[key]}&';
        }).join()}$_activityMaterial';
    return md5
        .convert(
          utf8.encode(canonical).map((byte) {
            AppLog.instance.trace(
              "lib/api/xmly_crypto.dart::XmlyCrypto.activitySignature.closure#2",
            );
            return byte >= 65 && byte <= 90 ? byte + 32 : byte;
          }).toList(),
        )
        .toString();
  }

  static List<int> _mainTicketIdentity(String deviceId) {
    AppLog.instance.trace(
      'lib/api/xmly_crypto.dart::XmlyCrypto._mainTicketIdentity',
    );
    // Native xuidcc_parse_xuid supplies the original 16-byte device UUID.
    switch (deviceId.length) {
      case 16:
        return utf8.encode(deviceId);
      case 32:
        return _hex(deviceId);
      case 35:
        return base64Url
            .decode(base64Url.normalize(deviceId.substring(3)))
            .sublist(0, 16);
      case 36:
        return _hex(deviceId.replaceAll('-', ''));
      default:
        throw const XmlyException(
          'reward_device_invalid',
          '请导入正式版账号的原设备 ID 后重试',
        );
    }
  }

  static String freshTicket(
    Credentials credentials, {
    String? attributes,
    bool mainApp = false,
    String liteAppVersion = '3.4.10.3',
  }) {
    AppLog.instance.trace("lib/api/xmly_crypto.dart::XmlyCrypto.freshTicket");

    final identity = mainApp
        ? _mainTicketIdentity(credentials.deviceId)
        : md5
              .convert(
                utf8.encode('${credentials.uid}|${credentials.deviceId}'),
              )
              .bytes;
    final random = Random.secure();
    final uuid = List<int>.generate(16, (_) {
      AppLog.instance.trace(
        "lib/api/xmly_crypto.dart::XmlyCrypto.freshTicket.closure#1",
      );
      return random.nextInt(256);
    });
    uuid[6] = (uuid[6] & 15) | 64;
    uuid[8] = (uuid[8] & 63) | 128;
    final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final payload = <int>[
      (seconds >> 24) & 255,
      (seconds >> 16) & 255,
      (seconds >> 8) & 255,
      seconds & 255,
      ...identity,
      for (var i = 0; i < 16; i++) uuid[i] ^ identity[i],
    ];
    final suffix = utf8.encode(
      mainApp
          ? 'com.ximalaya.ting.android!1.3.27!9.5.31.3!$attributes'
          : 'com.ximalaya.ting.lite!1.3.24!$liteAppVersion!${attributes ?? 'b=lite&s=lite_track_play_url&&u=${credentials.uid}'}',
    );
    final digest = sha256.convert([
      ...payload,
      ...ascii.encode('TAC'),
      ..._ticketMaterial,
      ...suffix,
    ]).bytes;
    return 'TAC${base64Url.encode([...payload, ...digest, ...suffix]).replaceAll('=', '')}';
  }
}
