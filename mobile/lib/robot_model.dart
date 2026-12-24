import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// 舵机 ID → 模型里的关节名（MJCF 命名，与 assets/robot_joints.json 一致）。
const servoJointNames = <int, String>{
  10: 'right_hip_yaw',
  11: 'right_hip_roll',
  12: 'right_hip_pitch',
  13: 'right_knee',
  14: 'right_ankle',
  20: 'left_hip_yaw',
  21: 'left_hip_roll',
  22: 'left_hip_pitch',
  23: 'left_knee',
  24: 'left_ankle',
  30: 'neck_pitch',
  31: 'head_pitch',
  32: 'head_yaw',
  33: 'head_roll',
  34: 'mouth',
};

/// 模型摆出的姿态：展示姿态（官网查看器的站姿）或零位姿态（全部关节角为 0，标定对照用）。
enum RobotPose { display, zero }

class RobotModel extends StatefulWidget {
  final double initialYaw;
  final double extraYaw;

  /// 整机倾斜（弧度），来自机身 IMU；没有新鲜数据时保持 0。
  final double pitchOffset;
  final double rollOffset;
  final bool darkStyle;
  final RobotPose pose;

  /// 平躺摆放（标定参考）：仰躺、头下垫一本书，默认侧视。
  final bool lying;

  /// 初始俯视角（弧度）：0 为平视，越大越从上往下看。
  final double initialElevation;

  /// 实时关节角（弧度，MJCF 约定，键为关节名）：有值的关节按它摆，其余关节按 [pose]。
  /// 来源：运动模式下 robot.state 的 joints，标定模式下总线快照每个舵机的 position_rad。
  final Map<String, double>? jointAngles;

  /// 推送来的实时关节角（优先于 [jointAngles]）。模型直接监听它，不需要整页重建；
  /// 值为 null 时退回 [jointAngles]。
  final ValueListenable<Map<String, double>?>? liveJoints;

  /// 高亮的关节名（见 [servoJointNames]）：该舵机亮粉，随它转动的部件淡粉，其余半透明。
  final String? highlightJoint;

  /// 同时高亮一组关节（例如整条左腿的 5 颗舵机），优先于 [highlightJoint]。
  final List<String>? highlightGroup;

  /// 点中模型部件时回调它所属的关节；点中舵机外壳时回调它驱动的关节。
  final ValueChanged<String>? onJointTap;

  /// 点在模型外的空白处（或点中不属于任何关节的机身）时回调。
  final VoidCallback? onBlankTap;

  const RobotModel({
    super.key,
    this.initialYaw = -.58,
    this.extraYaw = 0.0,
    this.pitchOffset = 0.0,
    this.rollOffset = 0.0,
    this.darkStyle = false,
    this.pose = RobotPose.display,
    this.lying = false,
    this.initialElevation = .2014,
    this.jointAngles,
    this.liveJoints,
    this.highlightJoint,
    this.highlightGroup,
    this.onJointTap,
    this.onBlankTap,
  });
  @override
  State<RobotModel> createState() => _RobotModelState();
}

