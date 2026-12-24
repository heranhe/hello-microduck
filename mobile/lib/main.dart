import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'connect_flow.dart';
import 'device_profile.dart';
import 'duck_ble.dart';
import 'face_panel.dart';
import 'robot_client.dart';
import 'robot_links.dart' show HostKeyChanged, MediadLink;
import 'robot_model.dart';
import 'robot_video.dart';

// 参考图复古工业展厅配色体系：暖米灰展台 + 深炭黑控制台 + 暖白工程字体 + 工业橙点缀
const ink = Color(0xff1e2022),
    muted = Color(0xff78756e),
    surface = Color(0xffe8e3d9),
    stageLight = Color(0xfff4f1ea),
    charcoal = Color(0xff202123),
    charcoalCard = Color(0xff2a2c2f),
    bone = Color(0xfff3efe6),
    accent = Color(0xffdce8bf),
    accentOrange = Color(0xffe06324);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 界面按竖屏设计，锁定方向，避免横屏时布局错乱
  await SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
  runApp(const MicroDuckApp());
}

class MicroDuckApp extends StatelessWidget {
  const MicroDuckApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'MicroDuck',
    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: surface,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff6a8250),
        surface: surface,
      ),
      textTheme: const TextTheme(
        bodyMedium: TextStyle(color: ink, fontSize: 13),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: ink,
          minimumSize: const Size(44, 40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(13),
          ),
        ),
      ),
    ),
    home: const ControlScreen(),
  );
}

class ControlScreen extends StatefulWidget {
  final RobotClient? client;

  /// 蓝牙通道；测试和预览可注入替身，默认用真实蓝牙。
  final DuckRadio? radio;
  const ControlScreen({super.key, this.client, this.radio});
  @override
  State<ControlScreen> createState() => _ControlScreenState();
}

