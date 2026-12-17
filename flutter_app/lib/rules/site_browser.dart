import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'rule_engine.dart';
import 'site_client.dart';

class MediaProbe {
  final _result = Completer<ResolvedMedia?>();

  Future<ResolvedMedia?> resolve(
    SourceRule rule,
    String page, {
    Map<String, String> headers = const {},
  }) async {
    await prepareSiteBrowser();
    if (_result.isCompleted) return null;
    void found(String url, [Map<String, String>? headers]) {
      if (!_result.isCompleted && isPlaybackCandidate(url)) {
        const names = {
          'referer': 'Referer',
          'user-agent': 'User-Agent',
          'origin': 'Origin',
        };
        _result.complete(
          ResolvedMedia(url, {
            for (final entry in (headers ?? <String, String>{}).entries)
              if (names.containsKey(entry.key.toLowerCase()))
                names[entry.key.toLowerCase()]!: entry.value,
          }, fromBrowser: true),
        );
      }
    }

    final browser = HeadlessInAppWebView(
      webViewEnvironment: siteWebEnvironment,
      initialUrlRequest: URLRequest(
        url: WebUri(page),
        headers: {...rule.headers(page), ...headers},
      ),
      initialSettings: InAppWebViewSettings(
        userAgent: rule.headers(page)['User-Agent'],
        javaScriptEnabled: true,
        mediaPlaybackRequiresUserGesture: false,
        useOnLoadResource: true,
        useShouldInterceptRequest: true,
        supportMultipleWindows: false,
      ),
      onLoadResource: (_, resource) {
        if (resource.url != null) found(resource.url.toString());
      },
      shouldInterceptRequest: (_, request) async {
        found(request.url.toString(), request.headers);
        return null;
      },
      onWebViewCreated: (controller) {
        controller.addJavaScriptHandler(
          handlerName: 'animeMedia',
          callback: (arguments) {
            if (arguments.isNotEmpty) found('${arguments.first}');
            return null;
          },
        );
      },
      onReceivedError: (_, request, error) {
        if (request.isForMainFrame == true) cancel();
      },
      onLoadStop: (controller, _) async {
        if (_result.isCompleted) return;
        await controller.evaluateJavascript(
          source: r'''
          (() => {
            const report = u => {
              if (u && /\.(?:m3u8|mp4|mkv|webm|m4v|mpd)(?:[?#]|$)/i.test(u))
                window.flutter_inappwebview.callHandler('animeMedia', String(u));
            };
            const play = v => {
              report(v.currentSrc || v.src);
              if (v.tagName === 'VIDEO' && v.paused) {
                v.muted = true;
                v.play().catch(() => {});
              }
            };
            document.querySelectorAll('video,source').forEach(play);
            performance.getEntriesByType('resource').forEach(e => report(e.name));
            if (!window.__animeResourceObserver) {
              document.addEventListener('loadstart', e => {
                if (e.target.tagName === 'VIDEO') play(e.target);
              }, true);
              window.__animeResourceObserver = new PerformanceObserver(list => list.getEntries().forEach(e => report(e.name)));
              window.__animeResourceObserver.observe({entryTypes: ['resource']});
            }
          })();
        ''',
        );
      },
    );
    try {
      await browser.run().timeout(const Duration(seconds: 10));
      return await _result.future.timeout(
        const Duration(seconds: 18),
        onTimeout: () => null,
      );
    } finally {
      cancel();
      await browser.dispose();
    }
  }

  void cancel() {
    if (!_result.isCompleted) _result.complete(null);
  }
}
