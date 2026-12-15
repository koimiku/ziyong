import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../domain/library_backup.dart';
import '../rules/rule_engine.dart';
import '../rules/verification_dialog.dart';
import '../rules/site_client.dart';
import 'watch_page.dart';
import 'service_pages.dart';
import '../data/tokusatsu.dart';
import 'rule_repository.dart';
import 'rule_health_page.dart';

class SourcePage extends StatefulWidget {
  const SourcePage({
    super.key,
    required this.subject,
    required this.controller,
    this.initialRule = '',
    this.createClient = SiteClient.new,
  });
  final Subject subject;
  final AppController controller;
  final String initialRule;
  final SiteClient Function() createClient;
  @override
  State<SourcePage> createState() => _SourcePageState();
}

class _SourcePageState extends State<SourcePage> with WidgetsBindingObserver {
  bool currentRoute = true;
  Completer<void>? resumeSearch;
  void Function(SourceRule)? retrySearch;

  // Finish in-flight requests, but don't compete with video for new connections.
  void updateVisibility(AppLifecycleState? state) {
    if (opening != null ||
        !currentRoute ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      resumeSearch ??= Completer<void>();
    } else {
      resumeSearch?.complete();
      resumeSearch = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    currentRoute = ModalRoute.isCurrentOf(context) ?? true;
    updateVisibility(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      updateVisibility(state);

  late final query = TextEditingController(text: widget.subject.title);
  SiteClient? client, chapterClient;
  final hits = <String, List<SourceHit>>{};
  final errors = <String, Object>{};
  int generation = 0, pending = 0, openingGeneration = 0;
  String selected = '';
  SourceHit? opening;
  List<JsonMap>? cachedInput;
  List<SourceRule> cachedRules = [];
  List<SourceRule> get rules {
    final input = widget.controller.library.rules;
    if (!identical(cachedInput, input)) {
      cachedInput = input;
      cachedRules = widget.subject.id.startsWith('tz:')
          ? [SourceRule(tokusatsuRule)]
          : input
                .where(
                  (rule) =>
                      rule['disabled'] != true && rule['type'] != 'tokusatsu',
                )
                .map(SourceRule.new)
                .toList();
    }
    return cachedRules;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    updateVisibility(WidgetsBinding.instance.lifecycleState);
    if (rules.any((rule) => rule.name == widget.initialRule)) {
      selected = widget.initialRule;
    }
    if (widget.subject.id.startsWith('tz:')) {
      client = widget.createClient();
      hits['Tokuzilla'] = [
        SourceHit(
          SourceRule(tokusatsuRule),
          widget.subject.title,
          '${widget.subject.data['sourceUrl'] ?? 'https://tokuzilla.net/watch/${widget.subject.id.substring(3)}.html'}',
        ),
      ];
    } else {
      unawaited(search());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    generation++;
    openingGeneration++;
    resumeSearch?.complete();
    chapterClient?.close();
    client?.close();
    query.dispose();
    super.dispose();
  }

  Future<void> search() async {
    final keyword = query.text.trim();
    if (keyword.isEmpty) return;
    openingGeneration++;
    opening = null;
    chapterClient?.close();
    chapterClient = null;
    client?.close();
    updateVisibility(WidgetsBinding.instance.lifecycleState);
    final transport = client = widget.createClient();
    final engine = RuleEngine(transport.request);
    final current = ++generation;
    final progress = widget.controller.library.history
        .where((row) => '${row['id']}' == widget.subject.id)
        .firstOrNull?['progress'];
    final previous = progress is Map ? progress['sourceName'] : null;
    final active = rules.where(
      (rule) => selected.isEmpty || rule.name == selected,
    );
    // Start the last working source first, followed by lightweight JSON lookups.
    final sources = [
      ...active.where((r) => r.name == previous),
      ...active.where(
        (r) => r.name != previous && r.text('searchMode') == 'api',
      ),
      ...active.where(
        (r) => r.name != previous && r.text('searchMode') != 'api',
      ),
    ];
    setState(() {
      hits.clear();
      errors.clear();
      pending = sources.length;
    });
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < sources.length && mounted && current == generation) {
        if (resumeSearch case final paused?) {
          await paused.future;
          continue;
        }
        final rule = sources[cursor++];
        try {
          final result = await engine.search(rule, keyword);
          if (mounted && current == generation) {
            setState(() => hits[rule.name] = result.take(60).toList());
          }
        } catch (error) {
          if (mounted && current == generation) {
            setState(() => errors[rule.name] = error);
          }
        } finally {
          if (mounted && current == generation) setState(() => pending--);
        }
      }
    }

    // Keep the other sources' results after a user completes verification.
    retrySearch = (rule) {
      if (!mounted || current != generation || !errors.containsKey(rule.name)) {
        return;
      }
      setState(() {
        errors.remove(rule.name);
        sources.add(rule);
        pending++;
      });
      if (pending <= 3) unawaited(worker());
    };
    await Future.wait(
      List.generate(sources.length.clamp(0, 3), (_) => worker()),
    );
  }

  Future<bool> verify(SiteVerification challenge) =>
      showSiteVerification(context, challenge);

  Future<void> open(SourceHit hit) async {
    final current = ++openingGeneration;
    chapterClient?.close();
    setState(() => opening = hit);
    updateVisibility(WidgetsBinding.instance.lifecycleState);
    try {
      final transport = client;
      if (transport == null) return;
      final chapters = chapterClient = transport.fork();
      final lines = await RuleEngine(chapters.request)
          .chapters(hit.rule, hit.source);
      if (!mounted || current != openingGeneration) return;
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => WatchPage(
            connection: transport,
            subject: widget.subject,
            source: hit,
            lines: lines,
            controller: widget.controller,
          ),
        ),
      );
    } on SiteVerification catch (challenge) {
      if (mounted &&
          current == openingGeneration &&
          await verify(challenge) &&
          mounted &&
          current == openingGeneration) {
        await open(hit);
      }
    } catch (error) {
      if (mounted && current == openingGeneration) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (mounted && current == openingGeneration) {
        chapterClient?.close();
        chapterClient = null;
        setState(() => opening = null);
        updateVisibility(WidgetsBinding.instance.lifecycleState);
      }
    }
  }

