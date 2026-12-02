import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_icon_service.dart';

/// The app's named colors. Use these instead of typing hex values, so the same
/// meaning always gets the same shade. Report statuses have their own set in
/// shared/status_style.dart.
abstract final class AppColors {
  static const brand = Color(0xFFFF6B00); // ResQ orange: main buttons, highlights
  static const success = Color(0xFF16A34A); // done, available, accept
  static const danger = Color(0xFFEF4444); // errors, decline, emergency
  static const warning = Color(0xFFF59E0B); // waiting, caution
}

class ThemeService extends ChangeNotifier {
  static final ThemeService instance = ThemeService._internal();
  ThemeService._internal();

  String _themeMode = 'Light';
  bool _isDark = false;

  String get themeMode => _themeMode;
  bool get isDark => _isDark;

  static const _prefsKey = 'last_theme_mode';

  /// Restores the last mode used on this device, so startup and the login
  /// screen open in it even after logging out or closing the app.
  Future<void> load() async {
    try {
      final saved = (await SharedPreferences.getInstance()).getString(_prefsKey);
      if (saved != null) setThemeMode(saved);
    } catch (_) {}
    AppIconService.match(_isDark);
  }

  void setThemeMode(String mode) {
    if (_themeMode == mode) return;
    _themeMode = mode;
    SharedPreferences.getInstance().then((p) => p.setString(_prefsKey, mode)).catchError((_) => false);
    if (mode == 'Dark') {
      _isDark = true;
    } else if (mode == 'Light') {
      _isDark = false;
    } else {
      // Auto: system dark mode
      final brightness = WidgetsBinding.instance.platformDispatcher.platformBrightness;
      _isDark = brightness == Brightness.dark;
    }
    AppIconService.match(_isDark);
    notifyListeners();
  }

  // --- Dynamic Color System ---
  // Light mode is soft on purpose: grey page, off-white cards, firmer borders and
  // dark-slate (not black) text, so there's no glare from large pure-white areas.
  Color get cardBackground => _isDark ? const Color(0xFF1F2937) : const Color(0xFFFBFBFC);
  Color get pageBackground => _isDark ? const Color(0xFF111827) : const Color(0xFFE8EAEE);
  Color get sidebarBackground => _isDark ? const Color(0xFF1F2937) : const Color(0xFFF4F5F7);
  Color get headerBackground => _isDark ? const Color(0xFF1F2937) : const Color(0xFFF4F5F7);
  Color get subtleBackground => _isDark ? const Color(0xFF111827) : const Color(0xFFF0F2F5);
  Color get inputBackground => _isDark ? const Color(0xFF374151) : const Color(0xFFF0F2F5);

  Color get textPrimary => _isDark ? const Color(0xFFF9FAFB) : const Color(0xFF1E293B);
  Color get textSecondary => _isDark ? const Color(0xFF9CA3AF) : const Color(0xFF4B5563);
  Color get textMuted => _isDark ? const Color(0xFF6B7280) : const Color(0xFF6B7280);

  Color get borderColor => _isDark ? const Color(0xFF374151) : const Color(0xFFD3D8DF);
  Color get hoverColor => _isDark ? const Color(0xFF374151) : const Color(0xFFE4E7EC);
  Color get shadowColor => _isDark ? Colors.black.withValues(alpha: 0.3) : Colors.black.withValues(alpha: 0.07);
}

/// A pale badge/chip background as written for light mode; in dark mode, a deep shade of the same hue.
Color themedBg(Color light) {
  if (!ThemeService.instance.isDark) return light;
  final hsl = HSLColor.fromColor(light);
  if (hsl.saturation < 0.15) return ThemeService.instance.inputBackground;
  return hsl.withSaturation(hsl.saturation.clamp(0.0, 0.55)).withLightness(0.2).toColor();
}

/// Dark text/icon colour as written for light mode; in dark mode, a light colour of the same hue.
Color themedInk(Color light) {
  if (!ThemeService.instance.isDark) return light;
  final hsl = HSLColor.fromColor(light);
  if (hsl.lightness >= 0.55) return light;
  return hsl.withLightness(hsl.saturation < 0.3 ? 1 - hsl.lightness : 0.72).toColor();
}
