import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'rule_engine.dart';

WebViewEnvironment? siteWebEnvironment;
Future<WebViewEnvironment?>? _webEnvironment;
Future<WebViewEnvironment?> prepareSiteBrowser() =>
    _webEnvironment ??= () async {
      if (Platform.isWindows) {
        siteWebEnvironment = await WebViewEnvironment.create(
          settings: WebViewEnvironmentSettings(
            userDataFolder: p.join(
              (await getApplicationSupportDirectory()).path,
              'site-browser',
            ),
          ),
        );
      }
      return siteWebEnvironment;
    }();

class SiteClient {
  SiteClient() : _client = HttpClient(), _ownsClient = true {
    _client.connectionTimeout = const Duration(seconds: 12);
    _client.idleTimeout = const Duration(seconds: 20);
  }
  SiteClient._shared(this._client) : _ownsClient = false;
  final HttpClient _client;
  final bool _ownsClient;
  final _pending = <HttpClientRequest>{};
  final _bodies = <StreamIterator<List<int>>>{};

  // Search, chapter lookup and playback share warm connections, but each
  // playback attempt can be cancelled without stopping other sources.
  SiteClient fork() {
    if (_closed) throw const HttpException('请求已取消');
    return SiteClient._shared(_client);
  }

  // CookieJar scopes each cookie to its domain/path across search and playback.
  static final _cookies = CookieJar();
  bool _closed = false;
  Future<Map<String, String>> playbackHeaders(
    SourceRule rule,
    String media,
    String page,
  ) async {
    final cookie = await cookies(Uri.parse(media));
    return {
      ...rule.headers(page, playback: true),
      'Referer': rule.text('referer').isNotEmpty ? rule.text('referer') : page,
      if (cookie.isNotEmpty) 'Cookie': cookie,
    };
  }

  Future<String> cookies(Uri uri) async {
    final jar = {
      for (final cookie in await _cookies.loadForRequest(uri))
        cookie.name: cookie.value,
    };
    try {
      if (!Platform.isWindows || siteWebEnvironment != null) {
        for (final cookie
            in await CookieManager.instance(
                  webViewEnvironment: siteWebEnvironment,
                )
                .getCookies(url: WebUri.uri(uri))
                .timeout(const Duration(seconds: 3))) {
          jar[cookie.name] = cookie.value;
        }
      }
    } catch (_) {
      /* An HTTP-only source does not require a browser runtime. */
    }
    return jar.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');
  }

  Future<String> request(PreparedRequest prepared) async {
    var uri = Uri.parse(prepared.url);
    var method = prepared.method;
    var body = prepared.body;
    var headers = {...prepared.headers};
    for (var redirect = 0; redirect < 6; redirect++) {
      if (_closed) throw const HttpException('请求已取消');
      if (!{'http', 'https'}.contains(uri.scheme)) {
        throw const FormatException('不支持的片源地址');
      }
      final cookieLookup = cookies(uri).onError((_, _) => '');
      final request = await _client.openUrl(method, uri);
      // An abort can race with the cookie lookup, before close() is awaited.
      request.done.ignore();
      if (_closed) {
        request.abort();
        throw const HttpException('请求已取消');
      }
      _pending.add(request);
      try {
        request.followRedirects = false;
        headers.forEach(request.headers.set);
        final cookie = await cookieLookup;
        if (_closed) throw const HttpException('请求已取消');
        if (cookie.isNotEmpty) request.headers.set('Cookie', cookie);
        if (body != null) request.add(utf8.encode(body));
        final response = await request.close().timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            request.abort();
            throw TimeoutException('连接片源超时');
          },
        );
        await _cookies.saveFromResponse(uri, response.cookies);
        if ({301, 302, 303, 307, 308}.contains(response.statusCode) &&
            response.headers.value('location') != null) {
          final next = uri.resolve(response.headers.value('location')!);
          if (next.origin != uri.origin) {
            headers.removeWhere(
              (key, _) =>
                  {'authorization', 'cookie'}.contains(key.toLowerCase()),
            );
          }
          if (response.statusCode == 303 ||
              (method == 'POST' && {301, 302}.contains(response.statusCode))) {
            method = 'GET';
            body = null;
            headers.removeWhere(
              (key, _) => key.toLowerCase() == 'content-type',
            );
          }
          await _readBody(response, discard: true);
          uri = next;
          continue;
        }
        final text = utf8.decode(
          await _readBody(response),
          allowMalformed: true,
        );
        if (response.statusCode >= 400 &&
            !RegExp(
              r'cf-chl-|challenge-platform|Just a moment|验证码|人机验证',
              caseSensitive: false,
            ).hasMatch(text)) {
          throw HttpException('片源请求失败（${response.statusCode}）');
        }
        return text;
      } finally {
        _pending.remove(request);
      }
    }
    throw const HttpException('片源重定向过多');
  }

  // HttpClientRequest.abort only covers the wait for response headers.
  // Release a stalled body as soon as the user switches source or episode.
  Future<Uint8List> _readBody(
    HttpClientResponse response, {
    bool discard = false,
  }) async {
    final chunks = StreamIterator<List<int>>(
      response.timeout(const Duration(seconds: 20)),
    );
    final bytes = BytesBuilder(copy: false);
    var length = 0;
    _bodies.add(chunks);
    try {
      while (!_closed && await chunks.moveNext()) {
        final chunk = chunks.current;
        length += chunk.length;
        if (length > 8 * 1024 * 1024) {
          throw const FormatException('片源响应过大');
        }
        if (!discard) bytes.add(chunk);
      }
      if (_closed) throw const HttpException('请求已取消');
      return bytes.takeBytes();
    } finally {
      _bodies.remove(chunks);
      await chunks.cancel();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final body in _bodies) {
      unawaited(body.cancel());
    }
    for (final request in _pending) {
      request.abort();
    }
    if (_ownsClient) _client.close(force: true);
  }
}
