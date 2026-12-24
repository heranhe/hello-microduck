// 首次连接：蓝牙发现 → 配对 → 联网（家里 Wi-Fi 或手机热点）→ 拿到 IP → 检测手机能否连到它。
// 流程参照固件 docs/design/mobile-app.md 与 Pollen 公开的 reachy_mini_mobile_app 的 BLE_SETUP_FLOW：
// - IP 一律通过蓝牙读取（net.status），不靠 mDNS；
// - 已联网的机器人走快速路径，不再让用户选 Wi-Fi；
// - 每个错误都带“回到哪一步”，重试不会从头再来；
// - 出厂 PIN 自动发送，不出现 PIN 输入页。
import 'dart:async';

import 'package:flutter/material.dart';

import 'duck_ble.dart';

const _ink = Color(0xff1e2022),
    _muted = Color(0xff78756e),
    _card = Color(0xfffffdf8),
    _line = Color(0x1f1e2022),
    _accent = Color(0xffe06324),
    _ok = Color(0xff3d6327),
    _warn = Color(0xffc8452e);

/// 配对完成后交给连接页的结果。
class PairedDuck {
  final String name;
  final String? ip;
  final String? ssid;
  final bool reachable;

  /// 已认证的蓝牙连接，交给主页继续用（不必重新配对）。
  final DuckLink? link;
  const PairedDuck(this.name, this.ip, this.ssid, this.reachable, [this.link]);
}

/// 连接页上的“附近的 MicroDuck”列表（蓝牙扫描）。
class NearbyDucks extends StatefulWidget {
  final DuckRadio radio;
  final ValueChanged<DuckAdvert> onPick;

  /// 每次扫描结果更新时通知（连接页据此自动填 IP）。
  final ValueChanged<List<DuckAdvert>>? onFound;
  const NearbyDucks({super.key, required this.radio, required this.onPick, this.onFound});
  @override
  State<NearbyDucks> createState() => _NearbyDucksState();
}

class _NearbyDucksState extends State<NearbyDucks> {
  DuckRadioState radioState = DuckRadioState.unknown;
  List<DuckAdvert> ducks = const [];
  StreamSubscription<DuckRadioState>? _state;
  StreamSubscription<List<DuckAdvert>>? _scan;

  @override
  void initState() {
    super.initState();
    _state = widget.radio.state.listen((s) {
      if (!mounted) return;
      setState(() => radioState = s);
      if (s == DuckRadioState.ready) {
        if (_scan == null) _startScan();
      } else {
        _stopScan();
        _clearScanResults();
      }
    }, onError: (_) {});
  }

  bool scanFailed = false;

  void _startScan() {
    setState(() => scanFailed = false);
    _scan = widget.radio.scan().listen(
      (list) {
        if (!mounted) return;
        setState(() => ducks = list);
        widget.onFound?.call(list);
      },
      onError: (_) {
        _stopScan();
        if (!mounted) return;
        setState(() => scanFailed = true);
        _clearScanResults();
      },
    );
  }

  void _stopScan() {
    _scan?.cancel();
    _scan = null;
  }

  void _clearScanResults() {
    if (ducks.isEmpty) return;
    setState(() => ducks = const []);
    widget.onFound?.call(ducks);
  }

  @override
  void dispose() {
    _state?.cancel();
    _stopScan();
    super.dispose();
  }

  String? get _blocked => switch (radioState) {
    DuckRadioState.ready => null,
    DuckRadioState.off => '手机蓝牙已关闭，请在控制中心打开蓝牙',
    DuckRadioState.unauthorized => '请在 设置 → MicroDuck 里允许使用蓝牙',
    DuckRadioState.unsupported => '这台设备不支持蓝牙（例如模拟器），可以用下方的调试连接',
    DuckRadioState.locationOff => '旧版 Android 需要打开定位才能扫描蓝牙',
    DuckRadioState.unknown => '正在启动蓝牙…',
  };

