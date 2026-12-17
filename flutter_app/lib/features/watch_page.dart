import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:audio_session/audio_session.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

import '../domain/playback_policy.dart';
import '../domain/playback_recovery.dart';
import '../data/app_update.dart';
import 'player_controls.dart';
import 'episode_panel.dart';

import '../app_controller.dart';
import '../domain/library_backup.dart';
import '../rules/rule_engine.dart';
import '../rules/media_resolver.dart';
import '../rules/site_browser.dart';
import '../rules/verification_dialog.dart';
import '../rules/site_client.dart';

class WatchPage extends StatefulWidget {
  const WatchPage({
    super.key,
    required this.subject,
    required this.source,
    required this.lines,
    this.connection,
    required this.controller,
  });
  final SiteClient? connection;
  final Subject subject;
  final SourceHit source;
  final List<EpisodeLine> lines;
  final AppController controller;
  @override
  State<WatchPage> createState() => _WatchPageState();
}

class _WatchPageState extends State<WatchPage> with WidgetsBindingObserver {
  late final Player player;
  late final VideoController video;
  late final PlaybackRecovery recovery;
  bool wantsPlayback = true, softwareDecoder = false, playbackError = false;
  ResolvedMedia? currentMedia;
  String? playbackNotice;
  String lastPlayerMessage = "";
  final timeline = PlaybackTimeline();
  final saveClock = Stopwatch()..start();
  final progressWriter = PlaybackProgressWriter();
  final subscriptions = <StreamSubscription<dynamic>>[];
  Timer? hideTimer;
  int controlPanels = 0;
  bool touchingControls = false;
  SiteClient? client;
  MediaResolver? resolver;
  bool canRetryInBrowser = false;
  Duration startPosition = Duration.zero;
  int line = 0, episode = 0, generation = 0;
  bool loading = true,
      visible = true,
      locked = false,
      full = false,
      rotating = false,
      active = true;
  Object? error;
  Duration get position => timeline.position;
  Duration get retryPosition {
    if (position > Duration.zero) return position;
    return currentMedia == null ? startPosition : recovery.checkpoint;
  }

  Duration get duration => timeline.duration;
  Duration? dragPosition;
  bool playing = false, buffering = false;
  double rate = 1, level = .5;
  bool? adjustingVolume;
  final gestureLabel = ValueNotifier('');
  final loadingLabel = ValueNotifier('正在连接片源');
  BoxFit fit = BoxFit.contain;
  AudioSession? audioSession;
  Episode get current => widget.lines[line].episodes[episode];

