import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/text_styles.dart';

/// The builder stays mounted while the drawer changes height.
Future<T?> showGrablyticInsetSheet<T>(
  BuildContext context, {
  required String title,
  String? subtitle,
  required WidgetBuilder builder,
}) {
  final duration = GrablyticMotion.duration(
    context,
    GrablyticMotion.drawerEntrance,
  );
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    enableDrag: false,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    sheetAnimationStyle: AnimationStyle(
      duration: duration,
      reverseDuration: duration,
    ),
    builder: (context) => _InsetSheet(
      title: title,
      subtitle: subtitle,
      content: Builder(builder: builder),
    ),
  );
}

class _InsetSheet extends StatefulWidget {
  const _InsetSheet({
    required this.title,
    required this.subtitle,
    required this.content,
  });

  final String title;
  final String? subtitle;
  final Widget content;

  @override
  State<_InsetSheet> createState() => _InsetSheetState();
}

class _InsetSheetState extends State<_InsetSheet> {
  bool _expanded = false;
  double _drag = 0;

  void _toggle() => setState(() => _expanded = !_expanded);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final keyboardOpen = keyboard > 0;
    final expanded = _expanded || keyboardOpen;
    final label = expanded ? 'Collapse drawer' : 'Expand drawer';
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(
          GrablyticSpacing.md,
          0,
          GrablyticSpacing.md,
          GrablyticSpacing.sm,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => AnimatedContainer(
            duration: GrablyticMotion.duration(
              context,
              GrablyticMotion.drawerResize,
            ),
            curve: GrablyticMotion.curve,
            height: constraints.maxHeight * (expanded ? 0.86 : 0.58),
            child: Material(
              color: theme.scaffoldBackgroundColor,
              clipBehavior: Clip.antiAlias,
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(GrablyticRadii.insetSheetTop),
                  bottom: Radius.circular(GrablyticRadii.md),
                ),
              ),
              child: Column(
                children: [
                  GestureDetector(
                    key: const Key('inset-sheet-handle'),
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragStart: (_) => _drag = 0,
                    onVerticalDragUpdate: (event) => _drag += event.delta.dy,
                    onVerticalDragEnd: (_) {
                      if (_drag < -30 && !expanded) _toggle();
                      if (_drag > 30 && keyboardOpen) {
                        FocusScope.of(context).unfocus();
                      } else if (_drag > 30) {
                        if (_expanded) {
                          _toggle();
                        } else {
                          Navigator.of(context).pop();
                        }
                      }
                    },
                    child: InkWell(
                      onTap: keyboardOpen ? null : _toggle,
                      child: Semantics(
                        label: label,
                        button: true,
                        child: SizedBox(
                          width: double.infinity,
                          height: kMinInteractiveDimension,
                          child: Center(
                            child: Container(
                              width: 38,
                              height: 4,
                              decoration: BoxDecoration(
                                color: theme.colorScheme.outline,
                                borderRadius: BorderRadius.circular(
                                  GrablyticRadii.pill,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: GrablyticSpacing.lg),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.title,
                                style: theme.textTheme.sectionHeading,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (widget.subtitle case final subtitle?)
                                Text(
                                  subtitle,
                                  style: theme.textTheme.supporting,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: label,
                          onPressed: keyboardOpen ? null : _toggle,
                          icon: Icon(
                            expanded
                                ? Icons.keyboard_arrow_down
                                : Icons.keyboard_arrow_up,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                  Expanded(child: widget.content),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
