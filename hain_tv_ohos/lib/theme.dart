import 'package:flutter/material.dart';

import 'services/theme_mode_service.dart';

/// 应用调色板。
///
/// 主色（海蓝）在明暗主题下保持一致；背景与文字在明亮主题下反相，
/// 以保证可读性。所有颜色均为运行时 getter，依据 [ThemeModeService] 的
/// 实际亮度动态返回，因此调用点（如 `AppColors.bgApp`）无需随主题改动。
class AppColors {
  /// 海蓝色主体色，与载入封面海浪/胶片色调保持一致。明暗主题下均不变。
  static const Color primary = Color(0xFF00C8E0);
  static const Color primaryHover = Color(0xFF00E0FF);
  static const Color primaryTint = Color(0x2600C8E0);
  static const Color primaryMuted = Color(0x9900C8E0);

  /// 科技感加载圈默认使用的更鲜亮的海蓝色。
  static const Color loading = Color(0xFF00F0FF);

  // —— 随主题切换的背景与文字 ——
  static Color get bgApp =>
      _light ? const Color(0xFFF1F3F8) : const Color(0xFF0A0A0F);
  static Color get bgSurface =>
      _light ? const Color(0xFFFFFFFF) : const Color(0xFF14141F);
  static Color get bgElevated =>
      _light ? const Color(0xFFFFFFFF) : const Color(0xFF1C1C2E);
  static Color get bgOverlay =>
      _light ? const Color(0xD9FFFFFF) : const Color(0xD90A0A0F);

  /// 顶栏 / 底部悬浮导航栏的栏体底色（浅色主题专用）。
  ///
  /// 【为什么不用 bgSurface】浅色主题下 [bgSurface] 是纯白，而栏内卡片
  /// （筛选胶囊、菜单块）也是白底 + 细描边 —— 白压白会糊成一片。
  /// 这里给栏体一个略深的灰白（#F6F7FA），白色卡片与胶囊才浮得出来。
  static Color get barSurface =>
      _light ? const Color(0xFFF6F7FA) : const Color(0xFF14141F);

  static Color get textPrimary =>
      _light ? const Color(0xFF0D1117) : const Color(0xFFF0F0F5);
  static Color get textSecondary =>
      _light ? const Color(0xFF3C4553) : const Color(0xFF9CA3AF);
  static Color get textMuted =>
      _light ? const Color(0xFF59636F) : const Color(0xFF6B7280);
  static Color get textInverse =>
      _light ? const Color(0xFFFFFFFF) : const Color(0xFF0A0A0F);

  static Color get border =>
      _light ? const Color(0x26000000) : const Color(0x14FFFFFF);
  static Color get borderFocus => const Color(0x8000C8E0);

  /// **浅色主题下的可读主色**（2026-11-30 浅色可视性加强）。
  ///
  /// [primary] 是海蓝 `0xFF00C8E0`，压在白底上对比度极低（≈1.9:1），
  /// 用作按钮底色/文字色在明亮主题下几乎糊掉。这里给浅色主题单独一个
  /// 加深的青蓝（≈4.6:1，白字可读），暗色主题仍用原 [primary]。
  static Color get accent =>
      _light ? const Color(0xFF00859B) : primary;

  static const Color success = Color(0xFF22C55E);
  static const Color warning = Color(0xFFF59E0B);
  static const Color error = Color(0xFFEF4444);
  static const Color info = Color(0xFF3B82F6);

  /// 中性灰（用于「无服务器」这类非错误状态标签）。
  static const Color neutral = Color(0xFF6B7280);

  /// 当前是否处于明亮主题，依据 [ThemeModeService] 的实际亮度动态返回。
  static bool get _light => ThemeModeService.instance.effectiveIsLight;

  /// 根据评分返回标签背景色，用于豆瓣/Bangumi 评分徽章。
  /// - ≥ 9.0：蓝色
  /// - ≥ 8.0：绿色
  /// - ≥ 6.0：黄色
  /// - ＜ 6.0：红色
  /// - 无法解析：灰色
  static Color ratingColor(String? rate) {
    final score = double.tryParse(rate ?? '');
    if (score == null) return textMuted;
    if (score >= 9.0) return const Color(0xFF3B82F6);
    if (score >= 8.0) return const Color(0xFF22C55E);
    if (score >= 6.0) return const Color(0xFFEAB308);
    return const Color(0xFFEF4444);
  }

  /// 评分徽章上的文字色。
  ///
  /// 【为什么需要】黄/绿等浅色徽章底上写白字，在明亮主题下几乎糊掉
  /// （黄底白字对比度≈1.7:1）。这里按底色亮度决定用白字还是深字，
  /// 保证四种分区色在明暗两种主题下都读得清。
  static Color ratingTextColor(String? rate) {
    final score = double.tryParse(rate ?? '');
    if (score == null) return textPrimary;
    if (score >= 6.0 && score < 8.0) {
      // 黄色底：深棕字（白字不可读）
      return const Color(0xFF3D2B00);
    }
    return Colors.white;
  }
}

