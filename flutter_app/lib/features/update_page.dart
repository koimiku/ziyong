import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/app_update.dart';

class UpdatePage extends StatefulWidget {
  const UpdatePage({
    super.key,
    this.lookup = checkUpdate,
    this.createDownload = UpdateDownload.new,
  });
  final Future<AppRelease> Function() lookup;
  final UpdateDownload Function() createDownload;

  @override
  State<UpdatePage> createState() => _UpdatePageState();
}

class _UpdatePageState extends State<UpdatePage> with WidgetsBindingObserver {
  static const channel = MethodChannel('anime/native');
  bool checking = false, installing = false, awaitingPermission = false;
  bool manualFallback = false;
  String message = '';
  AppRelease? release;
  UpdateDownload? transfer;
  File? ready;
  int received = 0;
  bool get busy => checking || installing || transfer != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(check());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    transfer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && awaitingPermission && !busy) {
      unawaited(resumeInstall());
    }
  }

  Future<void> resumeInstall() async {
    awaitingPermission = false;
    try {
      final allowed = await channel.invokeMethod<bool>('canInstallUpdates');
      if (allowed == true &&
          mounted &&
          !busy &&
          ready != null &&
          ModalRoute.isCurrentOf(context) == true) {
        await install();
      }
    } on PlatformException {
      if (mounted) setState(() => message = '请检查系统安装权限后继续安装');
    }
  }

  Future<void> check() async {
    if (busy) return;
    setState(() {
      checking = true;
      manualFallback = false;
      message = '';
      awaitingPermission = false;
      ready = null;
      release = null;
    });
    try {
      final value = await widget.lookup();
      if (!mounted) return;
      if (!newerVersion(value.version, appVersion)) {
        message = '已是最新版本';
      } else {
        release = value;
        if (!value.downloadable) {
          manualFallback = true;
          message = '暂时没有可校验的安装包，请稍后重试';
        }
      }
    } catch (_) {
      manualFallback = true;
      message = '暂时无法检查更新，请检查网络后重试';
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  Future<void> download() async {
    final value = release;
    if (value == null || busy) return;
    final task = widget.createDownload();
    setState(() {
      transfer = task;
      manualFallback = false;
      message = '';
      received = 0;
    });
    try {
      final file = await task.run(
        value,
        onProgress: (bytes) {
          if (mounted && !task.cancelled) setState(() => received = bytes);
        },
      );
      if (!mounted || task.cancelled) return;
      ready = file;
      message = value.android
          ? '校验通过，可以安装'
          : '已保存到 ${file.path}，请完整解压后运行 anime.exe';
    } catch (error) {
      message = switch (error) {
        FormatException(:final message) => message,
        FileSystemException() => '无法保存更新包，请检查剩余空间和写入权限',
        TimeoutException() => '下载超时，请稍后重试',
        _ => '下载失败，请检查网络后重试',
      };
    } finally {
      if (mounted) {
        setState(() {
          transfer = null;
          manualFallback = !task.cancelled && ready == null;
          if (task.cancelled) message = '已取消下载';
        });
      }
    }
    if (mounted &&
        ready != null &&
        value.android &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        ModalRoute.isCurrentOf(context) == true) {
      await install();
    }
  }

  Future<void> install() async {
    if (busy || ready == null) return;
    setState(() {
      awaitingPermission = false;
      installing = true;
      manualFallback = false;
    });
    try {
      if (!release!.android) {
        if (!await launchUrl(ready!.parent.uri)) {
          message = '请在下载文件夹的 anime 目录中查看新版压缩包';
        }
        return;
      }
      final launched = await channel.invokeMethod<bool>('installUpdate', {
        'version': release!.version.substring(1),
      });
      awaitingPermission = launched == false;
      message = awaitingPermission
          ? '请在系统设置中允许此来源安装应用，返回后继续安装'
          : '请在系统安装界面确认更新';
    } on PlatformException catch (e) {
      if (e.code == 'invalid') ready = null;
      manualFallback = e.code != 'inactive';
      message = e.message ?? '暂时无法打开安装包';
    } catch (_) {
      message = '暂时无法打开安装包，请稍后重试';
    } finally {
      if (mounted) setState(() => installing = false);
    }
  }

  String mb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = release;
    final task = transfer;
    return Scaffold(
      appBar: AppBar(title: const Text('应用更新')),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 40),
            children: [
              Text(
                value == null ? 'anime $appVersion' : '发现新版本 ${value.version}',
                style: theme.textTheme.headlineSmall,
              ),
              const SizedBox(height: 8),
              Text(
                value == null ? '检查正式版本更新' : '当前版本 $appVersion',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              if (checking) const LinearProgressIndicator(),
              if (value != null) ...[
                if (value.notes.trim().isNotEmpty) ...[
                  Text(
                    value.notes.trim(),
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.55),
                  ),
                  const SizedBox(height: 20),
                ],
                if (value.downloadable) ...[
                  if (task != null) ...[
                    LinearProgressIndicator(
                      value: received == value.size
                          ? null
                          : received / value.size,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      received == value.size
                          ? '正在校验安装包…'
                          : '${mb(received)} / ${mb(value.size)}  ·  ${(100 * received / value.size).floor()}%',
                    ),
                    TextButton(
                      onPressed: task.cancel,
                      child: const Text('取消下载'),
                    ),
                  ] else if (ready != null)
                    FilledButton.icon(
                      onPressed: busy ? null : install,
                      icon: Icon(
                        value.android
                            ? Icons.system_update_alt
                            : Icons.folder_open_rounded,
                      ),
                      label: Text(value.android ? '继续安装' : '打开下载文件夹'),
                    )
                  else
                    FilledButton.icon(
                      onPressed: busy ? null : download,
                      icon: const Icon(Icons.download_rounded),
                      label: Text('下载更新 · ${mb(value.size)}'),
                    ),
                  const SizedBox(height: 12),
                  Text(
                    value.android
                        ? '下载并校验后，由系统确认安装。首次更新可能需要允许此来源安装应用。'
                        : '下载后请解压 ZIP，运行新版 anime.exe。',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ],
              if (message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(message),
                ),
              if (!busy) ...[
                const SizedBox(height: 16),
                if (value == null || !value.downloadable)
                  FilledButton.tonal(
                    onPressed: check,
                    child: const Text('重新检查'),
                  ),
                if (manualFallback)
                  TextButton(
                    onPressed: () => launchUrl(
                      Uri.parse(releasesUrl),
                      mode: LaunchMode.externalApplication,
                    ),
                    child: const Text('手动打开发布页'),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
