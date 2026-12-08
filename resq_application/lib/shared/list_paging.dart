import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import 'resq_dropdown.dart';

/// The items on [page] (1-based) when showing [size] per page.
List<T> pageOf<T>(List<T> items, int page, int size) {
  final start = (page - 1) * size;
  if (start >= items.length || start < 0) return <T>[];
  return items.sublist(start, math.min(start + size, items.length));
}

/// Number of pages for [count] items ([size] per page); at least 1.
int pageCount(int count, int size) => count <= 0 ? 1 : (count / size).ceil();

/// "Showing 11–20 of 48   ‹ 1 2 3 … 5 ›". Hidden when everything fits on one page.
class PageBar extends StatelessWidget {
  final int page;
  final int total;
  final int pageSize;
  final ValueChanged<int> onPage;
  final EdgeInsetsGeometry padding;

  /// Narrow panels: just "‹ 2 / 5 ›".
  final bool compact;

  const PageBar({
    super.key,
    required this.page,
    required this.total,
    required this.pageSize,
    required this.onPage,
    this.padding = const EdgeInsets.only(top: 10),
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final pages = pageCount(total, pageSize);
    if (pages <= 1) return const SizedBox.shrink();
    final ts = ThemeService.instance;
    final p = page.clamp(1, pages);
    final from = (p - 1) * pageSize + 1;
    final to = math.min(p * pageSize, total);

    // Page numbers to show: first, last, and two around the current one
    final nums = <int>{1, pages, for (var i = p - 1; i <= p + 1; i++) if (i >= 1 && i <= pages) i}.toList()..sort();

    Widget btn(Widget child, VoidCallback? onTap, {bool active = false}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: active ? const Color(0xFFEA580C) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: onTap,
              child: Container(
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: DefaultTextStyle.merge(
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: active ? Colors.white : (onTap == null ? ts.textMuted : ts.textPrimary),
                  ),
                  child: IconTheme.merge(
                    data: IconThemeData(size: 20, color: onTap == null ? ts.textMuted : ts.textPrimary),
                    child: child,
                  ),
                ),
              ),
            ),
          ),
        );

    final prev = btn(const Icon(Icons.chevron_left_rounded), p > 1 ? () => onPage(p - 1) : null);
    final next = btn(const Icon(Icons.chevron_right_rounded), p < pages ? () => onPage(p + 1) : null);
    if (compact) {
      return Padding(
        padding: padding,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            prev,
            Text('$p / $pages', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: ts.textSecondary)),
            next,
          ],
        ),
      );
    }

    final buttons = <Widget>[prev];
    int? last;
    for (final n in nums) {
      if (last != null && n - last > 1) buttons.add(btn(const Text('…'), null));
      buttons.add(btn(Text('$n'), n == p ? null : () => onPage(n), active: n == p));
      last = n;
    }
    buttons.add(next);

    return Padding(
      padding: padding,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 6,
        spacing: 12,
        children: [
          Text('Showing $from–$to of $total', style: TextStyle(fontSize: 12, color: ts.textSecondary)),
          Row(mainAxisSize: MainAxisSize.min, children: buttons),
        ],
      ),
    );
  }
}

/// Compact search box for filtering a list.
class ListSearchField extends StatelessWidget {
  final ValueChanged<String> onChanged;
  final String hint;
  final double width;
  final TextEditingController? controller;

  const ListSearchField({super.key, required this.onChanged, this.hint = 'Search…', this.width = 260, this.controller});

  @override
  Widget build(BuildContext context) {
    final ts = ThemeService.instance;
    return SizedBox(
      width: width,
      height: 38,
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        style: TextStyle(fontSize: 13, color: ts.textPrimary),
        decoration: InputDecoration(
          isDense: true,
          hintText: hint,
          hintStyle: TextStyle(fontSize: 13, color: ts.textMuted),
          prefixIcon: Icon(Icons.search_rounded, size: 18, color: ts.textMuted),
          filled: true,
          fillColor: ts.cardBackground,
          contentPadding: const EdgeInsets.symmetric(vertical: 8),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: ts.borderColor)),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: ts.borderColor)),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFFEA580C), width: 1.5),
          ),
        ),
      ),
    );
  }
}

/// Filter dropdown with counts, e.g. "All 12 / Available 5 / En Route 4 / Offline 3".
/// (Was a row of chips; kept the name so every filter shares one look.)
class CountChips extends StatelessWidget {
  final List<String> options;
  final String selected;
  final int Function(String option) countOf;
  final Color Function(String option)? colorOf;
  final ValueChanged<String> onSelect;

  const CountChips({
    super.key,
    required this.options,
    required this.selected,
    required this.countOf,
    required this.onSelect,
    this.colorOf,
    this.icon = Icons.filter_list_rounded,
    this.iconOf,
    this.width = 200,
  });

  /// Leading icon of the field.
  final IconData icon;

  /// Icon for an option (e.g. an agency's symbol); else a coloured dot.
  final IconData? Function(String option)? iconOf;

  /// Width when the space around it is unbounded (e.g. in a row of other widgets).
  final double width;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final w = box.maxWidth.isFinite ? box.maxWidth.clamp(0, width + 80).toDouble() : width;
      return SizedBox(
        width: w,
        child: ResqSelect<String>(
          value: selected,
          height: 38,
          compact: true,
          icon: icon,
          onChanged: (v) {
            if (v != null) onSelect(v);
          },
          options: [
            for (final o in options)
              ResqOption(o, o,
                  count: countOf(o),
                  color: colorOf?.call(o) ?? AppColors.brand,
                  icon: iconOf?.call(o) ?? (o.startsWith('All') ? Icons.all_inclusive_rounded : null)),
          ],
        ),
      );
    });
  }
}