class _RobotModelState extends State<RobotModel>
    with SingleTickerProviderStateMixin {
  static Future<_ModelData>? cached;
  _ModelData? data;
  late double yaw = widget.initialYaw;
  late double elevation = widget.initialElevation;
  _Scene? scene; // 最新的几何
  _Frame? frame; // 已光栅化的画面（可能比 scene 晚一帧）
  bool rendering = false;

  // 平滑：显示的关节角每帧向最新目标靠近（时间常数约 60 ms），30 Hz 推送也能连贯播放
  late final Ticker _ticker = createTicker(_tick);
  Map<String, double>? _shown;
  Duration _lastTick = Duration.zero;

  Map<String, double>? get _target =>
      widget.liveJoints?.value ?? widget.jointAngles;

  @override
  void initState() {
    super.initState();
    cached ??= _ModelData.load();
    cached!.then((value) {
      if (mounted) setState(() => data = value);
    });
    _shown = _target == null ? null : Map.of(_target!);
    widget.liveJoints?.addListener(_retarget);
  }

  @override
  void didUpdateWidget(RobotModel old) {
    super.didUpdateWidget(old);
    if (old.liveJoints != widget.liveJoints) {
      old.liveJoints?.removeListener(_retarget);
      widget.liveJoints?.addListener(_retarget);
    }
    _retarget();
  }

  void _retarget() {
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _tick(Duration now) {
    final dt = _lastTick == Duration.zero
        ? 1 / 60
        : (now - _lastTick).inMicroseconds / 1e6;
    _lastTick = now;
    final target = _target;
    if (target == null || _shown == null) {
      _ticker.stop();
      if (!identical(_shown, target)) {
        setState(() => _shown = target == null ? null : Map.of(target));
      }
      return;
    }
    final a = 1 - math.exp(-dt / .06);
    var largest = 0.0;
    final next = <String, double>{};
    for (final e in target.entries) {
      final current = _shown![e.key] ?? e.value;
      final value = current + (e.value - current) * a;
      largest = math.max(largest, (e.value - value).abs());
      next[e.key] = value;
    }
    if (largest < .001) {
      _ticker.stop();
      setState(() => _shown = Map.of(target));
    } else {
      setState(() => _shown = next);
    }
  }

  @override
  void dispose() {
    widget.liveJoints?.removeListener(_retarget);
    _ticker.dispose();
    frame?.image.dispose();
    super.dispose();
  }

  /// 把最新的场景光栅化成图片（带深度缓冲）。一次只渲染一张，渲染期间场景又变了，
  /// 完成后 build 会再触发下一张，拖动时不会堆积。
  void _render(_Scene target, double ratio) {
    if (rendering || frame?.scene == target) return;
    rendering = true;
    final out = _rasterize(target, ratio);
    ui.decodeImageFromPixels(
      out.rgba,
      out.width,
      out.height,
      ui.PixelFormat.rgba8888,
      (image) {
        rendering = false;
        if (!mounted) {
          image.dispose();
          return;
        }
        setState(() {
          frame?.image.dispose();
          frame = _Frame(target, image, out.ids, out.width, out.height, ratio);
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final model = data;
    final ratio = math.min(2.0, MediaQuery.devicePixelRatioOf(context));
    return Semantics(
      label: widget.onJointTap == null
          ? '机器鸭三维模型，可拖动旋转'
          : '机器鸭三维模型，可拖动旋转，点击部件选择对应舵机',
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          if (model == null || !size.isFinite || size.isEmpty) {
            return const SizedBox.expand();
          }
          final key = _SceneKey(
            size,
            yaw + widget.extraYaw,
            widget.pitchOffset,
            widget.rollOffset,
            model.anglesFor(widget.pose, _shown),
            widget.highlightGroup?.join(',') ?? widget.highlightJoint,
            widget.darkStyle,
            elevation,
            widget.lying,
          );
          // 正在光栅化时不重算几何：只按光栅化的速度追最新的姿态，拖动和实时同步都不会堆积
          if (scene == null || (scene!.key != key && !rendering)) {
            scene = _Scene.build(model, key);
          }
          _render(scene!, ratio);
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            // 像抓住模型一样转：往右拖模型向右转，往下拖从更高处俯视
            onPanUpdate: (d) => setState(() {
              yaw -= d.delta.dx * .012;
              // 平躺时不允许钻到地面以下去看
              elevation = (elevation + d.delta.dy * .01).clamp(
                widget.lying ? 0.0 : -1.2,
                1.45,
              );
            }),
            onDoubleTap: () => setState(() {
              yaw = widget.initialYaw;
              elevation = widget.initialElevation;
            }),
            onTapUp: widget.onJointTap == null && widget.onBlankTap == null
                ? null
                : (d) {
                    final joint = frame?.jointAt(d.localPosition);
                    if (joint != null) {
                      widget.onJointTap?.call(joint);
                    } else {
                      widget.onBlankTap?.call();
                    }
                  },
            child: RepaintBoundary(
              child: CustomPaint(painter: _FramePainter(frame), size: size),
            ),
          );
        },
      ),
    );
  }
}

class _Body {
  final String? joint;
  final int parent;
  final List<double> pivot, axis;
  _Body(this.joint, this.parent, this.pivot, this.axis);
}

class _ModelData {
  final Float32List base; // 每个三角形 9 个坐标（零位姿态）
  final Float32List normal; // 每个三角形 9 个顶点法线分量（零位姿态，平滑法线）
  final Uint32List rgb;
  final Uint8List part; // 所属部件序号
  final Uint8List servo; // 舵机外壳驱动的关节部件序号；0 表示不是关节舵机
  final List<_Body> bodies;
  final Map<String, double> displayPose;
  _ModelData(
    this.base,
    this.normal,
    this.rgb,
    this.part,
    this.servo,
    this.bodies,
    this.displayPose,
  );

  int get count => rgb.length;

  int bodyOf(String joint) => bodies.indexWhere((b) => b.joint == joint);

  /// 每个部件的关节角（按部件顺序）。量化到 0.002 rad，避免传感器微抖导致每帧重算整个场景。
  List<double> anglesFor(RobotPose pose, Map<String, double>? live) => [
    for (final b in bodies)
      b.joint == null
          ? 0.0
          : ((live?[b.joint] ??
                          (pose == RobotPose.display
                              ? displayPose[b.joint] ?? 0.0
                              : 0.0)) /
                      .002)
                  .roundToDouble() *
              .002,
  ];

  static Future<_ModelData> load() async {
    final bytes = await rootBundle.load('assets/robot.mesh');
    final table =
        jsonDecode(await rootBundle.loadString('assets/robot_joints.json'))
            as Map<String, dynamic>;
    final count = bytes.getUint32(0, Endian.little);
    final base = Float32List(count * 9);
    final packed = (await rootBundle.load('assets/robot.normals')).buffer
        .asInt8List();
    final normal = Float32List(count * 9);
    for (int i = 0; i < count * 9 && i < packed.length; i++) {
      normal[i] = packed[i] / 127;
    }
    final rgb = Uint32List(count), part = Uint8List(count);
    final servo = Uint8List(count);
    for (int i = 0; i < count; i++) {
      final at = 4 + i * 40;
      final word = bytes.getUint32(at, Endian.little);
      rgb[i] = word & 0xffffff;
      part[i] = (word >> 24) & 0x0f;
      servo[i] = (word >> 28) & 0x0f;
      for (int j = 0; j < 9; j++) {
        base[i * 9 + j] = bytes.getFloat32(at + 4 + j * 4, Endian.little);
      }
    }
    List<double> vec(dynamic v) =>
        (v as List).map((e) => (e as num).toDouble()).toList();
    final bodies = [
      for (final b in table['bodies'] as List)
        _Body(
          b['joint'] as String?,
          b['parent'] as int,
          vec(b['pivot']),
          vec(b['axis']),
        ),
    ];
    final pose = (table['display_pose'] as Map).map(
      (k, v) => MapEntry(k as String, (v as num).toDouble()),
    );
    return _ModelData(base, normal, rgb, part, servo, bodies, pose);
  }
}

/// 3×4 仿射变换：x' = M·x + t。
class _Affine {
  final Float64List m; // m00 m01 m02 m10 m11 m12 m20 m21 m22 tx ty tz
  _Affine(this.m);
  factory _Affine.identity() =>
      _Affine(Float64List.fromList([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]));

  /// 绕经过 [p]、方向为 [axis] 的直线旋转 [angle] 弧度（Rodrigues 公式）。
  factory _Affine.rotation(List<double> p, List<double> axis, double angle) {
    final n = math.sqrt(
      axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2],
    );
    final x = axis[0] / n, y = axis[1] / n, z = axis[2] / n;
    final c = math.cos(angle), s = math.sin(angle), k = 1 - c;
    final r = [
      c + x * x * k, x * y * k - z * s, x * z * k + y * s, //
      y * x * k + z * s, c + y * y * k, y * z * k - x * s,
      z * x * k - y * s, z * y * k + x * s, c + z * z * k,
    ];
    return _Affine(
      Float64List.fromList([
        ...r,
        p[0] - (r[0] * p[0] + r[1] * p[1] + r[2] * p[2]),
        p[1] - (r[3] * p[0] + r[4] * p[1] + r[5] * p[2]),
        p[2] - (r[6] * p[0] + r[7] * p[1] + r[8] * p[2]),
      ]),
    );
  }

  /// this ∘ b：先做 b，再做 this。
  _Affine then(_Affine b) {
    final a = m, o = Float64List(12);
    for (int r = 0; r < 3; r++) {
      for (int c = 0; c < 3; c++) {
        o[r * 3 + c] =
            a[r * 3] * b.m[c] +
            a[r * 3 + 1] * b.m[3 + c] +
            a[r * 3 + 2] * b.m[6 + c];
      }
      o[9 + r] =
          a[r * 3] * b.m[9] +
          a[r * 3 + 1] * b.m[10] +
          a[r * 3 + 2] * b.m[11] +
          a[9 + r];
    }
    return _Affine(o);
  }

  List<double> apply(List<double> p) => [
    m[0] * p[0] + m[1] * p[1] + m[2] * p[2] + m[9],
    m[3] * p[0] + m[4] * p[1] + m[5] * p[2] + m[10],
    m[6] * p[0] + m[7] * p[1] + m[8] * p[2] + m[11],
  ];
}

class _SceneKey {
  final Size size;
  final double yaw, pitch, roll;
  final List<double> angles;
  final String? highlight;
  final bool dark;
  final double elevation;
  final bool lying;
  const _SceneKey(
    this.size,
    this.yaw,
    this.pitch,
    this.roll,
    this.angles,
    this.highlight,
    this.dark,
    this.elevation,
    this.lying,
  );
  @override
  bool operator ==(Object o) =>
      o is _SceneKey &&
      o.size == size &&
      o.yaw == yaw &&
      o.pitch == pitch &&
      o.roll == roll &&
      listEquals(o.angles, angles) &&
      o.highlight == highlight &&
      o.dark == dark &&
      o.elevation == elevation &&
      o.lying == lying;
  @override
  int get hashCode => Object.hash(
    size,
    yaw,
    pitch,
    roll,
    Object.hashAll(angles),
    highlight,
    dark,
    elevation,
    lying,
  );
}

const _pink = Color(0xffff2fa8), _cyan = Color(0xff00b8b0);

/// 一次投影的结果：可见三角形的屏幕坐标、每个顶点朝向镜头的深度和颜色，交给光栅化器。
class _Scene {
  final _SceneKey key;
  final _ModelData data;
  final Int32List tri; // 可见三角形在原始数组中的序号（>= data.count 的是书本）
  final Float32List screen; // 每个可见三角形 6 个屏幕坐标（逻辑像素）
  final Float32List depth; // 每个可见三角形 3 个顶点深度（越大越近）
  final Int32List argb; // 每个可见三角形 3 个顶点颜色（alpha 相同，< 255 为半透明）
  final Offset? pivot; // 高亮关节支点的屏幕位置
  final Offset? axisEnd;
  final Rect shadow; // 落地阴影（地面高度处，宽度随模型）
  _Scene(
    this.key,
    this.data,
    this.tri,
    this.screen,
    this.depth,
    this.argb,
    this.pivot,
    this.axisEnd,
    this.shadow,
  );

  static _Scene build(_ModelData d, _SceneKey key) {
    // 正运动学：每个部件 = 父部件变换 ∘ 绕自身关节转轴旋转（转轴为零位姿态下的世界坐标）
    final transforms = <_Affine>[];
    for (int bi = 0; bi < d.bodies.length; bi++) {
      final b = d.bodies[bi];
      final local = b.joint == null
          ? _Affine.identity()
          : _Affine.rotation(b.pivot, b.axis, key.angles[bi]);
      transforms.add(b.parent < 0 ? local : transforms[b.parent].then(local));
    }
    // 整机摆放：平躺（标定参考，仰躺）或按机身 IMU 倾斜
    final _Affine base;
    if (key.lying) {
      base = _Affine.rotation(const [0, 0, 0], const [0, 1, 0], -math.pi / 2);
    } else {
      const center = [0.0, 0.0, 0.135];
      base = _Affine.rotation(
        center,
        const [0, 1, 0],
        key.pitch,
      ).then(_Affine.rotation(center, const [1, 0, 0], key.roll));
    }

    final n = d.count;
    final parts = [for (final t in transforms) base.then(t).m];
    final neck = d.bodyOf('neck_pitch');
    final isHead = [
      for (int b = 0; b < d.bodies.length; b++) _descends(d, b, neck),
    ];
    final robot = Float32List(n * 9);
    double floor = double.infinity, headMin = double.infinity;
    for (int i = 0; i < n; i++) {
      final m = parts[d.part[i]];
      final head = isHead[d.part[i]];
      for (int v = 0; v < 3; v++) {
        final o = i * 9 + v * 3;
        final x = d.base[o], y = d.base[o + 1], z = d.base[o + 2];
        final zz = m[6] * x + m[7] * y + m[8] * z + m[11];
        robot[o] = m[0] * x + m[1] * y + m[2] * z + m[9];
        robot[o + 1] = m[3] * x + m[4] * y + m[5] * z + m[10];
        robot[o + 2] = zz;
        if (head) {
          if (zz < headMin) headMin = zz;
        } else if (zz < floor) {
          floor = zz;
        }
      }
    }
    final book = key.lying && headMin - floor > .002
        ? _bookUnderHead(d, robot, isHead, floor, headMin)
        : const <(int, List<double>)>[];
    final total = n + book.length;
    final raw = Float32List(total * 9)..setRange(0, n * 9, robot);
    for (int k = 0; k < book.length; k++) {
      raw.setRange((n + k) * 9, (n + k + 1) * 9, book[k].$2);
    }

    // 以包围盒中心为画面中心
    final lo = [double.infinity, double.infinity, double.infinity];
    final hi = [-double.infinity, -double.infinity, -double.infinity];
    for (int o = 0; o < raw.length; o += 3) {
      for (int a = 0; a < 3; a++) {
        final v = raw[o + a];
        if (v < lo[a]) lo[a] = v;
        if (v > hi[a]) hi[a] = v;
      }
    }
    final cx = (lo[0] + hi[0]) / 2, cy = (lo[1] + hi[1]) / 2;
    final cz = (lo[2] + hi[2]) / 2;

    final size = key.size;
    final double scale;
    if (key.lying) {
      // 平躺：按包围球缩放，转动视角时大小不变
      double r2 = 0;
      for (int o = 0; o < raw.length; o += 3) {
        final dx = raw[o] - cx, dy = raw[o + 1] - cy, dz = raw[o + 2] - cz;
        final q = dx * dx + dy * dy + dz * dz;
        if (q > r2) r2 = q;
      }
      scale = math.min(size.width, size.height) / (2 * math.sqrt(r2)) * .98;
    } else {
      // 站立：按当前姿态的高度自适应（展示姿态高约 0.215 m）
      scale =
          math.min(
            size.height / ((hi[2] - lo[2]) * .93 + .045),
            size.width / .205,
          ) *
          .90;
    }
    final c = math.cos(key.yaw), s = math.sin(key.yaw);
    final ce = math.cos(key.elevation), se = math.sin(key.elevation);
    // 指向镜头的方向（正交投影：镜头在水平方向 (c, s)，再抬高 elevation）
    final vx = c * ce, vy = s * ce, vz = se;
    Offset project(double x, double y, double z) {
      final dx = x - cx, dy = y - cy, dz = z - cz;
      final horizontal = dy * c - dx * s, forward = dx * c + dy * s;
      return Offset(
        size.width / 2 + horizontal * scale,
        size.height * .5 - (dz * ce - forward * se) * scale,
      );
    }

    // 高亮：选中关节的部件及其所有子部件会随该舵机转动
    // 高亮的关节可以是一个，也可以是逗号分隔的一组
    final hls = {
      for (final name in key.highlight?.split(',') ?? const <String>[])
        if (d.bodyOf(name) >= 0) d.bodyOf(name),
    };
    final hl = hls.length == 1 ? hls.first : -1; // 只有单个时才画转轴标记
    final moving = [
      for (int b = 0; b < d.bodies.length; b++)
        hls.any((h) => _descends(d, b, h)),
    ];

    final tri = <int>[];
    final screen = <double>[], depth = <double>[], argb = <int>[];
    for (int i = 0; i < total; i++) {
      // 背面剔除：导出时已统一为法向朝外，背向镜头的三角形不画（省一半光栅化）
      final o9 = i * 9;
      final ax = raw[o9 + 3] - raw[o9], ay = raw[o9 + 4] - raw[o9 + 1];
      final az = raw[o9 + 5] - raw[o9 + 2];
      final bx = raw[o9 + 6] - raw[o9], by = raw[o9 + 7] - raw[o9 + 1];
      final bz = raw[o9 + 8] - raw[o9 + 2];
      final facing =
          (ay * bz - az * by) * vx +
          (az * bx - ax * bz) * vy +
          (ax * by - ay * bx) * vz;
      if (facing <= 0) continue;
      tri.add(i);
      for (int v = 0; v < 3; v++) {
        final o = o9 + v * 3;
        final p = project(raw[o], raw[o + 1], raw[o + 2]);
        screen
          ..add(p.dx)
          ..add(p.dy);
        depth.add(
          (raw[o] - cx) * vx + (raw[o + 1] - cy) * vy + (raw[o + 2] - cz) * vz,
        );
      }
      if (i >= n) {
        final color = _bookColor(book[i - n].$1, _shade(raw, o9, c, s));
        argb.addAll(List.filled(3, color.toARGB32()));
      } else {
        // 顶点光照：用平滑法线（随部件一起旋转）逐顶点算亮度，光栅化时再插值，曲面才显得光滑
        final m = parts[d.part[i]];
        for (int v = 0; v < 3; v++) {
          final o = o9 + v * 3;
          final nx0 = d.normal[o], ny0 = d.normal[o + 1], nz0 = d.normal[o + 2];
          final shade = _light(
            m[0] * nx0 + m[1] * ny0 + m[2] * nz0,
            m[3] * nx0 + m[4] * ny0 + m[5] * nz0,
            m[6] * nx0 + m[7] * ny0 + m[8] * nz0,
            c,
            s,
          );
          argb.add(_colorFor(d, i, shade, hls, moving, key.dark).toARGB32());
        }
      }
    }

    Offset? pivot, axisEnd;
    if (hl >= 0) {
      final b = d.bodies[hl];
      final frame = base.then(
        b.parent < 0 ? _Affine.identity() : transforms[b.parent],
      );
      final p = frame.apply(b.pivot);
      final e = frame.apply([
        for (int j = 0; j < 3; j++) b.pivot[j] + b.axis[j] * .022,
      ]);
      pivot = project(p[0], p[1], p[2]);
      axisEnd = project(e[0], e[1], e[2]);
    }

    // 落地阴影：画在地面（最低点）的投影高度上，宽度取模型水平投影宽度
    final ground = project(cx, cy, lo[2]).dy;
    double left = double.infinity, right = -double.infinity;
    for (int j = 0; j < screen.length; j += 2) {
      if (screen[j] < left) left = screen[j];
      if (screen[j] > right) right = screen[j];
    }
    final width = right > left ? (right - left) * .85 : size.width * .44;
    final shadow = Rect.fromCenter(
      center: Offset((left + right) / 2, ground + 4),
      width: width,
      height: 10 + 26 * se.abs(),
    );
    return _Scene(
      key,
      d,
      Int32List.fromList(tri),
      Float32List.fromList(screen),
      Float32List.fromList(depth),
      Int32List.fromList(argb),
      pivot,
      axisEnd,
      shadow,
    );
  }

  /// 平躺时垫在头下的书：只按头部贴近地面的那一小块（接触面）定大小，
  /// 并且不伸进身体下方，避免和躯干穿插。厚度 = 头部最低点到地面。
  static List<(int, List<double>)> _bookUnderHead(
    _ModelData d,
    Float32List robot,
    List<bool> isHead,
    double floor,
    double headMin,
  ) {
    double fx0 = double.infinity, fx1 = -double.infinity;
    double fy0 = double.infinity, fy1 = -double.infinity;
    final n = d.count;
    for (int i = 0; i < n; i++) {
      if (!isHead[d.part[i]]) continue;
      for (int v = 0; v < 3; v++) {
        final o = i * 9 + v * 3;
        if (robot[o + 2] > headMin + .012) continue; // 只看头部底面附近
        fx0 = math.min(fx0, robot[o]);
        fx1 = math.max(fx1, robot[o]);
        fy0 = math.min(fy0, robot[o + 1]);
        fy1 = math.max(fy1, robot[o + 1]);
      }
    }
    var x0 = fx0 - .02, x1 = fx1 + .02;
    final y0 = fy0 - .02, y1 = fy1 + .02;
    // 书的高度范围内，身体任何部分都不能落进书里：沿头→脚方向截短
    final headCenter = (fx0 + fx1) / 2;
    for (int i = 0; i < n; i++) {
      if (isHead[d.part[i]]) continue;
      for (int v = 0; v < 3; v++) {
        final o = i * 9 + v * 3;
        final x = robot[o], y = robot[o + 1], z = robot[o + 2];
        if (z > headMin || y < y0 || y > y1) continue;
        if (x > headCenter && x - .003 < x1) x1 = x - .003;
        if (x < headCenter && x + .003 > x0) x0 = x + .003;
      }
    }
    if (x1 - x0 < .02) return const [];
    return _box(x0, x1, y0, y1, floor, headMin);
  }

  static bool _descends(_ModelData d, int body, int ancestor) {
    if (ancestor < 0) return false;
    for (int a = body; a >= 0; a = d.bodies[a].parent) {
      if (a == ancestor) return true;
    }
    return false;
  }

  static const _cover = Color(0xff3f5873), _pages = Color(0xfff1ead8);

  static Color _bookColor(int rgb, double shade) {
    final c = Color(0xff000000 | rgb);
    return Color.from(
      alpha: 1,
      red: (c.r * shade).clamp(0, 1),
      green: (c.g * shade).clamp(0, 1),
      blue: (c.b * shade).clamp(0, 1),
    );
  }

  /// 轴对齐的书本长方体，绕序为法向朝外（背面剔除才正确）。上下是封面色，四周是书页色。
  static List<(int, List<double>)> _box(
    double x0,
    double x1,
    double y0,
    double y1,
    double z0,
    double z1,
  ) {
    final cover = _cover.toARGB32() & 0xffffff;
    final pages = _pages.toARGB32() & 0xffffff;
    final quads = <(int, List<List<double>>)>[
      (cover, [[x0, y0, z1], [x1, y0, z1], [x1, y1, z1], [x0, y1, z1]]),
      (cover, [[x0, y1, z0], [x1, y1, z0], [x1, y0, z0], [x0, y0, z0]]),
      (pages, [[x1, y0, z0], [x1, y1, z0], [x1, y1, z1], [x1, y0, z1]]),
      (pages, [[x0, y0, z1], [x0, y1, z1], [x0, y1, z0], [x0, y0, z0]]),
      (pages, [[x1, y1, z0], [x0, y1, z0], [x0, y1, z1], [x1, y1, z1]]),
      (pages, [[x1, y0, z1], [x0, y0, z1], [x0, y0, z0], [x1, y0, z0]]),
    ];
    return [
      for (final (color, q) in quads) ...[
        (color, [...q[0], ...q[1], ...q[2]]),
        (color, [...q[0], ...q[2], ...q[3]]),
      ],
    ];
  }

  /// 面法线的亮度（书本这种平面用）。
  static double _shade(Float32List p, int o, double c, double s) {
    final ax = p[o + 3] - p[o], ay = p[o + 4] - p[o + 1];
    final az = p[o + 5] - p[o + 2];
    final bx = p[o + 6] - p[o], by = p[o + 7] - p[o + 1];
    final bz = p[o + 8] - p[o + 2];
    return _light(ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx, c, s);
  }

  /// 复刻官网 Three.js 场景的三点柔和光照：主光（前上偏右）+ 辅光（前左）+ 顶部暖色轮廓光，
  /// 环境光比早先略亮，整体更接近官网“轻”的观感。
  static double _light(double nx, double ny, double nz, double c, double s) {
    final len = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (len > 1e-12) {
      nx /= len;
      ny /= len;
      nz /= len;
    } else {
      nx = ny = 0;
      nz = 1;
    }
    final rnx = nx * c + ny * s; // 朝向镜头方向分量
    final rny = ny * c - nx * s; // 屏幕水平方向分量
    final keyDot = (rnx * 0.58 + rny * 0.36 + nz * 0.73).abs();
    final fillDot = (rnx * 0.50 - rny * 0.60 + nz * 0.62).clamp(0.0, 1.0);
    final rimWarm = (-rnx * 0.45 + nz * 0.75).clamp(0.0, 1.0);
    return (0.70 + keyDot * 0.30 + fillDot * 0.10 + rimWarm * 0.05).clamp(
      0.66,
      1.08,
    );
  }

  static Color _colorFor(
    _ModelData d,
    int i,
    double shade,
    Set<int> hls,
    List<bool> moving,
    bool dark,
  ) {
    Color shaded(Color c, [double alpha = 1]) => Color.from(
      alpha: alpha,
      red: (c.r * shade).clamp(0, 1),
      green: (c.g * shade).clamp(0, 1),
      blue: (c.b * shade).clamp(0, 1),
    );
    final original = Color(0xff000000 | d.rgb[i]);
    if (hls.isEmpty) {
      if (!dark) return shaded(original);
      final lum = (original.r * .299 + original.g * .587 + original.b * .114)
          .clamp(.11, .92);
      return shaded(
        Color.from(alpha: 1, red: lum, green: lum, blue: lum * 1.02),
      );
    }
    final servo = d.servo[i];
    if (hls.contains(servo)) return shaded(_pink);
    if (servo != 0) return shaded(_cyan, .55);
    if (moving[d.part[i]]) {
      return shaded(Color.lerp(original, _pink, .38)!, .62);
    }
    return shaded(Color.lerp(original, const Color(0xffd9d4ca), .55)!, .22);
  }
}

class _Raster {
  final Uint8List rgba;
  final Int32List ids; // 每个像素最前面的原始三角形序号，-1 为空
  final int width, height;
  _Raster(this.rgba, this.ids, this.width, this.height);
}

/// 带深度缓冲的光栅化：逐像素比较远近，不再依赖三角形排序（排序误差就是外壳穿模的来源）。
/// 先画不透明三角形并写深度；再把半透明三角形由远到近混合在可见的不透明表面之前。
/// 半透明盖在空白处时与 [backdrop] 混合，输出像素 alpha 只有 0 或 255，避免预乘问题。
_Raster _rasterize(
  _Scene scene,
  double ratio, {
  Color backdrop = const Color(0xfff4f1ea),
}) {
  final w = math.max(1, (scene.key.size.width * ratio).ceil());
  final h = math.max(1, (scene.key.size.height * ratio).ceil());
  final rgba = Uint8List(w * h * 4);
  final zbuf = Float32List(w * h)..fillRange(0, w * h, -1e30);
  final ids = Int32List(w * h)..fillRange(0, w * h, -1);
  final count = scene.tri.length;
  final sx = scene.screen, dz = scene.depth;
  final br = (backdrop.r * 255).round(), bg = (backdrop.g * 255).round();
  final bb = (backdrop.b * 255).round();

  void raster(int t, bool opaque) {
    var x0 = sx[t * 6] * ratio, y0 = sx[t * 6 + 1] * ratio;
    var x1 = sx[t * 6 + 2] * ratio, y1 = sx[t * 6 + 3] * ratio;
    var x2 = sx[t * 6 + 4] * ratio, y2 = sx[t * 6 + 5] * ratio;
    var z0 = dz[t * 3], z1 = dz[t * 3 + 1], z2 = dz[t * 3 + 2];
    var c0 = scene.argb[t * 3], c1 = scene.argb[t * 3 + 1];
    var c2 = scene.argb[t * 3 + 2];
    var area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
    if (area == 0) return;
    if (area < 0) {
      // 统一成正向，便于用边函数判断像素在内
      final tx = x1, ty = y1, tz = z1, tc = c1;
      x1 = x2;
      y1 = y2;
      z1 = z2;
      c1 = c2;
      x2 = tx;
      y2 = ty;
      z2 = tz;
      c2 = tc;
      area = -area;
    }
    final minX = math.max(0, math.min(x0, math.min(x1, x2)).floor());
    final maxX = math.min(w - 1, math.max(x0, math.max(x1, x2)).ceil());
    final minY = math.max(0, math.min(y0, math.min(y1, y2)).floor());
    final maxY = math.min(h - 1, math.max(y0, math.max(y1, y2)).ceil());
    if (minX > maxX || minY > maxY) return;
    final inv = 1 / area;
    final a = (c0 >> 24) & 0xff;
    final af = a / 255, keep = 1 - af;
    final r0 = (c0 >> 16) & 0xff, g0 = (c0 >> 8) & 0xff, b0 = c0 & 0xff;
    final r1 = (c1 >> 16) & 0xff, g1 = (c1 >> 8) & 0xff, b1 = c1 & 0xff;
    final r2 = (c2 >> 16) & 0xff, g2 = (c2 >> 8) & 0xff, b2 = c2 & 0xff;
    final id = scene.tri[t];
    // 边函数沿 x 的增量
    final e0x = -(y2 - y1), e1x = -(y0 - y2), e2x = -(y1 - y0);
    for (int py = minY; py <= maxY; py++) {
      final cyy = py + .5, cx0 = minX + .5;
      var w0 = (x2 - x1) * (cyy - y1) - (y2 - y1) * (cx0 - x1);
      var w1 = (x0 - x2) * (cyy - y2) - (y0 - y2) * (cx0 - x2);
      var w2 = (x1 - x0) * (cyy - y0) - (y1 - y0) * (cx0 - x0);
      for (int px = minX; px <= maxX; px++, w0 += e0x, w1 += e1x, w2 += e2x) {
        if (w0 < 0 || w1 < 0 || w2 < 0) continue;
        final z = (w0 * z0 + w1 * z1 + w2 * z2) * inv;
        final i = py * w + px;
        if (z <= zbuf[i]) continue;
        final o = i * 4;
        // 逐像素插值顶点光照（Gouraud）
        final r = ((w0 * r0 + w1 * r1 + w2 * r2) * inv).round();
        final g = ((w0 * g0 + w1 * g1 + w2 * g2) * inv).round();
        final b = ((w0 * b0 + w1 * b1 + w2 * b2) * inv).round();
        if (opaque) {
          zbuf[i] = z;
          rgba[o] = r;
          rgba[o + 1] = g;
          rgba[o + 2] = b;
          rgba[o + 3] = 255;
        } else {
          final empty = rgba[o + 3] == 0;
          rgba[o] = (r * af + (empty ? br : rgba[o]) * keep).round();
          rgba[o + 1] = (g * af + (empty ? bg : rgba[o + 1]) * keep).round();
          rgba[o + 2] = (b * af + (empty ? bb : rgba[o + 2]) * keep).round();
          rgba[o + 3] = 255;
        }
        ids[i] = id;
      }
    }
  }

  final translucent = <int>[];
  for (int t = 0; t < count; t++) {
    if (((scene.argb[t * 3] >> 24) & 0xff) < 255) {
      translucent.add(t);
    } else {
      raster(t, true);
    }
  }
  double mid(int t) => dz[t * 3] + dz[t * 3 + 1] + dz[t * 3 + 2];
  translucent.sort((p, q) => mid(p).compareTo(mid(q)));
  for (final t in translucent) {
    raster(t, false);
  }
  return _Raster(rgba, ids, w, h);
}

class _Frame {
  final _Scene scene;
  final ui.Image image;
  final Int32List ids;
  final int width, height;
  final double ratio;
  _Frame(
    this.scene,
    this.image,
    this.ids,
    this.width,
    this.height,
    this.ratio,
  );

  /// 点击拾取：直接读该像素最前面是哪个三角形（深度缓冲给出的结果，和画面完全一致）。
  String? jointAt(Offset p) {
    final x = (p.dx * ratio).floor(), y = (p.dy * ratio).floor();
    if (x < 0 || y < 0 || x >= width || y >= height) return null;
    final i = ids[y * width + x];
    final d = scene.data;
    if (i < 0 || i >= d.count) return null; // 空白或书本
    final servo = d.servo[i];
    if (servo != 0) return d.bodies[servo].joint;
    return d.bodies[d.part[i]].joint;
  }
}

class _FramePainter extends CustomPainter {
  final _Frame? frame;
  _FramePainter(this.frame);

  @override
  void paint(Canvas canvas, Size size) {
    final f = frame;
    if (f == null) return;
    final scene = f.scene;
    canvas.drawOval(
      scene.shadow,
      Paint()
        ..color = scene.key.dark
            ? const Color(0x44000000)
            : const Color(0x1c1d1e20)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawImageRect(
      f.image,
      Rect.fromLTWH(0, 0, f.width.toDouble(), f.height.toDouble()),
      Rect.fromLTWH(0, 0, f.width / f.ratio, f.height / f.ratio),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final pivot = scene.pivot, end = scene.axisEnd;
    if (pivot != null && end != null) {
      final stroke = Paint()
        ..color = _pink
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6;
      canvas.drawLine(pivot - (end - pivot), end, stroke);
      canvas.drawCircle(pivot, 9, stroke..strokeWidth = 2);
      canvas.drawCircle(pivot, 3, Paint()..color = _pink);
    }
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.frame != frame;
}
