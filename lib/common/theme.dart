// Adapted from PiliPlus lib/utils/theme_utils.dart::getThemeData and
// lib/common/style.dart, commit d9e9626f1a3f89cd9ca85e18f61aaba02634e12a.
// Original source: https://github.com/bggRGjQaUbCoE/PiliPlus (GNU GPL v3).
import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PredictiveBackEvent;

import '../services/app_log.dart';
import '../storage/app_storage.dart';

class AppAppearance extends ChangeNotifier {
  static const defaultSeedColor = 0xFF245C56;

  AppAppearance(this.storage) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.new");

    _load();
  }

  final AppStorage storage;
  ThemeMode _themeMode = ThemeMode.system;
  Color _seedColor = const Color(defaultSeedColor);
  double _textScale = 1;
  bool _oledBlack = false;
  final _pending = <String, Object>{};
  String? error;

  void reload() {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.reload");

    _load();
    notifyListeners();
  }

  void _load() {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance._load");

    final settings = storage.state['settings'] as Map;
    final value = settings['appearance'] as Map? ?? const {};
    final mode = value['themeMode'] ?? 'system';
    _themeMode = ThemeMode.values.firstWhere((item) {
      AppLog.instance.trace(
        "lib/common/theme.dart::AppAppearance._load.closure#1",
      );
      return item.name == mode;
    });
    final color = value['seedColor'] ?? defaultSeedColor;
    final scale = value['textScale'] ?? 1;
    final oledBlack = value['oledBlack'] ?? false;
    if (color is! int ||
        color < 0 ||
        color > 0xFFFFFFFF ||
        scale is! num ||
        !scale.isFinite ||
        scale < 0.8 ||
        scale > 1.5 ||
        oledBlack is! bool) {
      throw const FormatException('外观设置无效，请恢复有效备份');
    }
    _seedColor = Color(color);
    _textScale = scale.toDouble();
    _oledBlack = oledBlack;
  }

  Future<void> _save(Map<String, dynamic> changes) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance._save");
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/common/theme.dart::AppAppearance._save.closure#1",
      );

      final request = Object();
      for (final key in changes.keys) {
        _pending[key] = request;
      }
      try {
        await storage.transaction((state) {
          AppLog.instance.trace(
            "lib/common/theme.dart::AppAppearance._save.closure#1.closure#1",
          );

          final settings = state['settings'] as Map;
          final appearance = Map<String, dynamic>.from(
            settings['appearance'] as Map? ?? const {},
          );
          settings['appearance'] = appearance..addAll(changes);
        });
        _load();
        error = null;
      } catch (failure, stack) {
        if (!AppLog.instance.errorWasRecorded(failure)) {
          AppLog.instance.write(
            AppLogLevel.error,
            'appearance',
            'Saving appearance settings failed',
            error: failure,
            stackTrace: stack,
          );
        }
        AppLog.instance.requestUploadPrompt();
        error = '设置保存失败，原设置已保留';
      } finally {
        for (final key in changes.keys) {
          if (identical(_pending[key], request)) _pending.remove(key);
        }
      }
      notifyListeners();
    });
  }

  ThemeMode get themeMode {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.themeMode.get");
    return _themeMode;
  }

  Color get seedColor {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.seedColor.get");
    return _seedColor;
  }

  double get textScale {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.textScale.get");
    return _textScale;
  }

  bool get oledBlack {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.oledBlack.get");
    return _oledBlack;
  }

  set themeMode(ThemeMode value) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.themeMode.set");

    if (!_pending.containsKey('themeMode') && _themeMode == value) return;
    unawaited(_save({'themeMode': value.name}));
  }

  set seedColor(Color value) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.seedColor.set");

    if (!_pending.containsKey('seedColor') && _seedColor == value) return;
    unawaited(_save({'seedColor': value.toARGB32()}));
  }

  set textScale(double value) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.textScale.set");

    if (!value.isFinite || value < 0.8 || value > 1.5) {
      throw RangeError.value(
        value,
        'textScale',
        'Expected a finite value from 0.8 to 1.5',
      );
    }
    if (!_pending.containsKey('textScale') && _textScale == value) return;
    unawaited(_save({'textScale': value}));
  }

  set oledBlack(bool value) {
    AppLog.instance.trace("lib/common/theme.dart::AppAppearance.oledBlack.set");

    if (!_pending.containsKey('oledBlack') && _oledBlack == value) return;
    unawaited(_save({'oledBlack': value}));
  }
}

