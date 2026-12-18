abstract final class SettingBoxKey {
  // 历史 Pro 授权键（open 版已移除授权逻辑，键保留以备旧数据兼容/清理）
  /// 激活码原文
  static const String proLicenseKey = 'proLicenseKey';
  /// 试用起点 ISO 时间
  static const String proTrialStartAt = 'proTrialStartAt';
  /// 桌面端设备原始标识
  static const String proDeviceRawId = 'proDeviceRawId';
  // ---- 历史服务端租约键（Pro 3.0，open 版已废弃）----
  /// 租约原文
  static const String proLeaseToken = 'proLeaseToken';
  /// 租约到期时间
  static const String proLeaseExp = 'proLeaseExp';
  /// 是否曾成功获得过租约
  static const String proLeaseSeen = 'proLeaseSeen';
  /// 服务端明确答复已吊销
  static const String proLeaseRevoked = 'proLeaseRevoked';
  /// 最近一次向服务端续期尝试的时间
  static const String proLeaseLastTry = 'proLeaseLastTry';
  /// 时间锚点：历史观察到的最大 UTC 时间
  static const String proClockAnchor = 'proClockAnchor';
  /// 时钟异常状态
  static const String proClockTampered = 'proClockTampered';
  /// 「有授权码但从未联网激活」的起始时间
  static const String proUnenrolledSince = 'proUnenrolledSince';
  // ---- 历史引擎密钥键（服务器强验证版，open 版已废弃）----
  /// 引擎解密密钥
  static const String proEngineKey = 'proEngineKey';
  /// 引擎密钥对应租约的到期时间
  static const String proEngineKeyExp = 'proEngineKeyExp';
  /// 匿名使用统计开关（功能已于 2026-12-03 拿掉，键保留作兼容）
  static const String trafficStatEnabled = 'trafficStatEnabled';

  // 主题/外观
  static const String themeMode = 'themeMode';
  static const String dynamicColor = 'dynamicColor';
  static const String schemeVariant = 'schemeVariant';
  static const String customColor = 'customColor';
  /// 遥控焦点框色（-1=跟随主题色，否则 colorThemeTypes 索引），
  /// AppColors.focusRing 消费
  static const String tvFocusColor = 'tvFocusColor';
  static const String isPureBlackTheme = 'isPureBlackTheme';
  static const String uiScale = 'uiScale';
  static const String defaultTextScale = 'defaultTextScale';
  static const String appFontWeightV2 = 'appFontWeightV2';
  static const String reduceLuxColor = 'reduceLuxColor';
  static const String pageTransition = 'pageTransition';
  /// 界面模式（UiForm index，0=auto 跟随设备；TV/盒子形态默认横屏、
  /// 手机默认竖屏，外观页可手动切，docs/ui/TV-FOCUS-NAV-DESIGN.md §三）
  static const String uiForm = 'uiForm';
  /// 筛选区显示方式（FilterDisplay index，0=sheet 弹层默认 / 1=inline
  /// 常驻筛选行，docs/ui/VOD-FILTER-MODE2-DESIGN.md；仅竖屏/窄窗生效）
  static const String filterDisplay = 'filterDisplay';
  /// 常驻筛选行整块折叠态（bool，默认 false=展开；收起为细条）
  static const String filterCollapsed = 'filterCollapsed';
  /// TV 键盘语义调试开关（tv34 等 isTv=false 环境强制 TV 键盘行为）
  static const String debugTvKb = 'debugTvKb';
  /// 书架常驻开关（2026-09-24 用户需求：竖屏底栏/横屏 Rail 均随开关显隐）
  static const String showShelfTab = 'showShelfTab';

  /// 搜索热搜布局（list/grid/tag）
  static const String hotSearchLayout = 'hotSearchLayout';
  /// 文件浏览器源站点 key 集（跨会话识别记忆，FileBrowserSites 持久化）
  static const String fileBrowserSites = 'fileBrowserSites';
  /// 搜索结果布局（VodCardLayout.name，独立于点播全局/热搜）
  static const String searchResultLayout = 'searchResultLayout';
  /// 点播卡片布局：grid=海报网格（默认）/ list=图文列表 / text=无图文本
  static const String vodCardLayout = 'vodCardLayout';
  /// 历史/收藏页布局（独立于点播全局）
  static const String historyCardLayout = 'historyCardLayout';
  static const String favCardLayout = 'favCardLayout';
  /// 书架布局（独立于点播全局，docs/reader/READER-DESIGN.md §八 P2）
  static const String shelfCardLayout = 'shelfCardLayout';
  /// 本地书自选导入文件夹（2026-12-14 xu：书籍导入自己选本地文件夹）：
  /// 物理路径，'' = 未选；书架递归扫 .txt 导入，可重新扫描补新书
  static const String bookImportFolder = 'bookImportFolder';
  /// 书架排列（xu 2026-12-15 只有两种）：list=列表（默认）/ shelf=网格
  static const String shelfLayoutMode = 'shelfLayoutMode';
  /// 书籍主题色调（xu 2026-12-15）：follow=跟随应用（默认）/
  /// paper/mist/warm/green/dark 书籍分区背景+书脊统一色调
  static const String bookTheme = 'bookTheme';
  /// 用户自选字体库文件夹（阅读字体扫描，'' = 未选）
  static const String readerFontFolder = 'readerFontFolder';
  /// 搜书记录（Pro 0.0.30，xu：搜书没有搜索记录）：JSON 数组，最近在前
  static const String bookSearchHistory = 'bookSearchHistory';
  /// 书源运行时状态（变量/cache/登录头/cookie 按源落盘，JSON）
  static const String legadoSourceState = 'legadoSourceState';
  /// 书源校验结果（按包+源身份存可用/原因/时间，JSON）
  static const String legadoCheckResults = 'legadoCheckResults';
  /// 书源专用备份上次选的文件夹（物理路径，'' = 未选；
  /// 每次点开始备份仍弹选文件夹，这里只记最近一次位置）
  static const String legadoSourceBackupFolder =
      'legadoSourceBackupFolder';
  /// 音乐搜索记录（同上）
  static const String musicSearchHistory = 'musicSearchHistory';
  /// 书籍下载目录（Pro 0.0.31 下载地址管理）：'' = 默认应用目录 novels，
  /// 自选后正文/书签/划线都落自选目录下每书一文件夹
  static const String bookDownloadDir = 'bookDownloadDir';
  /// 选集面板每行列数（1=单列列表形态，默认 4）
  static const String episodeColumns = 'episodeColumns';
  /// 选集按钮高度（逻辑像素 28-72，默认 32；详情面板与播放器弹层共用）
  static const String episodeTileHeight = 'episodeTileHeight';
  /// 孤儿在线源一次性清理已执行标记（2026-09-17 源叠加治理）
  static const String orphanSitesCleaned = 'orphanSitesCleaned';
  /// 小说阅读器设置（JSON：主题/字号/行高/边距，docs/reader/READER-DESIGN.md §4.3）
  static const String readerNovelSettings = 'readerNovelSettings';
  /// 漫画阅读器设置（JSON：方向/适应/预加载张数，docs/reader/READER-DESIGN.md §4.4）
  static const String readerComicSettings = 'readerComicSettings';
  /// 听书语速倍率（0.5–2.0，Pro）
  static const String readerTtsRate = 'readerTtsRate';
  /// 小说/漫画详情页自动全屏阅读（2026-10-13 用户需求：书架直点的丝滑
  /// 全屏体验推广到所有详情入口；关闭 = 进详情先看选集，手动点章阅读）
  static const String readerAutoFullscreen = 'readerAutoFullscreen';
  /// 剧名跑马灯滚动（片名溢出时循环滚动），默认关——静态截断
  static const String vodNameMarquee = 'vodNameMarquee';
  /// WebView Basic Auth 凭证（JSON：host → {user,pass}，按 host 免重复输入）
  static const String webviewAuthMap = 'webviewAuthMap';

  /// 免责声明已确认的条款版本（0=未确认；条款实质修订时升 kDisclaimerVersion
  /// 使已读态自动失效，docs/ui/DISCLAIMER-DESIGN.md）
  static const String disclaimerAckVersion = 'disclaimerAckVersion';

  /// 匿名使用统计（DISCLAIMER.md §9.1 披露，services/media/traffic_stat.dart）：
  /// 最近上报时间戳（毫秒；距上次不足 10 小时不再上报）
  static const String statLastReportMs = 'statLastReportMs';
  /// 匿名使用统计：第三方统计服务下发的访客 cookie 值（HMACCOUNT，UV 去重
  /// 凭据；非设备标识，清数据即重置）
  static const String statVisitCookie = 'statVisitCookie';

  /// 换源弹层记忆：布局/tag 筛选/搜索词（跨次打开恢复）。
  /// sitePickerLayout = list/grid/compact/icons 四态；
  /// sitePickerGrid 为旧布尔键（true=grid），仅作迁移读取不再写入
  static const String sitePickerLayout = 'sitePickerLayout';
  static const String sitePickerGrid = 'sitePickerGrid';
  static const String sitePickerTag = 'sitePickerTag';
  static const String sitePickerKeyword = 'sitePickerKeyword';

  // ===== 外观背景图 =====
  /// none = 不启用 / builtin = 内置渐变 / custom = 自定义图片
  static const String bgType = 'bgType';
  static const String bgBuiltinIndex = 'bgBuiltinIndex';
  static const String bgImageIndex = 'bgImageIndex';
  static const String bgCustomPath = 'bgCustomPath';
  static const String bgBlur = 'bgBlur';
  static const String bgDim = 'bgDim';

  /// 玻璃质感（顶栏/导航/卡片半透明毛玻璃）
  static const String bgGlass = 'bgGlass';

  /// 背景图层透明度 0–1（默认 1；与蒙层浓度 bgDim 语义分离：图透明度调
  /// 「背景多显眼」，蒙层调「前景多易读」）
  static const String bgOpacity = 'bgOpacity';

  /// 自定义/内置图背景高斯模糊强度 σ 0–30（0 = 关；替代旧布尔 bgBlur）
  static const String bgBlurSigma = 'bgBlurSigma';

  /// 玻璃面板不透明度基准 0.3–0.85（默认 0.6；bar/卡面/渐变 α 以它为基准）
  static const String bgGlassOpacity = 'bgGlassOpacity';

  // ===== 加载动画（功能已删除，键保留：storage_pref.dart 的 accessor
  // 保留未删，见该文件节首注释）=====
  /// off=关闭走骨架屏 / builtin=内置动图（按 loadingAnimBuiltin 选张）/
  /// custom=自定义选中项
  static const String loadingAnimMode = 'loadingAnimMode';
  /// 内置素材 id：dance / hudie
  static const String loadingAnimBuiltin = 'loadingAnimBuiltin';
  /// 自定义素材库（文件绝对路径有序表，JSON）
  static const String loadingAnimPaths = 'loadingAnimPaths';
  /// 当前选中项路径（mode=custom 且非空且文件存在才生效）
  static const String loadingAnimPath = 'loadingAnimPath';

  /// site box 整库快照（hive 自恢复清空 site box 后用于还原源配置）
  static const String siteBackup = 'siteBackup';

  /// 最近一次批量源检测报告（SiteCheckReport 整表 JSON，低危可再生数据，
  /// docs/t4/SOURCE-CHECK-DESIGN.md §3.1）
  static const String siteCheckReport = 'siteCheckReport';

  /// 最近一次风险检测报告（RiskCheckReport 整表 JSON，低危可再生，
  /// docs/security/SOURCE-RISK-CHECK-DESIGN.md）
  static const String riskCheckReport = 'riskCheckReport';

  /// 源检测页参数记忆（范围/模式/并发/步超时/搜索词/播放验证）
  static const String siteCheckScope = 'siteCheckScope';
  static const String siteCheckMode = 'siteCheckMode';
  static const String siteCheckConcurrency = 'siteCheckConcurrency';
  static const String siteCheckTimeout = 'siteCheckTimeout';
  static const String siteCheckKeyword = 'siteCheckKeyword';
  static const String siteCheckPlayCheck = 'siteCheckPlayCheck';

  // 播放器通用
  static const String enableQuickDouble = 'enableQuickDouble';
  static const String fullScreenGestureReverse = 'fullScreenGestureReverse';
  static const String enableSlideVolumeBrightness =
      'enableSlideVolumeBrightness';
  static const String enableSlideFS = 'enableSlideFS';
  static const String fastForBackwardDuration = 'fastForBackwardDuration';
  static const String enableLongShowControl = 'enableLongShowControl';
  static const String enableAutoLongPressSpeed = 'enableAutoLongPressSpeed';
  static const String enableDragSubtitle = 'enableDragSubtitle';
  static const String autoEnterFullScreen = 'enableAutoEnter';
  static const String autoExitFullscreen = 'enableAutoExit';
  static const String autoPlayEnable = 'autoPlayEnable';
  static const String enableVerticalExpand = 'enableVerticalExpand';
  static const String tempPlayerConf = 'tempPlayerConf';
  static const String keyboardControl = 'keyboardControl';
  static const String showFSActionItem = 'showFSActionItem';
  static const String showFsLockBtn = 'showFsLockBtn';
  static const String showFsScreenshotBtn = 'showFsScreenshotBtn';
  // 播放器屏显 OSD（2.1.6）：总开关 + 左上标题/分辨率、右上时钟、
  // 左下进度时间、右下网速五个分项
  static const String osdEnabled = 'osdEnabled';
  static const String osdShowTitle = 'osdShowTitle';
  static const String osdShowResolution = 'osdShowResolution';
  static const String osdShowClock = 'osdShowClock';
  static const String osdShowProgress = 'osdShowProgress';
  static const String osdShowSpeed = 'osdShowSpeed';
  static const String enableShrinkVideoSize = 'enableShrinkVideoSize';
  static const String darkVideoPage = 'darkVideoPage';
  static const String showWindowTitleBar = 'showWindowTitleBar';
  static const String setSystemBrightness = 'setSystemBrightness';
  static const String feedBackEnable = 'feedBackEnable';
  static const String defaultToastOp = 'defaultToastOp';

  // 全屏模式
  static const String fullScreenMode = 'fullScreenMode';
  static const String horizontalScreen = 'horizontalScreen';
  static const String removeSafeArea = 'removeSafeArea';
  static const String angleDegrees = 'angleDegrees';
  static const String horizontalSeasonPanel = 'horizontalSeasonPanel';

  // 播放内核
  static const String enableHA = 'enableHA';
  static const String hardwareDecoding = 'hardwareDecoding';
  static const String videoSync = 'videoSync';
  static const String audioOutput = 'audioOutput';
  static const String autosync = 'autosync';
  static const String audioNormalization = 'audioNormalization';
  static const String fallbackNormalization = 'fallbackNormalization';
  static const String superResolutionType = 'superResolutionType';
  static const String bufferSec = 'bufferSec';
  static const String bufferSize = 'bufferSize';
  static const String desktopVolume = 'desktopVolume';
  static const String maxVolume = 'maxVolume';
  static const String preInitPlayer = 'preInitPlayer';
  static const String enableBackgroundPlay = 'enableBackgroundPlay';
  static const String continuePlayInBackground = 'continuePlayInBackground';
  static const String autoPiP = 'autoPiP';
  static const String pipNoDanmaku = 'pipNoDanmaku';

  // 字幕
  static const String subtitleFontScale = 'subtitleFontScale';
  static const String subtitleFontScaleFS = 'subtitleFontScaleFS';
  static const String subtitlePaddingH = 'subtitlePaddingH';
  static const String subtitlePaddingB = 'subtitlePaddingB';
  static const String subtitleBgOpacity = 'subtitleBgOpacity';
  static const String subtitleStrokeWidth = 'subtitleStrokeWidth';
  static const String subtitleFontWeight = 'subtitleFontWeight';
  static const String subtitleTextColor = 'subtitleTextColor';
  static const String subtitlePosOffset = 'subtitlePosOffset';
  static const String subtitleSearchToken = 'subtitleSearchToken';
  static const String subtitleAutoLoadProtocol = 'subtitleAutoLoadProtocol';

  // 弹幕
  static const String enableShowDanmaku = 'enableShowDanmaku';
  static const String enableShowLiveDanmaku = 'enableShowLiveDanmaku';
  static const String enableTapDm = 'enableTapDm';
  static const String mergeDanmaku = 'mergeDanmaku';
  static const String showVipDanmaku = 'showVipDanmaku';
  static const String danmakuBlockType = 'danmakuBlockType';
  static const String danmakuFixedV = 'danmakuFixedV';
  static const String danmakuStatic2Scroll = 'danmakuStatic2Scroll';
  static const String danmakuWeight = 'danmakuWeight';
  static const String maxCacheSize = 'maxCacheSize';
  static const String danmakuOpacity = 'danmakuOpacity';
  static const String danmakuFontScale = 'danmakuFontScale';
  static const String danmakuFontScaleFS = 'danmakuFontScaleFS';
  static const String danmakuFontWeight = 'danmakuFontWeight';
  static const String danmakuLineHeight = 'danmakuLineHeight';
  static const String danmakuShowArea = 'danmakuShowArea';
  static const String danmakuDuration = 'danmakuDuration';
  static const String danmakuStaticDuration = 'danmakuStaticDuration';
  static const String danmakuMassiveMode = 'danmakuMassiveMode';
  static const String danmakuStrokeWidth = 'danmakuStrokeWidth';
  static const String danmakuColorMode = 'danmakuColorMode';
  static const String danmakuFixedColor = 'danmakuFixedColor';
  static const String danmakuTimeOffset = 'danmakuTimeOffset';

  // 手势/滑动手感
  static const String useRelativeSlide = 'useRelativeSlide';
  static const String sliderDuration = 'sliderDuration';
  static const String touchSlopH = 'touchSlopH';
  static const String springDescription = 'springDescription';

  // 图片
  static const String defaultPicQa = 'defaultPicQa';
  static const String smallCardWidth = 'smallCardWidth';
  /// 图片下载并发数（唯一事实源，P0-3）：1–16，默认 16
  static const String imageWorkers = 'imageWorkers';

  /// 解码闸门开关（M1b/T8，默认 false=关；E3 数据决定是否默认开）
  /// QJS 引擎进程隔离开关（默认 true，见 Pref.qjsIpcEnabled）。2026-10-15
  /// 换键：旧键 'qjsIpcEnabled' 被源检测的「临时开→恢复原值」逻辑把灰度期
  /// 默认 false 显式写进存储（凡跑过检测的用户都中招，备份恢复同样带回），
  /// 默认翻 true 对存量用户无效——新键让旧值整体失效
  static const String qjsIpcEnabled = 'qjsIpcOn';

  static const String imageDecodeGate = 'imageDecodeGate';

  /// 每帧放行解码数（T8 §3）
  static const String imageDecodeGatePerFrame = 'imageDecodeGatePerFrame';
  /// 图片磁盘缓存上限 MB（P1-4）：128–2048，默认 512
  static const String diskCacheMaxMb = 'diskCacheMaxMb';

  // 窗口
  static const String windowPosition = 'windowPosition';
  static const String windowSize = 'windowSize';
  static const String isWindowMaximized = 'isWindowMaximized';
  /// 关闭窗口时最小化到托盘（PC 桌面托盘，2026-10-16；关于页桌面分组开关）
  static const String closeToTray = 'closeToTray';
  /// 托盘「首次关闭已最小化」提示是否已展示（仅提示一次）
  static const String trayHintShown = 'trayHintShown';

  // 网络
  static const String enableHttp2 = 'enableHttp2';
  static const String badCertificateCallback = 'badCertificateCallback';
  static const String requestTimeout = 'requestTimeout';
  static const String retryCount = 'retryCount';
  static const String retryDelay = 'retryDelay';

  // ===== DsPlayer T4 专属 =====
  // 播放行为
  static const String skipHeadSeconds = 'skipHeadSeconds';
  static const String skipTailSeconds = 'skipTailSeconds';
  static const String autoNextEpisode = 'autoNextEpisode';
  /// 播放循环模式（PlayRepeatMode index）；-1 = 从未设置过（由 autoNextEpisode 推导）
  static const String playRepeatMode = 'playRepeatMode';
  /// 播放自定义 UA（空 = 发空 UA 头，不放行播放器默认 UA）
  static const String customUserAgent = 'customUserAgent';
  /// 底部导航常驻搜索 tab（默认关）
  static const String showSearchTab = 'showSearchTab';
  /// 启动崩溃守卫：上次启动正在加载的首页源 key（2.1.4，MarcoMovie 机制 5）
  static const String bootGuardSiteKey = 'bootGuardSiteKey';
  /// 启动崩溃守卫：连续崩溃次数（2.1.4）
  static const String bootGuardCrashes = 'bootGuardCrashes';
  /// 底部导航常驻首页 tab（默认开）
  static const String showHomeTab = 'showHomeTab';
  /// 底部导航常驻点播 tab（默认关；2026-10-20 起点播/电视降为可关项）
  static const String showVodTab = 'showVodTab';
  /// 底部导航常驻电视 tab（默认关）
  static const String showLiveTab = 'showLiveTab';
  /// 自定义底部导航标签页配置（JSON 数组，docs/ui/CUSTOM-NAV-TAB-DESIGN.md §2.1）
  static const String customTabs = 'customTabs';
  /// 用户导入的源文件夹列表（JSON 字符串数组：绝对路径有序表；
  /// 文件夹导入时持久化，本地源同步除内置目录外一并扫描，
  /// 直接读原文件夹不复制）
  static const String importedSourceFolders = 'importedSourceFolders';
  /// 单源接口卡拖动顺序（JSON 字符串数组：单源站点 key 有序表；
  /// 卡内拖动时持久化，单源列表按此排）
  static const String singleSourceOrder = 'singleSourceOrder';
  static const String defaultSpeed = 'defaultSpeed';
  static const String rememberSpeed = 'rememberSpeed';
  // 双内核
  static const String playerKernel = 'playerKernel';
  /// 播放失败自动切换内核（Exo 起播失败/超时静默换 MPV + 会话记忆快路径；
  /// 关闭后播放失败直接落错误态。默认开保持现状）
  static const String autoSwitchKernel = 'autoSwitchKernel';
  // Exo 解码方式偏好（auto/hw/sw，docs/player/EXO-DECODER-MODE-DESIGN.md §4；仅 Exo 消费）
  static const String exoDecoderMode = 'exoDecoderMode';
  // mpv 渲染：true=D3D11 硬件渲染（性能好，部分机器黑屏），false=软件渲染（兼容）
  static const String hwRender = 'hwRender';
  // 嗅探/解析
  static const String snifferMode = 'snifferMode';
  static const String snifferUrl = 'snifferUrl';
  static const String snifferTimeoutMs = 'snifferTimeoutMs';
  /// 实验室嗅探测试模式：true=前台（可交互 WebView，手动点播放触发资源），
  /// false=后台（屏外嗅探，默认）。2026-10-17 用户需求
  static const String labSniffForeground = 'labSniffForeground';
  static const String proxyPlayEnabled = 'proxyPlayEnabled';
  static const String proxyPlayTemplate = 'proxyPlayTemplate';
  /// m3u8 智能去广告（FIXAD-M3U8-DESIGN）：qjs 引擎清洗清单经 /fixad
  /// 代理播放；依赖 QJS 插件安装且启用，默认关
  static const String m3u8FixAd = 'm3u8FixAd';
  /// 极速播放（2026-10-17）：点播直链包 mediaProxy 插件代理加速
  /// （health 探活通过才走），默认关
  static const String fastPlay = 'fastPlay';
  /// 本地源限速档位（0=性能优先/1=常规限制/2=无限制；LocalSourceLimits）
  static const String localSourceLimit = 'localSourceLimit';
  /// jx 解析器用户列表（TVBox parses 形态数组，docs/t4/PARSE-MANAGE-DESIGN.md §2.2）
  static const String parsers = 'parsers';
  /// 上次手选解析器 id（被删/禁用视为无记忆）
  static const String parserLastSelected = 'parserLastSelected';
  /// 内置解析已播种标记（2.2.63）：true 后不再自动加内置解析，
  /// 用户删掉内置解析也不会复活
  static const String builtinParsersSeeded = 'builtinParsersSeeded';
  // 手动电视源地址（非空覆盖 config lives；空 = 接口默认）
  static const String customLiveUrl = 'customLiveUrl';
  /// 首页内容源模式（2026-10-20）：'browser' 内置浏览器（默认；未授权时
  /// 唯一可用）/ 'follow' 跟随点播源 / 'custom' 自定义源
  static const String homeSourceMode = 'homeSourceMode';
  /// 内置浏览器首页的起始地址（homeSourceMode='browser' 时生效）
  static const String homeBrowserUrl = 'homeBrowserUrl';
  /// 首页浏览器搜索引擎（2026-10-20）：key 见 services/browser/search_engines.dart，
  /// 缺省 'baidu'。地址栏输入不是 URL 时按它拼搜索地址
  static const String browserSearchEngine = 'browserSearchEngine';
  /// 自定义搜索引擎的 URL 模板（含 `{q}` 占位；仅 key='custom' 时生效）
  static const String browserSearchTemplate = 'browserSearchTemplate';
  // ===== 首页浏览器其余数据键（docs/ui/HOME-BROWSER-DESIGN.md §十四）=====
  /// 会话恢复：`List<Map>{url,title}`（只存 URL 级状态）
  static const String browserTabs = 'browserTabs';
  /// 上次激活标签下标
  static const String browserActiveTab = 'browserActiveTab';
  /// 书签 `List<Map>{url,title,createdAt}`（用户数据，出厂重置保留）
  static const String browserBookmarks = 'browserBookmarks';
  /// 历史 `List<Map>{url,title,visitedAt}`（用户数据，出厂重置保留）
  static const String browserHistory = 'browserHistory';
  /// 全局桌面版 UA（站点级覆盖见 [browserSiteUa]）
  static const String browserDesktopMode = 'browserDesktopMode';
  /// 站点级 UA 覆盖 `Map<host,'desktop'|'mobile'>`
  static const String browserSiteUa = 'browserSiteUa';
  /// 下载前询问（默认 true）
  static const String browserDownloadAsk = 'browserDownloadAsk';
  /// 起始页海报模式（'builtin'=内置壁纸随机 / 'bing'=必应每日在线）
  static const String browserPosterMode = 'browserPosterMode';
  /// 下载记录 `List<Map>{url,fileName,createdAt}`（仅菜单计数/后续管理页）
  static const String browserDownloads = 'browserDownloads';
  /// 全局 EPG 服务地址（电视源未配 epg 且 m3u 无 url-tvg 时的兜底源，
  /// 2026-10-16 EPG-SERVICE 批次）：`{name}`/`{date}` 日模板或全量 XMLTV
  /// 地址；'' = 关闭；键缺省 = 内置 112114 逐频道模板（Pref.epgGlobalUrl）
  static const String epgGlobalUrl = 'epgGlobalUrl';
  /// EPG 来源模式（bool，2026-10-16 第二批）：缺省 true=跟随电视源
  /// （优先用电视源自带 epg——接口下发/手动地址所配——失效自动降级到
  /// [epgGlobalUrl]）；false=仅用所选源（忽略电视源自带 epg）
  static const String epgFollowInterface = 'epgFollowInterface';
  // 后台播放前台服务（锁屏听歌保活；默认关）
  static const String backgroundPlay = 'backgroundPlay';
  /// 预解析下一集直链（切集免解析等待，仅直链源生效；默认开保持现状）
  static const String preloadNextEpisode = 'preloadNextEpisode';

  /// 刷剧模式入口总开关（docs/ui/BINGE-WATCH-DESIGN.md §3.5）：默认开，
  /// 关 = 详情页胶囊与播放器面板条目全部隐藏（已进入的会话不受影响）
  static const String bingeEnabled = 'bingeEnabled';
  /// py 源分类页翻页预取（后台预拉下一页进缓存；多耗引擎调用，默认关）
  static const String pyPrefetch = 'pyPrefetch';

  /// 插件/服务的「运行日志」弹层自动滚动（默认开）：新日志到达时自动贴到
  /// 最新位置；用户上滑查看历史时自动暂停，回到底部自动恢复。全局一份，
  /// 各处日志弹层共用（2026-10-19）
  static const String logSheetAutoScroll = 'logSheetAutoScroll';

  /// 童锁（功能已于 2026-12-03 拿掉，键保留作兼容）
  static const String childLockEnabled = 'childLockEnabled';

  // ===== 音乐播放器（docs/music/MUSIC-PLAYER-DESIGN.md）=====
  /// 音乐播放器开关（默认关）：开=详情页选集起播音频直链/纯音频自动进音乐
  /// 队列（懒解析），关=照旧 Exo/MPV 视频内核播放零行为变化
  static const String musicPlayerEnabled = 'musicPlayerEnabled';
  /// 音乐悬浮球（默认开）——旧键，仅作挂件形态迁移源（融合篇 §七）
  static const String musicBallEnabled = 'musicBallEnabled';
  /// 音乐迷你条（默认开）——旧键，语义并入球态单击展开，仅作迁移源
  static const String musicMiniBarEnabled = 'musicMiniBarEnabled';
  /// 前台挂件形态（MusicWidgetForm index；-1=未写入，走旧双开关迁移）
  static const String musicWidgetForm = 'musicWidgetForm';
  /// 音乐循环模式（PlayRepeatMode index，独立于视频的 playRepeatMode）
  static const String musicRepeatMode = 'musicRepeatMode';
  /// 音乐随机开关（与四档循环叠加，UI 显示「随机」）
  static const String musicShuffle = 'musicShuffle';
  /// 歌单页收藏卡独立播放方式（0顺序/1列表循环/2单曲循环/3随机）
  static const String musicFavCardMode = 'musicFavCardMode';
  /// 歌单页历史卡独立播放方式（同上编码，与收藏卡互不影响）
  static const String musicHistoryCardMode = 'musicHistoryCardMode';
  /// 悬浮球位置（相对比例 [dx, dy]，参照日志悬浮钮）
  static const String musicFabPos = 'musicFabPos';
  /// 后台灵动岛悬浮窗（岛形胶囊形态退后台保留岛，需悬浮窗授权）
  static const String musicIslandBg = 'musicIslandBg';
  /// 贴边小圆钮位置（[边 0左/1右/2上/3下, 沿边比例, 15]，拖动吸附后记住）
  static const String musicIslandPos = 'musicIslandPos';
  /// 系统通知权限已主动申请标记（Android 13+ POST_NOTIFICATIONS）：
  /// targetSdk 28 的一次性系统弹窗点拒后永不重弹，每次安装只主动弹一次
  static const String musicNotifAsked = 'musicNotifAsked';
  /// 正在播放快照（队列+当前下标 JSON，退出重进恢复显示，0.0.78）
  static const String musicPlaybackQueue = 'musicPlaybackQueue';
  /// 正在播放进度（下标/位置/时长/状态 JSON，每秒节流落盘）
  static const String musicPlaybackProgress = 'musicPlaybackProgress';
  /// 本地音乐目录（我的音乐升级 §6.1）：下载目录 = 扫描目录（同键双义）。
  /// '' = 未设置 → 运行时按平台取默认（Android /storage/emulated/0/cmplayer pro/music、
  /// 桌面 appSupport/music），默认值不落盘——改默认即全量生效
  static const String musicLocalDir = 'musicLocalDir';
  /// 音乐雷达预设位置开关位表（升级篇 §9.3，预设目录路径 → bool 的
  /// JSON 串；缺项 = 默认全开）
  static const String musicRadarPresets = 'musicRadarPresets';
  /// 音乐雷达自定义扫描目录（升级篇 §9.7「管理扫描位置」，JSON 字符串列表）
  static const String musicRadarCustomDirs = 'musicRadarCustomDirs';
  /// 本地音乐自选文件夹（2026-12-14 xu：音乐导入自己选本地文件夹）：
  /// 物理路径，'' = 未选；递归扫描登记进 musicLocal 盒，只登记不搬运
  static const String musicPickedFolder = 'musicPickedFolder';
  /// 洛雪音源元数据列表 JSON 串（js 原文在 appSupport/lx_sources/）
  static const String lxMusicSources = 'lxMusicSources';
  /// 当前使用音源 id（LxSourceEntry.id，'' = 未选，取首个启用）
  static const String lxCurrentSourceId = 'lxCurrentSourceId';
  /// 洛雪点播默认音质（128k/320k/flac）
  static const String lxMusicQuality = 'lxMusicQuality';
  /// 自建歌单 JSON 串（歌单列表，歌曲存 LxMusicInfo 形态可再解析重播）
  static const String musicUserPlaylists = 'musicUserPlaylists';
  /// 音乐播放历史 JSON 串（最近 100 首，去重，LX 轨存 LxMusicInfo）
  static const String musicPlayHistory = 'musicPlayHistory';
  /// 歌词字号倍率（0.8~1.4，默认 1.0），LrcView 消费
  static const String musicLyricFontScale = 'musicLyricFontScale';
  /// 进播放页默认显示歌词（默认关 = 先看唱片）
  static const String musicLyricDefaultShow = 'musicLyricDefaultShow';
  /// 下载音质（'' = 跟随点播音质；128k/320k/flac）
  static const String musicDownloadQuality = 'musicDownloadQuality';
  /// 同时下载任务数（1~3，默认 1）
  static const String musicDownloadConcurrency = 'musicDownloadConcurrency';
  /// 仅 WiFi 下载（默认关）
  static const String musicDownloadWifiOnly = 'musicDownloadWifiOnly';

  // ===== 备份与恢复（docs/infra/BACKUP-RESTORE-DESIGN.md §5）=====
  /// 每日自动快照开关（默认开：键不存在 = true）
  static const String backupAutoEnabled = 'backupAutoEnabled';
  /// 每日自动快照执行日（yyyy-MM-dd，同日不重复拍）
  static const String backupLastAutoDate = 'backupLastAutoDate';
  /// 上次带本体快照时的插件+服务目录指纹（无变化自动快照只拍数据）
  static const String backupFilesFingerprint = 'backupFilesFingerprint';
  /// 上次快照（任意来源）时间戳（入口卡「上次备份」展示，ISO 串）
  static const String backupLastAt = 'backupLastAt';

  // ===== 悬浮日志（docs/infra/LOGGER-DESIGN.md）=====
  /// 悬浮日志总开关（关 = 采集停止 + 按钮窗口全消），默认关
  static const String logEnabled = 'logEnabled';  /// 操作审计轨开关（关于页长按版本号解锁），默认关
  static const String logAudit = 'logAudit';
  /// 审计项解锁标记（长按版本号 5 次置 true，避免开了审计却关不掉的死锁）
  static const String logAuditUnlocked = 'logAuditUnlocked';
  /// 采集级别下限（LogLevel.index），默认 info（滤 V/D 噪声）
  static const String logLevel = 'logLevel';
  /// 悬浮按钮位置（相对比例 [dx, dy]，旋转/换机自动重映射）
  static const String logFabPos = 'logFabPos';
  /// 日志窗 rect（相对比例 [dx, dy, w/W, h/H]）
  static const String logWinRect = 'logWinRect';
  /// 日志窗档位（mini/half/large/full/custom）
  static const String logWinPreset = 'logWinPreset';
  /// 日志窗模式（pro=专业/simple=精简）
  static const String logWinMode = 'logWinMode';
  /// 日志字号档（0/1/2 → 10/11.5/13）
  static const String logFontSize = 'logFontSize';
  /// 日志窗不透明度档（0/1/2 → 70/85/100%）
  static const String logOpacity = 'logOpacity';
  /// 缓冲容量档（0/1/2/3 → 500/1000/3000/10000）
  static const String logBuffer = 'logBuffer';

  // ===== R6 裸 key 收口（2026-10-02 敏捷地基 B1）：此前散在 storage_pref 的字面量 =====
  /// 弹幕自动匹配开关（默认开）
  static const String danmakuAutoMatch = 'danmakuAutoMatch';
  /// 自动匹配时长门槛（分钟，0=不限）
  static const String danmakuMinDurationMin = 'danmakuMinDurationMin';
  /// 弹幕接口多配置（JSON 列表）
  static const String danmakuApiList = 'danmakuApiList';
  /// 弹幕当前启用接口 URL
  static const String danmakuApiBase = 'danmakuApiBase';
  /// 弹幕接口激活项（兼容旧链）
  static const String danmakuApiActive = 'danmakuApiActive';
  /// 弹幕手动搜索记忆（vodId 到 api 的映射）
  static const String danmakuManualMap = 'danmakuManualMap';
  /// 点播自动连播下一集
  static const String autoPlayNextVod = 'autoPlayNextVod';
  /// py 写存储授权
  static const String pyWriteGrant = 'pyWriteGrant';
  /// py 插件保活
  static const String pyKeepAlive = 'pyKeepAlive';
  /// 沙盒内软件包源偏好（SandboxAptMirror.name；缺省 huawei=华为云）
  static const String sandboxAptMirror = 'sandboxAptMirror';
  /// 文件浏览器源视图模式（list/grid）
  static const String folderViewMode = 'folderViewMode';
  /// 编程调试（playground）各运行时档位
  static const String playgroundRuntimeJs = 'playgroundRuntimeJs';
  static const String playgroundRuntimePhp = 'playgroundRuntimePhp';
  static const String playgroundRuntimePy = 'playgroundRuntimePy';
  /// 编程调试编辑器字号
  static const String playgroundFontSize = 'playgroundFontSize';
  /// 编程调试软换行
  static const String playgroundSoftWrap = 'playgroundSoftWrap';
  /// 二进制插件开关 key 前缀（拼接冒号加插件名）
  static const String binaryPluginEnabled = 'binaryPluginEnabled';
  /// dr3 引擎 store 快照（当前 + 历史列表）
  static const String drpy3StoreSnapshot = 'drpy3StoreSnapshot';
  static const String drpy3StoreSnapshots = 'drpy3StoreSnapshots';
  /// 电视页最后频道记忆
  static const String liveLastChannel = 'liveLastChannel';
  /// 插件市场来源列表
  static const String marketList = 'marketList';
  /// 服务配置（drpys/T4-PHP/node 等）
  static const String servicesRepo = 'servicesRepo';
  /// MCP 遥控开关与令牌
  static const String mcpControlEnabled = 'mcpControlEnabled';
  static const String mcpToken = 'mcpToken';
  /// AI 对话 token 自动管理
  static const String aiChatAutoToken = 'aiChatAutoToken';

  // ===== 壳转 T4（docs/lab/SHELL-TO-T4-DESIGN.md §六）=====
  /// 服务总开关（关 = `/t4.json` 与 `/t4/<key>` 两端点 404），默认开
  static const String shellT4Enabled = 'shellT4Enabled';
  /// 参与转换的 siteKey 集合（`List<String>`，请求时与现存源交集）
  static const String shellT4Keys = 'shellT4Keys';

  // ===== 引擎源并发（2026-10-14 用户需求：插件卡操作列滑块 0-32 默认 8）=====
  /// py 引擎源并发上限（聚合搜索/源检测 py 桶共用；0 视为 1 串行）
  static const String pyEngineConcurrency = 'pyEngineConcurrency';
  /// qjs 引擎源并发上限（搜索/检测 qjs 桶/引擎池容量共用；0 视为 1 串行）
  static const String qjsEngineConcurrency = 'qjsEngineConcurrency';
}