  @override
  void initState() {
    super.initState();
    VolumeController.instance.showSystemUI = false;
    WidgetsBinding.instance.addObserver(this);
    MediaKit.ensureInitialized();
    player = Player(
      configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn),
    );
    softwareDecoder =
        widget.controller.library.settings['anime-player-decoder'] ==
        'software';
    recovery = PlaybackRecovery(
      recover: () => reopenMedia(software: true, fromRecovery: true),
      onInterrupted: (checkpoint) {
        if (!mounted || !active || !wantsPlayback) return;
        unawaited(
          load(
            line,
            episode,
            resume: checkpoint,
            forceBrowser: currentMedia?.fromBrowser ?? false,
            reconnecting: true,
          ),
        );
      },
      wantsPlayback: () => wantsPlayback && active,
      onNotice: (message) {
        if (!mounted) return;
        setState(() {
          playbackNotice = message;
          if (message == null && playbackError) {
            error = null;
            playbackError = false;
          }
        });
        if (message != null) showControls();
      },
      onFailure: (message) {
        if (!mounted) return;
        if (retryInBrowser()) return;
        setState(() {
          error = message;
          playbackError = true;
          playbackNotice = null;
          loading = false;
        });
        showControls();
      },
    );
    if (Platform.isAndroid) unawaited(prepareAudioSession());
    video = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        hwdec: softwareDecoder ? 'no' : null,
      ),
    );
    subscriptions.add(
      player.stream.position.listen((value) {
        if (value > startPosition + const Duration(seconds: 1)) {
          canRetryInBrowser = false;
        }
        recovery.progress(value);
        timeline.update(position: value);
        if (playing &&
            active &&
            !loading &&
            saveClock.elapsedMilliseconds >= 15000) {
          saveClock.reset();
          unawaited(save());
        }
      }),
    );
    subscriptions.add(
      player.stream.buffer.listen((value) => timeline.update(buffer: value)),
    );
    subscriptions.add(
      player.stream.duration.listen(
        (value) => timeline.update(duration: value),
      ),
    );
    subscriptions.add(
      player.stream.playing.listen((value) {
        playing = value;
        if (audioSession case final session?) {
          unawaited(
            session.setActive(value && active).then((allowed) {
              if (value && !allowed && mounted) unawaited(pausePlayback());
            }),
          );
        }
        unawaited(WakelockPlus.toggle(enable: value && active));
        if (!value) unawaited(save());
        if (mounted) {
          setState(() {});
          showControls();
        }
      }),
    );
    subscriptions.add(
      player.stream.buffering.listen((value) {
        if (mounted && buffering != value) setState(() => buffering = value);
      }),
    );
    subscriptions.add(
      player.stream.log.listen((log) {
        if (log.prefix == 'ffmpeg') recovery.networkLog(log.text);
      }),
    );
    subscriptions.add(
      player.stream.error.listen((value) {
        lastPlayerMessage = value.replaceAll(RegExp(r'https?://\S+'), '[媒体地址]');
        if (isDecodeError(value)) canRetryInBrowser = false;
        recovery.error(value);
      }),
    );
    subscriptions.add(
      player.stream.completed.listen((value) {
        if (value &&
            !loading &&
            error == null &&
            active &&
            recovery.completed(duration) &&
            episode + 1 < widget.lines[line].episodes.length) {
          unawaited(load(line, episode + 1));
        }
      }),
    );
    final saved = widget.controller.library.history
        .where((row) => '${row['id']}' == widget.subject.id)
        .firstOrNull?['progress'];
    final resume = resumePlayback(saved, widget.source, widget.lines);
    line = resume.line;
    episode = resume.episode;
    unawaited(load(line, episode, resume: resume.position));
  }

  Future<void> configureDecoder(bool software) async {
    await video.platform.future.timeout(const Duration(seconds: 15));
    final native = player.platform;
    if (native is NativePlayer) {
      await native.setProperty(
        'hwdec',
        software
            ? 'no'
            : Platform.isAndroid
            ? 'auto-safe'
            : 'auto',
      );
    }
  }

  Future<void> pausePlayback() async {
    wantsPlayback = false;
    recovery.cancel();
    await player.pause();
  }

  Future<void> togglePlayback() async {
    if (playing) {
      await pausePlayback();
    } else {
      wantsPlayback = true;
      recovery.begin(software: softwareDecoder, start: retryPosition);
      await player.play();
    }
    showControls();
  }

  Future<void> openMedia(ResolvedMedia media, Duration start) async {
    final token = generation;
    currentMedia = media;
    await player.open(
      Media(media.url, httpHeaders: media.headers, start: start),
      play: active && wantsPlayback,
    );
    if (!mounted || token != generation) return;
    if (rate != 1) await player.setRate(rate);
    if (!mounted || token != generation) return;
    setState(() => loading = false);
    showControls();
  }

  Future<void> reopenMedia({
    required bool software,
    bool fromRecovery = false,
  }) async {
    final media = currentMedia;
    if (media == null || !mounted) return;
    final token = generation;
    final resume = retryPosition;
    if (!fromRecovery) recovery.cancel();
    loadingLabel.value = '正在切换解码方式';
    setState(() {
      softwareDecoder = software;
      error = null;
      playbackError = false;
      loading = true;
    });
    try {
      await configureDecoder(software);
      if (!mounted || token != generation) return;
      if (!fromRecovery) recovery.begin(software: software, start: resume);
      await openMedia(media, resume);
    } catch (_) {
      if (!mounted || token != generation) return;
      if (fromRecovery) rethrow;
      setState(() {
        loading = false;
        error = '无法切换当前媒体的解码方式，请换一条线路';
      });
      showControls();
    }
  }

  Future<void> save() async {
    if (loading || duration.inSeconds <= 0) return;
    final savedPosition = retryPosition;
    await progressWriter.save(
      line: line,
      episode: episode,
      position: savedPosition,
      duration: duration,
      persist: () => widget.controller.recordProgress(widget.subject, {
        'sourceName': widget.source.rule.name,
        'sourceUrl': widget.source.source,
        'lineIndex': line,
        'episodeIndex': episode,
        'episodeNumber': current.name,
        'position': savedPosition.inSeconds,
        'duration': duration.inSeconds,
        'percent':
            (savedPosition.inMilliseconds / duration.inMilliseconds * 100)
                .clamp(0, 100),
      }),
    );
  }

  Future<void> prepareAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(
        const AudioSessionConfiguration(
          androidAudioAttributes: AndroidAudioAttributes(
            contentType: AndroidAudioContentType.movie,
            usage: AndroidAudioUsage.media,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
          androidWillPauseWhenDucked: true,
        ),
      );
      if (!mounted) return;
      audioSession = session;
      subscriptions.add(
        session.interruptionEventStream.listen((event) {
          if (event.begin) unawaited(pausePlayback());
        }),
      );
      subscriptions.add(
        session.becomingNoisyEventStream.listen(
          (_) => unawaited(pausePlayback()),
        ),
      );
      if (playing && active) await session.setActive(true);
    } catch (_) {}
  }

  bool retryInBrowser() {
    if (!canRetryInBrowser || !active || !wantsPlayback) return false;
    canRetryInBrowser = false;
    unawaited(load(line, episode, resume: startPosition, forceBrowser: true));
    return true;
  }

  Future<void> retry() async {
    if (error case final SiteVerification challenge) {
      if (!await showSiteVerification(context, challenge) || !mounted) return;
    }
    await load(line, episode, resume: retryPosition);
  }

  Future<void> load(
    int newLine,
    int newEpisode, {
    Duration resume = Duration.zero,
    bool forceBrowser = false,
    bool reconnecting = false,
  }) async {
    final refreshLink =
        reconnecting ||
        (error != null && newLine == line && newEpisode == episode);
    recovery.cancel();
    canRetryInBrowser = false;
    resolver?.cancel();
    final token = ++generation;
    await save();
    if (!mounted || token != generation) return;
    if (reconnecting && (!active || !wantsPlayback)) return;
    currentMedia = null;
    client?.close();
    final transport = client = widget.connection?.fork() ?? SiteClient();
    final rule = widget.source.rule;
    final attempt = resolver = MediaResolver(
      headStart: rule.data['useWebview'] == true
          ? Duration.zero
          : const Duration(milliseconds: 1500),
    );
    final detector = MediaProbe();
    loadingLabel.value = reconnecting ? '播放中断，正在重新连接' : '正在连接片源';
    setState(() {
      line = newLine;
      episode = newEpisode;
      startPosition = resume;
      loading = true;
      error = null;
      playbackError = false;
      playbackNotice = null;
      timeline.reset();
      saveClock.reset();
      if (!reconnecting) {
        softwareDecoder =
            widget.controller.library.settings['anime-player-decoder'] ==
            'software';
      }
      wantsPlayback = active;
      visible = true;
    });
    try {
      ResolvedMedia? resolved;
      var page = absoluteUrl(rule.baseUrl, current.url);
      Future<void> preparePlayer() async {
        if (token > 1) await player.stop();
        if (mounted && token == generation) {
          await configureDecoder(softwareDecoder);
        }
      }

      Future<void> resolveMedia() async {
        final http = transport.fork();
        try {
          final engine = RuleEngine(http.request);
          resolved = await attempt.resolve(
            direct: () async {
              if (forceBrowser) return null;
              if (refreshLink && isMediaUrl(page)) {
                page = await engine.refreshDirectUrl(
                  widget.source,
                  widget.lines[newLine],
                  newEpisode,
                );
              }
              return engine.resolve(rule, page);
            },
            browser: () async {
              if (!mounted || token != generation || isMediaUrl(page)) {
                return null;
              }
              loadingLabel.value = forceBrowser ? '正在重新获取播放地址' : '正在解析播放地址';
              final cookie = await transport.cookies(Uri.parse(page));
              if (!mounted || token != generation) return null;
              final url = await detector.resolve(
                rule,
                page,
                headers: {if (cookie.isNotEmpty) 'Cookie': cookie},
              );
              return url == null
                  ? null
                  : ResolvedMedia(
                      url,
                      detector.resolvedHeaders,
                      fromBrowser: true,
                    );
            },
          );
        } finally {
          http.close();
          detector.cancel();
        }
      }

      await Future.wait([preparePlayer(), resolveMedia()], eagerError: true);
      if (!mounted || token != generation) return;
      final media = resolved;
      if (media == null) throw const FormatException('未找到可播放的视频，请尝试其他线路或片源');
      final url = media.url;
      final headers = await transport.playbackHeaders(rule, url, page);
      if (!mounted || token != generation) return;
      loadingLabel.value = '正在打开视频';
      final playbackHeaders = media.fromBrowser
          ? {...headers, ...media.headers}
          : {...media.headers, ...headers};
      canRetryInBrowser =
          !reconnecting &&
          !forceBrowser &&
          !media.fromBrowser &&
          !isMediaUrl(page);
      recovery.begin(
        software: softwareDecoder,
        start: resume,
        reconnecting: reconnecting,
      );
      await openMedia(
        ResolvedMedia(url, playbackHeaders, fromBrowser: media.fromBrowser),
        resume,
      );
    } catch (failure) {
      attempt.cancel();
      if (!mounted || token != generation) return;
      if (currentMedia != null && isDecodeError('$failure')) {
        canRetryInBrowser = false;
        setState(() => loading = false);
        recovery.error('$failure');
        return;
      }
      if (retryInBrowser()) return;
      recovery.cancel();
      setState(() {
        loading = false;
        error = switch (failure) {
          FormatException e => e.message,
          TimeoutException e => e.message ?? '连接超时，请重试',
          SiteVerification e => e,
          _ => '无法加载视频，请重试或切换线路',
        };
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextActive =
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden &&
        state != AppLifecycleState.detached;
    if (nextActive == active) return;
    active = nextActive;
    if (active) {
      showControls();
    } else {
      hideTimer?.cancel();
      wantsPlayback = false;
      recovery.cancel();
      unawaited(save());
      unawaited(player.pause());
      resolver?.cancel();
      if (loading) {
        generation++;
        client?.close();
        if (mounted) {
          setState(() {
            loading = false;
            error = '加载已暂停，返回后可点击重试';
          });
        }
      }
      unawaited(WakelockPlus.disable());
      unawaited(
        ScreenBrightness.instance.resetApplicationScreenBrightness().catchError(
          (Object _) {},
        ),
      );
    }
  }

  void showControls() {
    if (!mounted || !active) return;
    hideTimer?.cancel();
    if (mounted && !visible) setState(() => visible = true);
    if ((!full && !playing) ||
        loading ||
        error != null ||
        controlPanels > 0 ||
        touchingControls) {
      return;
    }
    hideTimer = Timer(controlsTimeout(fullscreen: full), () {
      if (mounted &&
          (full || playing) &&
          !loading &&
          error == null &&
          controlPanels == 0 &&
          !touchingControls) {
        setState(() => visible = false);
      }
    });
  }

  void holdControls() {
    touchingControls = true;
    hideTimer?.cancel();
  }

  void releaseControls() {
    touchingControls = false;
    showControls();
  }

  Future<void> withControlsHeld(Future<void> Function() action) async {
    controlPanels++;
    hideTimer?.cancel();
    try {
      await action();
    } finally {
      controlPanels--;
      showControls();
    }
  }

  Future<void> fullscreen(bool value) async {
    if (rotating) return;
    rotating = true;
    try {
      if (Platform.isWindows) {
        await windowManager.ensureInitialized();
        if (!mounted) return;
        await windowManager.setFullScreen(value);
        if (!mounted) {
          await windowManager.setFullScreen(false);
          return;
        }
      }
      if (Platform.isAndroid) {
        await SystemChrome.setPreferredOrientations(
          value
              ? [
                  DeviceOrientation.landscapeLeft,
                  DeviceOrientation.landscapeRight,
                ]
              : [DeviceOrientation.portraitUp],
        );
        await SystemChrome.setEnabledSystemUIMode(
          value ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        );
        final deadline = DateTime.now().add(const Duration(milliseconds: 700));
        while (mounted &&
            DateTime.now().isBefore(deadline) &&
            (MediaQuery.orientationOf(context) == Orientation.landscape) !=
                value) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
        }
      }
      if (mounted) {
        setState(() {
          full = value;
          locked = false;
          visible = true;
        });
      }
      showControls();
    } finally {
      rotating = false;
    }
  }

  Future<void> playerSheet(WidgetBuilder builder) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: full ? const Color(0xff181c24) : null,
      builder: (_) => Theme(
        data: full
            ? ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: Theme.of(context).colorScheme.primary,
                  brightness: Brightness.dark,
                ),
                useMaterial3: true,
                scaffoldBackgroundColor: const Color(0xff181c24),
              )
            : Theme.of(context),
        child: Builder(builder: builder),
      ),
    );
  }

  void selectEpisode(int selectedLine, int selectedEpisode) {
    if (selectedLine == line && selectedEpisode == episode) {
      if (error != null) {
        unawaited(retry());
      } else {
        showControls();
      }
      return;
    }
    final sameEpisode =
        selectedLine != line &&
        widget.lines[selectedLine].uniqueEpisodeIndex(current.name) ==
            selectedEpisode;
    unawaited(
      load(
        selectedLine,
        selectedEpisode,
        resume: sameEpisode ? retryPosition : Duration.zero,
      ),
    );
  }

  Future<void> chooseEpisode() => withControlsHeld(chooseEpisodePanel);

  Future<void> chooseEpisodePanel() async {
    hideTimer?.cancel();
    (int, int)? selection;
    Widget panel(BuildContext context) => EpisodePanel(
      lines: widget.lines,
      line: line,
      episode: episode,
      onSelect: (l, e) {
        selection = (l, e);
        Navigator.pop(context);
      },
      onClose: () => Navigator.pop(context),
    );
    if (full) {
      await showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: '关闭选集',
        transitionDuration: const Duration(milliseconds: 180),
        transitionBuilder: (context, animation, secondary, child) =>
            SlideTransition(
              position: Tween(begin: const Offset(1, 0), end: Offset.zero)
                  .animate(
                    CurvedAnimation(
                      parent: animation,
                      curve: Curves.easeOutCubic,
                    ),
                  ),
              child: child,
            ),
        pageBuilder: (context, animation, secondary) => Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: MediaQuery.sizeOf(context).width.clamp(0, 400).toDouble(),
            child: Theme(
              data: ThemeData(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: Theme.of(this.context).colorScheme.primary,
                  brightness: Brightness.dark,
                ),
              ),
              child: Material(
                color: const Color(0xff181c24),
                child: SafeArea(child: panel(context)),
              ),
            ),
          ),
        ),
      );
    } else {
      await playerSheet(
        (context) => SizedBox(
          height: MediaQuery.sizeOf(context).height * .75,
          child: panel(context),
        ),
      );
    }
    if (mounted && selection != null) {
      selectEpisode(selection!.$1, selection!.$2);
    }
    showControls();
  }

  Future<void> playbackSettings() => withControlsHeld(playbackSettingsPanel);

  Future<void> playbackSettingsPanel() async {
    hideTimer?.cancel();
    await playerSheet(
      (sheetContext) => StatefulBuilder(
        builder: (sheetContext, update) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * .8,
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(
                  '播放设置',
                  style: Theme.of(sheetContext).textTheme.titleLarge,
                ),
                const Text('解码方式'),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final mode in ['auto', 'software'])
                      ChoiceChip(
                        label: Text(mode == 'auto' ? '自动 · 优先硬解' : '兼容 · 软解'),
                        selected: softwareDecoder == (mode == 'software'),
                        onSelected: (_) async {
                          await widget.controller.setSetting(
                            'anime-player-decoder',
                            mode,
                          );
                          if (!mounted || !sheetContext.mounted) return;
                          await reopenMedia(software: mode == 'software');
                          if (sheetContext.mounted) update(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                const Text('倍速'),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final value in [.5, .75, 1.0, 1.25, 1.5, 2.0, 3.0])
                      ChoiceChip(
                        label: Text('$value×'),
                        selected: rate == value,
                        onSelected: (_) {
                          unawaited(player.setRate(value));
                          setState(() => rate = value);
                          update(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                const Text('画面比例'),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final item in [
                      (BoxFit.contain, '适应'),
                      (BoxFit.cover, '填满'),
                      (BoxFit.fill, '拉伸'),
                    ])
                      ChoiceChip(
                        label: Text(item.$2),
                        selected: fit == item.$1,
                        onSelected: (_) {
                          setState(() => fit = item.$1);
                          update(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                const Text('音轨'),
                for (final track in player.state.tracks.audio)
                  ListTile(
                    title: Text(
                      track.title ??
                          track.language ??
                          (track.id == 'auto'
                              ? '自动'
                              : track.id == 'no'
                              ? '关闭'
                              : '音轨 ${track.id}'),
                    ),
                    selected: player.state.track.audio.id == track.id,
                    trailing: player.state.track.audio.id == track.id
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () async {
                      await player.setAudioTrack(track);
                      if (sheetContext.mounted) update(() {});
                    },
                  ),
                const SizedBox(height: 16),
                const Text('字幕'),
                for (final track in player.state.tracks.subtitle)
                  ListTile(
                    title: Text(
                      track.title ??
                          track.language ??
                          (track.id == 'auto'
                              ? '自动'
                              : track.id == 'no'
                              ? '关闭'
                              : '字幕 ${track.id}'),
                    ),
                    selected: player.state.track.subtitle.id == track.id,
                    trailing: player.state.track.subtitle.id == track.id
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () async {
                      await player.setSubtitleTrack(track);
                      if (sheetContext.mounted) update(() {});
                    },
                  ),
                TextButton.icon(
                  onPressed: () async {
                    final file = await FilePicker.pickFile(
                      type: FileType.custom,
                      allowedExtensions: ['srt', 'ass', 'ssa', 'vtt'],
                    );
                    if (file == null) return;
                    try {
                      final bytes = <int>[];
                      await for (final chunk in file.readAsByteStream()) {
                        if (bytes.length + chunk.length > 2 * 1024 * 1024) {
                          throw const FormatException('字幕不能超过 2 MB');
                        }
                        bytes.addAll(chunk);
                      }
                      await player.setSubtitleTrack(
                        SubtitleTrack.data(
                          utf8.decode(bytes),
                          title: file.name,
                        ),
                      );
                      if (sheetContext.mounted) update(() {});
                    } catch (_) {
                      if (sheetContext.mounted) {
                        ScaffoldMessenger.of(sheetContext).showSnackBar(
                          const SnackBar(
                            content: Text('无法读取这份字幕，请使用 UTF-8 编码的字幕'),
                          ),
                        );
                      }
                    }
                  },
                  icon: const Icon(Icons.subtitles_outlined),
                  label: const Text('导入外部字幕'),
                ),
                const SizedBox(height: 12),
                Text('当前解码：${softwareDecoder ? '兼容软解' : '自动'}'),
                if (lastPlayerMessage.isNotEmpty)
                  Text(
                    lastPlayerMessage,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                TextButton.icon(
                  onPressed: () => Clipboard.setData(
                    ClipboardData(
                      text:
                          'anime $appVersion · ${Platform.operatingSystem}\n片源 ${widget.source.rule.name}\n解码 ${softwareDecoder ? 'software' : 'auto'}\n位置 ${position.inSeconds} / ${duration.inSeconds}\n$lastPlayerMessage',
                    ),
                  ),
                  icon: const Icon(Icons.copy_rounded),
                  label: const Text('复制播放诊断'),
                ),
                const SizedBox(height: 16),
                const Text(
                  '横向滑动定位，左侧调亮度、右侧调音量。长按临时 2 倍速。全屏点击画面显示或隐藏控制栏，6 秒无操作自动收起。',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    showControls();
  }

  Future<void> startLevel(bool volume) async {
    adjustingVolume = volume;
    try {
      final value = volume
          ? await VolumeController.instance.getVolume()
          : await ScreenBrightness.instance.application;
      if (mounted && adjustingVolume == volume) level = value;
    } catch (_) {}
  }

  void updateLevel(double delta) {
    if (adjustingVolume == null) return;
    level = (level - delta / 240).clamp(0, 1);
    gestureLabel.value =
        '${adjustingVolume! ? '音量' : '亮度'} ${(level * 100).round()}%';
    if (adjustingVolume!) {
      unawaited(
        VolumeController.instance.setVolume(level).catchError((Object _) {}),
      );
    } else {
      unawaited(
        ScreenBrightness.instance
            .setApplicationScreenBrightness(level.clamp(.02, 1))
            .catchError((Object _) {}),
      );
    }
  }

  @override
  void dispose() {
    unawaited(save());
    generation++;
    recovery.cancel();
    client?.close();
    resolver?.cancel();
    hideTimer?.cancel();
    for (final subscription in subscriptions) {
      unawaited(subscription.cancel());
    }
    timeline.dispose();
    gestureLabel.dispose();
    loadingLabel.dispose();
    unawaited(player.dispose());
    unawaited(audioSession?.setActive(false));
    unawaited(WakelockPlus.disable());
    VolumeController.instance.showSystemUI = true;
    unawaited(
      ScreenBrightness.instance.resetApplicationScreenBrightness().catchError(
        (Object _) {},
      ),
    );
    if (Platform.isWindows && full) {
      unawaited(windowManager.setFullScreen(false));
    }
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isAndroid) {
      unawaited(
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]),
      );
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    super.dispose();
  }

  String clock(Duration value) =>
      '${value.inMinutes.toString().padLeft(2, '0')}:${(value.inSeconds % 60).toString().padLeft(2, '0')}';
  Widget action(IconData icon, String tooltip, VoidCallback callback) =>
      IconButton(
        color: Colors.white,
        style: IconButton.styleFrom(
          backgroundColor: Colors.black45,
          minimumSize: const Size(52, 52),
        ),
        tooltip: tooltip,
        onPressed: callback,
        icon: Icon(icon),
      );

  @override
  Widget build(BuildContext context) {
    // Wait for Android's landscape metrics before expanding the existing surface.
    final expanded = full;
    return PopScope(
      canPop: !full && !locked,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !locked) unawaited(fullscreen(false));
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.space): () {
            if (!locked) {
              unawaited(togglePlayback());
              showControls();
            }
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (!locked) {
              unawaited(
                player.seek(
                  seekPosition(
                    position + const Duration(seconds: 10),
                    duration,
                  ),
                ),
              );
              showControls();
            }
          },
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            if (!locked) {
              unawaited(
                player.seek(
                  seekPosition(
                    position - const Duration(seconds: 10),
                    duration,
                  ),
                ),
              );
              showControls();
            }
          },
          const SingleActivator(LogicalKeyboardKey.keyF): () {
            if (!locked) unawaited(fullscreen(!full));
          },
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (!locked && full) unawaited(fullscreen(false));
          },
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: expanded ? Colors.black : null,
            appBar: full
                ? null
                : AppBar(
                    title: Text(
                      widget.subject.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
            body: LayoutBuilder(
              builder: (context, constraints) {
                final height = expanded
                    ? constraints.maxHeight
                    : (constraints.maxWidth * 9 / 16).clamp(
                        constraints.maxHeight.clamp(0.0, 180.0),
                        (constraints.maxHeight - 64).clamp(
                          constraints.maxHeight.clamp(0.0, 180.0),
                          constraints.maxHeight,
                        ),
                      );
                return Stack(
                  children: [
                    if (!expanded)
                      Positioned(
                        top: height,
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: SafeArea(
                          top: false,
                          child: Align(
                            alignment: Alignment.topCenter,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 960),
                              child: EpisodePanel(
                                source: widget.source.rule.label,
                                lines: widget.lines,
                                line: line,
                                episode: episode,
                                onClose: chooseEpisode,
                                onSelect: selectEpisode,
                              ),
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: height,
                      child: ColoredBox(
                        color: Colors.black,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Video(
                              controller: video,
                              controls: NoVideoControls,
                              fit: fit,
                              wakelock: false,
                              pauseUponEnteringBackgroundMode: false,
                              resumeUponEnteringForegroundMode: false,
                            ),
                            Positioned.fill(
                              top: expanded ? 48 : 0,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  if (locked) {
                                    showControls();
                                  } else {
                                    setState(() => visible = !visible);
                                    hideTimer?.cancel();
                                    if (visible) showControls();
                                  }
                                },
                                onDoubleTap: locked
                                    ? null
                                    : () {
                                        unawaited(togglePlayback());
                                        showControls();
                                      },
                                onHorizontalDragStart: locked || loading
                                    ? null
                                    : (_) {
                                        dragPosition = position;
                                        holdControls();
                                      },
                                onHorizontalDragUpdate: locked || loading
                                    ? null
                                    : (details) {
                                        dragPosition = seekPosition(
                                          (dragPosition ?? position) +
                                              Duration(
                                                milliseconds:
                                                    (details.delta.dx /
                                                            constraints
                                                                .maxWidth *
                                                            120000)
                                                        .round(),
                                              ),
                                          duration,
                                        );
                                        gestureLabel.value = clock(
                                          dragPosition!,
                                        );
                                      },
                                onHorizontalDragEnd: locked || loading
                                    ? null
                                    : (_) {
                                        if (dragPosition case final target?) {
                                          unawaited(player.seek(target));
                                        }
                                        dragPosition = null;
                                        gestureLabel.value = '';
                                        releaseControls();
                                      },
                                onHorizontalDragCancel: () {
                                  if (dragPosition == null) return;
                                  dragPosition = null;
                                  gestureLabel.value = '';
                                  releaseControls();
                                },
                                onVerticalDragStart: locked || loading
                                    ? null
                                    : (details) {
                                        holdControls();
                                        unawaited(
                                          startLevel(
                                            details.localPosition.dx >
                                                constraints.maxWidth / 2,
                                          ),
                                        );
                                      },
                                onVerticalDragUpdate: locked || loading
                                    ? null
                                    : (details) =>
                                          updateLevel(details.delta.dy),
                                onVerticalDragEnd: locked
                                    ? null
                                    : (_) {
                                        adjustingVolume = null;
                                        gestureLabel.value = '';
                                        releaseControls();
                                      },
                                onVerticalDragCancel: () {
                                  if (adjustingVolume == null) return;
                                  adjustingVolume = null;
                                  gestureLabel.value = '';
                                  releaseControls();
                                },
                                onLongPressStart: locked || loading
                                    ? null
                                    : (_) {
                                        unawaited(player.setRate(2));
                                        gestureLabel.value = '2×';
                                      },
                                onLongPressEnd: locked
                                    ? null
                                    : (_) {
                                        unawaited(player.setRate(rate));
                                        gestureLabel.value = '';
                                      },
                              ),
                            ),
                            if ((loading || buffering) &&
                                error == null &&
                                playbackNotice == null)
                              IgnorePointer(
                                child: Center(
                                  child: ValueListenableBuilder<String>(
                                    valueListenable: loadingLabel,
                                    builder: (context, label, _) =>
                                        DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: Colors.black54,
                                            borderRadius: BorderRadius.circular(
                                              20,
                                            ),
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 16,
                                              vertical: 9,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                const SizedBox.square(
                                                  dimension: 16,
                                                  child:
                                                      CircularProgressIndicator(
                                                        strokeWidth: 2,
                                                        color: Colors.white,
                                                      ),
                                                ),
                                                const SizedBox(width: 10),
                                                Text(
                                                  loading ? label : '正在缓冲',
                                                  style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 13,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                  ),
                                ),
                              ),
                            ValueListenableBuilder<String>(
                              valueListenable: gestureLabel,
                              builder: (context, label, _) => label.isEmpty
                                  ? const SizedBox.shrink()
                                  : IgnorePointer(
                                      child: Center(
                                        child: Card(
                                          color: Colors.black87,
                                          child: Padding(
                                            padding: const EdgeInsets.all(16),
                                            child: Text(
                                              label,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 22,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                            ),
                            if (error != null && !locked)
                              Align(
                                alignment: Alignment.topLeft,
                                child: action(
                                  Icons.arrow_back,
                                  full ? '退出全屏' : '返回',
                                  () {
                                    if (full) {
                                      unawaited(fullscreen(false));
                                    } else {
                                      Navigator.pop(context);
                                    }
                                  },
                                ),
                              ),
                            if (playbackNotice != null && error == null)
                              Center(
                                child: Card(
                                  color: Colors.black87,
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: Text(
                                      playbackNotice!,
                                      style: const TextStyle(
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (error != null)
                              Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '$error',
                                        style: const TextStyle(
                                          color: Colors.white,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                      const SizedBox(height: 12),
                                      Wrap(
                                        alignment: WrapAlignment.center,
                                        spacing: 8,
                                        children: [
                                          FilledButton(
                                            onPressed: retry,
                                            child: Text(
                                              error is SiteVerification
                                                  ? '完成网站验证'
                                                  : '重试',
                                            ),
                                          ),
                                          if (widget.lines.length > 1 ||
                                              widget
                                                      .lines[line]
                                                      .episodes
                                                      .length >
                                                  1)
                                            FilledButton.tonal(
                                              onPressed: chooseEpisode,
                                              child: Text(
                                                widget.lines.length > 1
                                                    ? '换线路'
                                                    : '选集',
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (!locked)
                              PlayerControls(
                                full: full,
                                timeline: timeline,
                                failed: error != null,
                                onNext:
                                    episode + 1 <
                                        widget.lines[line].episodes.length
                                    ? () => unawaited(load(line, episode + 1))
                                    : null,
                                visible: visible && error == null,
                                playing: playing,
                                loading: loading,
                                rate: rate,
                                title: widget.subject.title,
                                subtitle:
                                    '${widget.source.rule.label} · ${current.name}',
                                onPlay: () {
                                  unawaited(togglePlayback());
                                  showControls();
                                },
                                onFullscreen: () =>
                                    unawaited(fullscreen(!full)),
                                onEpisodes: chooseEpisode,
                                onSettings: playbackSettings,
                                onSkip: () => unawaited(
                                  player.seek(
                                    seekPosition(
                                      position + const Duration(seconds: 85),
                                      duration,
                                    ),
                                  ),
                                ),
                                onSeek: (value) => unawaited(
                                  player.seek(seekPosition(value, duration)),
                                ),
                                onSeekStart: holdControls,
                                onActivity: releaseControls,
                              ),
                            if (expanded && visible)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: action(
                                  locked ? Icons.lock : Icons.lock_open,
                                  locked ? '解锁' : '锁定',
                                  () {
                                    setState(() => locked = !locked);
                                    showControls();
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
