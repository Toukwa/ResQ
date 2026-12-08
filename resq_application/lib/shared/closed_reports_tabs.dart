import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import 'resq_dropdown.dart';

/// The closed-reports panel under the queues (Fleet & Vehicles, both maps):
/// Declined (also cancelled), Completed and Invalid (prank reports, closed after the warning was unlocked).
class ClosedReportsTabs {
  static const tabs = ['Declined', 'Completed', 'Invalid'];

  static const _red = AppColors.danger;
  static const _green = AppColors.success;
  static const _purple = Color(0xFF7C3AED);

  static Color colorOf(String tab) => switch (tab) {
        'Completed' => _green,
        'Invalid' => _purple,
        _ => _red,
      };

  static IconData iconOf(String tab) => switch (tab) {
        'Completed' => Icons.check_circle_outline,
        'Invalid' => Icons.gpp_bad_outlined,
        _ => Icons.cancel_outlined,
      };

  /// Text colour on a tint: brighter on dark backgrounds.
  static Color textOf(String tab) {
    final c = colorOf(tab);
    return ThemeService.instance.isDark ? Color.lerp(c, Colors.white, 0.45)! : c;
  }

  /// Panel background and border for the open tab.
  static ({Color bg, Color border}) panel(String tab) {
    final c = colorOf(tab);
    final dark = ThemeService.instance.isDark;
    return (
      bg: Color.alphaBlend(c.withValues(alpha: dark ? 0.12 : 0.05), ThemeService.instance.cardBackground),
      border: c.withValues(alpha: dark ? 0.45 : 0.25),
    );
  }

  static String emptyText(String tab) => switch (tab) {
        'Completed' => 'No completed incidents',
        'Invalid' => 'No invalid (prank) reports',
        _ => 'No cancelled requests',
      };
}

/// Dropdown to pick which closed reports to show, with the count on the right.
class ClosedReportsHeader extends StatelessWidget {
  final String selected;
  final int count;
  final ValueChanged<String> onSelect;
  const ClosedReportsHeader({super.key, required this.selected, required this.count, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 170,
          child: ResqSelect<String>(
            value: selected,
            height: 34,
            compact: true,
            onChanged: (v) {
              if (v != null) onSelect(v);
            },
            options: [
              for (final tab in ClosedReportsTabs.tabs)
                ResqOption(tab, tab, icon: ClosedReportsTabs.iconOf(tab), color: ClosedReportsTabs.colorOf(tab)),
            ],
          ),
        ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: ClosedReportsTabs.colorOf(selected).withValues(alpha: ThemeService.instance.isDark ? 0.3 : 0.14),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            '$count',
            style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: ClosedReportsTabs.textOf(selected)),
          ),
        ),
      ],
    );
  }
}