class AppTextScaler extends TextScaler {
  const AppTextScaler(this.systemScaler, this.appScale);

  final TextScaler systemScaler;
  final double appScale;

  @override
  double scale(double fontSize) {
    AppLog.instance.trace("lib/common/theme.dart::AppTextScaler.scale");
    return systemScaler.scale(fontSize) * appScale;
  }

  @override
  double get textScaleFactor {
    AppLog.instance.trace(
      "lib/common/theme.dart::AppTextScaler.textScaleFactor.get",
    );
    return scale(14) / 14;
  }
}

ThemeData getThemeData({
  required Color seedColor,
  required Brightness brightness,
  bool oledBlack = false,
}) {
  AppLog.instance.trace("lib/common/theme.dart::getThemeData");

  final dark = brightness == Brightness.dark;
  final ios = defaultTargetPlatform == TargetPlatform.iOS;
  // tool/package_ios.py strips the bundled font; iOS uses PingFang instead.
  final fontFamily = ios ? null : 'HarmonyOS Sans SC';
  final android = defaultTargetPlatform == TargetPlatform.android;
  final mobile = ios || android;
  final isOled = brightness == Brightness.dark && oledBlack;
  var colorScheme = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: brightness,
  );
  if (mobile) {
    // Neutral surfaces keep content, playback and navigation in one palette.
    // Custom seeds still control the accent; OLED overrides these surfaces below.
    colorScheme = colorScheme.copyWith(
      surface: Color(dark ? 0xFF111314 : 0xFFF7F7F7),
      surfaceDim: Color(dark ? 0xFF111314 : 0xFFDDE0E2),
      surfaceBright: Color(dark ? 0xFF33383C : 0xFFFFFFFF),
      surfaceContainerLowest: Color(dark ? 0xFF0B0C0D : 0xFFFFFFFF),
      surfaceContainerLow: Color(dark ? 0xFF1B1E20 : 0xFFFFFFFF),
      surfaceContainer: Color(dark ? 0xFF222629 : 0xFFF2F3F4),
      surfaceContainerHigh: Color(dark ? 0xFF26292C : 0xFFEEEFF0),
      surfaceContainerHighest: Color(dark ? 0xFF33383C : 0xFFE3E6E8),
      onSurface: Color(dark ? 0xFFE9ECEE : 0xFF1A1D1F),
      onSurfaceVariant: Color(dark ? 0xFFA7AFB5 : 0xFF596066),
      outline: Color(dark ? 0xFF858E95 : 0xFF747D84),
      outlineVariant: Color(dark ? 0xFF33383C : 0xFFDDE0E2),
    );
    if (seedColor.toARGB32() == AppAppearance.defaultSeedColor) {
      colorScheme = colorScheme.copyWith(
        primary: Color(dark ? 0xFFA1D1BD : 0xFF245C56),
        onPrimary: Color(dark ? 0xFF12372B : 0xFFFFFFFF),
        primaryContainer: Color(dark ? 0xFF1E3A37 : 0xFFE2EEEC),
        onPrimaryContainer: Color(dark ? 0xFFC5E8D7 : 0xFF245C56),
        secondaryContainer: Color(dark ? 0xFF1E3A37 : 0xFFE2EEEC),
        onSecondaryContainer: Color(dark ? 0xFFC5E8D7 : 0xFF245C56),
      );
    }
  }
  if (isOled) {
    colorScheme = colorScheme.copyWith(
      surface: Colors.black,
      surfaceDim: Colors.black,
      surfaceBright: const Color(0xFF202020),
      surfaceContainerLowest: Colors.black,
      surfaceContainerLow: const Color(0xFF0A0A0A),
      surfaceContainer: const Color(0xFF101010),
      surfaceContainerHigh: const Color(0xFF181818),
      surfaceContainerHighest: const Color(0xFF242424),
      outline: const Color(0xFF96908E),
      outlineVariant: const Color(0xFF45413F),
    );
  }
  final buttonStyle = ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 20, vertical: 12),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    shadowColor: const WidgetStatePropertyAll(Colors.transparent),
    animationDuration: const Duration(milliseconds: 160),
  );
  final surfaceEdge = colorScheme.outlineVariant.withValues(alpha: .55);
  final softShadow = colorScheme.shadow.withValues(alpha: dark ? .28 : .12);
  return ThemeData(
    useMaterial3: true,
    colorScheme: colorScheme,
    fontFamily: fontFamily,
    scaffoldBackgroundColor: colorScheme.surface,
    canvasColor: colorScheme.surface,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    splashFactory: NoSplash.splashFactory,
    hoverColor: colorScheme.onSurface.withValues(alpha: .04),
    focusColor: colorScheme.primary.withValues(alpha: .1),
    highlightColor: colorScheme.onSurface.withValues(alpha: .06),
    textTheme: const TextTheme(
      bodyLarge: TextStyle(fontSize: 15),
      bodyMedium: TextStyle(fontSize: 14),
      bodySmall: TextStyle(fontSize: 12),
      titleLarge: TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
      titleMedium: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
      titleSmall: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
      headlineLarge: TextStyle(fontSize: 26),
      headlineMedium: TextStyle(fontSize: 24),
      headlineSmall: TextStyle(fontSize: 20),
      labelLarge: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
      labelMedium: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
      labelSmall: TextStyle(fontSize: 11, fontWeight: FontWeight.w500),
    ),
    pageTransitionsTheme: PageTransitionsTheme(
      builders: {
        ...const PageTransitionsTheme().builders,
        TargetPlatform.android: const _FadePageTransitionsBuilder(),
        TargetPlatform.windows: const _FadePageTransitionsBuilder(),
        TargetPlatform.linux: const _FadePageTransitionsBuilder(),
      },
    ),
    appBarTheme: AppBarTheme(
      elevation: 0,
      titleSpacing: 16,
      centerTitle: false,
      scrolledUnderElevation: 0,
      backgroundColor: colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(
        fontFamily: fontFamily,
        fontSize: android ? 18 : 16,
        fontWeight: android ? FontWeight.w600 : FontWeight.normal,
        color: colorScheme.onSurface,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: isOled ? Colors.black : colorScheme.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      height: mobile ? 68 : null,
      elevation: mobile ? 0 : null,
      labelTextStyle: mobile
          ? WidgetStateProperty.resolveWith((states) {
              AppLog.instance.trace(
                "lib/common/theme.dart::getThemeData.closure#1",
              );

              return TextStyle(
                fontFamily: fontFamily,
                fontSize: 12,
                fontWeight: states.contains(WidgetState.selected)
                    ? FontWeight.w600
                    : FontWeight.w400,
                color: states.contains(WidgetState.selected)
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              );
            })
          : null,
      indicatorColor: mobile
          ? Colors.transparent
          : colorScheme.primary.withValues(alpha: .1),
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
      ),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        AppLog.instance.trace("lib/common/theme.dart::getThemeData.closure#2");

        return IconThemeData(
          color: states.contains(WidgetState.selected)
              ? colorScheme.primary
              : colorScheme.onSurfaceVariant,
        );
      }),
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: colorScheme.surface,
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
      ),
    ),
    tabBarTheme: TabBarThemeData(
      dividerHeight: 0,
      indicatorSize: TabBarIndicatorSize.label,
      indicatorAnimation: TabIndicatorAnimation.linear,
      indicator: UnderlineTabIndicator(
        borderSide: BorderSide(color: colorScheme.primary, width: 2),
        borderRadius: BorderRadius.circular(2),
      ),
      labelColor: colorScheme.onSurface,
      unselectedLabelColor: colorScheme.onSurfaceVariant,
      labelStyle: const TextStyle(fontWeight: FontWeight.w600),
      unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w500),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbVisibility: const WidgetStatePropertyAll(false),
      trackVisibility: const WidgetStatePropertyAll(false),
      thickness: WidgetStateProperty.resolveWith((states) {
        AppLog.instance.trace("lib/common/theme.dart::getThemeData.closure#3");

        return states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.dragged)
            ? 4.0
            : 2.5;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        AppLog.instance.trace("lib/common/theme.dart::getThemeData.closure#4");

        final opacity = states.contains(WidgetState.dragged)
            ? .48
            : states.contains(WidgetState.hovered)
            ? .32
            : .18;
        return colorScheme.onSurfaceVariant.withValues(alpha: opacity);
      }),
      radius: const Radius.circular(6),
      crossAxisMargin: 3,
      mainAxisMargin: 4,
      minThumbLength: 28,
      interactive: true,
    ),
    snackBarTheme: SnackBarThemeData(
      elevation: 0,
      actionTextColor: colorScheme.primary,
      closeIconColor: colorScheme.secondary,
      backgroundColor: colorScheme.secondaryContainer,
      contentTextStyle: TextStyle(
        fontFamily: fontFamily,
        color: colorScheme.onSecondaryContainer,
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      position: PopupMenuPosition.under,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: softShadow,
      color: colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: surfaceEdge),
      ),
    ),
    cardTheme: CardThemeData(
      elevation: mobile || isOled ? 0 : .5,
      margin: EdgeInsets.zero,
      color: colorScheme.surfaceContainerLow,
      shadowColor: softShadow,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(android ? 14 : 18),
        side: android ? BorderSide.none : BorderSide(color: surfaceEdge),
      ),
    ),
    chipTheme: android
        ? ChipThemeData(
            backgroundColor: colorScheme.surfaceContainerHigh,
            selectedColor: colorScheme.primaryContainer,
            labelStyle: TextStyle(
              fontFamily: fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: colorScheme.onSurfaceVariant,
            ),
            secondaryLabelStyle: TextStyle(
              fontFamily: fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colorScheme.onPrimaryContainer,
            ),
            side: BorderSide.none,
            shape: const StadiumBorder(),
          )
        : null,
    dialogTheme: DialogThemeData(
      elevation: 12,
      shadowColor: softShadow,
      surfaceTintColor: Colors.transparent,
      barrierColor: colorScheme.scrim.withValues(alpha: dark ? .32 : .2),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: surfaceEdge),
      ),
      titleTextStyle: TextStyle(
        fontFamily: fontFamily,
        fontSize: 18,
        fontWeight: FontWeight.normal,
        color: colorScheme.onSurface,
      ),
      backgroundColor: colorScheme.surface,
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 420),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 700),
      exitDuration: const Duration(milliseconds: 100),
      showDuration: const Duration(seconds: 2),
      preferBelow: false,
      verticalOffset: 20,
      constraints: const BoxConstraints(minHeight: 24, maxWidth: 240),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      margin: const EdgeInsets.symmetric(horizontal: 12),
      textStyle: TextStyle(
        fontFamily: fontFamily,
        fontSize: 12,
        height: 1.2,
        color: colorScheme.onInverseSurface,
      ),
      decoration: BoxDecoration(
        color: colorScheme.inverseSurface.withValues(alpha: .94),
        borderRadius: BorderRadius.circular(6),
        boxShadow: [
          BoxShadow(
            color: softShadow,
            blurRadius: 12,
            offset: const Offset(0, 2),
          ),
        ],
      ),
    ),
    expansionTileTheme: const ExpansionTileThemeData(
      shape: Border(),
      collapsedShape: Border(),
    ),
    listTileTheme: const ListTileThemeData(
      controlAffinity: ListTileControlAffinity.leading,
      minTileHeight: 48,
      minVerticalPadding: 10,
      horizontalTitleGap: 12,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: android
          ? colorScheme.surfaceContainerHigh
          : colorScheme.surfaceContainerLow,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: android
            ? BorderSide.none
            : BorderSide(color: colorScheme.outlineVariant),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: android
            ? BorderSide.none
            : BorderSide(color: colorScheme.outlineVariant),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colorScheme.primary, width: 2),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: buttonStyle),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: android
          ? buttonStyle.copyWith(
              side: WidgetStatePropertyAll(
                BorderSide(color: colorScheme.outlineVariant),
              ),
            )
          : buttonStyle,
    ),
    textButtonTheme: TextButtonThemeData(style: buttonStyle),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: buttonStyle.copyWith(elevation: const WidgetStatePropertyAll(0)),
    ),
  );
}

