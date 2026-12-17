import 'package:flutter/material.dart';

/// Scroll the active tab into view on resume, including long source lists.
class PickerTabs extends StatefulWidget {
  const PickerTabs({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelect,
    required this.tooltip,
    this.playing,
  });

  final List<String> labels;
  final int selected;
  final int? playing;
  final ValueChanged<int> onSelect;
  final String tooltip;

  @override
  State<PickerTabs> createState() => _PickerTabsState();
}

class _PickerTabsState extends State<PickerTabs> with TickerProviderStateMixin {
  late TabController controller = createController();

  TabController createController() => TabController(
    length: widget.labels.length,
    initialIndex: widget.selected,
    vsync: this,
  );

  @override
  void didUpdateWidget(PickerTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (controller.length != widget.labels.length) {
      controller.dispose();
      controller = createController();
    } else if (controller.index != widget.selected) {
      controller.animateTo(widget.selected);
    }
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: TabBar(
            controller: controller,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            dividerColor: Colors.transparent,
            labelPadding: const EdgeInsets.symmetric(horizontal: 12),
            labelStyle: Theme.of(context).textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.w700),
            unselectedLabelStyle: Theme.of(context).textTheme.titleSmall,
            onTap: widget.onSelect,
            tabs: [
              for (var i = 0; i < widget.labels.length; i++)
                Tab(
                  height: 42,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 164),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (i == widget.playing) ...[
                          Icon(
                            Icons.equalizer_rounded,
                            size: 16,
                            color: colors.primary,
                            semanticLabel: '正在播放',
                          ),
                          const SizedBox(width: 4),
                        ],
                        Flexible(
                          child: Text(
                            widget.labels[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (widget.labels.length > 3 || widget.labels.any((s) => s.length > 10))
          PopupMenuButton<int>(
            tooltip: widget.tooltip,
            initialValue: widget.selected,
            icon: const Icon(Icons.format_list_bulleted_rounded, size: 21),
            onSelected: widget.onSelect,
            itemBuilder: (context) => [
              for (var i = 0; i < widget.labels.length; i++)
                CheckedPopupMenuItem(
                  value: i,
                  checked: i == widget.selected,
                  child: Text(widget.labels[i]),
                ),
            ],
          ),
      ],
    );
  }
}