  @override
  Widget build(BuildContext context) {
    final blocked = _blocked;
    return Container(
      key: const Key('nearby-ducks'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.bluetooth_searching_rounded, size: 18, color: _accent),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '附近的 MicroDuck',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: _ink),
                ),
              ),
              if (blocked == null && scanFailed)
                TextButton(onPressed: _startScan, child: const Text('重新扫描'))
              else if (blocked == null)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 1.8),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            blocked ??
                (scanFailed ? '蓝牙扫描中断，请重新扫描' : ducks.isEmpty
                    ? '正在寻找…请打开 MicroDuck 电源并靠近手机（约 10 米内）'
                    : '点一只开始配对；不需要家里的网络'),
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: blocked != null && radioState != DuckRadioState.unknown
                  ? _warn
                  : _muted,
            ),
          ),
          for (final duck in ducks) ...[
            const SizedBox(height: 8),
            _DuckRow(duck: duck, onTap: () => widget.onPick(duck)),
          ],
        ],
      ),
    );
  }
}

class _DuckRow extends StatelessWidget {
  final DuckAdvert duck;
  final VoidCallback onTap;
  const _DuckRow({required this.duck, required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xfff4f1ea),
    borderRadius: BorderRadius.circular(12),
    child: InkWell(
      key: Key('duck-${duck.name}'),
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(
              const [
                Icons.signal_cellular_0_bar_rounded,
                Icons.network_cell_rounded,
                Icons.signal_cellular_alt_2_bar_rounded,
                Icons.signal_cellular_alt_rounded,
              ][duck.bars],
              size: 16,
              color: _muted,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    duck.name,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: _ink,
                    ),
                  ),
                  Text(
                    duck.ip != null
                        ? '已联网 · ${duck.ip}'
                        : (duck.hasAddressField ? '未联网' : '网络状态未知（固件较旧）'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: duck.ip != null ? _ok : _muted,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: _muted),
          ],
        ),
      ),
    ),
  );
}

// ── 配对向导 ─────────────────────────────────────────────────────────────────

enum _Phase { connecting, paired, chooseWifi, password, joining, error }

/// 打开配对向导；完成时返回 [PairedDuck]，取消返回 null。
Future<PairedDuck?> showPairingSheet(
  BuildContext context,
  DuckRadio radio,
  DuckAdvert duck,
) => showModalBottomSheet<PairedDuck>(
  context: context,
  isScrollControlled: true,
  isDismissible: false,
  enableDrag: false,
  showDragHandle: true,
  backgroundColor: _card,
  builder: (_) => PairingWizard(radio: radio, duck: duck),
);

class PairingWizard extends StatefulWidget {
  final DuckRadio radio;
  final DuckAdvert duck;
  const PairingWizard({super.key, required this.radio, required this.duck});
  @override
  State<PairingWizard> createState() => _PairingWizardState();
}

class _PairingWizardState extends State<PairingWizard> {
  _Phase phase = _Phase.connecting;
  _Phase recover = _Phase.connecting; // 出错后“再试一次”回到哪一步
  String step = '正在连接蓝牙…';
  String? error;
  DuckLink? link;
  DuckSession? session;
  NetStatus? net;
  List<WifiNetwork> networks = const [];
  bool scanning = false;
  bool hotspot = false;
  String? ssid;
  bool? reachable;
  final password = TextEditingController(), hotspotName = TextEditingController();
  // 默认自动发出厂 PIN；机器人拒绝（改过 PIN）时才让用户输入
  String pin = factoryPin;
  bool needPin = false;
  bool handedOff = false;
  final pinInput = TextEditingController();

  @override
  void initState() {
    super.initState();
    _connect();
  }

  @override
  void dispose() {
    if (!handedOff) unawaited(link?.close());
    password.dispose();
    hotspotName.dispose();
    pinInput.dispose();
    super.dispose();
  }