class _FadePageTransitionsBuilder extends PageTransitionsBuilder {
  const _FadePageTransitionsBuilder();

  @override
  Duration get transitionDuration {
    AppLog.instance.trace(
      "lib/common/theme.dart::_FadePageTransitionsBuilder.transitionDuration.get",
    );
    return const Duration(milliseconds: 180);
  }

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    AppLog.instance.trace(
      "lib/common/theme.dart::_FadePageTransitionsBuilder.buildTransitions",
    );
    if (Theme.of(context).platform != TargetPlatform.android) {
      if (MediaQuery.disableAnimationsOf(context)) return child;
      return FadeTransition(
        opacity: animation.drive(CurveTween(curve: Curves.easeOutCubic)),
        child: child,
      );
    }
    return _PredictiveBackFadeTransition(
      route: route,
      animation: animation,
      child: child,
    );
  }
}

class _PredictiveBackFadeTransition extends StatefulWidget {
  const _PredictiveBackFadeTransition({
    required this.route,
    required this.animation,
    required this.child,
  });

  final PageRoute<dynamic> route;
  final Animation<double> animation;
  final Widget child;

  @override
  State<_PredictiveBackFadeTransition> createState() {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransition.createState",
    );
    return _PredictiveBackFadeTransitionState();
  }
}

