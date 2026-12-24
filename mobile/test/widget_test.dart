import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:microduck_app/main.dart';
import 'package:microduck_app/robot_client.dart';
import 'package:microduck_app/robot_model.dart';

import 'fake_lan.dart';

Future<RobotClient> _pumpDemo(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = RobotClient()..startDemo();
  await tester.pumpWidget(MaterialApp(home: ControlScreen(client: client)));
  await tester.pump(const Duration(milliseconds: 100));
  return client;
}

Future<void> _dispose(WidgetTester tester, RobotClient client) async {
  await tester.pumpWidget(const SizedBox());
  client.dispose();
}

Map<String, dynamic> _demoState(RobotClient client) =>
    (client.snapshot['channels'] as Map)['state']['data']
        as Map<String, dynamic>;

int _servoPos(RobotClient client, int id) {
  final servos = (client.bus['last_sample'] as Map)['servos'] as List;
  return servos.firstWhere((e) => e['id'] == id)['position_raw'] as int;
}

Future<void> _enterCalibration(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('open-calibration')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('confirm-ok')));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('App opens directly to connection without a hard-coded IP', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MicroDuckApp());

    expect(find.byKey(const Key('debug-connect-section')), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byKey(const Key('direct-host'))).controller!.text,
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('V360 camera and behavior controls fit the compact screen', (tester) async {
    final client = await _pumpDemo(tester, const Size(360, 640));
    client.rtc = FakeLan()..api = 67;
    client.firmwareApi = 67;
    client.changed();
    await tester.pump();
    expect(find.byKey(const Key('free-explore')), findsOneWidget);
    expect(find.byKey(const Key('laser-track')), findsOneWidget);
    expect(find.byKey(const Key('stop-behavior')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('chip-摄像头')));
    await tester.tap(find.byKey(const Key('chip-摄像头')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fullscreen-cam')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _dispose(tester, client);
  });

  testWidgets('Actions come from the robot, imported ONNX included, and can be reordered', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    // 模拟主控上新导入了一个 .onnx 动作
    client.skills = [
      ...demoSkills,
      const RobotSkill('moonwalk', path: '/home/pi/policies/moonwalk.onnx', duration: 3.5),
    ];
    client.changed();
    await tester.pump();
    expect(find.byKey(const Key('action-moonwalk')), findsOneWidget);

    await tester.tap(find.byKey(const Key('chip-动作')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('deck-action-moonwalk')), findsOneWidget);
    expect(find.textContaining('moonwalk.onnx'), findsOneWidget);

    // 长按进入排序模式，拖动后顺序保存到本机
    await tester.longPress(find.byKey(const Key('deck-action-roulade')));
    await tester.pump(const Duration(milliseconds: 300)); // 抖动是循环动画，不能 pumpAndSettle
    expect(find.byKey(const Key('action-reorder-list')), findsOneWidget);
    // 两列卡片：把 moonwalk 拖到“翻跟头”上，就占到它的位置
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const Key('reorder-moonwalk'))),
    );
    await tester.pump(const Duration(milliseconds: 50));
    final target = tester.getCenter(find.byKey(const Key('reorder-roulade')));
    final start = tester.getCenter(find.byKey(const Key('reorder-moonwalk')));
    for (int i = 1; i <= 10; i++) {
      await gesture.moveTo(Offset.lerp(start, target, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList('action_order');
    expect(saved, isNotNull);
    expect(saved!.first, 'moonwalk');
    await tester.tap(find.byKey(const Key('reorder-done')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('action-reorder-list')), findsNothing);
    await _dispose(tester, client);
  });

  testWidgets('Head range lives in head mode; ⋯ is a popup with confirmation', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(find.byKey(const Key('head-range')), findsNothing);
    await tester.tap(find.byKey(const Key('stick-mode-head')));
    await tester.pump();
    expect(find.byKey(const Key('head-range')), findsOneWidget);
    await tester.tap(find.byKey(const Key('head-range-大')));
    await tester.pump();
    expect(client.headLimitRad, 2.5);

    await tester.tap(find.byKey(const Key('deck-more-btn')));
    await tester.pumpAndSettle();
    expect(find.text('头部摇杆幅度 ±1.0 rad'), findsNothing);
    await tester.tap(find.text('重启舵机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('瘫软倒下'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(find.text('雷达'), findsOneWidget);
    expect(find.text('ToF'), findsNothing);
    await _dispose(tester, client);
  });

  testWidgets('Short quack shows a playback sweep', (tester) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    await tester.tap(find.byKey(const Key('quack-short')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.descendant(
        of: find.byKey(const Key('quack-short')),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );
    await tester.pump(const Duration(milliseconds: 800));
    await _dispose(tester, client);
  });

  for (final size in [
    const Size(375, 667),
    const Size(390, 844),
    const Size(360, 640),
  ]) {
    testWidgets('Essential controls fit ${size.width}x${size.height}', (
      tester,
    ) async {
      final client = await _pumpDemo(tester, size);
      final policy = tester.getRect(find.byKey(const Key('policy-toggle'))),
          back = tester.getRect(find.byKey(const Key('后退'))),
          relax = tester.getRect(find.byKey(const Key('relax-button')));
      expect(policy.top, greaterThan(0));
      expect(back.bottom, lessThan(size.height - 40));
      expect(relax.bottom, lessThanOrEqualTo(size.height));
      // 上拉面板、回中、勾选框都已移除
      expect(find.byKey(const Key('stage-handle')), findsNothing);
      expect(find.byKey(const Key('center-sticks')), findsNothing);
      expect(find.byType(Checkbox), findsNothing);
      expect(tester.takeException(), isNull);
      await _dispose(tester, client);
    });
  }

  testWidgets('Relax asks for confirmation every time and cancel does nothing', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(_demoState(client)['safety']['limp'], false);

    await tester.tap(find.byKey(const Key('relax-button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('全身瘫软倒下'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(_demoState(client)['safety']['limp'], false);

    await tester.tap(find.byKey(const Key('relax-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await tester.pumpAndSettle();
    expect(_demoState(client)['safety']['limp'], true);
    expect(_demoState(client)['policy'], 'held');
    await _dispose(tester, client);
  });

  testWidgets('Center button follows the official Start: relaxed → Home → walking', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(find.byKey(const Key('deck-home-btn')), findsNothing);
    // 主页模型跟随 robot.state 的关节角
    final main = tester.widget<RobotModel>(find.byType(RobotModel).first);
    expect(main.jointAngles?['left_knee'], closeTo(1.0472, 1e-9));
    expect(client.policyRunning, true);
    expect(find.text('停止行走'), findsOneWidget);

    // 行走中 → 停止行走：回到 Home 保持，不弹窗
    await tester.tap(find.byKey(const Key('policy-toggle')));
    await tester.pumpAndSettle();
    expect(client.policyRunning, false);
    expect(_demoState(client)['safety']['limp'], false);
    expect(find.text('开始行走'), findsOneWidget);

    // 卸力后：中间按钮变成“站起”，要确认；取消则不发
    await tester.tap(find.byKey(const Key('relax-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await tester.pumpAndSettle();
    expect(find.text('站起'), findsOneWidget);
    await tester.tap(find.byKey(const Key('policy-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('站起来（Home）'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(_demoState(client)['safety']['limp'], true);

    // 确认站起 → Home 保持；再按 → 开始行走
    await tester.tap(find.byKey(const Key('policy-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await tester.pumpAndSettle();
    expect(_demoState(client)['safety']['limp'], false);
    expect(client.policyRunning, false);
    await tester.tap(find.byKey(const Key('policy-toggle')));
    await tester.pumpAndSettle();
    expect(client.policyRunning, true);
    await _dispose(tester, client);
  });

  testWidgets(
    'Calibration: confirm to enter, 15 servos, highlight selection, big zero button, confirm to exit',
    (tester) async {
      final client = await _pumpDemo(tester, const Size(390, 844));

      // 入口叫“标定”；取消则不切模式、不进页面
      await tester.tap(find.byKey(const Key('open-calibration')));
      await tester.pumpAndSettle();
      expect(find.textContaining('机器人会直接全身瘫软倒下'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm-cancel')));
      await tester.pumpAndSettle();
      expect(client.mode, 'motion');
      expect(find.byKey(const Key('calibration-model')), findsNothing);

      await _enterCalibration(tester);
      expect(client.mode, 'commissioning');
      expect(find.byKey(const Key('calibration-model')), findsOneWidget);
      // 标定页里不再有模式切换开关
      expect(find.byKey(const Key('debug-mode-toggle')), findsNothing);

      // 右腿 / 头部 / 左腿 三个标签，每次显示该组 5 颗舵机；默认右腿
      for (final id in [10, 11, 12, 13, 14]) {
        expect(find.byKey(Key('servo-$id')), findsOneWidget);
      }
      expect(find.byKey(const Key('servo-20')), findsNothing);
      await tester.tap(find.text('头部'));
      await tester.pumpAndSettle();
      for (final id in [30, 31, 32, 33, 34]) {
        expect(find.byKey(Key('servo-$id')), findsOneWidget);
      }
      await tester.tap(find.text('右腿'));
      await tester.pumpAndSettle();
      RobotModel model() =>
          tester.widget<RobotModel>(find.byKey(const Key('calibration-model')));
      // 默认显示实体；点了舵机才变半透明并高亮
      expect(model().pose, RobotPose.zero);
      expect(model().highlightJoint, isNull);
      await tester.tap(find.byKey(const Key('servo-10')));
      await tester.pump();
      expect(model().highlightJoint, 'right_hip_yaw');

      // 选中 23 左膝：3D 高亮跟随
      await tester.tap(find.text('左腿'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('servo-23')));
      await tester.pump();
      expect(model().highlightJoint, 'left_knee');

      // 3D 区要大，零位按钮要大
      final modelRect = tester.getRect(find.byKey(const Key('calibration-model')));
      expect(modelRect.height, greaterThan(250));
      final zero = tester.getRect(find.byKey(const Key('zero-pose-calibrate')));
      expect(zero.height, greaterThanOrEqualTo(48));
      expect(zero.width, greaterThan(300));

      // ±5° 步进作用在选中的舵机上
      await tester.tap(find.byKey(const Key('step-plus-57')));
      await tester.pump();
      expect(_servoPos(client, 23), 2105);
      // 3D 模型实时同步：标定模式下取总线快照的 position_rad
      expect(model().lying, true);
      expect(model().jointAngles?['left_knee'], closeTo(57 * 2 * 3.14159265 / 4096, 1e-6));
      // 切到“零位参考”后不再跟随
      await tester.tap(find.text('零位参考'));
      await tester.pump();
      expect(model().jointAngles, isNull);
      await tester.tap(find.text('实时'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('step-minus-57')));
      await tester.pump();
      expect(_servoPos(client, 23), 2048);

      // 零位弹窗按官方模型预填该关节限位
      await tester.tap(find.byKey(const Key('servo-21'))); // 仍在左腿标签
      await tester.pump();
      await tester.tap(find.byKey(const Key('zero-pose-calibrate')));
      await tester.pumpAndSettle();
      final hint = find.textContaining('限位按官方模型预填（-22°~22°）');
      expect(hint, findsOneWidget);
      Navigator.of(tester.element(hint)).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 整组设为零位：左腿 5 颗；不勾选确认不能执行，逐颗显示结果
      await tester.tap(find.byKey(const Key('zero-group')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-model')), findsOneWidget);
      for (final id in [20, 21, 22, 23, 24]) {
        expect(find.byKey(Key('group-row-$id')), findsOneWidget);
      }
      expect(
        tester.widget<FilledButton>(find.byKey(const Key('group-run'))).onPressed,
        isNull,
      );
      await tester.tap(find.byKey(const Key('group-confirm')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('group-run')));
      await tester.pumpAndSettle();
      expect(find.text('已设为零位'), findsNWidgets(5));
      await tester.tap(find.byKey(const Key('group-run'))); // “完成”关闭
      await tester.pumpAndSettle();
      expect(client.message, contains('左腿 5 颗舵机已设为零位'));

      // 行程检查：读数偏到会超出 0–4095 的舵机被点名拦下
      final servos = (client.bus['last_sample'] as Map)['servos'] as List;
      servos.firstWhere((e) => e['id'] == 22)['position_raw'] = 100;
      client.changed();
      await tester.pump();
      await tester.tap(find.byKey(const Key('zero-group')));
      await tester.pumpAndSettle();
      expect(find.textContaining('22 号舵机当前读数 100'), findsOneWidget);
      expect(find.text('先处理标红的舵机'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      servos.firstWhere((e) => e['id'] == 22)['position_raw'] = 2048;

      // 完成标定：确认后切回运动模式并回到主页
      await tester.tap(find.byKey(const Key('calibration-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-ok')));
      await tester.pumpAndSettle();
      expect(client.mode, 'motion');
      expect(find.byKey(const Key('calibration-model')), findsNothing);
      await _dispose(tester, client);
    },
  );

  testWidgets('Fake features are gone; real skills still use two-step trigger', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(find.byKey(const Key('import-onnx')), findsNothing);
    expect(find.byKey(const Key('action-walk')), findsNothing);
    expect(find.byKey(const Key('chip-摄像头')), findsNothing);

    await tester.tap(find.byKey(const Key('chip-动作')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('deck-action-sit_toggle')), findsOneWidget);
    expect(find.byKey(const Key('deck-action-wave')), findsNothing);
    expect(find.byKey(const Key('deck-action-dance')), findsNothing);
    expect(find.byKey(const Key('deck-import-onnx')), findsNothing);

    await tester.tap(find.byKey(const Key('deck-action-sit_toggle')));
    await tester.pump();
    expect(find.byKey(const Key('play-icon-sit_toggle')), findsOneWidget);
    await tester.tap(find.byKey(const Key('deck-action-sit_toggle')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(client.message, contains('坐下/起立'));
    await tester.pump(const Duration(milliseconds: 900));

    await tester.tap(find.byKey(const Key('close-right-deck')));
    await tester.pumpAndSettle();
    await _dispose(tester, client);
  });

  testWidgets('Walk / roller toggle asks about the roller shoes', (tester) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(client.driveSubMode, 'walk');
    // 点已选中的“行走”不弹窗
    await tester.tap(find.byKey(const Key('drive-walk')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('confirm-ok')), findsNothing);

    await tester.tap(find.byKey(const Key('drive-roller')));
    await tester.pumpAndSettle();
    expect(find.textContaining('换好轮滑鞋'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(client.driveSubMode, 'walk');

    await tester.tap(find.byKey(const Key('drive-roller')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await tester.pumpAndSettle();
    expect(client.driveSubMode, 'roller');

    await tester.tap(find.byKey(const Key('drive-walk')));
    await tester.pumpAndSettle();
    expect(find.textContaining('拆掉轮滑鞋'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await tester.pumpAndSettle();
    expect(client.driveSubMode, 'walk');
    await _dispose(tester, client);
  });

  testWidgets('Sticks, stick modes and quack sounds', (tester) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(find.byKey(const Key('left-joystick')), findsOneWidget);
    expect(find.byKey(const Key('right-joystick')), findsOneWidget);

    await tester.tap(find.byKey(const Key('stick-mode-head')));
    await tester.pump();
    expect(client.stickMode, 'head');
    expect(find.text('抬头'), findsOneWidget);
    await tester.tap(find.byKey(const Key('stick-mode-pose')));
    await tester.pump();
    expect(find.text('下蹲'), findsOneWidget);
    await tester.tap(find.byKey(const Key('stick-mode-drive')));
    await tester.pump();

    await tester.tap(find.byKey(const Key('quack-short')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(client.message, contains('短叫声'));

    // 长叫：按住期间持续，松手结束
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const Key('quack-long'))),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(client.longQuacking, true);
    await gesture.up();
    await tester.pump();
    expect(client.longQuacking, false);
    await _dispose(tester, client);
  });

  testWidgets('Main stage shows a banner when the robot is in calibration mode', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    client.bus['mode'] = 'commissioning';
    client.changed();
    await tester.pump();
    expect(find.byKey(const Key('calibration-banner')), findsOneWidget);
    expect(client.canDrive, false);
    await _dispose(tester, client);
  });

  testWidgets('Battery and main-controller temperature come from robot.health', (
    tester,
  ) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    expect(find.byKey(const Key('battery-badge')), findsOneWidget);
    expect(find.text('82%'), findsOneWidget);
    expect(find.text('主控温度'), findsOneWidget);
    expect(find.text('47.5°C'), findsOneWidget);
    expect(find.text('15 轴'), findsNothing);
    // 没读到时显示“—”，不能当成 0%
    ((client.snapshot['channels'] as Map)['health'] as Map)['age_ms'] = 9000;
    client.changed();
    await tester.pump();
    expect(find.text('82%'), findsNothing);
    expect(find.text('0%'), findsNothing);
    await _dispose(tester, client);
  });

  testWidgets('Model eases toward pushed joint angles', (tester) async {
    final client = await _pumpDemo(tester, const Size(390, 844));
    final model = tester.widget<RobotModel>(find.byType(RobotModel).first);
    expect(model.liveJoints, same(client.pushedJoints));
    client.pushedJoints.value = {'left_knee': .5};
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    await _dispose(tester, client);
  });

  test('Every servo id maps to a model joint', () {
    expect(servoJointNames.keys.toSet(), jointNames.keys.toSet());
  });

  test('Stop is sent even while another operation is busy', () async {
    final client = RobotClient()..startDemo();
    client.busy = true;
    client.stopNow();
    await Future<void>.delayed(Duration.zero);
    expect(client.message, '已停止移动');
    client.dispose();
  });

  test('Release invalidates a held gesture and stale feedback blocks driving', () {
    final client = RobotClient()..startDemo();
    client.hold(.08, 0);
    expect(client.holding, true);
    client.release();
    expect(client.holding, false);
    client.received = DateTime.now().subtract(const Duration(seconds: 2));
    expect(client.canDrive, false);
    client.dispose();
  });

  testWidgets('Connection page uses colorful robot model and comic disconnect bubble', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final client = RobotClient();
    await tester.pumpWidget(MaterialApp(home: ControlScreen(client: client)));
    await tester.pump(const Duration(milliseconds: 100));

    // 验证 3D 机器鸭不再是黑白灰度模式
    final robot = tester.widget<RobotModel>(find.byType(RobotModel));
    expect(robot.darkStyle, isFalse);

    // 验证头顶存在漫画风断开链接气泡与未连接标识
    expect(find.byKey(const Key('comic-disconnect-badge')), findsOneWidget);
    expect(find.text('未连接'), findsOneWidget);
    expect(find.text('体验演示设备'), findsOneWidget);
    expect(find.text('连接设备'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await _dispose(tester, client);
  });
}
