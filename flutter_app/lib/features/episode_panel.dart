import 'package:flutter/material.dart';

import '../rules/rule_engine.dart';

class EpisodePanel extends StatefulWidget {
  const EpisodePanel({
    super.key,
    required this.lines,
    required this.line,
    required this.episode,
    required this.onSelect,
    required this.onClose,
    this.source,
  });
  final List<EpisodeLine> lines;
  final int line, episode;
  final void Function(int, int) onSelect;
  final VoidCallback onClose;
  // In portrait the panel lives under the video and expands into a sheet.
  final String? source;
  @override
  State<EpisodePanel> createState() => _EpisodePanelState();
}

class _EpisodePanelState extends State<EpisodePanel> {
  late int selectedLine = widget.line;
  final scroll = ScrollController();
  (int, int, int)? lastGrid;

  @override
  void didUpdateWidget(EpisodePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.line != widget.line || oldWidget.episode != widget.episode) {
      selectedLine = widget.line;
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  Widget grid(BuildContext context, BoxConstraints constraints) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final episodes = widget.lines[selectedLine].episodes;
    final columns = (constraints.maxWidth / 84).floor().clamp(2, 8);
    final playing = selectedLine == widget.line ? widget.episode : -1;
    final signature = (selectedLine, playing, columns);
    if (lastGrid != signature) {
      lastGrid = signature;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !scroll.hasClients || lastGrid != signature) return;
        final position = scroll.position;
        final row = (playing ~/ columns) * 58.0;
        final visible = position.viewportDimension;
        if (playing >= 0 &&
            row >= position.pixels &&
            row + 48 <= position.pixels + visible) {
          return;
        }
        final offset = playing < 0 ? 0.0 : row - (visible - 48) / 2;
        scroll.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
      });
    }
    return GridView.builder(
      controller: scroll,
      padding: const EdgeInsets.only(bottom: 16),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisExtent: 48,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
      ),
      itemCount: episodes.length,
      itemBuilder: (context, index) {
        final active = index == playing;
        final label = episodes[index].name;
        return Semantics(
          selected: active,
          child: Tooltip(
            message: label,
            child: FilledButton(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                backgroundColor: active
                    ? colors.primary
                    : colors.surfaceContainerHigh,
                foregroundColor: active ? colors.onPrimary : colors.onSurface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(13),
                ),
              ),
              onPressed: () => widget.onSelect(selectedLine, index),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (active) ...[
                    const Icon(Icons.equalizer_rounded, size: 16),
                    const SizedBox(width: 3),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final inline = widget.source != null;
    final episodes = widget.lines[widget.line].episodes;
    final next = widget.episode + 1;
    final count = widget.lines[selectedLine].episodes.length;
    return LayoutBuilder(
      builder: (context, space) {
        final compact = space.maxHeight < 230;
        if (inline && space.maxHeight < 156) {
          lastGrid = null;
          return Center(
            child: TextButton.icon(
              onPressed: widget.onClose,
              icon: const Icon(Icons.playlist_play_rounded),
              label: const Text('选集与线路'),
            ),
          );
        }
        return Padding(
          padding: EdgeInsets.fromLTRB(18, compact ? 4 : 14, 18, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (inline && !compact) ...[
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            episodes[widget.episode].name,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${widget.source} · ${widget.lines[widget.line].name}',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    if (next < episodes.length)
                      FilledButton.tonalIcon(
                        onPressed: () => widget.onSelect(widget.line, next),
                        icon: const Icon(Icons.skip_next_rounded, size: 21),
                        label: const Text('下一集'),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Divider(height: 1, color: colors.outlineVariant),
              ],
              Row(
                children: [
                  Text(
                    '选集',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '共 $count 集',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (inline)
                    TextButton.icon(
                      onPressed: widget.onClose,
                      iconAlignment: IconAlignment.end,
                      icon: const Icon(Icons.expand_more_rounded, size: 20),
                      label: const Text('展开'),
                    )
                  else
                    IconButton(
                      tooltip: '关闭选集',
                      onPressed: widget.onClose,
                      icon: const Icon(Icons.close_rounded),
                    ),
                ],
              ),
              if (widget.lines.length > 1) ...[
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < widget.lines.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            showCheckmark: false,
                            shape: const StadiumBorder(),
                            label: Text(widget.lines[i].name),
                            selected: i == selectedLine,
                            onSelected: (_) => setState(() => selectedLine = i),
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(height: compact ? 4 : 12),
              ],
              Expanded(child: LayoutBuilder(builder: grid)),
            ],
          ),
        );
      },
    );
  }
}
