// 记住的设备信息：上次连接的鸭子（名字 + IP）和每台机器人的 SSH 主机指纹。
// 读写都吞掉异常：存储不可用时只是“记不住”，不影响连接本身。
import 'package:shared_preferences/shared_preferences.dart';

const defaultSshPort = 22;

int? parseSshPort(String text) {
  final port = int.tryParse(text.trim(), radix: 10);
  return port != null && port >= 1 && port <= 65535 ? port : null;
}

/// 上次连接的设备。
class SavedDuck {
  final String name, ip;
  final int sshPort;
  const SavedDuck(this.name, this.ip, {this.sshPort = defaultSshPort});
}

class DeviceProfiles {
  static const _key = 'last_duck';

  static Future<SavedDuck?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_key);
      if (saved == null || saved.length < 2 || saved[1].isEmpty) return null;
      final port = saved.length > 2 ? parseSshPort(saved[2]) : null;
      return SavedDuck(saved[0], saved[1], sshPort: port ?? defaultSshPort);
    } catch (_) {
      return null;
    }
  }

  /// 记住这只鸭子。[name] 为空时沿用已记住的名字（手动输 IP 连接时不知道名字）。
  static Future<void> remember({String? name, required String ip, int? sshPort}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final old = prefs.getStringList(_key);
      final sameDevice = old != null && old.length >= 2 && old[1] == ip;
      final previousPort = sameDevice && old.length > 2 ? parseSshPort(old[2]) : null;
      final port = sshPort ?? previousPort ?? defaultSshPort;
      await prefs.setStringList(_key, [
        name ?? (sameDevice ? old[0] : 'MicroDuck'),
        ip,
        if (port != defaultSshPort) '$port',
      ]);
    } catch (_) {}
  }
}

/// SSH 主机指纹的存取：首次连接时记住，之后不一致就拒绝（和 kissqy 中控的 accept-new 一致）。
abstract class HostKeyStore {
  Future<String?> read(String host);
  Future<void> write(String host, String fingerprint);
  Future<void> forget(String host);
}

class PrefsHostKeyStore implements HostKeyStore {
  const PrefsHostKeyStore();
  static String _k(String host) => 'ssh_hostkey_$host';

  @override
  Future<String?> read(String host) async {
    try {
      return (await SharedPreferences.getInstance()).getString(_k(host));
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String host, String fingerprint) async {
    try {
      await (await SharedPreferences.getInstance()).setString(_k(host), fingerprint);
    } catch (_) {}
  }

  @override
  Future<void> forget(String host) async {
    try {
      await (await SharedPreferences.getInstance()).remove(_k(host));
    } catch (_) {}
  }
}

/// 只放在内存里（测试用）。
class MemoryHostKeyStore implements HostKeyStore {
  final map = <String, String>{};
  @override
  Future<String?> read(String host) async => map[host];
  @override
  Future<void> write(String host, String fingerprint) async => map[host] = fingerprint;
  @override
  Future<void> forget(String host) async => map.remove(host);
}