  void _fail(Object e, _Phase back) {
    if (!mounted) return;
    setState(() {
      phase = _Phase.error;
      recover = back;
      error = e is DuckRpcError ? e.message : '出错了：$e';
    });
  }

  Future<void> _connect() async {
    setState(() {
      phase = _Phase.connecting;
      step = '正在连接蓝牙…';
    });
    try {
      final connected = await widget.radio.connect(widget.duck);
      if (!mounted) {
        await connected.close();
        return;
      }
      link = connected;
      session = DuckSession(connected);
      setState(() => step = '正在配对…');
      await session!.pair(pin: pin);
      if (!mounted) return;
      setState(() => phase = _Phase.paired);
      unawaited(_readNetwork());
    } catch (e) {
      final failedLink = link;
      link = null;
      await failedLink?.close();
      needPin = e is DuckAuthError;
      _fail(e, _Phase.connecting);
    }
  }

  Future<void> _readNetwork() async {
    try {
      final status = await session!.netStatus();
      if (!mounted || phase != _Phase.paired) return;
      setState(() => net = status);
      if (status.online) await _probe(status.ip4!);
    } catch (_) {
      // 网络状态暂时读不到时，已配对的蓝牙仍可进入控制页。
    }
  }

  Future<void> _loadNetworks() async {
    setState(() {
      phase = _Phase.chooseWifi;
      scanning = true;
    });
    try {
      // 机器人的扫描结果有缓存延迟（NetworkManager），空结果时再扫两次
      for (var i = 0; i < 3; i++) {
        networks = await session!.scanWifi();
        if (!mounted || phase != _Phase.chooseWifi) return;
        if (networks.isNotEmpty) break;
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted || phase != _Phase.chooseWifi) return;
      }
    } catch (e) {
      _fail(e, _Phase.chooseWifi);
      return;
    }
    if (mounted) setState(() => scanning = false);
  }

  Future<void> _probe(String ip) async {
    setState(() => reachable = null);
    bool ok;
    try {
      ok = await widget.radio.reachable(ip);
    } catch (_) {
      ok = false;
    }
    if (mounted && phase == _Phase.paired && net?.ip4 == ip) {
      setState(() => reachable = ok);
    }
  }

  Future<void> _join() async {
    final name = hotspot ? hotspotName.text.trim() : ssid;
    if (name == null || name.isEmpty) return;
    setState(() {
      phase = _Phase.joining;
      step = hotspot ? '正在连接你的手机热点…' : '正在连接 $name…';
    });
    try {
      await session!.joinWifi(name, password.text);
      if (!mounted) return;
      setState(() => step = '已连上 $name，正在等待分配 IP…');
      final status = await session!.waitForAddress();
      if (!mounted) return;
      if (!status.online) {
        throw const DuckRpcError('已连上网络，但暂时没拿到 IP，请稍后重试');
      }
      setState(() {
        net = status;
        phase = _Phase.paired;
      });
      unawaited(_probe(status.ip4!));
    } catch (e) {
      _fail(e, _Phase.password);
    }
  }

  void _finish() {
    if (handedOff) return;
    final ip = net == null ? widget.duck.ip : net!.ip4;
    final result = PairedDuck(
      widget.duck.name,
      ip,
      net?.ssid,
      ip != null && reachable != false,
      link,
    );
    handedOff = true;
    Navigator.pop(context, result);
  }

  void _cancel() => Navigator.pop(context);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        20 + MediaQuery.viewInsetsOf(context).bottom + MediaQuery.paddingOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          key: const Key('pairing-wizard'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.duck.name,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: _ink),
            ),
            const SizedBox(height: 2),
            const SizedBox(height: 14),
            ..._body(),
          ],
        ),
      ),
    );
  }

  List<Widget> _body() => switch (phase) {
    _Phase.connecting || _Phase.joining => [
      Row(
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2.2),
          ),
          const SizedBox(width: 12),
          Expanded(child: Text(step, style: const TextStyle(fontSize: 14))),
        ],
      ),
      const SizedBox(height: 16),
      TextButton(onPressed: _cancel, child: const Text('取消')),
    ],
    _Phase.paired => [
      const Text(
        '蓝牙已连接',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: _ok),
      ),
      const SizedBox(height: 6),
      const Text(
        '现在可以查看电量和状态、让机器人站起、执行动作。',
        style: TextStyle(fontSize: 13, color: _ink, height: 1.45),
      ),
      const SizedBox(height: 12),
      _enterControlButton('pairing-done'),
      const SizedBox(height: 8),
      if (net?.online == true) ...[
        Text(
          net?.ssid == null ? '已联网' : '已连接 Wi-Fi「${net!.ssid}」',
          style: const TextStyle(fontSize: 13, color: _ink),
        ),
        const SizedBox(height: 6),
        _addressBadge(),
        const SizedBox(height: 8),
      ],
      const Text(
        '摇杆遥控、3D 实时姿态和标定需要手机与机器人在同一个网络。',
        style: TextStyle(fontSize: 12, color: _muted, height: 1.45),
      ),
      OutlinedButton(
        key: const Key('pairing-change-wifi'),
        onPressed: _loadNetworks,
        child: Text(net?.online == true ? '更换网络' : '设置 Wi-Fi 或手机热点'),
      ),
      if (pin == factoryPin) ...[
        const SizedBox(height: 6),
        const Text(
          '提示：这只 MicroDuck 还在用出厂 PIN $factoryPin，蓝牙范围内的任何人都能配对它。'
          '可以在电脑上用 robotctl system set-pin 改掉。',
          key: Key('factory-pin-note'),
          style: TextStyle(fontSize: 12, color: _warn, height: 1.45),
        ),
      ],
      TextButton(onPressed: _cancel, child: const Text('取消')),
    ],
    _Phase.chooseWifi => [
      const Text(
        '让 MicroDuck 连上哪个网络？',
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      ),
      const SizedBox(height: 8),
      _enterControlButton('pairing-ble-only'),
      const SizedBox(height: 8),
      _hotspotTile(),
      const SizedBox(height: 8),
      if (scanning)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              SizedBox(width: 10),
              Text('机器人正在扫描附近的 Wi-Fi…', style: TextStyle(fontSize: 12.5, color: _muted)),
            ],
          ),
        )
      else if (networks.isEmpty)
        const Text('没扫到 Wi-Fi，可以用上面的手机热点', style: TextStyle(fontSize: 12.5, color: _muted))
      else
        for (final n in networks)
          ListTile(
            key: Key('wifi-${n.ssid}'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              n.signal >= 66
                  ? Icons.wifi_rounded
                  : (n.signal >= 33 ? Icons.wifi_2_bar_rounded : Icons.wifi_1_bar_rounded),
            ),
            title: Text(n.ssid),
            subtitle: n.saved ? const Text('已保存') : null,
            trailing: n.needsPassword ? const Icon(Icons.lock_outline_rounded, size: 16) : null,
            onTap: () => setState(() {
              hotspot = false;
              ssid = n.ssid;
              password.clear();
              phase = _Phase.password;
            }),
          ),
      TextButton(onPressed: () => setState(() => phase = _Phase.paired), child: const Text('返回')),
    ],
    _Phase.password => [
      if (hotspot) ...[
        const Text(
          '用手机热点连接',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        const Text(
          '1. 打开手机「设置 → 个人热点」，打开「允许其他人加入」\n'
          '2. 在下面填写热点名称（就是这台手机的名字）和热点密码\n'
          '数据只在手机和 MicroDuck 之间传，不消耗流量。',
          style: TextStyle(fontSize: 12.5, color: _muted, height: 1.5),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const Key('hotspot-name'),
          controller: hotspotName,
          decoration: const InputDecoration(labelText: '热点名称', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 10),
      ] else
        Text(
          '「$ssid」的密码',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
      if (!hotspot) const SizedBox(height: 10),
      TextField(
        key: const Key('wifi-password'),
        controller: password,
        obscureText: true,
        autocorrect: false,
        decoration: InputDecoration(
          labelText: hotspot ? '热点密码' : 'Wi-Fi 密码',
          border: const OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 14),
      SizedBox(
        height: 48,
        child: FilledButton(
          key: const Key('wifi-join'),
          style: FilledButton.styleFrom(backgroundColor: _ink, foregroundColor: Colors.white),
          onPressed: _join,
          child: const Text('连接'),
        ),
      ),
      TextButton(
        onPressed: () => setState(() => phase = _Phase.chooseWifi),
        child: const Text('返回选择网络'),
      ),
    ],
    _Phase.error => [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.error_outline_rounded, color: _warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              error ?? '出错了',
              key: const Key('pairing-error'),
              style: const TextStyle(fontSize: 13.5, color: _ink, height: 1.45),
            ),
          ),
        ],
      ),
      if (needPin) ...[
        const SizedBox(height: 12),
        TextField(
          key: const Key('pairing-pin'),
          controller: pinInput,
          keyboardType: TextInputType.number,
          maxLength: 6,
          autocorrect: false,
          decoration: const InputDecoration(labelText: '这只 MicroDuck 的 PIN（6 位数字）', border: OutlineInputBorder()),
        ),
      ],
      const SizedBox(height: 14),
      SizedBox(
        height: 46,
        child: FilledButton(
          key: const Key('pairing-retry'),
          style: FilledButton.styleFrom(backgroundColor: _ink, foregroundColor: Colors.white),
          onPressed: () {
            switch (recover) {
              case _Phase.connecting:
                if (needPin && pinInput.text.trim().isNotEmpty) pin = pinInput.text.trim();
                _connect();
              case _Phase.chooseWifi:
                _loadNetworks();
              default:
                setState(() => phase = recover);
            }
          },
          child: const Text('再试一次'),
        ),
      ),
      if (recover != _Phase.connecting) _enterControlButton('pairing-ble-only'),
      TextButton(onPressed: _cancel, child: const Text('取消')),
    ],
  };

  Widget _enterControlButton(String key) => FilledButton.icon(
    key: Key(key),
    style: FilledButton.styleFrom(
      backgroundColor: _ink,
      foregroundColor: Colors.white,
      minimumSize: const Size(0, 48),
    ),
    onPressed: _finish,
    icon: const Icon(Icons.arrow_forward_rounded, size: 18),
    label: const Text('进入机器人控制'),
  );

  Widget _hotspotTile() => Material(
    color: const Color(0x14e06324),
    borderRadius: BorderRadius.circular(12),
    child: InkWell(
      key: const Key('use-hotspot'),
      borderRadius: BorderRadius.circular(12),
      onTap: () => setState(() {
        hotspot = true;
        password.clear();
        phase = _Phase.password;
      }),
      child: const Padding(
        padding: EdgeInsets.all(12),
        child: Row(
          children: [
            Icon(Icons.wifi_tethering_rounded, color: _accent),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                '没有家里的 Wi-Fi？用这台手机的个人热点',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            Icon(Icons.chevron_right_rounded),
          ],
        ),
      ),
    ),
  );

  /// IP 状态徽章：IP 来自蓝牙；手机能否连到它要另外试连才知道。
  Widget _addressBadge() {
    final ip = net?.ip4;
    final (color, icon, text) = switch (reachable) {
      null => (_muted, Icons.sync_rounded, '$ip · 正在检测手机能否连到它…'),
      true => (_ok, Icons.check_circle_rounded, '$ip · 手机可以连到它'),
      false => (_warn, Icons.warning_amber_rounded, '$ip · 手机连不到这个地址（不在同一网络？）'),
    };
    return Container(
      key: const Key('address-badge'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: .4)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 13, color: color, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