/// 磨砂玻璃视觉参数层（明暗主题自适应）。
///
/// 只描述「视觉」不描述「布局」：调用方负责摆位，本类负责
/// 渐变底、高光、描边、投影、图标色与选中发光，保证全应用玻璃质感一致。
///
/// 性能纪律：单层 [BackdropFilter]，不叠加多层；渐变/高光用一次性
/// [Decoration] 描述，避免每帧重建。
class AppGlass {
  /// 当前是否为明亮主题，与 [AppColors] 使用同一判定源。
  static bool get _light => ThemeModeService.instance.effectiveIsLight;

  /// 玻璃底色渐变（自上而下）。暗色更通透，亮色更接近白色磨砂。
  static List<Color> get surfaceGradient => _light
      ? const [
          Color(0xE6FFFFFF),
          Color(0xD6FFFFFF),
          Color(0xC2EEF1F6),
        ]
      : const [
          Color(0x2EFFFFFF),
          Color(0x1FFFFFFF),
          Color(0x14FFFFFF),
        ];

  /// 玻璃面板底色（与渐变配合使用的纯色底）。
  static Color get surfaceTint =>
      _light ? const Color(0xCCFFFFFF) : const Color(0x1AFFFFFF);

  /// 顶部内高光（模拟光线落在玻璃上沿）。
  static Color get highlight =>
      _light ? const Color(0x66FFFFFF) : const Color(0x3DFFFFFF);

  /// 玻璃描边（极细，弱化边界存在感）。
  static Color get borderColor =>
      _light ? const Color(0x33000000) : const Color(0x1FFFFFFF);

  /// 玻璃投影（暗色下更明显以拉开层次）。
  static Color get shadowColor =>
      _light ? const Color(0x1F000000) : const Color(0x66000000);

  /// 未选中图标/文字色：半透明融合，而非实色。
  static Color get iconColor =>
      _light ? const Color(0xFF3A4250) : const Color(0xB3FFFFFF);

  /// 选中态图标/文字色。
  static Color get iconColorSelected =>
      _light ? const Color(0xFF00303A) : const Color(0xFFF2FFFFFF);

  /// 选中态发光（主色柔光）。
  static Color get selectedGlow =>
      _light ? const Color(0x4000C8E0) : const Color(0x5900C8E0);

  /// 玻璃面板圆角（悬浮条/控制卡统一）。
  static const double radius = 22;

  /// 大圆角（播放控制卡）。
  static const double radiusLarge = 24;

  /// 玻璃面板描边宽度。
  static const double borderWidth = 0.8;

  /// **影视播放页风格的统一面板装饰**（2026-11-30）。
  ///
  /// 【为什么要抽出来】播放页（player_screen）的玻璃拟态视觉此前只在
  ///   播放页内部实现，首页 / 详情页 / 选源弹窗各写各的，导致同一应用里
  ///   「播放页很好看、别的页面很土」。这里把「影视播放页」的观感提炼成
  ///   三个可复用件，全应用统一调用：
  ///   · [panelDecoration] —— 半透明玻璃面板（卡片底）
  ///   · [panelBorder] —— 面板细描边（普通态 / 选中态）
  ///   · [panelShadow] —— 面板投影
  ///
  /// 【与 [decoration] 的区别】[decoration] 是**播放页控制卡**用的：
  ///   强模糊 + 大投影 + 22 圆角，是「悬浮在画面上」的观感；
  ///   而列表里的卡片要**弱化**（否则整屏都是玻璃、彼此打架），
  ///   所以这里单独给一套：更淡的底、更轻的描边、无强投影。
  static BoxDecoration panelDecoration({
    double radius = 16,
    bool selected = false,
  }) {
    // 【2026-11-30 浅色可视性】浅色主题下旧值是「4% 黑」压在白底上，
    // 面板几乎与背景同色（糊成一片）。改为实底白→浅灰渐变 + 可见描边，
    // 卡片才真正「浮」出来。
    final base = _light ? const Color(0xFFFFFFFF) : const Color(0x14FFFFFF);
    return BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: selected
            ? [
                // 浅色主题：选中态用加深的主色实底（白字可读≈4.5:1），
                // 不用原来的浅青 tint —— 浅青底 + 白字几乎读不出来。
                _light ? AppColors.accent : AppColors.primary.withValues(alpha: 0.22),
                _light
                    ? AppColors.accent.withValues(alpha: 0.88)
                    : AppColors.primary.withValues(alpha: 0.10),
              ]
            : [
                base,
                _light ? const Color(0xFFF1F4F9) : base.withValues(alpha: 0.07),
              ],
      ),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(
        color: selected
            ? (_light ? AppColors.accent : AppColors.primary.withValues(alpha: 0.55))
            : (_light ? const Color(0x1F000000) : const Color(0x1FFFFFFF)),
        width: selected ? 1.2 : 0.8,
      ),
      // 弱投影：让卡片与背景分层（比播放页控制卡的强投影轻得多，
      // 否则整屏卡片互相打架）。
      boxShadow: [
        BoxShadow(
          color: selected
              ? AppColors.accent.withValues(alpha: 0.30)
              : (_light ? const Color(0x14000000) : const Color(0x40000000)),
          blurRadius: selected ? 18 : 14,
          spreadRadius: -4,
          offset: const Offset(0, 6),
        ),
      ],
    );
  }

  /// 统一的玻璃面板装饰：渐变 + 细描边 + 内高光 + 投影。
  static BoxDecoration decoration({
    double radius = AppGlass.radius,
    List<Color>? gradient,
    bool withShadow = true,
  }) {
    return BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: gradient ?? surfaceGradient,
      ),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(color: borderColor, width: borderWidth),
      boxShadow: withShadow
          ? [
              BoxShadow(
                color: shadowColor,
                blurRadius: 28,
                spreadRadius: -6,
                offset: const Offset(0, 10),
              ),
            ]
          : null,
    );
  }
}

