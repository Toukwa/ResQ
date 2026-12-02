import 'package:flutter/material.dart';

import '../services/theme_service.dart';
import 'list_paging.dart';

/// Shape for the bell's dropdown menu, shared by the staff headers.
RoundedRectangleBorder staffMenuShape() => RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(color: ThemeService.instance.borderColor),
    );

/// Staff bell dropdown (Admin and Super Admin): same look as the citizen notification
/// list (icon header, rounded cards with a coloured type icon, unread ones highlighted).
class StaffNotificationsPanel extends StatefulWidget {
  final List<Map<String, dynamic>> notifications;
  final int unreadCount;
  final VoidCallback? onMarkAllRead;
  final ValueChanged<Map<String, dynamic>> onTap;
  final String Function(DateTime) timeAgo;

  const StaffNotificationsPanel({
    super.key,
    required this.notifications,
    required this.unreadCount,
    required this.onMarkAllRead,
    required this.onTap,
    required this.timeAgo,
  });

  static const _orange = AppColors.brand;

  /// Icon and colour by what the notification is about.
  static ({IconData icon, Color color}) _look(Map n) {
    final t = '${n['type'] ?? n['notificationType'] ?? ''} ${n['title'] ?? ''} ${n['message'] ?? ''}'.toUpperCase();
    if (t.contains('DISPATCH')) return (icon: Icons.local_shipping_rounded, color: const Color(0xFF2563EB));
    if (t.contains('COMPLET')) return (icon: Icons.check_circle_rounded, color: AppColors.success);
    if (t.contains('DECLIN') || t.contains('CANCEL')) return (icon: Icons.cancel_rounded, color: AppColors.danger);
    if (t.contains('EMERGENCY')) return (icon: Icons.campaign_rounded, color: AppColors.danger);
    return (icon: Icons.info_rounded, color: _orange);
  }

  /// Filter group a notification belongs to (matches the icons above).
  static String _kind(Map n) {
    final t = '${n['type'] ?? n['notificationType'] ?? ''} ${n['title'] ?? ''} ${n['message'] ?? ''}'.toUpperCase();
    if (t.contains('DISPATCH')) return 'Dispatches';
    if (t.contains('COMPLET')) return 'Completed';
    if (t.contains('DECLIN') || t.contains('CANCEL')) return 'Declined';
    if (t.contains('EMERGENCY')) return 'Reports';
    return 'Other';
  }

  static Color _lookOfKind(String kind) => switch (kind) {
        'Dispatches' => const Color(0xFF2563EB),
        'Completed' => AppColors.success,
        'Declined' || 'Reports' => AppColors.danger,
        _ => _orange,
      };

  static bool _unread(Map n) => n['isRead'] == false || n['unread'] == true;

  @override
  State<StaffNotificationsPanel> createState() => _StaffNotificationsPanelState();
}

class _StaffNotificationsPanelState extends State<StaffNotificationsPanel> {
  static const _orange = StaffNotificationsPanel._orange;
  static const _step = 15; // shown per "Show more"
  String _filter = 'All';
  int _limit = _step;

  @override
  Widget build(BuildContext context) {
    final notifications = widget.notifications;
    final unreadCount = widget.unreadCount;
    final timeAgo = widget.timeAgo;
    int countOf(String f) => switch (f) {
          'All' => notifications.length,
          'Unread' => notifications.where(StaffNotificationsPanel._unread).length,
          _ => notifications.where((n) => StaffNotificationsPanel._kind(n) == f).length,
        };
    // Only offer groups that have something in them
    final options = ['All', 'Unread', 'Reports', 'Dispatches', 'Completed', 'Declined', 'Other']
        .where((o) => o == 'All' || countOf(o) > 0)
        .toList();
    if (!options.contains(_filter)) _filter = 'All';
    final filtered = _filter == 'All'
        ? notifications
        : _filter == 'Unread'
            ? notifications.where(StaffNotificationsPanel._unread).toList()
            : notifications.where((n) => StaffNotificationsPanel._kind(n) == _filter).toList();
    final shown = filtered.take(_limit).toList();

    final ts = ThemeService.instance;
    final textDark = ts.textPrimary;
    final textBody = ts.textSecondary;
    final textGrey = ts.textMuted;
    final border = ts.borderColor;

    return SizedBox(
      width: 380,
      height: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 12, 12),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: _orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.notifications_rounded, color: _orange, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Notifications', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: textDark)),
                      Text(
                        notifications.isEmpty
                            ? 'System updates appear here'
                            : unreadCount > 0
                                ? '$unreadCount new'
                                : 'All caught up',
                        style: TextStyle(fontSize: 11, color: textGrey),
                      ),
                    ],
                  ),
                ),
                if (unreadCount > 0)
                  TextButton(
                    onPressed: widget.onMarkAllRead,
                    child: const Text('Mark all read',
                        style: TextStyle(color: _orange, fontWeight: FontWeight.w600, fontSize: 12)),
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: border),
          if (notifications.isNotEmpty && options.length > 2)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: CountChips(
                options: options,
                selected: _filter,
                countOf: countOf,
                colorOf: (o) => o == 'All' || o == 'Unread' ? _orange : StaffNotificationsPanel._lookOfKind(o),
                onSelect: (o) => setState(() {
                  _filter = o;
                  _limit = _step;
                }),
              ),
            ),
          Expanded(
            child: notifications.isEmpty
                ? Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(color: _orange.withValues(alpha: 0.1), shape: BoxShape.circle),
                        child: const Icon(Icons.notifications_none_rounded, size: 32, color: _orange),
                      ),
                      const SizedBox(height: 12),
                      Text('No notifications yet',
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: textDark)),
                      const SizedBox(height: 4),
                      Text('New reports and dispatches will show up here.',
                          style: TextStyle(fontSize: 12, color: textGrey)),
                    ],
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: shown.length + (filtered.length > shown.length ? 1 : 0),
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      if (i == shown.length) {
                        // Older ones load in steps so the dropdown stays quick
                        return TextButton(
                          onPressed: () => setState(() => _limit += _step),
                          child: Text('Show more (${filtered.length - shown.length} older)',
                              style: const TextStyle(color: _orange, fontWeight: FontWeight.w600, fontSize: 12)),
                        );
                      }
                      final n = shown[i];
                      final unread = StaffNotificationsPanel._unread(n);
                      final raw = n['timestamp'];
                      final time = raw is DateTime ? raw : (DateTime.tryParse('${raw ?? ''}')?.toLocal() ?? DateTime.now());
                      final look = StaffNotificationsPanel._look(n);
                      final title = (n['title'] ?? '').toString();
                      return Material(
                        color: unread ? _orange.withValues(alpha: ts.isDark ? 0.12 : 0.06) : ts.subtleBackground,
                        borderRadius: BorderRadius.circular(12),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => widget.onTap(n),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: unread ? _orange.withValues(alpha: 0.35) : border),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(7),
                                  decoration: BoxDecoration(
                                    color: look.color.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(9),
                                  ),
                                  child: Icon(look.icon, color: look.color, size: 18),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Expanded(
                                            child: Text(
                                              title.isNotEmpty ? title : (n['message'] ?? 'No message').toString(),
                                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: textDark),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Text(timeAgo(time), style: TextStyle(fontSize: 10, color: textGrey)),
                                        ],
                                      ),
                                      if (title.isNotEmpty) ...[
                                        const SizedBox(height: 3),
                                        Text('${n['message'] ?? ''}',
                                            style: TextStyle(fontSize: 12, height: 1.35, color: textBody)),
                                      ],
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
