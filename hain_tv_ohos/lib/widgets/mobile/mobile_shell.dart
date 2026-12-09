import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:hain_tv/screens/mobile/category_screen.dart';
import 'package:hain_tv/screens/mobile/home_screen.dart';
import 'package:hain_tv/screens/mobile/live_screen.dart';
import 'package:hain_tv/screens/mobile/guest_profile_screen.dart';
import 'package:hain_tv/screens/mobile/profile_screen.dart';
import 'package:hain_tv/screens/mobile/search_screen.dart';
import 'package:hain_tv/services/app_mode_service.dart';
import 'package:hain_tv/services/glass_style_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/services/theme_mode_service.dart';
import 'package:hain_tv/services/update_service.dart';
import 'package:hain_tv/services/user_data_service.dart';

class MobileShell extends StatefulWidget {
  const MobileShell({super.key});

  @override
  State<MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<MobileShell> {
  final _homeScreenKey = GlobalKey();
  /// 游客态「首页」页的 GlobalKey。
  ///
  /// 🔴 2026-11-04（1.4.2 五轮修正）：游客态与服务器态虽然用的是**同一种**页面类
  ///   （[MobileHomeScreen] / [MobileLiveScreen]），但必须用**不同的 GlobalKey**：
  ///   运行态切换的那一帧，旧树尚未卸载、新树已挂载，同一个 GlobalKey 同时挂在两个
  ///   Widget 上会抛「duplicate GlobalKey」异常。
  final _guestHomeScreenKey = GlobalKey();
  final _guestLiveScreenKey = GlobalKey();
  final _categoryScreenKey = GlobalKey();
  final _liveScreenKey = GlobalKey();
  final _searchScreenKey = GlobalKey();
  final _profileScreenKey = GlobalKey();
  /// 游客态「我的」页的 GlobalKey（与服务器态的 [_profileScreenKey] 必须是不同实例，
  /// 否则同一 Key 被两个不同 Widget 复用会抛 duplicate GlobalKey）。
  final _guestProfileScreenKey = GlobalKey();

  /// 沉浸式磨砂玻璃导航栏是否开启 / 透明度档位，统一由 [GlassStyleService]
  /// 提供（默认「中」档）。监听它实现设置页切换后即时刷新、无需重启。
  bool get _glassNavBar => GlassStyleService.instance.enabled;

  @override
  void initState() {
    super.initState();
    GlassStyleService.instance.load();
    GlassStyleService.instance.addListener(_onGlassChanged);
    ThemeModeService.instance.addListener(_onThemeChanged);
    // 🔴 2026-11-04（1.4.2 五轮修正）：监听运行态 → 游客态/服务器态切换时
    //   立即增减底栏导航项（分类 / 搜索 / 我的），无需重启应用。
    AppModeService.instance.addListener(_onModeChanged);

    // 🔴 2026-12-08：补回鸿蒙版的「启动时静默检查更新」（对齐安卓移动版）。
    //   · 自动检查**尊重**「跳过该版本」记录（用户跳过 ⇒ 启动不再提示）；
    //   · 用户从「我的 → 检查更新」手动检查时**忽略**跳过记录（可反悔）。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) await _checkUpdate();
    });
  }

  /// 静默检查更新（对齐安卓移动版：仅在有更新时静默提示，无更新不打扰）。
  Future<void> _checkUpdate() async {
    final channel = await UserDataService.getDefaultUpdateChannel();
    if (!mounted) return;
    final updateChannel = channel == 'github'
        ? UpdateChannel.github
        : UpdateChannel.domestic;
    await UpdateService.checkAndPrompt(
      context,
      silent: true,
      channel: updateChannel,
      platform: 'ohos',
    );
  }

  void _onGlassChanged() {
    if (mounted) setState(() {});
  }

  void _onThemeChanged() {
    // 切主题时重建自身，重读 AppColors 实现整页刷新。播放页是独立路由，不受影响。
    if (mounted) setState(() {});
  }

  /// 🔴🔴🔴 2026-11-04（1.4.2 五轮修正）：**游客态（未连接服务器）使用独立的一套页面**。
  ///
  /// 【游客态导航】首页 / 直播 / 我的 —— 只有这三项。
  ///   · 首页：本地视频、本地播放记录、添加服务器入口。
  ///   · 直播：本地直播源（服务器直播源游客态本就取不到，见 [LiveService.getAllSources]）。
  ///   · 我的：**游客精简版** —— 只保留「播放记录 / 软件设置 / 隐私政策与用户协议」，
  ///     账号管理、服务器管理、收藏夹全部隐藏（全是服务器相关内容）。
  ///
  /// 【服务器态导航】首页 / 分类 / 直播 / 搜索 / 我的 —— 五项，与原版一致。
  ///
  /// 【为什么分类与搜索要整页拿掉】两页内容 100% 来自服务器（豆瓣影视分类、
  ///   站源搜索），游客态下必然是空态 / 「搜索需要连接服务器后使用」，
  ///   对未连接服务器的用户没有价值，只会让应用显得像坏了。
  ///
  /// 【软件设置也分层】游客态的「软件设置」只保留 **直播设置 / 软件主题设置 / 其他**，
  ///   删掉「点播设置」（点播源全在服务器）与「数据源设置」（豆瓣/Bangumi 反代，
  ///   只服务于服务器的影视内容）。
  ///
  /// 【登录入口怎么办 —— 不能被隐藏掉】
  ///   用户必须能连服务器才有完整功能，所以入口**不能**消失。
  ///   现有的**首页右上角「加号」**（[showAddMenuSheet]）里第一项就是
  ///   「添加服务器地址」，游客态引导条里也有同名按钮 ⇒ 登录路径完整保留。
  ///   直播页右上角「添加直播源」同样保留（本地直播源无需服务器）。
  ///
  /// 【运行态切换】监听 [AppModeService]：登录成功后立刻换成服务器态五页，
  ///   退出登录后立刻退回游客态三页 ⇒ 无需重启应用。
  bool get _guest => AppModeService.instance.isGuest;

  /// 服务器态导航项（五项）。
  static const List<NavigationDestination> _serverDestinations = [
    NavigationDestination(
      icon: Icon(Icons.home_outlined),
      selectedIcon: Icon(Icons.home),
      label: '首页',
    ),
    NavigationDestination(
      icon: Icon(Icons.category_outlined),
      selectedIcon: Icon(Icons.category),
      label: '分类',
    ),
    NavigationDestination(
      icon: Icon(Icons.live_tv_outlined),
      selectedIcon: Icon(Icons.live_tv),
      label: '直播',
    ),
    NavigationDestination(
      icon: Icon(Icons.search_outlined),
      selectedIcon: Icon(Icons.search),
      label: '搜索',
    ),
    NavigationDestination(
      icon: Icon(Icons.person_outline),
      selectedIcon: Icon(Icons.person),
      label: '我的',
    ),
  ];

  /// 游客态导航项（三项：首页 / 直播 / 我的）。
  static const List<NavigationDestination> _guestDestinations = [
    NavigationDestination(
      icon: Icon(Icons.home_outlined),
      selectedIcon: Icon(Icons.home),
      label: '首页',
    ),
    NavigationDestination(
      icon: Icon(Icons.live_tv_outlined),
      selectedIcon: Icon(Icons.live_tv),
      label: '直播',
    ),
    NavigationDestination(
      icon: Icon(Icons.person_outline),
      selectedIcon: Icon(Icons.person),
      label: '我的',
    ),
  ];

  /// 当前生效的导航项。
  List<NavigationDestination> get _destinations =>
      _guest ? _guestDestinations : _serverDestinations;

  /// 服务器态分页的全量索引。
  static const int _sHome = 0;
  static const int _sCategory = 1;
  static const int _sLive = 2;
  static const int _sSearch = 3;
  static const int _sProfile = 4;

  /// 游客态分页的全量索引（**独立的一套**，与服务器态不共用）。
  static const int _gHome = 0;
  static const int _gLive = 1;
  static const int _gProfile = 2;

  /// 游客态下被选中的分页索引（与 [_selectedIndex] 分开保存，
  /// 这样登录/退出登录来回切换时，两边各自记住上次停留的位置）。
  int _guestSelectedIndex = 0;

  /// 服务器态下被选中的分页索引。
  int _serverSelectedIndex = 0;

  /// 当前生效的选中索引（供 NavigationBar 使用）。
  int get _effectiveSelectedIndex => _guest ? _guestSelectedIndex : _serverSelectedIndex;

  /// 运行态切换（游客态 ↔ 服务器态）：两套页面各自独立，切回时恢复各自的位置。
  void _onModeChanged() {
    if (!mounted) return;
    setState(() {
      _animatingFrom = null;
    });
  }

  // 切页淡入淡出期间保留的旧分页索引（仅用于过渡期绘制，结束后置空）。
  int? _animatingFrom;

  /// 已构建的导航页缓存：每个分页只构建一次并复用同一实例，切走后仍保留
  /// Element/State（见 [_fadeTab] 的 Offstage 处理），实现"首次加载、后续缓存"。
  /// 游客态与服务器态的「我的」是两个不同页面 ⇒ 索引空间也要分开，
  /// 这里用「服务器态索引 0..4 + 游客态索引 100..102」避免冲突。
  final Map<int, Widget> _builtTabs = {};

  void _onDestinationSelected(int index) {
    _selectIndex(index);
  }

  /// 切换导航分页，并在切页期间保留旧页以实现淡入淡出；
  /// 所有访问过的分页都带全局 Key 并被缓存（见 [_getTab]），切走后 Element/State
  /// 仍在树中（仅离屏隐藏），实现"首次加载、后续缓存"，切换不再重新加载数据。
  void _selectIndex(int index) {
    if (_effectiveSelectedIndex == index) return;
    _animatingFrom = _effectiveSelectedIndex;
    if (_guest) {
      _guestSelectedIndex = index;
    } else {
      _serverSelectedIndex = index;
    }
    // 淡入淡出结束后停止保留旧页的绘制（旧页仍常驻缓存，仅不再绘制）。
    Timer(const Duration(milliseconds: 260), () {
      if (mounted && _animatingFrom != null)
        setState(() => _animatingFrom = null);
    });
    setState(() {});
  }

  /// 游客态分页的缓存键偏移量。
  ///
  /// 🔴 2026-11-04（1.4.2 五轮修正）：游客态与服务器态的「我的」是**两个不同页面**
  ///   （游客精简版 vs 完整版），必须占不同的缓存槽，否则同一个 GlobalKey 会被
  ///   两个不同类型的 Widget 复用 ⇒ Flutter 抛「duplicate GlobalKey」异常。
  static const int _guestTabKeyOffset = 100;

  /// 把「可见分页索引」换算为缓存键（游客态与服务器态空间隔离）。
  int _tabKeyOf(int visibleIndex) =>
      _guest ? _guestTabKeyOffset + visibleIndex : visibleIndex;

  /// 懒构建并缓存对应索引的导航页；每个页面只构建一次，之后复用同一实例以保留状态。
  Widget _getTab(int visibleIndex) {
    final key = _tabKeyOf(visibleIndex);
    return _builtTabs[key] ??= _buildTab(visibleIndex);
  }

  /// 单个导航页的包装：选中页不透明可交互；切页过程中旧页短暂绘制以完成淡出；
  /// 其余已缓存页离屏隐藏（保留状态、不绘制、不接收焦点），节省绘制开销。
  Widget _fadeTab(int i) {
    final selected = i == _effectiveSelectedIndex;
    final animating = i == _animatingFrom;
    return Offstage(
      offstage: !selected && !animating,
      child: IgnorePointer(
        ignoring: !selected,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 220),
          opacity: selected ? 1.0 : 0.0,
          child: _getTab(i),
        ),
      ),
    );
  }

  /// 构建对应索引的导航页；每个页面都带全局 Key，配合 AnimatedSwitcher 在
  /// 切走后保留 Element/State，实现“首次加载、后续缓存”的效果。
  ///
  /// 🔴 2026-11-04（1.4.2 五轮修正）：游客态与服务器态走**两套独立页面**。
  Widget _buildTab(int index) {
    if (_guest) {
      switch (index) {
        case _gHome:
          return MobileHomeScreen(key: _guestHomeScreenKey);
        case _gLive:
          return MobileLiveScreen(key: _guestLiveScreenKey);
        case _gProfile:
          return MobileGuestProfileScreen(key: _guestProfileScreenKey);
        default:
          return const SizedBox.shrink();
      }
    }
    switch (index) {
      case _sHome:
        return MobileHomeScreen(key: _homeScreenKey);
      case _sCategory:
        return MobileCategoryScreen(key: _categoryScreenKey);
      case _sLive:
        return MobileLiveScreen(key: _liveScreenKey);
      case _sSearch:
        return MobileSearchScreen(key: _searchScreenKey);
      case _sProfile:
        return MobileProfileScreen(key: _profileScreenKey);
      default:
        return const SizedBox.shrink();
    }
  }

  @override
  void dispose() {
    GlassStyleService.instance.removeListener(_onModeChanged);
    GlassStyleService.instance.removeListener(_onGlassChanged);
    ThemeModeService.instance.removeListener(_onThemeChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgApp,
      // 🔴 2026-10-07 设计变更：底部导航栏由「Scaffold 独立的 bottomNavigationBar 槽」
      // 改为「与内容同层 Stack 上的浮动磨砂层」。
      //
      // 【为什么改】原 NavigationBar 放 bottomNavigationBar 槽时，其背景（无论是否透明）
      // 都会遮住下方内容，Blur 无法「看到」背后内容做模糊。用户希望底部导航变为
      // 磨砂玻璃并透出光线（沉浸光感），因此必须让它浮在内容之上、背景半透明，
      // 让 BackdropFilter 实时模糊下方滚动的列表/画面。
      //
      // 【结构（关键）】内容层**铺满全屏、不在底部收缩**——否则导航栏背后只会是
      // 纯色 bgApp，BackdropFilter 模糊纯色等于没模糊，「强/中/弱」档位看不出差别。
      // 内容真正画到导航栏区域之下后，模糊才作用在真实的海报/列表上，形成真磨砂。
      // 各分页滚动内容各自在底部留出导航栏高度（GlassStyleService.navBarTotalHeight），
      // 保证最后一行可滚到导航栏之上而不被永久遮挡。
      body: Container(
        color: AppColors.bgApp,
        child: Stack(
          children: [
            // 内容层：整页的多分页（首页/分类/直播/搜索/我的），铺满到底。
            //
            // 🔴 2026-11-04（1.4.2 五轮修正）：**只渲染当前运行态可见的分页**。
            //   游客态下「分类 / 搜索 / 我的」不仅要从底栏隐藏，**也不能被构建**——
            //   否则这三页会在后台发起服务器请求（豆瓣分类、站源搜索、账号信息），
            //   既浪费流量又可能在弱网下超时，反而拖慢游客态的启动速度。
            Positioned.fill(
              child: Stack(
                children: [
                  for (var i = 0; i < _destinations.length; i++)
                    if (_builtTabs[_tabKeyOf(i)] != null ||
                        i == _effectiveSelectedIndex)
                      _fadeTab(i),
                ],
              ),
            ),
            // 磨砂玻璃导航栏：**悬浮玻璃条**（左右留白 + 底部离屏），浮动于内容层之上。
            // 「关」档保持同样的悬浮造型，仅改用不透明实色，保证两种档位观感一致。
            //
            // 🔴 2026-11-30（用户真机反馈）：导航栏**位置偏高**——底部留了一大片
            //   未经处理的内容（海报）直接暴露在玻璃条下方，看起来像「内容被切断」。
            //   处理：① 玻璃条整体下移（不再完全让开系统手势条安全区，只保留
            //   必要的安全距离）；② 玻璃条**下方**补一条通栏磨砂渐隐带，
            //   把残留内容模糊并渐隐进背景，底部不再是生硬的截断。
            //
            // 【为什么下移只让开一部分手势条安全区】完全贴到屏幕最底会盖住
            //   系统手势指示条、并让图标紧贴屏幕边缘；只让开 35% 则既明显下移，
            //   又保留了指尖上滑手势的落点余量。
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: _buildBottomFrostBand(),
            ),
            Positioned(
              left: _kNavBarSideMargin,
              right: _kNavBarSideMargin,
              bottom: _navBarBottomOffset,
              child: _buildGlassNavBar(),
            ),
          ],
        ),
      ),
    );
  }

  /// 悬浮磨砂玻璃底部导航栏（2026-11-20 视觉打磨：abyss 风格）。
  ///
  /// 【与旧版的区别】旧版是「贴边通栏 + 顶部一条分割线」，视觉上仍是一条实心栏；
  ///   新版改为**悬浮玻璃条**：左右留白 [_kNavBarSideMargin]、底部离屏
  ///   [_kNavBarBottomMargin]、圆角 22 的独立玻璃卡片，内容从其下方穿过并被
  ///   真实模糊 → 画面与内容「浮」在玻璃之上，沉浸感更强。
  ///
  /// 【实现要点】
  /// · 单层 [BackdropFilter]（不叠加多层，控制 GPU 开销）。
  /// · 玻璃视觉参数统一取自 [AppGlass]（明暗主题自适应）。
  /// · 「关」档（[GlassLevel.off]）不生成 BackdropFilter，改用不透明实色，
  ///   但**保持同样的悬浮造型**，避免观感割裂。
  Widget _buildGlassNavBar() {
    final glass = GlassStyleService.instance;
    final isLight = ThemeModeService.instance.effectiveIsLight;
    final glassOn = _glassNavBar;

    // 磨砂档位参数：档位越高越通透、模糊越强（沿用既有语义，不改设置项）。
    final sigma = glass.sigma;
    final tintAlpha = glass.alphaFor(isLight: isLight);

    // 「关」档用不透明底色；开启档位用半透明渐变叠加，让背景光线透出。
    final List<Color> glassColors = glassOn
        ? [
            AppColors.barSurface.withValues(alpha: tintAlpha),
            AppColors.barSurface.withValues(alpha: tintAlpha * 0.72),
          ]
        : [AppColors.barSurface, AppColors.barSurface];

    // 图标 / 文字半透明融合：未选中用弱化色，选中用高亮色 + 主色柔光。
    final navTheme = Theme.of(context).copyWith(
      navigationBarTheme: NavigationBarThemeData(
        iconTheme: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return IconThemeData(
              color: AppGlass.iconColorSelected,
              shadows: [
                Shadow(color: AppGlass.selectedGlow, blurRadius: 10),
              ],
            );
          }
          return IconThemeData(color: AppGlass.iconColor);
        }),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 11,
            height: 1.1,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected
                ? AppGlass.iconColorSelected
                : AppGlass.iconColor,
          );
        }),
        // 【2026-11-30 浅色可视性】浅色主题下用加深的主色做选中指示器，
        // 原来的浅青指示器在白底上几乎看不见。
        indicatorColor: AppColors.accent.withValues(alpha: isLight ? 0.22 : 0.18),
        elevation: 0,
        backgroundColor: Colors.transparent,
      ),
    );

    // 🔴 2026-11-04（1.4.2 五轮修正）：用**可见索引**（游客态 3 项 / 服务器态 5 项）。
    final navigationBar = NavigationBar(
      selectedIndex: _effectiveSelectedIndex,
      onDestinationSelected: _onDestinationSelected,
      backgroundColor: Colors.transparent,
      indicatorColor: AppColors.primary.withValues(alpha: 0.18),
      height: _kNavigationBarHeight,
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      destinations: _destinations,
    );

    // 【为什么必须 removePadding(removeTop: true)】栏体在 body 槽内，body 槽的
    // removeTopPadding 仅为 `appBar != null`（我们无 appBar → false），若不剥离，
    // NavigationBar 内置的 SafeArea 会把**状态栏高度**垫在图标上方。
    final content = MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      child: Theme(data: navTheme, child: navigationBar),
    );

    // 【层级顺序】投影在最外层（不被圆角裁掉）→ 圆角裁切 → 高斯模糊 → 玻璃底色。
    Widget bar = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppGlass.radius),
        boxShadow: [
          BoxShadow(
            color: AppGlass.shadowColor,
            blurRadius: 28,
            spreadRadius: -6,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppGlass.radius),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: glassColors,
              ),
              borderRadius: BorderRadius.circular(AppGlass.radius),
              border: Border.all(
                color: AppGlass.borderColor,
                width: AppGlass.borderWidth,
              ),
            ),
            child: content,
          ),
        ),
      ),
    );

    // 顶部内高光：光线落在玻璃上沿的反射，进一步削弱「边框感」。
    bar = Stack(
      children: [
        bar,
        Positioned(
          top: 0,
          left: AppGlass.radius,
          right: AppGlass.radius,
          child: IgnorePointer(
            child: Container(
              height: 1,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    Colors.transparent,
                    AppGlass.highlight,
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );

    return bar;
  }

  /// 底部导航栏内容区高度（dp），统一取自 [GlassStyleService.navBarContentHeight]。
  /// 不含系统手势条安全区 —— 后者由 NavigationBar 内置的 SafeArea 自动保留。
  static const double _kNavigationBarHeight =
      GlassStyleService.navBarContentHeight;

  /// 悬浮导航条左右留白（dp）。
  static const double _kNavBarSideMargin = 12;

  /// 悬浮玻璃条与屏幕底部的**实际**间距（dp）。
  ///
  /// 🔴 2026-11-30（用户真机反馈「导航栏位置应该再靠下一些」）：
  ///   原实现是 `navBarBottomMargin + 系统手势条安全区`，在带手势条的鸿蒙机型上
  ///   底部会空出 ~60dp，玻璃条被顶到屏幕中下方，其下方露出的内容是**完全没处理
  ///   的原始海报**（真机截图里一片刺眼的黄色海报角）。
  ///
  /// 【现在的取法】只让开系统手势条安全区的 **35%**（外加 4dp 固定余量）：
  ///   · 明显下移（真机上约 40dp 的观感差）；
  ///   · 仍给系统上滑手势留了落点，图标不会紧贴屏幕边缘；
  ///   · 玻璃条正下方补一条通栏磨砂渐隐带（见 [_buildBottomFrostBand]），
  ///     残留内容被模糊并渐隐，不再是生硬截断。
  double get _navBarBottomOffset =>
      4 + MediaQuery.paddingOf(context).bottom * 0.35;

  /// 导航栏**下方**的通栏磨砂渐隐带。
  ///
  /// 【为什么需要】玻璃条是「悬浮」造型，它与屏幕底边之间那一小段是内容层直接
  ///   透出来的（真机反馈里看着像内容被硬生生切掉）。这条带子把那一段做成
  ///   磨砂玻璃并向下渐隐到背景色 ⇒ 底部收口自然、内容「沉」进背景。
  ///
  /// 【为什么用 ShaderMask 做渐入】BackdropFilter 的模糊半径是整块统一的，
  ///   直接糊会出现「上沿一条硬边」。用 [ShaderMask] 把模糊从上往下渐入
  ///   （顶透明 → 底实），并叠一层背景色渐变，得到无硬边的渐隐效果。
  Widget _buildBottomFrostBand() {
    final glass = GlassStyleService.instance;
    final isLight = ThemeModeService.instance.effectiveIsLight;
    // 🔴🔴 2026-11-30（用户真机反馈「导航栏下方的空间没有模糊显示」）：
    //   原实现里 sigma 直接取玻璃档位，而**玻璃档位默认是「关」**
    //   （GlassLevel.off ⇒ sigma=0）⇒ 这条带子只有一层渐变色、**完全没有模糊**，
    //   看起来就是「下方空间没被模糊」。
    //   现在改为：磨砂带是**功能性**收口（负责把内容沉进背景、遮住系统手势条），
    //   即使玻璃档位为「关」也保留一个下限模糊；档位开启时用档位的更强模糊。
    final sigma = glass.enabled ? glass.sigma : 14.0;
    final fadeAlpha = isLight ? 0.88 : 0.80;

    // 渐隐带高度 = 玻璃条与底边的间距（再向上多留 6dp 与玻璃条衔接）。
    final height = _navBarBottomOffset + 6;

    Widget band = Container(
      height: height,
      alignment: Alignment.bottomCenter,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                AppColors.bgApp.withValues(alpha: 0),
                AppColors.bgApp.withValues(alpha: fadeAlpha),
              ],
            ),
          ),
        ),
      ),
    );

    // 模糊从上往下渐入，避免上沿出现一条生硬的模糊边界。
    band = ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (rect) {
        return ui.Gradient.linear(
          rect.topCenter,
          rect.bottomCenter,
          [
            Colors.white.withValues(alpha: 0.55),
            Colors.white.withValues(alpha: 0.85),
            Colors.white,
          ],
          const [0.0, 0.5, 1.0],
        );
      },
      child: band,
    );

    // 纯装饰层，不能吃掉底部的触摸事件（列表在导航栏下仍可滑动）。
    return IgnorePointer(child: band);
  }
}