class AppRadius {
  static const double sm = 4;
  static const double md = 8;
  static const double lg = 12;
  static const double full = 9999;
}

class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 24;
  static const double xl = 32;
  static const double xxl = 48;
}

/// 全局页面切换使用纯淡入淡出，避免直接“跳进”页面的生硬感；
/// 仅透明度动画，由 GPU 合成层处理，不触发布局/重绘，几乎零性能开销。
class _FadePageTransitionsBuilder extends PageTransitionsBuilder {
  const _FadePageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T>? route,
    BuildContext? context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget? child,
  ) {
    return FadeTransition(opacity: animation, child: child);
  }
}

/// 根据当前主题模式构建 [ThemeData]。
/// 由 [buildLightTheme] / [buildDarkTheme] 选择亮度，二者配合
/// [MaterialApp.themeMode] 使用。
ThemeData _buildThemeData(Brightness brightness) {
  final isLight = brightness == Brightness.light;
  final colorScheme = isLight
      ? ColorScheme.light(
          primary: AppColors.primary,
          surface: AppColors.bgSurface,
          surfaceContainerHighest: AppColors.bgElevated,
          onSurface: AppColors.textPrimary,
          onSurfaceVariant: AppColors.textSecondary,
          outline: AppColors.border,
        )
      : ColorScheme.dark(
          primary: AppColors.primary,
          surface: AppColors.bgSurface,
          surfaceContainerHighest: AppColors.bgElevated,
          onSurface: AppColors.textPrimary,
          onSurfaceVariant: AppColors.textSecondary,
          outline: AppColors.border,
        );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    scaffoldBackgroundColor: AppColors.bgApp,
    colorScheme: colorScheme,
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.android: _FadePageTransitionsBuilder(),
        TargetPlatform.iOS: _FadePageTransitionsBuilder(),
        TargetPlatform.windows: _FadePageTransitionsBuilder(),
        TargetPlatform.linux: _FadePageTransitionsBuilder(),
        TargetPlatform.macOS: _FadePageTransitionsBuilder(),
        TargetPlatform.fuchsia: _FadePageTransitionsBuilder(),
      },
    ),
    textTheme: TextTheme(
      bodyLarge: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 16,
        color: AppColors.textPrimary,
      ),
      bodyMedium: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 14,
        color: AppColors.textSecondary,
      ),
      titleLarge: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 20,
        fontWeight: FontWeight.w700,
        color: AppColors.textPrimary,
      ),
      titleMedium: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: AppColors.textPrimary,
      ),
      labelLarge: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 14,
        fontWeight: FontWeight.w500,
        color: AppColors.textPrimary,
      ),
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: AppColors.bgSurface,
      elevation: 0,
      centerTitle: true,
      titleTextStyle: TextStyle(
        fontFamily: 'NotoSansSC',
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: AppColors.textPrimary,
      ),
      iconTheme: IconThemeData(color: AppColors.textPrimary),
      actionsIconTheme: IconThemeData(color: AppColors.textPrimary),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.bgSurface,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: BorderSide(color: AppColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: BorderSide(color: AppColors.borderFocus),
      ),
      hintStyle: TextStyle(color: AppColors.textMuted),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        minimumSize: const Size(120, 48),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'NotoSansSC',
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    // 全局滚动条样式：细、圆角、半透明。
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.all(4.0),
      radius: const Radius.circular(AppRadius.full),
      thumbVisibility: WidgetStateProperty.all(true),
      trackVisibility: WidgetStateProperty.all(false),
      thumbColor: WidgetStateProperty.all(
        AppColors.textMuted.withValues(alpha: 0.4),
      ),
    ),
  );
}

ThemeData buildLightTheme() => _buildThemeData(Brightness.light);

ThemeData buildDarkTheme() => _buildThemeData(Brightness.dark);

/// 兼容旧调用：等价于 [buildDarkTheme]（默认主题）。
@Deprecated('使用 buildLightTheme/buildDarkTheme 配合 themeMode')
ThemeData buildAppTheme() => buildDarkTheme();