  Widget results() {
    final rows = <Object>[
      // Append successful groups in arrival order, keeping existing taps stable.
      for (final group in hits.values)
        if (group.isNotEmpty) ...[group.first.rule, ...group],
      for (final rule in rules)
        if ((selected.isEmpty || selected == rule.name) &&
            (hits[rule.name]?.isEmpty ?? true))
          rule,
    ];
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        if (row case final SourceRule rule) {
          return ListTile(
            title: Text(
              rule.label,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              errors.containsKey(rule.name)
                  ? '${errors[rule.name]}'
                  : hits.containsKey(rule.name)
                  ? '${hits[rule.name]!.length} 个结果'
                  : '正在搜索…',
            ),
            trailing: errors[rule.name] is SiteVerification
                ? TextButton(
                    onPressed: () async {
                      final retry = retrySearch;
                      final done = await verify(
                        errors[rule.name] as SiteVerification,
                      );
                      if (done && mounted) retry?.call(rule);
                    },
                    child: const Text('验证'),
                  )
                : null,
          );
        }
        final hit = row as SourceHit;
        return ListTile(
          contentPadding: const EdgeInsets.only(left: 32, right: 20),
          title: Text(hit.name),
          trailing: identical(opening, hit)
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.chevron_right_rounded),
          onTap: identical(opening, hit) ? null : () => open(hit),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('选择片源'),
      actions: [
        IconButton(
          tooltip: '管理片源',
          icon: const Icon(Icons.tune_rounded),
          onPressed: () async {
            await Navigator.push<void>(
              context,
              MaterialPageRoute(
                builder: (_) => RuleLibraryPage(controller: widget.controller),
              ),
            );
            if (mounted) {
              selected = '';
              unawaited(search());
            }
          },
        ),
      ],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          child: TextField(
            controller: query,
            onSubmitted: (_) => search(),
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: '用其他名称查找片源',
              suffixIcon: IconButton(
                tooltip: '搜索',
                onPressed: search,
                icon: const Icon(Icons.search_rounded),
              ),
            ),
          ),
        ),
        if (rules.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: DropdownButtonFormField<String>(
              initialValue: selected,
              decoration: const InputDecoration(labelText: '搜索范围'),
              items: [
                const DropdownMenuItem(value: '', child: Text('所有片源')),
                ...rules.map(
                  (rule) => DropdownMenuItem(
                    value: rule.name,
                    child: Text(rule.label),
                  ),
                ),
              ],
              onChanged: (value) {
                selected = value ?? '';
                unawaited(search());
              },
            ),
          ),
        const SizedBox(height: 12),
        if (pending > 0) const LinearProgressIndicator(),
        Expanded(
          child: rules.isEmpty
              ? Center(
                  child: FilledButton.tonal(
                    onPressed: () async {
                      await Navigator.push<void>(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              RuleLibraryPage(controller: widget.controller),
                        ),
                      );
                      if (mounted) unawaited(search());
                    },
                    child: const Text('导入片源规则'),
                  ),
                )
              : results(),
        ),
      ],
    ),
  );
}

