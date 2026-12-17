import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const appVersion = '1.6.10';
const releasesUrl = 'https://github.com/koimiku/ziyong/releases';
const _timeout = Duration(seconds: 30);
final _tag = RegExp(r'^v[0-9]+\.[0-9]+\.[0-9]+$');
final _sha256 = RegExp(r'^sha256:[a-f0-9]{64}$');

bool newerVersion(String next, String current) {
  List<int> parts(String value) => value
      .replaceFirst(RegExp('^[vV]'), '')
      .split(RegExp('[.+-]'))
      .take(3)
      .map((part) => int.tryParse(part) ?? 0)
      .toList();
  final a = parts(next), b = parts(current);
  for (var i = 0; i < 3; i++) {
    final diff = (i < a.length ? a[i] : 0) - (i < b.length ? b[i] : 0);
    if (diff != 0) return diff > 0;
  }
  return false;
}

class AppRelease {
  const AppRelease._(
    this.version,
    this.notes,
    this.url,
    this.size,
    this.digest,
    this.android,
  );
  final String version, notes, url, digest;
  final int size;
  final bool android;
  bool get downloadable =>
      url != releasesUrl &&
      size > 0 &&
      size <= 512 * 1024 * 1024 &&
      _sha256.hasMatch(digest);
  String get fileName => Uri.parse(url).pathSegments.last;

  factory AppRelease.fromJson(Map data, {required bool android}) {
    final tag = '${data['tag_name'] ?? ''}';
    if (!_tag.hasMatch(tag) ||
        data['draft'] == true ||
        data['prerelease'] == true) {
      throw const FormatException('未找到正式版本');
    }
    final name = android
        ? 'app-release.apk'
        : 'anime-${tag.substring(1)}-windows-x64.zip';
    final url = '$releasesUrl/download/$tag/$name';
    final asset = (data['assets'] as List? ?? [])
        .whereType<Map>()
        .where((a) => a['name'] == name && a['browser_download_url'] == url)
        .firstOrNull;
    return AppRelease._(
      tag,
      '${data['body'] ?? ''}',
      asset == null ? releasesUrl : url,
      asset?['size'] as int? ?? 0,
      '${asset?['digest'] ?? ''}'.toLowerCase(),
      android,
    );
  }
}

Future<AppRelease> checkUpdate({http.Client? client, bool? android}) async {
  final ownClient = client == null;
  client ??= http.Client();
  try {
    final request = http.Request(
      'GET',
      Uri.parse('https://api.github.com/repos/koimiku/ziyong/releases/latest'),
    )..followRedirects = false;
    request.headers.addAll({
      'Accept': 'application/vnd.github+json',
      'User-Agent': 'anime/$appVersion',
    });
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      await response.stream.listen(null).cancel();
      throw const FormatException('暂时无法检查更新，请稍后重试');
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(_timeout)) {
      if (bytes.length + chunk.length > 1024 * 1024) {
        throw const FormatException('更新信息过大');
      }
      bytes.addAll(chunk);
    }
    return AppRelease.fromJson(
      jsonDecode(utf8.decode(bytes)) as Map,
      android: android ?? Platform.isAndroid,
    );
  } finally {
    if (ownClient) client.close();
  }
}

Future<String> _fileDigest(String path) async =>
    'sha256:${await sha256.bind(File(path).openRead()).first}';

class UpdateDownload {
  UpdateDownload({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;
  final _abort = Completer<void>();
  bool get cancelled => _abort.isCompleted;
  void cancel() {
    if (!cancelled) _abort.complete();
  }

  void _check() {
    if (cancelled) throw http.RequestAbortedException();
  }

  Future<http.StreamedResponse> _open(Uri uri) async {
    for (var hop = 0; hop < 6; hop++) {
      _check();
      if (uri.scheme != 'https' ||
          uri.port != 443 ||
          uri.userInfo.isNotEmpty ||
          !const {
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
            'github-releases.githubusercontent.com',
          }.contains(uri.host)) {
        throw const FormatException('更新下载地址不受信任');
      }
      final request =
          http.AbortableRequest('GET', uri, abortTrigger: _abort.future)
            ..followRedirects = false
            ..headers['User-Agent'] = 'anime/$appVersion';
      final response = await _client.send(request).timeout(_timeout);
      if (response.statusCode == 200) return response;
      await response.stream.listen(null).cancel();
      final location = response.headers['location'];
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) ||
          location == null) {
        throw const FormatException('更新包暂时无法下载，请稍后重试');
      }
      uri = uri.resolve(location);
    }
    throw const FormatException('下载重定向过多');
  }

  Future<Directory> _destination(bool android) async {
    if (android) {
      return Directory(
        p.join((await getApplicationCacheDirectory()).path, 'updates'),
      );
    }
    final downloads = await getDownloadsDirectory();
    if (downloads == null) throw const FileSystemException('找不到下载文件夹');
    return Directory(p.join(downloads.path, 'anime'));
  }

  // A transfer owns its HTTP client. Only a complete, verified file is published.
  Future<File> run(
    AppRelease release, {
    required void Function(int) onProgress,
    Directory? directory,
    String currentVersion = appVersion,
  }) async {
    Directory? temporary;
    try {
      if (!release.downloadable ||
          !newerVersion(release.version, currentVersion)) {
        throw const FormatException('缺少可验证的新版本安装包');
      }
      final root = directory ?? await _destination(release.android);
      await root.create(recursive: true);
      final file = File(p.join(root.path, release.fileName));
      _check();
      if (await file.exists() &&
          await file.length() == release.size &&
          await compute(_fileDigest, file.path) == release.digest) {
        _check();
        onProgress(release.size);
        return file;
      }
      _check();
      temporary = await root.createTemp('.download-');
      final partial = File(p.join(temporary.path, 'update.part'));
      final response = await _open(Uri.parse(release.url));
      if (response.contentLength != null &&
          response.contentLength != release.size) {
        await response.stream.listen(null).cancel();
        throw const FormatException('安装包大小与发布信息不符');
      }
      var received = 0;
      final throttle = Stopwatch()..start();
      final output = partial.openWrite();
      try {
        await output.addStream(
          response.stream.timeout(_timeout).map((chunk) {
            _check();
            received += chunk.length;
            if (received > release.size) {
              throw const FormatException('安装包超出预期大小');
            }
            if (throttle.elapsedMilliseconds >= 150 ||
                received == release.size) {
              onProgress(received);
              throttle.reset();
            }
            return chunk;
          }),
        );
      } finally {
        await output.close();
      }
      _check();
      if (received != release.size ||
          await compute(_fileDigest, partial.path) != release.digest) {
        throw const FormatException('安装包校验失败，请重新下载');
      }
      _check();
      return await partial.rename(file.path);
    } finally {
      _client.close();
      if (temporary != null && await temporary.exists()) {
        await temporary.delete(recursive: true);
      }
    }
  }
}
