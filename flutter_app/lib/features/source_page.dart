import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show mergeSort;
import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../domain/library_backup.dart';
import '../domain/playback_policy.dart';
import '../domain/source_match.dart';
import '../rules/rule_engine.dart';
import '../rules/verification_dialog.dart';
import '../rules/site_client.dart';
import 'watch_page.dart';
import 'picker_tabs.dart';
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
    this.useHistory = true,
    this.createClient = SiteClient.new,
  });
  final Subject subject;
  final AppController controller;
  final String initialRule;
  final bool useHistory;
  final SiteClient Function() createClient;
  @override
  State<SourcePage> createState() => _SourcePageState();
}

class _SourcePageState extends State<SourcePage> with WidgetsBindingObserver {
  bool currentRoute = true;
  void Function([SourceRule? retry])? schedule;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    currentRoute = ModalRoute.isCurrentOf(context) ?? true;
    schedule?.call();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => schedule?.call();

  late final query = TextEditingController(text: widget.subject.title);
  SiteClient? client, chapterClient;
  final hits = <String, SourceMatches>{};
  bool showAll = false;
  final errors = <String, Object>{};
  int generation = 0, pending = 0;
  String selected = '';
  bool singleSourceSearch = false;
  SourceHit? opening;
  SourceHit? remembered;
  List<SourceRule> ranked = [];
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
    if (rules.any((rule) => rule.name == widget.initialRule)) {
      selected = widget.initialRule;
    }
    if (widget.subject.id.startsWith('tz:')) {
      client = widget.createClient();
      ranked = rules;
      hits[rules.single.name] = SourceMatches([
        SourceHit(
          rules.single,
          widget.subject.title,
          '${widget.subject.data['sourceUrl'] ?? 'https://tokuzilla.net/watch/${widget.subject.id.substring(3)}.html'}',
        ),
      ]);
    } else {
      search(useHistory: widget.useHistory);
    }
  }

  void cancelOpening() {
    chapterClient?.close();
    chapterClient = null;
    opening = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    generation++;
    cancelOpening();
    client?.close();
    query.dispose();
    super.dispose();
  }

  bool inScope(String name) => selected.isEmpty || selected == name;

  void search({bool useHistory = false}) {
    final keyword = query.text.trim();
    if (keyword.isEmpty) return;
    final matcher = SourceTitleMatcher(
      keyword,
      aliases: keyword == widget.subject.title.trim()
          ? sourceAliases(widget.subject)
          : const [],
    );
    cancelOpening();
    client?.close();
    final transport = client = widget.createClient();
    final engine = RuleEngine(transport.request);
    final current = ++generation;
    final progress = widget.controller.progressFor(widget.subject);
    final previous = progress?['sourceName'];
    singleSourceSearch = selected.isNotEmpty;
    ranked = rules.where((rule) => inScope(rule.name)).toList();
    int priority(SourceRule rule) => widget.controller.playbackStats.priority(
      rule,
      previous: rule.name == previous,
    );
    mergeSort(ranked, compare: (a, b) => priority(a).compareTo(priority(b)));
    final queue = {for (final rule in ranked) rule.name: rule};
    final last = queue[previous];
    remembered = useHistory && last != null
        ? rememberedSource(progress, last)
        : null;
    setState(() {
      showAll = false;
      hits.clear();
      if (remembered case final hit?) {
        queue.remove(hit.rule.name);
        hits[hit.rule.name] = SourceMatches([hit]);
      }
      errors.clear();
      pending = queue.length;
    });
    var running = 0;
    Future<void> fetch(SourceRule rule) async {
      running++;
      Object result;
      try {
        result = matcher.select(await engine.search(rule, keyword));
      } catch (error) {
        result = error;
      }
      if (!mounted || current != generation) return;
      running--;
      setState(() {
        if (result is SourceMatches) {
          hits[rule.name] = result;
        } else {
          errors[rule.name] = result;
        }
        pending--;
      });
      schedule!();
    }

    schedule = ([retry]) {
      if (!mounted || current != generation) return;
      if (retry != null && errors.remove(retry.name) != null) {
        queue[retry.name] = retry;
        setState(() => pending++);
      }
      // Leave connections free for playback while fetching episodes or watching.
      if (opening != null ||
          !currentRoute ||
          const {
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.detached,
          }.contains(WidgetsBinding.instance.lifecycleState)) {
        return;
      }
      // Reserve one extra request for an explicit tab selection.
      while (queue.isNotEmpty && running < 4) {
        if (running == 3 && !queue.containsKey(selected)) break;
        final rule = queue.remove(selected) ?? queue.remove(queue.keys.first)!;
        unawaited(fetch(rule));
      }
    };
    schedule!();
  }

  Future<bool> verify(SiteVerification challenge) =>
      showSiteVerification(context, challenge);

  void filter(String name) {
    if (name == selected) return;
    cancelOpening();
    setState(() {
      selected = name;
      showAll = false;
    });
    if (singleSourceSearch) {
      search();
    } else {
      schedule?.call();
    }
  }

  Future<void> open(SourceHit hit) async {
    final transport = client;
    if (transport == null) return;
    cancelOpening();
    final chapters = chapterClient = transport.fork();
    bool isCurrent() => identical(chapterClient, chapters);
    setState(() => opening = hit);
    try {
      final lines = await RuleEngine(chapters.request)
          .chapters(hit.rule, hit.source);
      if (!mounted || !isCurrent()) return;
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
      if (isCurrent() && await verify(challenge) && isCurrent()) {
        await open(hit);
      }
    } catch (error) {
      if (mounted && isCurrent()) {
        if (identical(hit, remembered)) {
          remembered = null;
          hits.remove(hit.rule.name);
          errors[hit.rule.name] = error;
          schedule?.call(hit.rule);
        }
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    } finally {
      if (isCurrent()) {
        setState(cancelOpening);
        schedule?.call();
      }
    }
  }

  Future<void> manageRules() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => RuleLibraryPage(controller: widget.controller),
      ),
    );
    if (!mounted) return;
    setState(() => selected = '');
    if (query.text.trim().isEmpty) query.text = widget.subject.title;
    search();
  }

  Widget resultRow(List<Object> rows, int index) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final row = rows[index];
    if (row case final SourceRule rule) {
      final failure = errors[rule.name]!;
      final challenge = failure is SiteVerification;
      return ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 6),
        leading: Icon(
          challenge ? Icons.verified_user_outlined : Icons.cloud_off_outlined,
          size: 21,
          color: colors.onSurfaceVariant,
        ),
        title: Text(rule.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(challenge ? '需要网站验证' : '暂时无法连接'),
        trailing: TextButton(
          onPressed: () async {
            final retry = schedule;
            if (challenge && !await verify(failure)) return;
            retry?.call(rule);
          },
          child: Text(challenge ? '验证' : '重试'),
        ),
      );
    }
    if (row case final List<SourceHit> group) {
      final rule = group.first.rule;
      return Padding(
        padding: const EdgeInsets.fromLTRB(6, 16, 6, 8),
        child: Row(
          children: [
            Flexible(
              child: Text(
                rule.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: colors.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              identical(group.first, remembered) ? '上次播放' : '${group.length}',
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    final hit = row as SourceHit;
    final busy = identical(opening, hit);
    final first = rows[index - 1] is! SourceHit;
    final last = index == rows.length - 1 || rows[index + 1] is! SourceHit;
    const curve = Radius.circular(18);
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 4 : 2),
      child: Material(
        color: busy ? colors.primaryContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.vertical(
          top: first ? curve : const Radius.circular(4),
          bottom: last ? curve : const Radius.circular(4),
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 2,
          ),
          title: Text(
            hit.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyLarge?.copyWith(
              fontWeight: FontWeight.w500,
            ),
          ),
          trailing: busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(Icons.play_circle_outline_rounded, color: colors.primary),
          onTap: busy ? null : () => open(hit),
        ),
      ),
    );
  }

  Widget results() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rows = <Object>[];
    var hasOthers = false;
    var sourceCount = 0, hitCount = 0;
    for (final rule in ranked) {
      final result = hits[rule.name];
      if (result == null || !inScope(rule.name)) continue;
      hasOthers |= result.others.isNotEmpty;
      final group = result.visible(showAll);
      if (group.isEmpty) continue;
      rows
        ..add(group)
        ..addAll(group);
      sourceCount++;
      hitCount += group.length;
    }
    rows.addAll(
      rules.where(
        (rule) => inScope(rule.name) && errors.containsKey(rule.name),
      ),
    );
    final searching = selected.isEmpty
        ? pending > 0
        : !hits.containsKey(selected) && !errors.containsKey(selected);
    final summary = hitCount > 0
        ? '$sourceCount 个片源 · $hitCount 个结果'
        : searching
        ? '正在查找片源…'
        : '没有找到匹配的剧集';
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              const SizedBox(height: 44),
              Expanded(
                child: Text(
                  summary,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              if (hasOthers)
                TextButton(
                  onPressed: () => setState(() => showAll = !showAll),
                  child: Text(showAll ? '只看匹配' : '查看全部结果'),
                )
              else if (searching && selected.isEmpty)
                Text(
                  '${rules.length - pending} / ${rules.length}',
                  style: theme.textTheme.labelMedium,
                ),
            ],
          ),
        ),
        SizedBox(
          height: 2,
          child: searching
              ? LinearProgressIndicator(
                  value: selected.isEmpty
                      ? (rules.length - pending) / rules.length
                      : null,
                  backgroundColor: colors.surfaceContainer,
                )
              : null,
        ),
        Expanded(
          child: rows.isEmpty
              ? searching
                    ? const SizedBox.shrink()
                    : Center(
                        child: TextButton.icon(
                          onPressed: search,
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('重新搜索'),
                        ),
                      )
              : ListView.builder(
                  key: ValueKey((generation, selected)),
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  itemCount: rows.length,
                  itemBuilder: (_, index) => resultRow(rows, index),
                ),
        ),
      ],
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
          onPressed: manageRules,
        ),
      ],
    ),
    body: SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: rules.isEmpty
              ? Center(
                  child: FilledButton.tonal(
                    onPressed: manageRules,
                    child: const Text('导入片源规则'),
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      child: TextField(
                        controller: query,
                        onSubmitted: (_) => search(),
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          hintText: '用其他名称查找片源',
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                          suffixIcon: IconButton(
                            tooltip: '搜索',
                            onPressed: search,
                            icon: const Icon(Icons.search_rounded),
                          ),
                        ),
                      ),
                    ),
                    if (rules.length > 1)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: PickerTabs(
                          labels: ['全部', for (final rule in rules) rule.label],
                          selected:
                              rules.indexWhere((r) => r.name == selected) + 1,
                          tooltip: '全部片源',
                          onSelect: (i) =>
                              filter(i == 0 ? '' : rules[i - 1].name),
                        ),
                      ),
                    Expanded(child: results()),
                  ],
                ),
        ),
      ),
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