class RuleLibraryPage extends StatefulWidget {
  const RuleLibraryPage({super.key, required this.controller});
  final AppController controller;
  @override
  State<RuleLibraryPage> createState() => _RuleLibraryPageState();
}

class _RuleLibraryPageState extends State<RuleLibraryPage> {
  bool busy = false;
  Future<void> importRules() async {
    setState(() => busy = true);
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (file == null) return;
      if ((await file.length() ?? 0) > 1024 * 1024) {
        throw const FormatException('规则文件不能超过 1 MB');
      }
      final bytes = <int>[];
      await for (final chunk in file.readAsByteStream()) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw const FormatException('规则文件不能超过 1 MB');
        }
        bytes.addAll(chunk);
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      final list = decoded is List ? decoded : [decoded];
      final validated = LibraryBackup.decode(
        LibraryBackup(
          rules: list
              .map((row) => Map<String, dynamic>.from(row as Map))
              .toList(),
        ).encode(),
      );
      await widget.controller.restore(validated);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已导入 ${validated.rules.length} 条规则')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('片源规则'),
      actions: [
        IconButton(
          tooltip: '规则仓库',
          onPressed: () => Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => RuleRepositoryPage(controller: widget.controller),
            ),
          ),
          icon: const Icon(Icons.extension_outlined),
        ),
        PopupMenuButton<String>(
          tooltip: '添加规则',
          icon: const Icon(Icons.add),
          onSelected: (value) {
            if (value == 'new') {
              Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) => RuleEditorPage(controller: widget.controller),
                ),
              );
            }
            if (value == 'paste') importRuleText(context, widget.controller);
            if (value == 'file') importRules();
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'new', child: Text('新建规则')),
            PopupMenuItem(value: 'paste', child: Text('粘贴规则或链接')),
            PopupMenuItem(value: 'file', child: Text('导入规则文件')),
          ],
        ),
      ],
    ),
    body: ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) => ListView(
        children: [
          if (busy) const LinearProgressIndicator(),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          RuleHealthPage(controller: widget.controller),
                    ),
                  ),
                  icon: const Icon(Icons.network_check_rounded),
                  label: const Text('片源检测'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          RuleRepositoryPage(controller: widget.controller),
                    ),
                  ),
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('一键安装'),
                ),
              ],
            ),
          ),
          for (final rule in widget.controller.library.rules)
            ListTile(
              title: Text('${rule['name']}'),
              subtitle: Text(
                '已安装 · ${rule['disabled'] == true ? '已停用' : '已启用'} · v${rule['version']}\n${rule['baseUrl'] ?? rule['baseURL'] ?? ''}',
              ),
              isThreeLine: true,
              onTap: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      RuleEditorPage(controller: widget.controller, rule: rule),
                ),
              ),
              trailing: PopupMenuButton<String>(
                onSelected: (value) async {
                  if (value == 'toggle') {
                    await widget.controller.restore(
                      LibraryBackup(
                        rules: [
                          {...rule, 'disabled': rule['disabled'] != true},
                        ],
                      ),
                    );
                  }
                  if (value == 'share') {
                    await shareJson('${rule['name']}.json', rule);
                  }
                  if (value == 'remove' && context.mounted) {
                    final remove = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text('移除 ${rule['name']}？'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: const Text('移除'),
                          ),
                        ],
                      ),
                    );
                    if (remove == true) {
                      await widget.controller.removeRecord(
                        'rules',
                        '${rule['name']}',
                      );
                    }
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'toggle',
                    child: Text(rule['disabled'] == true ? '启用' : '停用'),
                  ),
                  PopupMenuItem(value: 'share', child: Text('分享文件')),
                  PopupMenuItem(value: 'remove', child: Text('移除')),
                ],
              ),
            ),
          if (widget.controller.library.rules.isEmpty)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Text('导入规则文件后即可搜索片源'),
            ),
        ],
      ),
    ),
  );
}