class _PredictiveBackFadeTransitionState
    extends State<_PredictiveBackFadeTransition>
    with WidgetsBindingObserver {
  Animation<double>? _committedOpacity;

  @override
  void initState() {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.initState",
    );

    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.handleStartBackGesture",
    );

    if (backEvent.isButtonEvent ||
        !widget.route.isCurrent ||
        !widget.route.popGestureEnabled) {
      return false;
    }
    _committedOpacity = null;
    widget.route.handleStartBackGesture(progress: 1 - backEvent.progress);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.handleUpdateBackGestureProgress",
    );
    widget.route.handleUpdateBackGestureProgress(
      progress: 1 - backEvent.progress,
    );
  }

  @override
  void handleCancelBackGesture() {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.handleCancelBackGesture",
    );
    widget.route.handleCancelBackGesture();
  }

  @override
  void handleCommitBackGesture() {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.handleCommitBackGesture",
    );
    final opacity = (_committedOpacity ?? widget.animation).value;
    widget.route.handleCommitBackGesture();
    final start = widget.animation.value;
    if (!mounted || start == 0 || start == opacity) return;
    setState(() {
      AppLog.instance.trace(
        'lib/common/theme.dart::_PredictiveBackFadeTransitionState.handleCommitBackGesture.closure#1',
      );
      // Keep the visible opacity when Flutter rebases its commit animation.
      _committedOpacity = Tween<double>(
        begin: 0,
        end: opacity / start,
      ).animate(widget.animation);
    });
  }

  @override
  void dispose() {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.dispose",
    );

    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    AppLog.instance.trace(
      "lib/common/theme.dart::_PredictiveBackFadeTransitionState.build",
    );
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return FadeTransition(
      opacity: _committedOpacity ?? widget.animation,
      child: widget.child,
    );
  }
}