abstract final class LocalCacheKey {
  static const String searchHistory = 'searchHistory';
  static const String lastSiteKey = 'lastSiteKey';

  /// 聚合搜索勾选旧版全局 key（已按作用域分键
  /// `searchSiteKeys:scope:<作用域>`，此键仅供迁移读取）
  static const String searchSiteKeys = 'searchSiteKeys';

  /// 聚合搜索「只搜默认源」开关（开 = 只搜当前选中站点）
  static const String searchOnlyDefault = 'searchOnlyDefault';
}

/// GStorage.site 盒内的站点级附加数据
abstract final class SiteBoxKey {
  /// 电视收藏频道（本地置顶组「我的收藏」）
  static const String liveFavs = 'liveFavs';

  /// 当前选中的导入文件夹（绝对路径；'' = 未选）。Stage 7 单选模型：
  /// 与 activeProfileId 三选一（profile / 文件夹 / 不使用接口），
  /// 落 site box，启动恢复（SiteController._loadFromDb 校验回落）。
  static const String activeFolder = 'activeFolder';

  /// 站点自定义嗅探正则规则（`Map<siteKey, List<RegExp>>`）
  static const String sniffRules = 'sniffRules';

  /// 接口源改名覆盖表（`Map<siteKey, 显示名>`，FongMi site_names 同款）：
  /// 接口配置文件本身不动，改名只记在这里，`_loadProfileSites` 加载时套用。
  static const String siteNameOverrides = 'siteNameOverrides';

  /// 全局嗅探规则（`List<Map>`：hosts/include/exclude/script，
  /// 按域名匹配不绑源，FongMi RuleConfig 对齐，2026-10-12）
  static const String sniffGlobalRules = 'sniffGlobalRules';

  /// Node 兜底引擎记忆（`Map<siteKey\n指纹, 指纹>`，指纹含
  /// api+ext）：QuickJS 报错后换 Node 非空跑通的 js 源记在这里，
  /// 下次直接走 Node；api/ext 变更指纹失配自动失效
  /// （见 qjs_plugin/node_engine_client.dart）。
  static const String nodeEngineSites = 'nodeEngineSites';
}

abstract final class VideoBoxKey {
  static const String playSpeedDefault = 'playSpeedDefault';
  static const String longPressSpeedDefault = 'longPressSpeedDefault';
  static const String speedsList = 'speedsList';
  static const String cacheVideoFit = 'cacheVideoFit';
  static const String playRepeat = 'playRepeat';
}