class _ControlScreenState extends State<ControlScreen>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  late final RobotClient client;

  // 0: 主控展台（上浅 3D 展台 + 下深炭黑操控台），1: 零位标定页（仅在标定模式下进入）
  int tab = 0, joint = 10;

  // 标定页 3D 透视：默认显示实体；点舵机或部件后变半透明并高亮该舵机，点空白处回到实体
  bool xray = false;

  // 标定页 3D 显示：true = 跟随机器人实时姿态，false = 显示零位参考姿态
  bool calibLive = true;

  // 标定页舵机分组标签：0 右腿，1 头部，2 左腿
  int jointGroup = 0;
  static const _jointGroups = [
    [10, 11, 12, 13, 14],
    [30, 31, 32, 33, 34],
    [20, 21, 22, 23, 24],
  ];
  bool connecting = false;

  // 右侧工作台展开模式：'actions' (全部动作与 ONNX 策略合一列表) | 'sensors' (传感器HUD) | null (未展开居中)
  String? rightDeckMode;

  // 右侧传感器小窗开关（与顶部传感器胶囊及右侧传感器面板联动）
  bool showImu = false, showTof = false, showCam = false;

  // 点击视频/传感器小窗后放大铺满整个 3D 区的状态：'cam' | 'imu' | 'tof' | null
  String? fullscreenOverlay;


  // 当前正在执行或选中的技能动作 ID
  String activeActionId = 'walk';

  // 两步确认动作执行状态：
  // 第一次点击动作按钮 -> 设为 armedActionId（显示 ▶ 播放图标）；
  // 第二次点击同一动作按钮 -> 设为 runningActionId 并跑满从左到右进度条后执行动作
  String? armedActionId;
  String? runningActionId;
  late final AnimationController _actionProgressController;
  // 短叫声按下后的播放进度
  late final AnimationController _quackProgress;
  // 排序模式下卡片的抖动
  late final AnimationController _wiggle;

  // 操控台功能键（Home / 启用策略 / 回中 / 停止卸力 等）按下后的高亮状态标识
  String activeDeckCommand = '';

  // 动作列表来自机器人（robot.skills：技能表 + 固件内置），包括在主控上新导入的 .onnx 动作。
  // 顺序由用户在「动作」面板长按后拖动调整，保存在本机。
  List<String> actionOrder = [];
  bool reorderMode = false;
  String selectedAction = '';
  static const _actionOrderKey = 'action_order';

  // 已知动作的中文名、手柄键位提示和图标；其余（用户导入的 .onnx）显示原名
  static const _knownSkills = <String, (String, String, IconData, String)>{
    'sit_toggle': ('坐下/起立', '↓', Icons.airline_seat_recline_normal_rounded, '平地站立/下坐循环'),
    'ground_pick': ('捡东西', 'A', Icons.downloading_rounded, '深蹲低头触地拾物'),
    'roulade': ('翻跟头', 'X', Icons.rotate_right_rounded, '前倾前向动态翻滚'),
    'kick_left': ('左踢', 'LB', Icons.sports_soccer_rounded, '左足摆动踢出'),
    'kick_right': ('右踢', 'RB', Icons.sports_soccer_rounded, '右足摆动踢出'),
  };

  /// (显示名, 键位/标记, 图标, 说明, 是否为导入的 ONNX 动作)
  (String, String, IconData, String, bool) skillMeta(RobotSkill skill) {
    final known = _knownSkills[skill.name];
    if (known != null) return (known.$1, known.$2, known.$3, known.$4, false);
    final file = skill.path?.split('/').last;
    final seconds = skill.duration == null
        ? null
        : '${skill.duration!.toStringAsFixed(skill.duration! % 1 == 0 ? 0 : 1)} 秒';
    return (
      skill.name,
      'ONNX',
      Icons.memory_rounded,
      [?seconds, ?file].join(' · ').isEmpty ? '导入的动作' : [?seconds, ?file].join(' · '),
      true,
    );
  }

  /// 按用户保存的顺序排列；没排过的（例如刚导入的）按机器人上报的顺序接在后面。
  List<RobotSkill> get orderedSkills {
    final list = [...?client.skills];
    int rank(RobotSkill s) {
      final i = actionOrder.indexOf(s.name);
      return i < 0 ? actionOrder.length + list.indexOf(s) : i;
    }

    list.sort((a, b) => rank(a).compareTo(rank(b)));
    return list;
  }

  Future<void> _loadActionOrder() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_actionOrderKey);
      if (saved != null && mounted) setState(() => actionOrder = saved);
    } catch (_) {
      // 读不到就用机器人上报的顺序
    }
  }

  Future<void> _saveActionOrder() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_actionOrderKey, actionOrder);
    } catch (_) {}
  }

  /// 把 [name] 挪到 [target] 当前所在的位置（拖到哪张卡上就占哪张卡的位置）。
  void _moveActionTo(String name, String target) {
    final names = orderedSkills.map((e) => e.name).toList();
    final to = names.indexOf(target);
    if (to < 0 || name == target) return;
    names.remove(name);
    names.insert(to, name);
    _vibrate();
    setState(() => actionOrder = names);
    unawaited(_saveActionOrder());
  }

  /// 排序模式：就是平时的两列卡片，开始抖动表示可以拖了；拖到另一张卡上即换到那个位置。
  Widget _reorderGrid(List<RobotSkill> list) {
    Widget tile(RobotSkill skill, {bool dragging = false, bool target = false}) {
      final meta = skillMeta(skill);
      final index = list.indexOf(skill);
      return AnimatedBuilder(
        animation: _wiggle,
        builder: (context, child) => Transform.rotate(
          // 相邻卡片反向摆动，看起来像 iOS 整理图标时的抖动
          angle: (index.isEven ? 1 : -1) * (_wiggle.value - .5) * .045,
          child: child,
        ),
        child: Opacity(
          opacity: dragging ? .3 : 1,
          child: _actionDeckCard(
            id: skill.name,
            title: meta.$1,
            keyTag: meta.$2,
            icon: meta.$3,
            desc: meta.$4,
            isTriggered: target,
            onTap: () {},
          ),
        ),
      );
    }

    Widget cell(RobotSkill skill, double width) => DragTarget<String>(
      onWillAcceptWithDetails: (d) => d.data != skill.name,
      onAcceptWithDetails: (d) => _moveActionTo(d.data, skill.name),
      builder: (context, candidates, _) => Draggable<String>(
        key: Key('reorder-${skill.name}'),
        data: skill.name,
        onDragStarted: _vibrate,
        feedback: Material(
          color: Colors.transparent,
          child: SizedBox(
            width: width,
            child: Transform.scale(scale: 1.06, child: tile(skill)),
          ),
        ),
        childWhenDragging: tile(skill, dragging: true),
        child: tile(skill, target: candidates.isNotEmpty),
      ),
    );

    return LayoutBuilder(
      builder: (context, c) {
        final width = (c.maxWidth - 3.5) / 2;
        return ListView(
          key: const Key('action-reorder-list'),
          padding: EdgeInsets.zero,
          children: [
            for (int i = 0; i < list.length; i += 2)
              Padding(
                padding: const EdgeInsets.only(bottom: 3.5),
                child: Row(
                  children: [
                    Expanded(child: cell(list[i], width)),
                    const SizedBox(width: 3.5),
                    Expanded(
                      child: i + 1 < list.length
                          ? cell(list[i + 1], width)
                          : const SizedBox(),
                    ),
                  ],
                ),
              ),
            const Padding(
              padding: EdgeInsets.only(top: 2),
              child: Text(
                '按住卡片拖到另一张卡上即可换位置',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 8.5, color: muted),
              ),
            ),
          ],
        );
      },
    );
  }

  void _enterReorder() {
    _vibrate(heavy: true);
    _wiggle.repeat(reverse: true);
    setState(() {
      reorderMode = true;
      armedActionId = null;
    });
  }

  void _exitReorder() {
    _wiggle
      ..stop()
      ..value = .5;
    setState(() => reorderMode = false);
  }

  // IP 由路由器分配、会变，不写死：来自上次连接的设备或蓝牙广播（见 _fillAddress）
  final host = TextEditingController(),
      sshPortInput = TextEditingController(text: '$defaultSshPort'),
      target = TextEditingController();

  // 是否开启右侧多功能工作台（开启时 3D 模型向左平滑移动，未开启时居中）
  bool get hasSidePanel => rightDeckMode != null || showImu || showTof || showCam;

  // 当前在右侧工作台呈现的选项卡（'actions' | 'onnx' | 'sensors'）
  String get activeRightTab {
    if (rightDeckMode != null) return rightDeckMode!;
    if (showCam || showImu || showTof) return 'sensors';
    return 'actions';
  }

  @override
  void initState() {
    super.initState();
    _actionProgressController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    _quackProgress = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _wiggle = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      value: .5,
    );
    unawaited(_loadActionOrder());
    client = widget.client ?? RobotClient();
    client.addListener(changed);
    WidgetsBinding.instance.addObserver(this);
    // 真机启动：有上次连接的设备就自动连；没有就停在连接页（演示设备要用户自己点）
    if (widget.client == null && !client.connected) {
      unawaited(_restoreLastDuck());
    }
  }

  bool _hostEdited = false; // 用户手动改过 IP：不再自动覆盖
  bool _hostFromScan = false;
  String? _savedDuckName;
  int _connectionSelection = 0;

  /// 扫到已联网的鸭子时，把它广播的当前 IP 填进连接页。
  void _fillAddress(List<DuckAdvert> ducks) {
    if (_hostEdited) return;
    final ip = pickAddress(ducks, savedName: _savedDuckName);
    if (ip != null && ip != host.text) {
      host.text = ip;
      _hostFromScan = true;
    } else if (ip == null && _hostFromScan) {
      host.clear();
      _hostFromScan = false;
    }
  }

  void _selectAnotherConnection() {
    _connectionSelection++;
    if (connecting) {
      client.message = '';
      setState(() => connecting = false);
    }
  }

  /// 把上次连接的 IP 填回连接页，并在后台自动重连（连不上就停在连接页并提示）。
  Future<void> _restoreLastDuck() async {
    final selection = _connectionSelection;
    final saved = await DeviceProfiles.load();
    if (saved == null ||
        !mounted ||
        client.connected ||
        _hostEdited ||
        selection != _connectionSelection) {
      return;
    }
    _savedDuckName = saved.name;
    _hostFromScan = false;
    host.text = saved.ip;
    sshPortInput.text = '${saved.sshPort}';
    setState(() => connecting = true);
    client.message = '正在连接上次的 ${saved.name}（${saved.ip}）…';
    client.changed();
    try {
      await client.connectLan(saved.ip, sshPort: saved.sshPort);
    } catch (e) {
      if (mounted && selection == _connectionSelection) client.report(e);
    } finally {
      if (mounted && selection == _connectionSelection) {
        setState(() => connecting = false);
      }
    }
  }

  void changed() {
    if (mounted) setState(() {});
  }

  // 触发震动反馈（兼容真机与模拟器测试环境）
  void _vibrate({bool heavy = false}) {
    if (heavy) {
      HapticFeedback.mediumImpact();
    } else {
      HapticFeedback.selectionClick();
    }
  }

  // 两步确认动作触发器：
  // 第一次点击 -> 选中该动作，按钮上浮现播放图标 ▶ 并震动提示；
  // 第二次点击 -> 立即执行该动作，整个动作按钮呈现从左到右跑满进度条的感觉并触发震动！
  void _triggerTwoStepAction(
    String id,
    String label,
    VoidCallback onExecute,
  ) {
    if (armedActionId != id) {
      _vibrate(heavy: false);
      setState(() {
        armedActionId = id;
        selectedAction = id;
        activeActionId = id;
        client.message = '已选中动作：$label（再点一次 ▶ 执行）';
      });
      return;
    }
    _vibrate(heavy: true);
    setState(() {
      runningActionId = id;
      selectedAction = id;
      activeActionId = id;
    });
    _actionProgressController.forward(from: 0.0);
    onExecute();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      client.resume();
    } else {
      client.background();
    }
  }

  @override
  void dispose() {
    _actionProgressController.dispose();
    _quackProgress.dispose();
    _wiggle.dispose();
    WidgetsBinding.instance.removeObserver(this);
    client.removeListener(changed);
    if (widget.client == null) client.dispose();
    host.dispose();
    sshPortInput.dispose();
    target.dispose();
    super.dispose();
  }

  Widget card(
    Widget child, {
    EdgeInsets padding = const EdgeInsets.all(12),
    Color color = Colors.white,
  }) => Container(
    padding: padding,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(16),
    ),
    child: child,
  );

  Widget label(String text, {Color color = muted}) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(fontSize: 10.5, color: color, height: 1.2),
  );

  Widget button(
    String title,
    VoidCallback? action, {
    IconData? icon,
    Color? bg,
    Color? fg,
  }) => FilledButton(
    style: bg != null || fg != null
        ? FilledButton.styleFrom(
            backgroundColor: bg,
            foregroundColor: fg,
            disabledBackgroundColor: bg?.withValues(alpha: .28),
            disabledForegroundColor: fg?.withValues(alpha: .38),
          )
        : null,
    onPressed: action,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[Icon(icon, size: 16), const SizedBox(width: 5)],
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    // 无论是否连接，顶部区域均采用明快浅色展台风格，状态栏使用深色文字
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.dark.copyWith(
        statusBarColor: Colors.transparent,
      ),
      child: Scaffold(
        backgroundColor: client.connected
            ? (tab == 0 ? charcoal : surface)
            : stageLight,
        body: client.connected
            ? (tab == 0
                  ? mainStageAndDeck()
                  : SafeArea(bottom: false, child: calibrationPage()))
            : SafeArea(bottom: false, child: connection()),
      ),
    );
  }

  // ===========================================================================
  // 第一屏：彩色活力连接页（彩色 3D 机器鸭 + 漫画风断联气泡 + 清爽连接表单）
  // ===========================================================================
  Widget connection() => Container(
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color(0xfffaf6ee),
          Color(0xffedf4f8),
          Color(0xfff6efe6),
        ],
      ),
    ),
    child: ListView(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
      children: [
        Row(
          children: [
            // 彩色品牌小标识
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xff3b82f6), accentOrange],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(
                Icons.smart_toy_rounded,
                size: 16,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 9),
            const Text(
              'MicroDuck',
              style: TextStyle(
                color: ink,
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.6,
              ),
            ),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xffe3eefb),
                border: Border.all(color: const Color(0xff9cc0ee)),
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Text(
                'HD1910',
                style: TextStyle(
                  color: Color(0xff1e4e8c),
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        // 中央彩色 3D 机器鸭展台卡片（支持左右拖动 360° 检视，头顶带漫画风断联气泡）
        Container(
          height: 236,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0xfffffdf9),
                Color(0xffe7f1f8),
                Color(0xfff5ece1),
              ],
            ),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Colors.white, width: 1.5),
            boxShadow: const [
              BoxShadow(
                color: Color(0x16202123),
                blurRadius: 18,
                offset: Offset(0, 8),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              // 展台柔和彩色光晕装饰
              Positioned(
                top: -28,
                left: -20,
                child: Container(
                  width: 130,
                  height: 130,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0x223b82f6),
                  ),
                ),
              ),
              Positioned(
                bottom: -36,
                right: -18,
                child: Container(
                  width: 150,
                  height: 150,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0x1fe06324),
                  ),
                ),
              ),
              // 官方三色 3D 机器鸭模型
              const RobotModel(initialYaw: -.58, darkStyle: false),
              // 机器鸭脑袋右上方的漫画风断开链接气泡
              const Align(
                alignment: Alignment(0.42, -0.76),
                child: IgnorePointer(
                  child: _ComicDisconnectBubble(
                    key: Key('comic-disconnect-badge'),
                  ),
                ),
              ),
              // 左下角轻量未连接状态胶囊
              Positioned(
                left: 12,
                bottom: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.88),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xfff5c2b8)),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.link_off_rounded,
                        size: 12,
                        color: Color(0xffe84a27),
                      ),
                      SizedBox(width: 4),
                      Text(
                        '未连接',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xffb83519),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // 首选：蓝牙发现与配对（不需要家里的网络）
        NearbyDucks(radio: _radio, onPick: _pairDuck, onFound: _fillAddress),
        const SizedBox(height: 18),
        // 备选：暂不连接蓝牙，直接用局域网地址进入调试
        const Row(
          key: Key('debug-connect-section'),
          children: [
            Expanded(child: Divider()),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 10),
              child: Text(
                '暂不连接蓝牙 · 直接调试连接',
                style: TextStyle(fontSize: 11.5, color: muted),
              ),
            ),
            Expanded(child: Divider()),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('direct-host'),
          controller: host,
          onChanged: (_) => _hostEdited = true,
          style: const TextStyle(color: ink, fontSize: 13, fontWeight: FontWeight.w500),
          decoration: InputDecoration(
            labelText: 'MicroDuck 的 IP',
            helperText: '蓝牙扫到已联网的 MicroDuck 会自动填入',
            labelStyle: const TextStyle(color: muted, fontSize: 12),
            prefixIcon: const Icon(
              Icons.wifi_tethering_rounded,
              size: 18,
              color: Color(0xff2f6fed),
            ),
            filled: true,
            fillColor: Colors.white,
            isDense: true,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(13),
              borderSide: const BorderSide(color: Color(0xffd8d2c7)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(13),
              borderSide: const BorderSide(color: Color(0xffddd7cc)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(13),
              borderSide: const BorderSide(color: Color(0xff2f6fed), width: 1.5),
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const Key('direct-ssh-port'),
          controller: sshPortInput,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(
            labelText: 'SSH 端口',
            prefixIcon: const Icon(Icons.numbers_rounded, size: 18, color: accentOrange),
            filled: true,
            fillColor: Colors.white,
            isDense: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(13)),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: ink,
                  minimumSize: const Size(44, 44),
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                    side: const BorderSide(color: Color(0xffbfd29b)),
                  ),
                ),
                onPressed: () {
                  _vibrate(heavy: true);
                  _selectAnotherConnection();
                  client.startDemo();
                },
                icon: const Icon(
                  Icons.play_circle_filled_rounded,
                  size: 18,
                  color: Color(0xff3e6b23),
                ),
                label: const Text(
                  '体验演示设备',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: SizedBox(
                height: 44,
                child: button(
                  connecting ? '连接中…' : '连接设备',
                  connecting
                      ? null
                      : () {
                          _vibrate(heavy: true);
                          _performConnect();
                        },
                  icon: Icons.link_rounded,
                  bg: accentOrange,
                  fg: Colors.white,
                ),
              ),
            ),
          ],
        ),
        if (client.message.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              client.message,
              style: const TextStyle(fontSize: 11, color: Color(0xffb83519)),
            ),
          ),
      ],
    ),
  );

  late final DuckRadio _radio = widget.radio ?? platformDuckRadio();

  /// 蓝牙配对完成：记住这只鸭子，并把它的局域网地址填进调试连接。
  Future<void> _pairDuck(DuckAdvert duck) async {
    _selectAnotherConnection();
    client.cancelPendingLanConnection();
    final selection = _connectionSelection;
    final paired = await showPairingSheet(context, _radio, duck);
    if (paired == null) return;
    if (!mounted || selection != _connectionSelection) {
      await paired.link?.close();
      return;
    }
    _savedDuckName = paired.name;
    _hostEdited = false;
    _hostFromScan = false;
    host.text = paired.ip ?? '';
    if (paired.ip != null) unawaited(DeviceProfiles.remember(name: paired.name, ip: paired.ip!));
    if (paired.link != null) {
      // 沿用配对时已认证的蓝牙连接直接进入主页
      await client.connectBle(paired.link!, paired.name, paired.ip);
      // 手机能连到它的 IP 时，后台再连 WebRTC：摇杆、3D 实时、雷达、卸力等随即可用
      final ip = paired.ip;
      if (mounted && client.ble == paired.link && ip != null && paired.reachable) {
        unawaited(
          client.connectLan(ip).catchError((Object e) {
            if (!mounted || client.ble != paired.link) return;
            client.message = '蓝牙已连接；局域网暂时连不上（$e），先用蓝牙功能';
            client.changed();
          }),
        );
      }
      return;
    }
    setState(() {
      client.message = paired.ip == null
          ? '已配对 ${paired.name}，它还没有联网'
          : '已配对 ${paired.name}（${paired.ip}）'
                '${paired.reachable ? '' : '，但手机暂时连不到它，请确认在同一网络'}';
    });
  }

  Future<void> _performConnect() async {
    final port = parseSshPort(sshPortInput.text);
    if (port == null) {
      client.report('SSH 端口须为 1–65535');
      return;
    }
    final selection = ++_connectionSelection;
    setState(() => connecting = true);
    try {
      await client.connectLan(host.text, sshPort: port);
    } catch (e) {
      if (mounted && selection == _connectionSelection) client.report(e);
    } finally {
      if (mounted && selection == _connectionSelection) {
        setState(() => connecting = false);
      }
    }
  }

  // ===========================================================================
  // 第二 & 第三屏合一：上浅 3D 展台（可上拉收起展示全套常用动作+右侧合并动作/ONNX列表）+ 下深炭黑操控台
  // ===========================================================================
  Widget mainStageAndDeck() => LayoutBuilder(
    builder: (context, constraints) {
      final totalH = constraints.maxHeight;
      final topInset = MediaQuery.paddingOf(context).top;
      final usableH = math.max(300.0, totalH - topInset);
      final tight = usableH < 660;
      final stageH = (tight ? usableH * 0.38 : usableH * 0.44) + topInset;

      return Column(
        children: [
          // 上半部：暖米灰沉浸式 3D 展台区（向上无缝延伸覆盖状态栏）
          Container(
            height: stageH,
            decoration: const BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.vertical(bottom: Radius.circular(26)),
            ),
            child: Column(
              children: [
                if (topInset > 0) SizedBox(height: topInset),
                stageTopBar(),
                if (client.mode == 'commissioning') calibrationModeBanner(),
                Expanded(child: stageContent(tight: tight)),
                immersiveActionAndSoundBar(),
              ],
            ),
          ),
          const SizedBox(height: 10),
          // 下半部：深炭黑高频操控面板（双摇杆 + 中央策略开关 + 行走/头部/姿态模式切换 + 卸力）
          Expanded(child: darkControlDeck(tight: tight)),
        ],
      );
    },
  );

  // 顶部导航栏：左断开/状态 + 中快捷胶囊组（水平仪 / 雷达 / 摄像头 + 单一“动作 / ONNX”按钮）+ 右标定入口
  Widget stageTopBar() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
    child: SizedBox(
      height: 36,
      child: Row(
        children: [
          // 左圆按钮：断开连接
          InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () => client.disconnect().catchError(client.report),
            child: Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: stageLight,
                border: Border.all(color: Colors.black12),
              ),
              child: const Icon(
                Icons.chevron_left_rounded,
                size: 18,
                color: ink,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: client.fresh
                  ? (client.mode == 'motion'
                        ? const Color(0xff5b8c3e)
                        : accentOrange)
                  : Colors.redAccent,
            ),
          ),
          const SizedBox(width: 4),
          Flexible(
            flex: 0,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 52),
              child: Text(
                client.demo
                    ? (client.mode == 'motion' ? '演示' : '标定')
                    : (client.fresh
                          ? (client.mode == 'motion'
                                ? (client.viaBle ? '蓝牙' : '就绪')
                                : '标定')
                          : '断开'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: client.mode == 'motion' ? ink : accentOrange,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          batteryBadge(),
          const SizedBox(width: 6),
          // 传感器小窗快捷胶囊 + 右上角统一“动作 / ONNX”展开按钮（合并原重复的动作与ONNX按钮）
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  sensorQuickChip('水平仪', showImu, () {
                    setState(() {
                      showImu = !showImu;
                      if (showImu) {
                        rightDeckMode = 'sensors';
                      } else if (!showCam &&
                          !showTof &&
                          rightDeckMode == 'sensors') {
                        rightDeckMode = null;
                      }
                      if (!showImu && fullscreenOverlay == 'imu') {
                        fullscreenOverlay = null;
                      }
                    });
                  }),
                  const SizedBox(width: 4),
                  sensorQuickChip('雷达', showTof, () {
                    setState(() {
                      showTof = !showTof;
                      if (showTof) {
                        rightDeckMode = 'sensors';
                      } else if (!showCam &&
                          !showImu &&
                          rightDeckMode == 'sensors') {
                        rightDeckMode = null;
                      }
                      if (!showTof && fullscreenOverlay == 'tof') {
                        fullscreenOverlay = null;
                      }
                    });
                  }),
                  if (client.viaLan) ...[
                    const SizedBox(width: 4),
                    sensorQuickChip('摄像头', showCam, () {
                      setState(() {
                        showCam = !showCam;
                        if (showCam) {
                          rightDeckMode = 'sensors';
                          fullscreenOverlay = 'cam';
                        } else {
                          if (fullscreenOverlay == 'cam') fullscreenOverlay = null;
                          if (!showImu && !showTof && rightDeckMode == 'sensors') {
                            rightDeckMode = null;
                          }
                        }
                      });
                    }),
                  ],
                  const SizedBox(width: 5),
                  // 合并后的唯一动作选择按钮（点开后 3D 模型左移，在右上角列出所有 ONNX 与预设动作并支持下滑）
                  GestureDetector(
                    key: const Key('chip-动作'),
                    onTap: () {
                      setState(() {
                        rightDeckMode =
                            (rightDeckMode == 'actions' ||
                                rightDeckMode == 'onnx')
                            ? null
                            : 'actions';
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3.5,
                      ),
                      decoration: BoxDecoration(
                        color:
                            (rightDeckMode == 'actions' ||
                                rightDeckMode == 'onnx')
                            ? accentOrange
                            : stageLight,
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(
                          color:
                              (rightDeckMode == 'actions' ||
                                  rightDeckMode == 'onnx')
                              ? accentOrange
                              : accentOrange.withValues(alpha: .55),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.bolt_rounded,
                            size: 11,
                            color:
                                (rightDeckMode == 'actions' ||
                                    rightDeckMode == 'onnx')
                                ? Colors.white
                                : accentOrange,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            '动作',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              color:
                                  (rightDeckMode == 'actions' ||
                                      rightDeckMode == 'onnx')
                                  ? Colors.white
                                  : ink,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          // 右侧入口：进入标定模式（会先卸力），确认后才切换，切换成功才进入标定页
          InkWell(
            key: const Key('open-calibration'),
            borderRadius: BorderRadius.circular(18),
            onTap: enterCalibration,
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                color: stageLight,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: Colors.black12),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.tune_rounded, size: 13, color: ink),
                  SizedBox(width: 3),
                  Text(
                    '标定',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget sensorQuickChip(String title, bool active, VoidCallback onTap) =>
      GestureDetector(
        key: Key('chip-$title'),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3.5),
          decoration: BoxDecoration(
            color: active ? charcoal : stageLight,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: active ? charcoal : Colors.black12),
          ),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: active ? bone : ink,
            ),
          ),
        ),
      );

  // 3D 舞台内容区：
  // 1) 若点击了视频/传感器放大（fullscreenOverlay != null），则铺满整个 3D 区并显示右上角“缩小还原”按钮
  // 2) 若未开启右侧面板，3D 模型居中展示 + 参考图巨型背景水印字 + 四角工业铭牌
  // 3) 若点开了“动作 · ONNX”或传感器，3D 模型平滑移动到左侧，给右侧留出空间列出所有可下滑动作或传感器
  Widget stageContent({required bool tight}) {
    if (fullscreenOverlay != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
        child: Stack(
          children: [
            Positioned.fill(
              child: fullscreenSensorView(fullscreenOverlay!),
            ),
            Positioned(
              top: 6,
              right: 8,
              child: FilledButton.tonalIcon(
                key: const Key('shrink-overlay'),
                style: FilledButton.styleFrom(
                  backgroundColor: charcoal.withValues(alpha: .85),
                  foregroundColor: bone,
                  minimumSize: const Size(80, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () => setState(() => fullscreenOverlay = null),
                icon: const Icon(Icons.close_fullscreen_rounded, size: 14),
                label: const Text('缩小还原', style: TextStyle(fontSize: 11)),
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Stack(
        children: [
          // 参考图中屏标志性的背部巨型工业字体水印（使用 FittedBox 防止在 '/' 处折行截断）
          Positioned(
            top: tight ? 0 : 4,
            left: 2,
            right: 2,
            child: IgnorePointer(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.topLeft,
                child: Text(
                  client.mode == 'motion' ? '1910/MOTION' : '1910/CALIB',
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: tight ? 42 : 50,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 2,
                    height: 0.95,
                    color: ink.withValues(alpha: .07),
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ),
          ),
          // 主体区：当 hasSidePanel 为 true 时 3D 模型移动到左侧，右侧留出宽敞空间展示所有动作列表；否则 3D 模型居中
          Row(
            children: [
              // 左侧散点铭牌（仅在无右侧面板时展示，复刻参考图中屏左右对称参数感）
              if (!hasSidePanel)
                SizedBox(
                  width: 78,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      specBlock('机型代号', 'HD1910'),
                      // 主控（Radxa ZERO 3W）SoC 温度，来自 robot.health；
                      // 内核温控开始降频时标红并注明，阈值由主板自己决定，不在 App 里写死
                      if (!tight)
                        specBlock(
                          client.boardThrottled ? '主控温度 · 已降频' : '主控温度',
                          client.boardTempC == null
                              ? '—'
                              : '${client.boardTempC!.toStringAsFixed(1)}°C',
                          valueColor: client.boardThrottled
                              ? const Color(0xffc8452e)
                              : ink,
                        ),
                    ],
                  ),
                ),
              // 3D 机器鸭模型（居中或左移，支持实时跟随摇杆姿态响应与 360° 视角旋转）
              Expanded(
                flex: hasSidePanel ? 8 : 14,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Positioned.fill(
                      // 倾斜只来自机身 IMU 四元数（真实姿态）；没有新鲜数据就保持水平，不再跟着摇杆“演”
                      child: RobotModel(
                        pitchOffset: _imuTilt().$1,
                        rollOffset: _imuTilt().$2,
                        jointAngles: _liveJointAngles(),
                        liveJoints: client.pushedJoints,
                      ),
                    ),
                  ],
                ),
              ),
              // 右侧区域：未开启时展示极简铭牌；开启时在右上角向下列出所有动作（ONNX + 预设动作，支持下滑）或传感器
              if (!hasSidePanel)
                SizedBox(
                  width: 82,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      specBlock(
                        '当前状态',
                        client.mode == 'motion' ? '运动模式' : '标定模式',
                        alignEnd: true,
                      ),
                      if (!tight)
                        specBlock(
                          '驱动形态',
                          client.driveSubMode == 'roller' ? '轮滑' : '双足行走',
                          alignEnd: true,
                        ),
                    ],
                  ),
                )
              else
                Expanded(
                  flex: 13,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4, top: 1, bottom: 2),
                    child: rightWorkbenchDeck(),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // 右侧工作台：当点开“动作 · ONNX”按钮时，在右上角直接列出所有的动作（ONNX 动作策略 + 预设技能动作），支持上下滑动选择
  Widget rightWorkbenchDeck() {
    final isSensors = activeRightTab == 'sensors';
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
      decoration: BoxDecoration(
        color: stageLight.withValues(alpha: .72),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ink.withValues(alpha: .14), width: 0.8),
      ),
      child: Column(
        children: [
          _rightDeckHeader(isSensors),
          const SizedBox(height: 4),
          Expanded(
            child: isSensors
                ? sideSensorWidgetsColumn()
                : _unifiedActionsAndOnnxList(),
          ),
        ],
      ),
    );
  }

  // 右侧面板极简头部：左侧标题/导入按钮 + 右上角关闭按钮（如果同时开了传感器也支持切回动作列表）
  Widget _rightDeckHeader(bool isSensors) => SizedBox(
    height: 24,
    child: Row(
      children: [
        Flexible(
          child: GestureDetector(
            key: const Key('deck-tab-actions'),
            onTap: () => setState(() => rightDeckMode = 'actions'),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: !isSensors ? charcoal : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                reorderMode ? '拖动排序' : '动作',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w700,
                  color: !isSensors ? bone : muted,
                ),
              ),
            ),
          ),
        ),
        if (showCam || showImu || showTof) ...[
          const SizedBox(width: 3),
          GestureDetector(
            key: const Key('deck-tab-sensors'),
            onTap: () => setState(() => rightDeckMode = 'sensors'),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: isSensors ? charcoal : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '传感器',
                style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w700,
                  color: isSensors ? bone : muted,
                ),
              ),
            ),
          ),
        ],
        const Spacer(),
        if (isSensors && client.supportsV360)
          GestureDetector(
            key: const Key('m4-panel'),
            onTap: showFacePanel,
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: Text('M4', style: TextStyle(fontSize: 10, color: ink)),
            ),
          ),
        // 动作来自机器人；在主控上导入新的 .onnx 动作后点 ↻ 重新读取。长按卡片进入排序模式。
        if (!isSensors && reorderMode)
          GestureDetector(
            key: const Key('reorder-done'),
            onTap: _exitReorder,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: accentOrange,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                '完成排序',
                style: TextStyle(fontSize: 8.5, fontWeight: FontWeight.w700, color: Colors.white),
              ),
            ),
          )
        else if (!isSensors)
          GestureDetector(
            key: const Key('deck-refresh-skills'),
            onTap: client.loadingSkills ? null : client.loadSkills,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Icon(
                Icons.refresh_rounded,
                size: 14,
                color: client.loadingSkills ? muted.withValues(alpha: .4) : ink,
              ),
            ),
          ),
        const SizedBox(width: 3),
        InkWell(
          key: const Key('close-right-deck'),
          onTap: () {
            setState(() {
              rightDeckMode = null;
              showCam = false;
              showImu = false;
              showTof = false;
            });
          },
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ink.withValues(alpha: .06),
            ),
            child: const Icon(Icons.close_rounded, size: 13, color: muted),
          ),
        ),
      ],
    ),
  );

  // 动作面板：机器人上报的全部动作，两列卡片；长按任意卡片进入排序模式（拖动右侧把手调整顺序）
  Widget _unifiedActionsAndOnnxList() {
    final list = orderedSkills;
    if (client.skills == null) {
      return Center(
        child: Text(
          client.loadingSkills ? '正在读取机器人上的动作…' : '还没读到动作表，点右上角 ↻ 重试',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 9.5, color: muted),
        ),
      );
    }
    if (list.isEmpty) {
      return const Center(
        child: Text('机器人没有上报任何动作', style: TextStyle(fontSize: 9.5, color: muted)),
      );
    }
    if (reorderMode) return _reorderGrid(list);
    final rows = <Widget>[];
    for (int i = 0; i < list.length; i += 2) {
      Widget card(RobotSkill skill) {
        final meta = skillMeta(skill);
        return _actionDeckCard(
          id: skill.name,
          title: meta.$1,
          keyTag: meta.$2,
          icon: meta.$3,
          desc: meta.$4,
          isTriggered: activeActionId == skill.name,
          onTap: () => _handleDeckSkillTap(skill.name, meta.$1),
          onLongPress: _enterReorder,
        );
      }

      rows.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 3.5),
          child: Row(
            children: [
              Expanded(child: card(list[i])),
              const SizedBox(width: 3.5),
              Expanded(
                child: i + 1 < list.length ? card(list[i + 1]) : const SizedBox(),
              ),
            ],
          ),
        ),
      );
    }
    return ListView(padding: EdgeInsets.zero, children: rows);
  }

  void _handleDeckSkillTap(String id, String label) {
    // 注意：不能对 walk 槽位发不带路径的 loadPolicy——那会把机器人上自定义的行走策略重置为默认并写入配置
    _triggerTwoStepAction(id, label, () => client.triggerSkill(id, label));
  }

  // 右侧动作卡片：
  // 第一次点击选中（armedActionId == id），出现 ▶ 播放图标；
  // 第二次点击执行（runningActionId == id），整个动作按钮呈现从左到右跑满进度条的感觉
  Widget _actionDeckCard({
    required String id,
    required String title,
    required String keyTag,
    required IconData icon,
    required String desc,
    required bool isTriggered,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
  }) {
    final isArmed = armedActionId == id;
    final isRunning = runningActionId == id;
    final highlighted = isArmed || isTriggered;

    return GestureDetector(
      key: Key('deck-action-$id'),
      onTap: onTap,
      onLongPress: onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: Stack(
          children: [
            // 第二次点击执行时，整个按钮从左到右跑满的进度条
            if (isRunning)
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _actionProgressController,
                  builder: (context, _) => FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: _actionProgressController.value.clamp(0.0, 1.0),
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            accentOrange.withValues(alpha: .36),
                            accentOrange.withValues(alpha: .55),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4.5),
              decoration: BoxDecoration(
                color: highlighted
                    ? accentOrange.withValues(alpha: isArmed ? .18 : .10)
                    : ink.withValues(alpha: .03),
                borderRadius: BorderRadius.circular(7),
                border: Border.all(
                  color: highlighted ? accentOrange : ink.withValues(alpha: .13),
                  width: highlighted ? 1.1 : 0.7,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: isArmed ? accentOrange : charcoal,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: isArmed
                        ? Icon(
                            Icons.play_arrow_rounded,
                            key: Key('play-icon-$id'),
                            size: 10,
                            color: Colors.white,
                          )
                        : Text(
                            keyTag,
                            style: const TextStyle(
                              fontSize: 7.5,
                              fontWeight: FontWeight.w800,
                              color: bone,
                              fontFamily: 'monospace',
                            ),
                          ),
                  ),
                  const SizedBox(width: 3.5),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: highlighted ? accentOrange : ink,
                          ),
                        ),
                        Text(
                          isArmed ? '再点 ▶ 执行动作' : desc,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 7,
                            color: isArmed ? accentOrange : muted,
                            fontWeight: isArmed
                                ? FontWeight.w700
                                : FontWeight.w400,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget specBlock(
    String title,
    String value, {
    bool alignEnd = false,
    Color valueColor = ink,
  }) =>
      Column(
        crossAxisAlignment:
            alignEnd ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title, style: const TextStyle(fontSize: 9.5, color: muted)),
          const SizedBox(height: 1),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: valueColor,
              fontFamily: 'monospace',
            ),
          ),
        ],
      );

  /// 电量：固件按电池包换算的百分比（robot.health），没读到显示“—”，低于 20% 标红。
  Widget batteryBadge({Color color = ink}) {
    final percent = client.batteryPercent;
    final volts = client.batteryVolts;
    final low = percent != null && percent < 20;
    final icon = percent == null
        ? Icons.battery_unknown_rounded
        : percent >= 90
        ? Icons.battery_full_rounded
        : percent >= 60
        ? Icons.battery_5_bar_rounded
        : percent >= 35
        ? Icons.battery_3_bar_rounded
        : percent >= 20
        ? Icons.battery_2_bar_rounded
        : Icons.battery_alert_rounded;
    final shown = low ? const Color(0xffc8452e) : color;
    return Tooltip(
      message: volts == null ? '电量未知' : '电池 ${volts.toStringAsFixed(2)} V',
      child: Row(
        key: const Key('battery-badge'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Transform.rotate(
            angle: math.pi / 2,
            child: Icon(icon, size: 15, color: shown),
          ),
          const SizedBox(width: 1),
          Text(
            percent == null ? '—' : '${percent.round()}%',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: shown,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  // 右侧传感器小窗列（支持水平仪、ToF、摄像头同时或单独显示，点击任意小窗可放大铺满 3D 区）
  Widget sideSensorWidgetsColumn() {
    final items = <Widget>[];
    if (showCam) items.add(Expanded(child: miniCameraCard()));
    if (showImu) items.add(Expanded(child: miniImuLevelCard()));
    if (showTof) items.add(Expanded(child: miniTofCard()));

    return Column(
      children: [
        for (int i = 0; i < items.length; i++) ...[
          if (i > 0) const SizedBox(height: 4),
          items[i],
        ],
      ],
    );
  }

  // 右侧小窗 1：沉浸式摄像头取景 HUD（无黑底、无厚重白底，透明细线取景框，点击可放大至整个 3D 展示区域）
  Widget miniCameraCard() => GestureDetector(
    key: const Key('mini-cam-card'),
    onTap: () => setState(() => fullscreenOverlay = 'cam'),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: ink.withValues(alpha: .03),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ink.withValues(alpha: .18), width: 0.8),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _CameraReticlePainter(inkColor: ink.withValues(alpha: .22)),
            ),
          ),
          Row(
            children: [
              Container(
                width: 5,
                height: 5,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: accentOrange,
                ),
              ),
              const SizedBox(width: 4),
              const Expanded(
                child: Text(
                  '摄像头 CAM',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9.5,
                    color: ink,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const Icon(
                Icons.open_in_full_rounded,
                size: 10,
                color: muted,
              ),
            ],
          ),
          const Align(
            alignment: Alignment.bottomLeft,
            child: Text(
              '点击铺满 3D 区',
              style: TextStyle(fontSize: 8, color: muted),
            ),
          ),
        ],
      ),
    ),
  );

  // 右侧小窗 2：沉浸式无底色 IMU 水平仪（直接融于浅色 3D 舞台，透明细线仪表盘，点击可放大）
  Widget miniImuLevelCard() {
    final channels = client.snapshot['channels'] as Map? ?? {},
        state = channels['state'] as Map? ?? {};
    final dynamic imu = client.mode == 'commissioning'
        ? (client.bus['last_sample']?['imu'])
        : (state['age_ms'] is num && state['age_ms'] < 1000
              ? (state['data']?['imu'])
              : null);
    final valid = client.fresh && imu != null && imu['valid'] != false,
        gyro = imu?['gyro'] ?? imu?['gyro_rad_s'],
        quat = imu?['quat'] ?? imu?['quaternion_wxyz'];
    final pitchRoll = _extractPitchRoll(quat, gyro);
    final pitchDeg = (pitchRoll.$1 * 180 / math.pi).toStringAsFixed(1);
    final rollDeg = (pitchRoll.$2 * 180 / math.pi).toStringAsFixed(1);

    return GestureDetector(
      key: const Key('mini-imu-card'),
      onTap: () => setState(() => fullscreenOverlay = 'imu'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: .03),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: ink.withValues(alpha: .18), width: 0.8),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 32,
              height: 32,
              child: CustomPaint(
                painter: _LevelBubblePainter(
                  pitch: pitchRoll.$1,
                  roll: pitchRoll.$2,
                  valid: valid,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Expanded(
                        child: Text(
                          '水平仪 (°)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                      ),
                      Icon(Icons.open_in_full_rounded, size: 10, color: muted),
                    ],
                  ),
                  Text(
                    valid ? '俯仰 $pitchDeg° / 横滚 $rollDeg°' : '姿态获取中',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 8.8,
                      color: muted,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 右侧小窗 3：沉浸式无底色 ToF 8×8 距离热力阵列（透明细线点阵，点击可放大）
  Widget miniTofCard() {
    final channels = client.snapshot['channels'] as Map? ?? {},
        tof = channels['tof'] as Map? ?? {},
        frame = tof['data'] as Map? ?? {},
        distances = tofRanges(frame);
    final depthLive =
        client.fresh && tof['age_ms'] is num && tof['age_ms'] < 1000;
    int? minDist;
    if (depthLive && distances.isNotEmpty) {
      for (final d in distances) {
        if (d is int && d > 0 && (minDist == null || d < minDist)) {
          minDist = d;
        }
      }
    }

    return GestureDetector(
      key: const Key('mini-tof-card'),
      onTap: () => setState(() => fullscreenOverlay = 'tof'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: .03),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: ink.withValues(alpha: .18), width: 0.8),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 32,
              height: 32,
              child: CustomPaint(
                painter: _MiniTofPainter(distances, depthLive),
              ),
            ),
            const SizedBox(width: 5),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Expanded(
                        child: Text(
                          '雷达测距',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                      ),
                      Icon(Icons.open_in_full_rounded, size: 10, color: muted),
                    ],
                  ),
                  Text(
                    minDist != null ? '最近 $minDist mm' : '8×8 阵列',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 8.8,
                      color: muted,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 点击视频或传感器小窗后：铺满整个 3D 展示区的放大视图
  Widget fullscreenSensorView(String type) {
    if (type == 'cam') {
      final link = client.rtc;
      final hostname = client.lanHost;
      if (link is MediadLink && hostname != null) {
        return RobotVideo(
          key: ObjectKey(link),
          link: link,
          host: hostname,
          firmwareRotation: client.videoRotation ?? 0,
        );
      }
      return Container(
        key: const Key('fullscreen-cam'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: .06),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: ink.withValues(alpha: .18)),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: CustomPaint(
                painter: _CameraReticlePainter(
                  detailed: true,
                  inkColor: ink.withValues(alpha: .28),
                ),
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: accentOrange,
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      '摄像头 · 机头第一视角画面',
                      style: TextStyle(
                        color: ink,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const Spacer(),
                Text(
                  client.demo
                      ? '演示模式 · 机载摄像头沉浸式预览（点击右上角“缩小还原”回到 3D 模型）'
                      : '连接机器人的局域网后可查看实时视频',
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (type == 'imu') {
      final channels = client.snapshot['channels'] as Map? ?? {},
          state = channels['state'] as Map? ?? {};
      final dynamic imu = client.mode == 'commissioning'
          ? (client.bus['last_sample']?['imu'])
          : (state['age_ms'] is num && state['age_ms'] < 1000
                ? (state['data']?['imu'])
                : null);
      final valid = client.fresh && imu != null && imu['valid'] != false,
          gyro = imu?['gyro'] ?? imu?['gyro_rad_s'],
          quat = imu?['quat'] ?? imu?['quaternion_wxyz'];
      final pitchRoll = _extractPitchRoll(quat, gyro);

      return Container(
        key: const Key('fullscreen-imu'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: stageLight,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.black12),
        ),
        child: Row(
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: CustomPaint(
                painter: _LevelBubblePainter(
                  pitch: pitchRoll.$1,
                  roll: pitchRoll.$2,
                  valid: valid,
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '机身 IMU 水平仪与四元数',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    valid && gyro is List && gyro.length >= 3
                        ? '角速度 ω: ${number(gyro[0], 2)} / ${number(gyro[1], 2)} / ${number(gyro[2], 2)} rad/s'
                        : '角速度: —',
                    style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    valid && quat is List && quat.length >= 4
                        ? '四元数 q: ${number(quat[0], 2)}, ${number(quat[1], 2)}, ${number(quat[2], 2)}, ${number(quat[3], 2)}'
                        : '四元数: —',
                    style: const TextStyle(
                      fontSize: 11,
                      color: muted,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    // ToF 全区放大视图
    final channels = client.snapshot['channels'] as Map? ?? {},
        tof = channels['tof'] as Map? ?? {},
        frame = tof['data'] as Map? ?? {},
        distances = tofRanges(frame);
    final depthLive =
        client.fresh && tof['age_ms'] is num && tof['age_ms'] < 1000;

    return Container(
      key: const Key('fullscreen-tof'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: stageLight,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.black12),
      ),
      child: Row(
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: CustomPaint(
              painter: _MiniTofPainter(distances, depthLive),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '雷达 8×8 深度测距阵列',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  depthLive ? '实时更新 · 单位 mm' : '未报告 / 反馈过期',
                  style: const TextStyle(fontSize: 11, color: muted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // 首页常驻沉浸式动作与叫声栏：左侧固定高频双叫声（绝不滚走），右侧横向平滑滚动官方动作与 ONNX 策略
  Widget immersiveActionAndSoundBar() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
    child: SizedBox(
      height: 30,
      child: Row(
        children: [
          // 左侧固定音效区：RT · 短叫声 / LT · 长叫声（按下高亮并触发震动反馈）
          _soundPill(
            key: const Key('quack-short'),
            id: 'quack_short',
            icon: Icons.volume_up_rounded,
            title: '短叫声',
            progress: _quackProgress,
            onTap: () {
              _quackProgress.forward(from: 0);
              _vibrate(heavy: true);
              setState(() => activeDeckCommand = 'quack_short');
              client.triggerShortQuack();
            },
          ),
          const SizedBox(width: 5),
          // 长叫声：按住期间持续发声（固件要求不断续发 hold），松手结束并合嘴
          Listener(
            onPointerDown: (_) {
              _vibrate(heavy: true);
              setState(() => activeDeckCommand = 'quack_long');
              client.startLongQuack();
            },
            onPointerUp: (_) => client.stopLongQuack(),
            onPointerCancel: (_) => client.stopLongQuack(),
            child: _soundPill(
              key: const Key('quack-long'),
              id: 'quack_long',
              icon: Icons.graphic_eq_rounded,
              title: client.longQuacking ? '松手停' : '按住叫',
              onTap: () {},
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            child: Container(width: 1, color: ink.withValues(alpha: .18)),
          ),
          // 右侧独立横向滑动的官方预存技能与用户导入的 ONNX 策略流（第一次点击选中出现 ▶，第二次点击执行并跑满进度条）
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final skill in orderedSkills) ...[
                    Builder(
                      builder: (context) {
                        final meta = skillMeta(skill);
                        return _immersivePill(
                          key: Key('action-${skill.name}'),
                          actionId: skill.name,
                          icon: meta.$5 ? Icons.memory_rounded : Icons.directions_walk_rounded,
                          title: meta.$1,
                          selected: selectedAction == skill.name,
                          badge: meta.$5 ? 'ONNX' : null,
                          onTap: () => _triggerTwoStepAction(
                            skill.name,
                            meta.$1,
                            () => client.triggerSkill(skill.name, meta.$1),
                          ),
                        );
                      },
                    ),
                    const SizedBox(width: 5),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _soundPill({
    required Key key,
    required String id,
    required IconData icon,
    required String title,
    required VoidCallback onTap,
    AnimationController? progress,
  }) {
    final active = activeDeckCommand == id && progress == null;
    Widget content(bool lit) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: lit ? Colors.white : accentOrange),
          const SizedBox(width: 4),
          Text(
            title,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: lit ? Colors.white : ink,
            ),
          ),
        ],
      ),
    );
    return GestureDetector(
      key: key,
      onTap: onTap,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: active ? accentOrange : accentOrange.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: accentOrange.withValues(alpha: .88),
            width: 1.1,
          ),
        ),
        // 带进度的按钮（短叫声）：按下后底色从左到右走一遍，表示正在播放
        child: progress == null
            ? content(active)
            : AnimatedBuilder(
                animation: progress,
                builder: (context, _) => CustomPaint(
                  painter: _ProgressFillPainter(
                    progress.isAnimating ? progress.value : 0,
                    accentOrange.withValues(alpha: .5),
                  ),
                  child: content(false),
                ),
              ),
      ),
    );
  }

  // 底部常驻动作胶囊：支持两步选中（显示播放图标 ▶）+ 第二次点击跑满从左到右进度条
  Widget _immersivePill({
    Key? key,
    String? actionId,
    required IconData icon,
    required String title,
    bool selected = false,
    bool accentBorder = false,
    String? badge,
    VoidCallback? onTap,
  }) {
    final isArmed = actionId != null && armedActionId == actionId;
    final isRunning = actionId != null && runningActionId == actionId;
    final highlighted = isArmed || selected;

    return GestureDetector(
      key: key,
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            if (isRunning)
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _actionProgressController,
                  builder: (context, _) => FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: _actionProgressController.value.clamp(0.0, 1.0),
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            accentOrange.withValues(alpha: .35),
                            accentOrange.withValues(alpha: .58),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: isArmed
                    ? accentOrange.withValues(alpha: .18)
                    : (selected
                          ? ink.withValues(alpha: .11)
                          : Colors.transparent),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: isArmed
                      ? accentOrange
                      : (selected
                            ? ink
                            : accentBorder
                            ? accentOrange.withValues(alpha: .65)
                            : ink.withValues(alpha: .18)),
                  width: highlighted ? 1.25 : 0.9,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isArmed ? Icons.play_arrow_rounded : icon,
                    size: 13,
                    color: (isArmed || accentBorder) ? accentOrange : ink,
                  ),
                  const SizedBox(width: 4),
                  if (badge != null) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 3.5,
                        vertical: 0.5,
                      ),
                      decoration: BoxDecoration(
                        color: accentOrange.withValues(alpha: .16),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        badge,
                        style: const TextStyle(
                          fontSize: 8,
                          fontWeight: FontWeight.w800,
                          color: accentOrange,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    const SizedBox(width: 3),
                  ],
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight:
                          highlighted ? FontWeight.w700 : FontWeight.w500,
                      color: isArmed ? accentOrange : ink,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 下半部：深炭黑高频操控面板（对应参考图右屏下半部 + 官方双摇杆三大控制模式）
  // 核心功能：运动驱动切换 + 官方三种摇杆模式 + 左右双摇杆 + 中央暂停/急停按钮（标定仅在调试模式下提供）
  Widget darkControlDeck({required bool tight}) {
    final stickHint = switch (client.stickMode) {
      'head' => 'Y·头部 · 左杆:抬头/转头 右杆:颈部/侧歪',
      'pose' => 'B·姿态 · 左杆:蹲起高度 右杆:俯仰/侧倾',
      _ => '行走 · 左杆:前后/横移 右杆:左右转向',
    };
    return Padding(
      padding: EdgeInsets.fromLTRB(14, 2, 14, tight ? 12 : 24),
      child: Column(
        children: [
          // 顶部第一行：当前模式铭牌 + 驱动形态 / Home / 更多（危险操作都在确认弹窗之后）
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      client.mode == 'motion' ? '运动操控 · MOTION' : '标定模式 · CALIB',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: bone,
                        fontSize: tight ? 14 : 16,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                        height: 1.05,
                      ),
                    ),
                    Text(
                      client.mode == 'motion' ? stickHint : '机器人在标定模式，遥控已锁定',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xff9a968e),
                        fontSize: 9.5,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              // 标定模式下遥控锁定，只给“回到运动”；运动模式下是驱动形态 / Home / 更多
              if (client.mode != 'motion')
                _darkActionPill(
                  key: const Key('mode-switch'),
                  title: '回到运动',
                  active: true,
                  onTap: client.connected && !client.busy
                      ? exitCalibration
                      : null,
                )
              else ...[
                driveModeToggle(),
                const SizedBox(width: 4),
                // 低频且危险的操作：贴着按钮弹出的小菜单，选中后仍要确认
                PopupMenuButton<String>(
                  key: const Key('deck-more-btn'),
                  enabled: client.canDrive,
                  color: stageLight,
                  position: PopupMenuPosition.under,
                  onSelected: onMoreAction,
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: 'reboot',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.refresh_rounded),
                        title: Text('重启舵机'),
                        subtitle: Text('清除过载 / 过热锁定，会先卸力'),
                      ),
                    ),
                    if (!client.viaBle)
                    PopupMenuItem(
                      value: 'shutdown',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.power_settings_new_rounded),
                        title: Text('坐下并关机'),
                      ),
                    ),
                  ],
                  child: IgnorePointer(
                    child: _darkActionPill(
                      title: '⋯',
                      onTap: client.canDrive ? () {} : null,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          // 顶部第二行：官方三大摇杆模式切换（行走移动 / Y · 头部模式 / B · 身体姿态）
          SizedBox(
            height: 26,
            child: Row(
              children: [
                Expanded(
                  child: _stickModeTab(
                    key: const Key('stick-mode-drive'),
                    title: '行走移动',
                    active: client.stickMode == 'drive',
                    onTap: () {
                      _vibrate();
                      client.setStickMode('drive');
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _stickModeTab(
                    key: const Key('stick-mode-head'),
                    title: 'Y · 头部模式',
                    active: client.stickMode == 'head',
                    onTap: () {
                      _vibrate();
                      client.setStickMode('head');
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _stickModeTab(
                    key: const Key('stick-mode-pose'),
                    title: 'B · 身体姿态',
                    active: client.stickMode == 'pose',
                    onTap: () {
                      _vibrate();
                      client.setStickMode('pose');
                    },
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          if (client.mode == 'motion' && client.stickMode == 'head') ...[
            headRangeRow(),
            const SizedBox(height: 3),
          ],
          if (client.viaBle)
            const Padding(
              padding: EdgeInsets.only(bottom: 2),
              child: Text(
                '蓝牙模式 · 摇杆遥控需要同一网络，现在可以用实体手柄行走',
                key: Key('ble-teleop-hint'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 10, color: Color(0xffd9a074)),
              ),
            ),
          if (client.mode == 'motion') ...[
            runStageStrip(),
            if (client.supportsV360) behaviorControls(),
            const SizedBox(height: 2),
          ],
          // 中央核心双摇杆区（左摇杆 + 中央 Start 键 + 右摇杆）
          Expanded(child: dualJoystickDeck(tight: tight)),
          // 底部：状态文字 + 卸力（点击后弹窗确认）
          bottomStatusBar(),
        ],
      ),
    );
  }

  Widget _stickModeTab({
    Key? key,
    required String title,
    required bool active,
    required VoidCallback onTap,
  }) => GestureDetector(
    key: key,
    onTap: onTap,
    child: Container(
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? accentOrange.withValues(alpha: .22) : charcoalCard,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: active ? accentOrange : Colors.white12,
          width: active ? 1.2 : 0.8,
        ),
      ),
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10,
          fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          color: active ? bone : const Color(0xff9a968e),
        ),
      ),
    ),
  );

  // 操控台功能键（Home / 启用策略 / 行走模式）：按下后展示醒目高亮态（工业橙外框 + 暖白高亮底色）
  Widget _darkActionPill({
    Key? key,
    required String title,
    bool active = false,
    VoidCallback? onTap,
  }) => InkWell(
    key: key,
    onTap: onTap,
    borderRadius: BorderRadius.circular(12),
    child: AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? accentOrange : charcoalCard,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: active
              ? bone
              : (onTap != null ? Colors.white24 : Colors.white10),
          width: active ? 1.3 : 1.0,
        ),
      ),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: active
              ? Colors.white
              : (onTap != null ? bone : Colors.white38),
        ),
      ),
    ),
  );

  // 底部一行：左边是最近一次操作的回执，右边是「卸力」。
  // 卸力会让机器人直接倒下，所以不再用常驻勾选框放行，而是每次点击都弹窗确认。
  Widget bottomStatusBar() => SizedBox(
    height: 36,
    child: Row(
      children: [
        Expanded(
          child: Text(
            client.busy ? '操作进行中…' : client.message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 10, color: Color(0xff9a968e)),
          ),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          key: const Key('relax-button'),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xffe58b78),
            side: const BorderSide(color: Color(0x88e58b78)),
            minimumSize: const Size(84, 32),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            visualDensity: VisualDensity.compact,
          ),
          // 固件规定卸力不能走蓝牙
          onPressed: client.connected &&
                  client.mode == 'motion' &&
                  !client.busy &&
                  !client.viaBle
              ? confirmRelax
              : null,
          icon: const Icon(Icons.power_off_rounded, size: 15),
          label: const Text('卸力', style: TextStyle(fontSize: 12)),
        ),
      ],
    ),
  );

  // ===========================================================================
  // 确认弹窗：所有会让机器人掉扭矩、站起或改变驱动形态的操作，都在这里逐次确认
  // ===========================================================================
  Future<bool> _confirm({
    required String title,
    required String body,
    required String confirmLabel,
    bool danger = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: stageLight,
        title: Text(
          title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
        ),
        content: Text(body, style: const TextStyle(fontSize: 14, height: 1.45)),
        actions: [
          TextButton(
            key: const Key('confirm-cancel'),
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('confirm-ok'),
            style: FilledButton.styleFrom(
              backgroundColor: danger ? const Color(0xffc8452e) : charcoal,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// 切模式最长要等几十秒（卸力确认 + 服务重启 + 等新鲜反馈），期间挡住界面并说明在做什么。
  Future<bool> _withProgress(String text, Future<bool> Function() work) async {
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => PopScope(
          canPop: false,
          child: AlertDialog(
            backgroundColor: stageLight,
            content: Row(
              children: [
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
                const SizedBox(width: 16),
                Expanded(child: Text(text)),
              ],
            ),
          ),
        ),
      ),
    );
    try {
      return await work();
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
  }

  Future<void> confirmRelax() async {
    client.release();
    final ok = await _confirm(
      title: '卸力',
      body: '卸力后机器会直接全身瘫软倒下，请先让它躺下或用手扶好。',
      confirmLabel: '确认卸力',
      danger: true,
    );
    if (!ok) return;
    _vibrate(heavy: true);
    setState(() => activeDeckCommand = 'relax');
    await client.action('relax', const {}, true);
  }

  Future<void> confirmHome() async {
    client.release();
    final ok = await _confirm(
      title: '站起来（Home）',
      body: '舵机会上电并缓慢回到 Home 站姿。请把机器人放在平整地面上，手离开腿部关节。',
      confirmLabel: '站起来',
    );
    if (!ok) return;
    _vibrate(heavy: true);
    setState(() => activeDeckCommand = 'home');
    await client.action('init', const {}, true);
  }

  /// 运动状态机，和官方手柄 Start 键一致：
  /// 卸力（舵机无扭矩）→ 按一次：robot.init 上电回 Home 并保持 → 再按：robot.enable 启动行走策略
  /// → 再按：停用策略、回到 Home 保持。状态读自机器人（safety.limp 与 policy），不靠 App 记。
  _RunStage get runStage {
    // 蓝牙上没有 robot.state：按回执记录（第一次 Start 站起，之后切换策略）
    if (client.viaBle) {
      if (!client.bleHomed) return _RunStage.relaxed;
      return client.bleRunning ? _RunStage.running : _RunStage.home;
    }
    if (client.policyRunning) return _RunStage.running;
    if (client.limp == true) return _RunStage.relaxed;
    if (client.limp == false) return _RunStage.home;
    return _RunStage.unknown;
  }

  /// 中央按钮（等同手柄 Start）：按当前状态走下一步。
  Future<void> startButton() async {
    client.release();
    switch (runStage) {
      case _RunStage.relaxed:
        await confirmHome(); // 上电会让机器人站起来，先确认
      case _RunStage.home || _RunStage.running || _RunStage.unknown:
        // 启动 / 停用策略都从 Home 站姿出发或回到 Home 站姿，机器人不会倒，不弹窗
        _vibrate(heavy: true);
        await client.togglePolicy();
    }
  }

  /// 三段状态条：卸力 › Home 保持 › 行走中
  Widget runStageStrip() {
    final stage = runStage;
    Widget step(String text, _RunStage me) {
      final on = stage == me;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: on ? accentOrange.withValues(alpha: .22) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: on ? accentOrange : Colors.white12),
        ),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 10,
            fontWeight: on ? FontWeight.w700 : FontWeight.w500,
            color: on ? bone : const Color(0xff7d7a73),
          ),
        ),
      );
    }

    const arrow = Padding(
      padding: EdgeInsets.symmetric(horizontal: 4),
      child: Icon(Icons.chevron_right_rounded, size: 14, color: Colors.white24),
    );
    return Row(
      key: const Key('run-stage'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        step('卸力', _RunStage.relaxed),
        arrow,
        step('Home 保持', _RunStage.home),
        arrow,
        step('行走中', _RunStage.running),
      ],
    );
  }

  Future<void> showFacePanel() async {
    if (!await ensureSsh() || !mounted) return;
    try {
      final shell = await client.connectSsh();
      if (!mounted) return;
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => FacePanel(client: client, shell: shell),
      );
    } catch (error) {
      client.report(error);
    }
  }

  Widget behaviorControls() {
    final behavior = client.activeBehavior;
    final canStart = client.canStartBehavior;
    final laser = client.robotState?['laser'] as Map?;
    final dot = laser?['dot'];
    final String? status = switch (behavior) {
      _ when client.pickedUp => '已抱起 · 迈步暂停',
      DuckBehavior.laser when laser?['target_m'] is List => '已定位地面目标',
      DuckBehavior.laser when dot is Map && dot['ray'] != null => '已检测到光点',
      DuckBehavior.laser when dot == null => '正在等待相机检测帧',
      DuckBehavior.laser => '正在寻找光点',
      DuckBehavior.explore => '自由探索中',
      null => null,
    };
    return Column(
      children: [
        SizedBox(
          height: 29,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _darkActionPill(
                key: const Key('free-explore'),
                title: '自由探索',
                active: behavior == DuckBehavior.explore,
                onTap: canStart ? () => client.setBehavior(DuckBehavior.explore) : null,
              ),
              const SizedBox(width: 4),
              _darkActionPill(
                key: const Key('laser-track'),
                title: '激光追踪',
                active: behavior == DuckBehavior.laser,
                onTap: canStart && client.policyRunning && client.limp == false
                    ? () => client.setBehavior(DuckBehavior.laser) : null,
              ),
              const SizedBox(width: 4),
              _darkActionPill(
                key: const Key('stop-behavior'),
                title: '停止自主',
                onTap: () => client.setBehavior(null),
              ),
            ],
          ),
        ),
        if (status != null)
          Text(status, style: const TextStyle(color: bone, fontSize: 10)),
      ],
    );
  }

  /// 行走 / 轮滑 两段式切换：点另一段才切换，切换前确认轮滑鞋已换好 / 已拆掉。
  Widget driveModeToggle() {
    final roller = client.driveSubMode == 'roller';
    Widget segment(String title, bool selected, Key key) => Expanded(
      child: GestureDetector(
        key: key,
        behavior: HitTestBehavior.opaque,
        onTap: selected || !client.canTeleop ? null : confirmDriveMode,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? accentOrange : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: selected
                  ? Colors.white
                  : (client.canTeleop ? bone : Colors.white38),
            ),
          ),
        ),
      ),
    );
    return Container(
      key: const Key('drive-mode-switch'),
      width: 104,
      height: 32,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: charcoalCard,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white24),
      ),
      child: Row(
        children: [
          segment('行走', !roller, const Key('drive-walk')),
          segment('轮滑', roller, const Key('drive-roller')),
        ],
      ),
    );
  }

  Future<void> confirmDriveMode() async {
    if (client.activeBehavior != null || client.behaviorPending) {
      client.report('请先停止自主行为再切换移动方式');
      return;
    }
    client.release();
    if (!await ensureSsh()) return;
    await client.refreshDriveMode(); // 以机器人当前的实际模式为准，避免确认弹窗问反
    if (!mounted) return;
    final toRoller = client.driveSubMode == 'walk';
    final ok = await _confirm(
      title: toRoller ? '切换到轮滑模式' : '切换到行走模式',
      body: toRoller
          ? '请确认已经给 MicroDuck 换好轮滑鞋。\n\n切换时机器人会先回到 Home 站姿，再加载轮滑策略。'
          : '请确认已经拆掉轮滑鞋。\n\n切换时机器人会先回到 Home 站姿，再加载行走策略。',
      confirmLabel: toRoller ? '已换好，切换' : '已拆掉，切换',
    );
    if (!ok) return;
    _vibrate(heavy: true);
    await client.toggleDriveSubMode();
  }

  Future<void> onMoreAction(String choice) async {
    client.release();
    switch (choice) {
      case 'reboot':
        if (await _confirm(
          title: '重启舵机',
          body: '会先断开所有舵机的扭矩，机器人会直接瘫软倒下。请先让它躺下或用手扶好。重启后需要按中间的「站起」让它重新站起。',
          confirmLabel: '重启舵机',
          danger: true,
        )) {
          await client.action('reboot_motors', const {}, true);
        }
      case 'shutdown':
        if (await _confirm(
          title: '坐下并关机',
          body: '机器人会先坐下，然后关闭电源。关机后需要按机身电源键重新开机。',
          confirmLabel: '关机',
          danger: true,
        )) {
          await client.action('shutdown', const {}, true);
        }
    }
  }

  /// 头部模式下的摇杆幅度（官方手柄三档）：摇杆推到底时头部转多少弧度。只在头部模式显示。
  Widget headRangeRow() {
    const options = [(0.5, '小'), (1.0, '中'), (2.5, '大')];
    return SizedBox(
      height: 24,
      child: Row(
        key: const Key('head-range'),
        children: [
          const Text(
            '头部幅度',
            style: TextStyle(fontSize: 10, color: Color(0xff9a968e)),
          ),
          const SizedBox(width: 8),
          for (final (value, text) in options) ...[
            Expanded(
              child: GestureDetector(
                key: Key('head-range-$text'),
                onTap: () {
                  _vibrate();
                  setState(() => client.headLimitRad = value);
                },
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: client.headLimitRad == value
                        ? accentOrange.withValues(alpha: .22)
                        : charcoalCard,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: client.headLimitRad == value
                          ? accentOrange
                          : Colors.white12,
                    ),
                  ),
                  child: Text(
                    '$text · ±${value}rad',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: client.headLimitRad == value
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: client.headLimitRad == value
                          ? bone
                          : const Color(0xff9a968e),
                    ),
                  ),
                ),
              ),
            ),
            if (value != 2.5) const SizedBox(width: 5),
          ],
        ],
      ),
    );
  }

  // ===========================================================================
  // 标定模式的进入与退出：切模式时网关会先卸力（robot.relax），机器人一定会倒下
  // ===========================================================================
  /// 标定、切换模式、轮滑切换要用 SSH（与 kissqy 中控相同）：没有密码时先问一次，只存在内存里。
  Future<bool> ensureSsh() async {
    if (!client.viaLan || !client.needsSshPassword) return true;
    final lan = client.rtc;
    final ip = client.lanHost;
    bool stillConnected() => mounted && client.rtc == lan;
    final form = GlobalKey<FormState>();
    var portText = '${client.sshPort}';
    var password = '';
    final login = await showDialog<({int port, String password})>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: stageLight,
        title: const Text('需要 Zero 的 SSH 密码'),
        content: SingleChildScrollView(
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '标定和切换运动模式需要 SSH 连接，用户名为 radxa。',
                  style: TextStyle(fontSize: 13, height: 1.45),
                ),
                const SizedBox(height: 10),
                TextFormField(
                  key: const Key('ssh-port'),
                  initialValue: portText,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  onChanged: (value) => portText = value,
                  validator: (value) =>
                      parseSshPort(value ?? '') == null ? '请输入 1–65535' : null,
                  decoration: const InputDecoration(
                    labelText: 'SSH 端口',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextFormField(
                  key: const Key('ssh-password'),
                  onChanged: (value) => password = value,
                  validator: (value) => (value ?? '').isEmpty ? '请输入密码' : null,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'radxa 的密码',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            key: const Key('ssh-password-ok'),
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(context, (port: parseSshPort(portText)!, password: password));
              }
            },
            child: const Text('连接'),
          ),
        ],
      ),
    );
    if (login == null || !stillConnected() || ip == null) return false;
    client.sshPort = login.port;
    client.sshPassword = login.password;
    try {
      await client.connectSsh();
      if (!stillConnected()) return false;
      await DeviceProfiles.remember(ip: ip, sshPort: login.port);
      return stillConnected();
    } on HostKeyChanged catch (e) {
      if (!stillConnected()) return false;
      client.sshPassword = null;
      // 指纹变了：默认拒绝；用户明确确认“刚重装过系统”才忘掉旧指纹并重试
      final trust = await _confirm(
        title: '机器人的 SSH 指纹变了',
        body: '${e.message}\n\n只有你确定刚给它重装过系统时才选“信任新指纹”。',
        confirmLabel: '信任新指纹',
        danger: true,
      );
      if (!trust || !stillConnected()) return false;
      await client.hostKeys.forget(e.endpoint);
      if (!stillConnected()) return false;
      client.sshPassword = login.password;
      try {
        await client.connectSsh();
        if (!stillConnected()) return false;
        await DeviceProfiles.remember(ip: ip, sshPort: login.port);
        return stillConnected();
      } catch (e2) {
        if (!stillConnected()) return false;
        client.sshPassword = null;
        client.report(e2);
        return false;
      }
    } catch (e) {
      if (!stillConnected()) return false;
      client.sshPassword = null;
      client.report(e);
      return false;
    }
  }

  Future<void> enterCalibration() async {
    client.release();
    if (client.viaBle) {
      setState(() => client.message = RobotClient.bleRefusal('mode'));
      return;
    }
    if (!await ensureSsh()) return;
    if (client.mode == 'commissioning') {
      setState(() => tab = 1);
      return;
    }
    final ok = await _confirm(
      title: '进入标定模式',
      body: '进入标定会先卸力，机器人会直接全身瘫软倒下，请先让它躺下或用手扶好。\n\n标定期间遥控和动作都不可用。',
      confirmLabel: '卸力并进入',
      danger: true,
    );
    if (!ok) return;
    final switched = await _withProgress(
      '正在卸力并切换到标定模式，最长约 1 分钟…',
      () => client.switchMode('commissioning'),
    );
    if (switched && mounted) {
      setState(() {
        tab = 1;
        xray = false;
        target.clear();
      });
    }
  }

  Future<void> exitCalibration() async {
    client.release();
    if (client.mode != 'commissioning') {
      setState(() => tab = 0);
      return;
    }
    if (!await ensureSsh()) return;
    final ok = await _confirm(
      title: '完成标定，回到运动模式',
      body: '机器人会保持卸力状态。回到主页后点「Home」让它站起来。',
      confirmLabel: '回到运动模式',
    );
    if (!ok) return;
    final switched = await _withProgress(
      '正在切换回运动模式，最长约 1 分钟…',
      () => client.switchMode('motion'),
    );
    if (switched && mounted) setState(() => tab = 0);
  }

  /// 主页上的提示条：机器人处于标定模式（例如连上时它就在标定模式），遥控被锁定。
  Widget calibrationModeBanner() => Container(
    key: const Key('calibration-banner'),
    margin: const EdgeInsets.fromLTRB(12, 2, 12, 0),
    padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
    decoration: BoxDecoration(
      color: accentOrange.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: accentOrange.withValues(alpha: .5)),
    ),
    child: Row(
      children: [
        const Expanded(
          child: Text(
            '机器人在标定模式，遥控已锁定',
            style: TextStyle(fontSize: 11, color: ink),
          ),
        ),
        TextButton(
          onPressed: () => setState(() => tab = 1),
          child: const Text('继续标定', style: TextStyle(fontSize: 11)),
        ),
        TextButton(
          onPressed: client.busy ? null : exitCalibration,
          child: const Text('回到运动', style: TextStyle(fontSize: 11)),
        ),
      ],
    ),
  );

  // 官方双摇杆操控区：左摇杆（前后+横移 / 抬头转头 / 蹲起高度）+ 中央暂停/回中 + 右摇杆（转向 / 颈部侧歪 / 俯仰侧倾）
  Widget dualJoystickDeck({required bool tight}) => LayoutBuilder(
    builder: (context, c) {
      final availH = math.max(20.0, c.maxHeight - 2);
      final maxSide = math
          .min(availH, (c.maxWidth - 68) / 2)
          .clamp(30.0, 168.0);
      final leftLabels = switch (client.stickMode) {
        'head' => ('抬头', '低头', '左看', '右看'),
        'pose' => ('升高', '下蹲', '—', '—'),
        _ => ('前进', '后退', '左移', '右移'),
      };
      final rightLabels = switch (client.stickMode) {
        'head' => ('颈前', '颈后', '左歪', '右歪'),
        'pose' => ('前倾', '后仰', '左倾', '右倾'),
        _ => ('—', '—', '左转', '右转'),
      };

      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          // 左摇杆（支持 2D 拖拽与四向点按长按）
          SizedBox(
            width: maxSide,
            height: maxSide,
            child: _interactiveJoystickPad(
              padKey: const Key('left-joystick'),
              title: '左摇杆',
              xVal: client.stickLx,
              yVal: client.stickLy,
              upKey: const Key('前进'),
              downKey: const Key('后退'),
              leftKey: const Key('左移'),
              rightKey: const Key('右移'),
              upLabel: leftLabels.$1,
              downLabel: leftLabels.$2,
              leftLabel: leftLabels.$3,
              rightLabel: leftLabels.$4,
              onStickChanged: (x, y) => client.updateDualSticks(lx: x, ly: y),
              onStickReleased: () => client.updateDualSticks(lx: 0, ly: 0),
            ),
          ),
          // 中央：策略开关（等同手柄 Start）。松手摇杆就会停、头部/姿态会回中，所以不再放“暂停”和“回中”。
          // 状态读自机器人 robot.state 的 policy 字段，不靠 App 自己记。
          SizedBox(
            width: 58,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Builder(
                  builder: (context) {
                    final (icon, text, filled) = switch (runStage) {
                      _RunStage.relaxed => (Icons.arrow_upward_rounded, '站起', true),
                      _RunStage.home => (Icons.play_arrow_rounded, '开始行走', true),
                      _RunStage.running => (Icons.stop_rounded, '停止行走', false),
                      _RunStage.unknown => (Icons.play_arrow_rounded, '策略', true),
                    };
                    return Column(
                      children: [
                        Semantics(
                          label: text,
                          button: true,
                          child: FilledButton(
                            key: const Key('policy-toggle'),
                            style: FilledButton.styleFrom(
                              backgroundColor: filled ? accentOrange : charcoalCard,
                              foregroundColor: filled ? Colors.white : accentOrange,
                              side: filled
                                  ? null
                                  : const BorderSide(color: accentOrange, width: 1.6),
                              shape: const CircleBorder(),
                              padding: EdgeInsets.zero,
                              minimumSize: Size(tight ? 44 : 50, tight ? 44 : 50),
                            ),
                            onPressed: client.canDrive ? startButton : null,
                            child: Icon(icon, size: tight ? 24 : 28),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          text,
                          maxLines: 1,
                          style: const TextStyle(
                            fontSize: 9.5,
                            color: bone,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
          // 右摇杆（支持 2D 拖拽与四向点按长按）
          SizedBox(
            width: maxSide,
            height: maxSide,
            child: _interactiveJoystickPad(
              padKey: const Key('right-joystick'),
              title: '右摇杆',
              xVal: client.stickRx,
              yVal: client.stickRy,
              upKey: const Key('右杆上'),
              downKey: const Key('右杆下'),
              leftKey: const Key('左转'),
              rightKey: const Key('右转'),
              upLabel: rightLabels.$1,
              downLabel: rightLabels.$2,
              leftLabel: rightLabels.$3,
              rightLabel: rightLabels.$4,
              onStickChanged: (x, y) => client.updateDualSticks(rx: x, ry: y),
              onStickReleased: () => client.updateDualSticks(rx: 0, ry: 0),
            ),
          ),
        ],
      );
    },
  );

  // 单个圆形复合摇杆：既支持任意方向拖拽摇杆帽，也支持上下左右扇区点按保持
  Widget _interactiveJoystickPad({
    required Key padKey,
    required String title,
    required double xVal,
    required double yVal,
    required Key upKey,
    required Key downKey,
    required Key leftKey,
    required Key rightKey,
    required String upLabel,
    required String downLabel,
    required String leftLabel,
    required String rightLabel,
    required void Function(double x, double y) onStickChanged,
    required VoidCallback onStickReleased,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      final radius = constraints.maxWidth / 2;
      final maxTravel = radius * 0.42;
      void handlePan(Offset localPos) {
        if (!client.canTeleop) return;
        final dx = (localPos.dx - radius) / maxTravel;
        final dy = -(localPos.dy - radius) / maxTravel;
        final mag = math.sqrt(dx * dx + dy * dy);
        if (mag > 1.0) {
          onStickChanged(dx / mag, dy / mag);
        } else {
          onStickChanged(dx, dy);
        }
      }

      return GestureDetector(
        key: padKey,
        onPanStart: (d) => handlePan(d.localPosition),
        onPanUpdate: (d) => handlePan(d.localPosition),
        onPanEnd: (_) => onStickReleased(),
        onPanCancel: onStickReleased,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: charcoalCard,
            border: Border.all(color: Colors.white24, width: 1.1),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              // 十字准星刻度线与动态中心牵引线
              IgnorePointer(
                child: CustomPaint(
                  size: Size.square(constraints.maxWidth),
                  painter: _JoystickGridPainter(
                    activeOffset: (xVal.abs() > 0.05 || yVal.abs() > 0.05)
                        ? Offset(xVal * maxTravel, -yVal * maxTravel)
                        : null,
                  ),
                ),
              ),
              // 上下左右四个方向点按/长按扇区
              Column(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const Spacer(),
                        Expanded(
                          flex: 2,
                          child: _sectorButton(
                            upKey,
                            upLabel,
                            Icons.keyboard_arrow_up_rounded,
                            () => onStickChanged(0, 0.75),
                            onStickReleased,
                          ),
                        ),
                        const Spacer(),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: _sectorButton(
                            leftKey,
                            leftLabel,
                            Icons.keyboard_arrow_left_rounded,
                            () => onStickChanged(-0.75, 0),
                            onStickReleased,
                          ),
                        ),
                        const Spacer(),
                        Expanded(
                          child: _sectorButton(
                            rightKey,
                            rightLabel,
                            Icons.keyboard_arrow_right_rounded,
                            () => onStickChanged(0.75, 0),
                            onStickReleased,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Row(
                      children: [
                        const Spacer(),
                        Expanded(
                          flex: 2,
                          child: _sectorButton(
                            downKey,
                            downLabel,
                            Icons.keyboard_arrow_down_rounded,
                            () => onStickChanged(0, -0.75),
                            onStickReleased,
                          ),
                        ),
                        const Spacer(),
                      ],
                    ),
                  ),
                ],
              ),
              // 中央可偏移物理质感虚拟摇杆圆帽
              IgnorePointer(
                child: Transform.translate(
                  offset: Offset(xVal * maxTravel, -yVal * maxTravel),
                  child: Container(
                    width: radius * 0.62,
                    height: radius * 0.62,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: (xVal.abs() > 0.05 || yVal.abs() > 0.05)
                            ? [
                                accentOrange,
                                const Color(0xffb84814),
                              ]
                            : [
                                const Color(0xff4a4e54),
                                const Color(0xff2c2e32),
                              ],
                      ),
                      border: Border.all(
                        color: (xVal.abs() > 0.05 || yVal.abs() > 0.05)
                            ? Colors.white
                            : bone.withValues(alpha: .5),
                        width: 1.2,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: (xVal.abs() > 0.05 || yVal.abs() > 0.05)
                              ? accentOrange.withValues(alpha: .55)
                              : Colors.black45,
                          blurRadius: (xVal.abs() > 0.05 || yVal.abs() > 0.05)
                              ? 10
                              : 4,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Center(
                      child: Container(
                        width: radius * 0.26,
                        height: radius * 0.26,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white.withValues(alpha: .22),
                          border: Border.all(
                            color: Colors.white38,
                            width: 0.8,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _sectorButton(
    Key key,
    String labelText,
    IconData icon,
    VoidCallback onDown,
    VoidCallback onUp,
  ) => Semantics(
    label: labelText,
    button: true,
    enabled: client.canTeleop,
    child: Listener(
      onPointerDown: client.canTeleop ? (_) => onDown() : null,
      onPointerUp: (_) => onUp(),
      onPointerCancel: (_) => onUp(),
      child: Container(
        key: key,
        constraints: const BoxConstraints.expand(),
        color: Colors.transparent,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 14,
              color: client.canTeleop ? bone : Colors.white24,
            ),
            Flexible(
              child: Text(
                labelText,
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: TextStyle(
                  fontSize: 7.5,
                  height: 1.0,
                  color: client.canTeleop
                      ? const Color(0xffc8c4bc)
                      : Colors.white24,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  // ===========================================================================
  // 零位标定页：只在标定模式下可操作。进入 / 退出都走确认弹窗（切模式会卸力）。
  // ===========================================================================

  // 舵机短名（芯片里空间有限）
  static const _shortNames = <int, String>{
    10: '髋转向', 11: '髋侧摆', 12: '髋前后', 13: '膝', 14: '踝',
    20: '髋转向', 21: '髋侧摆', 22: '髋前后', 23: '膝', 24: '踝',
    30: '脖子', 31: '点头', 32: '转头', 33: '歪头', 34: '嘴',
  };

  // 每个关节的转动范围（度），来自官方 MicroDuck 模型（MJCF）的 joint range；
  // 嘴部不在模型里，是估计值。标定弹窗用它预填机械限位，用户可按实测修改。
  static const _jointRangeDeg = <int, (double, double)>{
    10: (-30, 25), 11: (-22, 22), 12: (-90, 90), 13: (-90, 90), 14: (-90, 90),
    20: (-25, 30), 21: (-22, 22), 22: (-90, 90), 23: (-90, 90), 24: (-90, 90),
    30: (-90, 60), 31: (-90, 90), 32: (-170, 170), 33: (-25, 25), 34: (0, 60),
  };

  Map<String, dynamic>? _servoRow(int id) {
    final rows = (client.bus['last_sample']?['servos'] as List?) ?? const [];
    final row = rows.where((r) => r is Map && r['id'] == id).firstOrNull;
    if (row is! Map || !client.fresh || row['feedback_fresh'] == false) {
      return null;
    }
    return row.cast<String, dynamic>();
  }

  void _selectJoint(int id) {
    if (joint == id && xray) return;
    _vibrate();
    client.release();
    setState(() {
      if (joint != id) target.clear();
      joint = id;
      jointGroup = _jointGroups.indexWhere((g) => g.contains(id));
      xray = true;
    });
  }

  Widget calibrationPage() {
    final inCalibration = client.mode == 'commissioning';
    final editable = inCalibration && client.fresh && !client.busy;
    final selectedJoint = servoJointNames[joint];
    return Column(
      children: [
        // 紧凑顶栏：返回 = 完成标定（确认后切回运动模式）
        SizedBox(
          height: 40,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                InkWell(
                  key: const Key('calibration-back'),
                  borderRadius: BorderRadius.circular(16),
                  onTap: client.busy ? null : exitCalibration,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: stageLight,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.black12),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.arrow_back_ios_new_rounded, size: 12),
                        const SizedBox(width: 4),
                        Text(
                          inCalibration ? '完成标定' : '返回',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '零位标定',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: !client.fresh
                        ? Colors.redAccent
                        : (inCalibration
                              ? const Color(0xff5b8c3e)
                              : accentOrange),
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  !client.fresh
                      ? '无反馈'
                      : (inCalibration ? '已卸力 · 可标定' : '未在标定模式'),
                  style: const TextStyle(fontSize: 10.5, color: muted),
                ),
                const SizedBox(width: 8),
                batteryBadge(color: muted),
              ],
            ),
          ),
        ),
        // 大 3D 区：零位姿态对照，选中舵机亮粉、随它转动的部件淡粉；点部件可直接选舵机
        Expanded(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: stageLight,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Stack(
              children: [
                Positioned.fill(
                  child: RobotModel(
                    key: const Key('calibration-model'),
                    pose: RobotPose.zero,
                    lying: true,
                    jointAngles: calibLive ? _liveJointAngles() : null,
                    liveJoints: calibLive ? client.pushedJoints : null,
                    // 侧视：头在左、腿在右，略微俯视
                    initialYaw: -math.pi / 2,
                    initialElevation: .18,
                    highlightJoint: xray ? selectedJoint : null,
                    onJointTap: (name) {
                      final id = servoJointNames.entries
                          .where((e) => e.value == name)
                          .firstOrNull
                          ?.key;
                      if (id != null) _selectJoint(id);
                    },
                    onBlankTap: () => setState(() => xray = false),
                  ),
                ),
                Positioned(
                  left: 10,
                  top: 8,
                  child: Text(
                    calibLive
                        ? '参考摆法：仰躺，头下垫一本约 2 cm 厚的书\n模型跟随实时姿态（未标定的关节按零位显示）'
                        : '零位参考：仰躺，头下垫一本约 2 cm 厚的书\n照这个姿态摆好实物，再逐个设为零位',
                    style: const TextStyle(fontSize: 10, color: muted, height: 1.35),
                  ),
                ),
                Positioned(
                  right: 8,
                  bottom: 8,
                  child: SegmentedButton<bool>(
                    key: const Key('calib-pose-toggle'),
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      selectedBackgroundColor: charcoal,
                      selectedForegroundColor: bone,
                      backgroundColor: surface,
                      textStyle: const TextStyle(fontSize: 11),
                    ),
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: true, label: Text('实时')),
                      ButtonSegment(value: false, label: Text('零位参考')),
                    ],
                    selected: {calibLive},
                    onSelectionChanged: (v) =>
                        setState(() => calibLive = v.first),
                  ),
                ),
                Positioned(
                  left: 10,
                  bottom: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xffff2fa8),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$joint · ${jointNames[joint]}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        // 舵机选择：右腿 / 头部 / 左腿 三个标签，下面是该组的 5 颗舵机
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<int>(
                key: const Key('joint-group-tabs'),
                style: SegmentedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  selectedBackgroundColor: charcoal,
                  selectedForegroundColor: bone,
                  side: BorderSide.none,
                  backgroundColor: stageLight,
                  minimumSize: const Size(0, 36),
                ),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('右腿')),
                  ButtonSegment(value: 1, label: Text('头部')),
                  ButtonSegment(value: 2, label: Text('左腿')),
                ],
                selected: {jointGroup},
                onSelectionChanged: (values) {
                  client.release();
                  _vibrate();
                  setState(() {
                    jointGroup = values.first;
                    joint = _jointGroups[jointGroup].first;
                    target.clear();
                  });
                },
              ),
              const SizedBox(height: 6),
              for (final id in _jointGroups[jointGroup])
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: _servoChip(id),
                ),
            ],
          ),
        ),
        const SizedBox(height: 5),
        // 底部固定操作区
        Container(
          padding: EdgeInsets.fromLTRB(
            14,
            10,
            14,
            10 + MediaQuery.paddingOf(context).bottom,
          ),
          decoration: const BoxDecoration(
            color: stageLight,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: inCalibration
              ? _calibrationActions(editable)
              : _notInCalibrationNotice(),
        ),
      ],
    );
  }

  Widget _servoChip(int id, {bool compact = false}) {
    final selected = joint == id;
    final row = _servoRow(id);
    final position = row == null ? '—' : number(row['position_raw'], 0);
    final fg = selected ? Colors.white : ink;
    return Material(
      color: selected ? const Color(0xffff2fa8) : stageLight,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        key: Key('servo-$id'),
        borderRadius: BorderRadius.circular(9),
        onTap: () => _selectJoint(id),
        child: SizedBox(
          height: compact ? 40 : 34,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7),
            child: compact
                ? Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '$id ${_shortNames[id]}',
                        maxLines: 1,
                        overflow: TextOverflow.clip,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: fg,
                        ),
                      ),
                      Text(
                        position,
                        style: TextStyle(
                          fontSize: 10,
                          color: selected ? Colors.white70 : muted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  )
                : Row(
                    children: [
                      Text(
                        '$id',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: fg,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          jointNames[id]!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: fg),
                        ),
                      ),
                      Text(
                        position,
                        style: TextStyle(
                          fontSize: 11,
                          color: selected ? Colors.white : muted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  Widget _calibrationActions(bool editable) {
    final row = _servoRow(joint);
    final range = _jointRangeDeg[joint]!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$joint · ${jointNames[joint]}',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  label(
                    '当前 ${row == null ? '—' : number(row['position_raw'], 0)}'
                    ' · 范围 ${range.$1.round()}°~${range.$2.round()}°'
                    '${row == null ? '' : ' · ${number(row['temperature_c'])}°C'}',
                  ),
                ],
              ),
            ),
            _stepCountPill(
              key: const Key('step-minus-57'),
              label: '−5°',
              enabled: editable,
              onTap: () => _stepSelectedJoint(-57),
            ),
            const SizedBox(width: 6),
            _stepCountPill(
              key: const Key('step-plus-57'),
              label: '+5°',
              enabled: editable,
              onTap: () => _stepSelectedJoint(57),
            ),
            IconButton(
              key: const Key('precise-move'),
              tooltip: '移动到指定位置',
              visualDensity: VisualDensity.compact,
              onPressed: editable ? preciseMove : null,
              icon: const Icon(Icons.more_horiz_rounded, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 52,
          child: FilledButton.icon(
            key: const Key('zero-pose-calibrate'),
            style: FilledButton.styleFrom(
              backgroundColor: charcoal,
              foregroundColor: bone,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            onPressed: editable ? calibration : null,
            icon: const Icon(Icons.my_location_rounded, size: 18),
            label: Text(
              '把 $joint ${jointNames[joint]} 设为零位',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 40,
          child: OutlinedButton.icon(
            key: const Key('zero-group'),
            style: OutlinedButton.styleFrom(
              foregroundColor: ink,
              side: const BorderSide(color: Colors.black26),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onPressed: editable ? calibrateGroup : null,
            icon: const Icon(Icons.done_all_rounded, size: 17),
            label: Text(
              '整组设为零位（${_groupNames[jointGroup]} 5 颗）',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        if (client.message.isNotEmpty || client.busy)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              client.busy ? '操作进行中…' : client.message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10, color: muted),
            ),
          ),
      ],
    );
  }

  Widget _notInCalibrationNotice() => Column(
    key: const Key('not-in-calibration'),
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        '机器人现在不在标定模式',
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
      const SizedBox(height: 2),
      label('可能是切换失败或机器人重启过。进入标定会先卸力，请先扶好。'),
      const SizedBox(height: 8),
      SizedBox(
        height: 48,
        child: FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: accentOrange,
            foregroundColor: Colors.white,
          ),
          onPressed: client.connected && !client.busy ? enterCalibration : null,
          child: const Text('卸力并进入标定模式'),
        ),
      ),
    ],
  );

  // 单关节步进微调（±57 counts ≈ ±5°）；固件在 2 秒内移到目标后会自行断开该关节扭矩
  void _stepSelectedJoint(int deltaCounts) {
    final row = _servoRow(joint);
    if (row == null) {
      client.report('没有该舵机的新鲜反馈，无法步进');
      return;
    }
    final current = (row['position_raw'] as num).round();
    final next = (current + deltaCounts).clamp(0, 4095);
    target.text = '$next';
    client.action('joint', {'id': joint, 'position': next}, true);
  }

  Widget _stepCountPill({
    required Key key,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) => InkWell(
    key: key,
    onTap: enabled ? onTap : null,
    borderRadius: BorderRadius.circular(10),
    child: Container(
      constraints: const BoxConstraints(minWidth: 48, minHeight: 36),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: enabled ? surface : Colors.black12,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.black12),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: enabled ? ink : muted,
          fontFamily: 'monospace',
        ),
      ),
    ),
  );

  // 高级：移动到指定编码器位置（0–4095）
  Future<void> preciseMove() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: stageLight,
      builder: (context) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          0,
          20,
          24 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '$joint · ${jointNames[joint]} · 移动到指定位置',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: target,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '目标 / counts',
                hintText: '0–4095，2048 为舵机中位',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            button('移动 · 2 秒', () {
              final value = int.tryParse(target.text);
              if (value == null || value < 0 || value > 4095) {
                client.report('位置必须是 0–4095 的整数');
                return;
              }
              Navigator.pop(context);
              client.action('joint', {'id': joint, 'position': value}, true);
            }, bg: charcoal, fg: bone),
          ],
        ),
      ),
    );
  }

  static const _groupNames = ['右腿', '头部', '左腿'];

  /// 设零位前的行程检查（飞特舵机单圈 0–4095）：当前位置记为 [angle]，按限位换算出两端的编码器值，
  /// 超出 0–4095 说明舵盘装偏了，只能拆下舵盘把舵机转回 2048 再装。返回问题描述，没问题返回 null。
  String? _zeroProblem(int id, double angle, double low, double high, int direction) {
    final row = _servoRow(id);
    final raw = (row?['position_raw'] as num?)?.toDouble();
    if (raw == null) return '$id 号舵机没有新鲜反馈，请检查接线后再试';
    const perDeg = 4096 / 360;
    final ends = [
      raw + (low - angle) * perDeg * direction,
      raw + (high - angle) * perDeg * direction,
    ];
    final lo = ends.reduce(math.min), hi = ends.reduce(math.max);
    if (lo < 0 || hi > 4095) {
      return '$id 号舵机当前读数 ${raw.round()}，按限位会转到 ${lo.round()}–${hi.round()}，'
          '超出 0–4095 的行程。请拆下舵盘，把舵机转回 2048 再装上。';
    }
    return null;
  }

  /// 整组设为零位：当前标签的 5 颗舵机按“当前位置 = 0°、限位按官方模型”一起记录。
  /// 先逐颗检查反馈和行程，并要求用户确认 5 个关节都已按图示摆好；执行时逐颗发送，逐颗显示结果。
  Future<void> calibrateGroup() async {
    final ids = _jointGroups[jointGroup];
    final group = _groupNames[jointGroup];
    final status = <int, String>{};
    final failed = <int>{};
    var confirmed = false, running = false, finished = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      showDragHandle: true,
      backgroundColor: stageLight,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          final problems = {
            for (final id in ids)
              id: _zeroProblem(
                id,
                0,
                _jointRangeDeg[id]!.$1,
                _jointRangeDeg[id]!.$2,
                1,
              ),
          };
          final blocked = problems.values.any((p) => p != null);
          Future<void> run() async {
            update(() => running = true);
            for (final id in ids) {
              update(() => status[id] = '进行中…');
              final range = _jointRangeDeg[id]!;
              final ok = await client.action('capture', {
                'id': id,
                'angle_deg': 0.0,
                'min_deg': range.$1,
                'max_deg': range.$2,
                'direction': 1,
              }, true);
              update(() {
                status[id] = ok ? '已设为零位' : '失败：${client.message}';
                if (!ok) failed.add(id);
              });
            }
            update(() {
              running = false;
              finished = true;
            });
            client.message = failed.isEmpty
                ? '$group 5 颗舵机已设为零位'
                : '$group：${failed.join('、')} 号舵机设零位失败';
            client.changed();
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              0,
              20,
              20 + MediaQuery.paddingOf(context).bottom,
            ),
            child: SingleChildScrollView(
              child: Column(
                key: const Key('group-sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '把$group 5 颗舵机一起设为零位',
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '请让 MicroDuck 仰躺、头下垫一本约 2 cm 厚的书，把$group的 5 个关节都摆成下图的零位姿态（粉色为这一组的舵机）。'
                    '每个关节的当前位置会记为 0°，限位按官方模型。',
                    style: const TextStyle(fontSize: 12, color: muted, height: 1.4),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    height: 190,
                    decoration: BoxDecoration(
                      color: surface,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: RobotModel(
                      key: const Key('group-model'),
                      pose: RobotPose.zero,
                      lying: true,
                      initialYaw: -math.pi / 2,
                      // 腿部两组从斜上方俯视：侧视时远侧那条腿会被近侧挡住
                      initialElevation: jointGroup == 1 ? .18 : .75,
                      highlightGroup: [for (final id in ids) servoJointNames[id]!],
                    ),
                  ),
                  const SizedBox(height: 8),
                  for (final id in ids)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        key: Key('group-row-$id'),
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 96,
                            child: Text(
                              '$id ${jointNames[id]}',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              status[id] ??
                                  problems[id] ??
                                  '读数 ${number(_servoRow(id)?['position_raw'], 0)} · '
                                      '限位 ${_jointRangeDeg[id]!.$1.round()}°~${_jointRangeDeg[id]!.$2.round()}°'
                                      '${id == 34 ? '（估计值）' : ''} · 检查通过',
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.35,
                                color: failed.contains(id) ||
                                        (status[id] == null && problems[id] != null)
                                    ? const Color(0xffc8452e)
                                    : (status[id] == '已设为零位'
                                          ? const Color(0xff3d6327)
                                          : muted),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 6),
                  if (!finished)
                    CheckboxListTile(
                      key: const Key('group-confirm'),
                      value: confirmed,
                      onChanged: running || blocked
                          ? null
                          : (v) => update(() => confirmed = v ?? false),
                      controlAffinity: ListTileControlAffinity.leading,
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Text(
                        '$group 5 个关节都已按上图摆好',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (!finished)
                        TextButton(
                          onPressed: running ? null : () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SizedBox(
                          height: 48,
                          child: FilledButton(
                            key: const Key('group-run'),
                            style: FilledButton.styleFrom(
                              backgroundColor: charcoal,
                              foregroundColor: bone,
                            ),
                            onPressed: finished
                                ? () => Navigator.pop(context)
                                : (confirmed &&
                                          !blocked &&
                                          !running &&
                                          client.mode == 'commissioning'
                                      ? run
                                      : null),
                            child: Text(
                              finished
                                  ? (failed.isEmpty
                                        ? '完成'
                                        : '完成（${failed.length} 颗失败，可单独重试）')
                                  : (running
                                        ? '正在设置…'
                                        : (blocked ? '先处理标红的舵机' : '5 颗一起设为零位')),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> calibration() async {
    final range = _jointRangeDeg[joint]!;
    final angle = TextEditingController(text: '0'),
        low = TextEditingController(text: range.$1.round().toString()),
        high = TextEditingController(text: range.$2.round().toString());
    int direction = 1;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: stageLight,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20,
            24 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '把 $joint · ${jointNames[joint]} 设为零位',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '请确认这个关节已经摆到和 3D 模型一致的零位姿态。当前位置会记为下面的“当前角度”。',
                  style: TextStyle(fontSize: 12, color: muted),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: angle,
                  keyboardType: const TextInputType.numberWithOptions(
                    signed: true,
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '当前角度 / °（零位姿态为 0）',
                  ),
                ),
                DropdownButton<int>(
                  value: direction,
                  isExpanded: true,
                  items: const [
                    DropdownMenuItem(value: 1, child: Text('方向 +1（默认）')),
                    DropdownMenuItem(
                      value: -1,
                      child: Text('方向 −1（舵机读数增大时关节反向转）'),
                    ),
                  ],
                  onChanged: (v) => update(() => direction = v!),
                ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: low,
                        keyboardType: const TextInputType.numberWithOptions(
                          signed: true,
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: '机械限位 最小 / °',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: high,
                        keyboardType: const TextInputType.numberWithOptions(
                          signed: true,
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: '机械限位 最大 / °',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  joint == 34
                      ? '嘴部不在官方模型里，限位是估计值，请按实测修改。'
                      : '限位按官方模型预填（${range.$1.round()}°~${range.$2.round()}°），实测不同请修改。',
                  style: const TextStyle(fontSize: 11, color: muted),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 50,
                  child: button(
                    '设为零位',
                    client.mode == 'commissioning' &&
                            client.fresh &&
                            !client.busy
                        ? () {
                            final a = double.tryParse(angle.text),
                                l = double.tryParse(low.text),
                                h = double.tryParse(high.text);
                            if (a == null ||
                                l == null ||
                                h == null ||
                                !a.isFinite ||
                                !l.isFinite ||
                                !h.isFinite ||
                                l >= h ||
                                a < l ||
                                a > h) {
                              client.report('请核对角度和机械限位：最小 < 最大，且当前角度在两者之间');
                              return;
                            }
                            final problem = _zeroProblem(joint, a, l, h, direction);
                            if (problem != null) {
                              client.report(problem);
                              return;
                            }
                            Navigator.pop(context);
                            client.action('capture', {
                              'id': joint,
                              'angle_deg': a,
                              'min_deg': l,
                              'max_deg': h,
                              'direction': direction,
                            }, true);
                          }
                        : null,
                    bg: charcoal,
                    fg: bone,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 350));
    angle.dispose();
    low.dispose();
    high.dispose();
  }

  /// 机器人实时关节角（弧度，MJCF 约定）。没有新鲜反馈时返回 null，模型退回参考姿态。
  /// 运动模式：robot.state 的 joints（按固件 JOINT_NAMES 顺序）；
  /// 标定模式：总线快照里每个舵机的 position_rad（只有已标定的舵机才有值）。
  Map<String, double>? _liveJointAngles() {
    if (!client.fresh) return null;
    final out = <String, double>{};
    if (client.mode == 'commissioning') {
      final rows = (client.bus['last_sample']?['servos'] as List?) ?? const [];
      for (final row in rows) {
        if (row is! Map || row['feedback_fresh'] == false) continue;
        final name = servoJointNames[row['id']];
        final rad = row['position_rad'];
        if (name != null && name != 'mouth' && rad is num && rad.isFinite) {
          out[name] = rad.toDouble();
        }
      }
    } else {
      final joints = client.robotState?['joints'];
      if (joints is! List || joints.length != robotJointNames.length) return null;
      for (int i = 0; i < joints.length; i++) {
        final v = joints[i];
        if (robotJointNames[i] != 'mouth' && v is num && v.isFinite) {
          out[robotJointNames[i]] = v.toDouble();
        }
      }
    }
    return out.isEmpty ? null : out;
  }

  /// 机身真实俯仰 / 横滚（弧度）：只认 IMU 四元数，且要求反馈新鲜；否则 (0, 0)。
  (double, double) _imuTilt() {
    if (!client.fresh) return (0.0, 0.0);
    final dynamic imu = client.mode == 'commissioning'
        ? (client.bus['last_sample']?['imu'])
        : (client.robotState?['imu']);
    final quat = imu is Map ? (imu['quat'] ?? imu['quaternion_wxyz']) : null;
    if (quat is! List || quat.length < 4) return (0.0, 0.0);
    return _extractPitchRoll(quat, null);
  }

  // 从四元数或角速度提取俯仰/横滚偏移（用于水平仪气泡绘制）
  (double, double) _extractPitchRoll(dynamic quat, dynamic gyro) {
    if (quat is List && quat.length >= 4) {
      final w = (quat[0] as num?)?.toDouble() ?? 1.0,
          x = (quat[1] as num?)?.toDouble() ?? 0.0,
          y = (quat[2] as num?)?.toDouble() ?? 0.0,
          z = (quat[3] as num?)?.toDouble() ?? 0.0;
      final roll = math.atan2(2 * (w * x + y * z), 1 - 2 * (x * x + y * y));
      final sinp = (2 * (w * y - z * x)).clamp(-1.0, 1.0);
      final pitch = math.asin(sinp);
      return (pitch, roll);
    }
    if (gyro is List && gyro.length >= 2) {
      return (
        ((gyro[0] as num?)?.toDouble() ?? 0.0) * 0.5,
        ((gyro[1] as num?)?.toDouble() ?? 0.0) * 0.5,
      );
    }
    return (0.0, 0.0);
  }
}

// 水平仪气泡与十字刻度绘制器
class _LevelBubblePainter extends CustomPainter {
  final double pitch, roll;
  final bool valid;
  _LevelBubblePainter({
    required this.pitch,
    required this.roll,
    required this.valid,
  });
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 2;
    final ringPaint = Paint()
      ..color = Colors.black26
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    canvas.drawCircle(center, radius, ringPaint);
    canvas.drawCircle(center, radius * 0.45, ringPaint);
    canvas.drawLine(
      Offset(center.dx - radius, center.dy),
      Offset(center.dx + radius, center.dy),
      ringPaint,
    );
    canvas.drawLine(
      Offset(center.dx, center.dy - radius),
      Offset(center.dx, center.dy + radius),
      ringPaint,
    );
    final dx = (roll / 0.6).clamp(-1.0, 1.0) * (radius * 0.65);
    final dy = (pitch / 0.6).clamp(-1.0, 1.0) * (radius * 0.65);
    canvas.drawCircle(
      center + Offset(dx, dy),
      radius * 0.22,
      Paint()..color = valid ? accentOrange : muted,
    );
  }

  @override
  bool shouldRepaint(_LevelBubblePainter old) =>
      old.pitch != pitch || old.roll != roll || old.valid != valid;
}

// ToF 8×8 热力缩略图绘制器
class _MiniTofPainter extends CustomPainter {
  final List<dynamic> distances;
  final bool live;
  _MiniTofPainter(this.distances, this.live);
  @override
  void paint(Canvas canvas, Size size) {
    final cellW = size.width / 8, cellH = size.height / 8;
    for (int r = 0; r < 8; r++) {
      for (int c = 0; c < 8; c++) {
        final i = r * 8 + c;
        final val = i < distances.length ? distances[i] : null;
        final ok = live && val is num && val > 0;
        final t = ok ? (val / 2000).clamp(0.0, 1.0) : 1.0;
        final color = ok
            ? Color.lerp(accentOrange, const Color(0xffdcd6c8), t)!
            : const Color(0xffe2ddd2);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              c * cellW + 0.6,
              r * cellH + 0.6,
              cellW - 1.2,
              cellH - 1.2,
            ),
            const Radius.circular(1.5),
          ),
          Paint()..color = color,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_MiniTofPainter old) =>
      old.distances != distances || old.live != live;
}

// 摄像头取景框与准星视觉绘制器
class _CameraReticlePainter extends CustomPainter {
  final bool detailed;
  final Color? inkColor;
  _CameraReticlePainter({this.detailed = false, this.inkColor});
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final p = Paint()
      ..color = inkColor ?? Colors.white24
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawCircle(center, detailed ? 28 : 12, p);
    canvas.drawLine(
      Offset(center.dx - (detailed ? 42 : 18), center.dy),
      Offset(center.dx + (detailed ? 42 : 18), center.dy),
      p,
    );
    canvas.drawLine(
      Offset(center.dx, center.dy - (detailed ? 42 : 18)),
      Offset(center.dx, center.dy + (detailed ? 42 : 18)),
      p,
    );
  }

  @override
  bool shouldRepaint(_CameraReticlePainter old) =>
      old.detailed != detailed || old.inkColor != inkColor;
}

// 双摇杆盘面十字刻度线与内环绘制器
// 双摇杆盘面十字刻度线、内环与推杆牵引弹力线绘制器
class _JoystickGridPainter extends CustomPainter {
  final Offset? activeOffset;
  _JoystickGridPainter({this.activeOffset});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2;

    // 外环与中环发光工程刻度
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: .14)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    canvas.drawCircle(center, r * 0.72, gridPaint);
    canvas.drawCircle(
      center,
      r * 0.38,
      Paint()
        ..color = Colors.white.withValues(alpha: .06)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8,
    );

    // 四向延长准星线
    canvas.drawLine(
      Offset(center.dx - r * 0.88, center.dy),
      Offset(center.dx + r * 0.88, center.dy),
      gridPaint,
    );
    canvas.drawLine(
      Offset(center.dx, center.dy - r * 0.88),
      Offset(center.dx, center.dy + r * 0.88),
      gridPaint,
    );

    // 动态弹性推杆牵引线（当手指推拉摇杆时，从中心拉出亮橙色弹性线）
    if (activeOffset != null) {
      final target = center + activeOffset!;
      canvas.drawLine(
        center,
        target,
        Paint()
          ..color = accentOrange.withValues(alpha: .75)
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawCircle(
        center,
        3.0,
        Paint()..color = accentOrange,
      );
    }
  }

  @override
  bool shouldRepaint(_JoystickGridPainter old) =>
      old.activeOffset != activeOffset;
}

/// 运动状态：卸力 → Home 保持 → 行走中（unknown = 机器人还没上报状态）
enum _RunStage { relaxed, home, running, unknown }

/// 从左到右填充的播放进度底色。
class _ProgressFillPainter extends CustomPainter {
  final double value;
  final Color color;
  _ProgressFillPainter(this.value, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    if (value <= 0) return;
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width * value.clamp(0.0, 1.0), size.height),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_ProgressFillPainter old) =>
      old.value != value || old.color != color;
}

/// 机器鸭头顶的漫画风“断开链接”情绪气泡（带轻柔上下浮动动画）。
class _ComicDisconnectBubble extends StatefulWidget {
  const _ComicDisconnectBubble({super.key});

  @override
  State<_ComicDisconnectBubble> createState() => _ComicDisconnectBubbleState();
}

class _ComicDisconnectBubbleState extends State<_ComicDisconnectBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _ctrl,
    builder: (context, child) {
      final t = Curves.easeInOut.transform(_ctrl.value);
      final dy = (t - 0.5) * 6.0;
      final angle = (t - 0.5) * 0.045;
      return Transform.translate(
        offset: Offset(0, dy),
        child: Transform.rotate(angle: angle, child: child),
      );
    },
    child: CustomPaint(
      size: const Size(72, 56),
      painter: _ComicDisconnectPainter(),
    ),
  );
}

/// 绘制漫画风气泡、指向脑袋的思考小圆泡、双色断开链条与闪电火花。
class _ComicDisconnectPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final bubbleRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(11, 7, 52, 33),
      const Radius.circular(14),
    );
    const inkColor = Color(0xff1e2022);
    const blueLink = Color(0xff2f6fed);
    const redLink = Color(0xffe84a27);
    const sparkYellow = Color(0xffffd43b);

    // 1. 漫画风格硬朗投影
    final shadowPaint = Paint()..color = inkColor.withValues(alpha: 0.85);
    canvas.drawRRect(bubbleRect.shift(const Offset(2.5, 2.5)), shadowPaint);
    canvas.drawCircle(const Offset(15.5, 44.5), 4.2, shadowPaint);
    canvas.drawCircle(const Offset(8.5, 51.0), 2.5, shadowPaint);

    // 2. 白色气泡主体 + 黑色漫画描边
    final fillPaint = Paint()..color = Colors.white;
    final strokePaint = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeJoin = StrokeJoin.round;

    canvas.drawRRect(bubbleRect, fillPaint);
    canvas.drawRRect(bubbleRect, strokePaint);

    // 指向机器鸭头顶的漫画思考小圆泡
    canvas.drawCircle(const Offset(14, 43), 4.2, fillPaint);
    canvas.drawCircle(const Offset(14, 43), 4.2, strokePaint);
    canvas.drawCircle(const Offset(7, 49.5), 2.5, fillPaint);
    canvas.drawCircle(const Offset(7, 49.5), 2.5, strokePaint);

    // 3. 气泡内部：双色错位断开的链环
    // 左半截蓝色链环
    canvas.save();
    canvas.translate(28, 22);
    canvas.rotate(-0.42);
    final leftChain = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset.zero, width: 13, height: 8.5),
      const Radius.circular(4.2),
    );
    canvas.drawRRect(
      leftChain,
      Paint()
        ..color = blueLink
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.8,
    );
    canvas.restore();

    // 右半截橙红色链环（向右下错开，体现断开）
    canvas.save();
    canvas.translate(46, 26);
    canvas.rotate(-0.42);
    final rightChain = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset.zero, width: 13, height: 8.5),
      const Radius.circular(4.2),
    );
    canvas.drawRRect(
      rightChain,
      Paint()
        ..color = redLink
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.8,
    );
    canvas.restore();

    // 4. 断口处的亮黄色漫画小闪电
    final bolt = Path()
      ..moveTo(39.0, 14.5)
      ..lineTo(35.0, 22.5)
      ..lineTo(38.5, 22.5)
      ..lineTo(35.8, 31.0)
      ..lineTo(41.2, 21.5)
      ..lineTo(37.6, 21.5)
      ..close();
    canvas.drawPath(bolt, Paint()..color = sparkYellow);
    canvas.drawPath(
      bolt,
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..strokeJoin = StrokeJoin.round,
    );

    // 5. 气泡右上角漫画放射状惊叹短线
    final rayPaint = Paint()
      ..color = redLink
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(61, 5), const Offset(65, 1.5), rayPaint);
    canvas.drawLine(const Offset(65, 10), const Offset(70, 8.5), rayPaint);
    canvas.drawLine(const Offset(55, 4), const Offset(56, 0.8), rayPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
