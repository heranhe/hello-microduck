"""Local SSH adapter for the Feetech robotd JSON-RPC commissioning API.

Written for hello-microduck; no code is copied from the community console.
The robot daemon remains the only owner of its servo UART.
"""
import base64
import errno
import hashlib
import json
import math
import os
import re
import shlex
import socket
import sys
import threading
import time
from pathlib import Path


JOINTS = {
    20: 'left_hip_yaw', 21: 'left_hip_roll', 22: 'left_hip_pitch',
    23: 'left_knee', 24: 'left_ankle', 10: 'right_hip_yaw',
    11: 'right_hip_roll', 12: 'right_hip_pitch', 13: 'right_knee',
    14: 'right_ankle', 30: 'neck_pitch', 31: 'head_pitch',
    32: 'head_yaw', 33: 'head_roll', 34: 'mouth',
}
# 卸力：总时限、单次等待、发出后等待扭矩回读的时限（秒）
RELAX_DEADLINE = 25
RELAX_RPC_TIMEOUT = 8
RELAX_CONFIRM = 8
BACKUP_KEEP = 50
SERVICE_SCRIPT = '/opt/robot/feetech-ft5-r5/service.sh'
ANSI_ESCAPE = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
REMOTE = '''import json,socket,sys
r=json.load(sys.stdin)
with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as s:
 s.settimeout(12)
 s.connect(r['socket'])
 s.sendall((json.dumps(r['request'])+'\\n').encode())
 with s.makefile('rb') as f: line=f.readline(1048577)
 if len(line)>1048576 or not line.endswith(b'\\n'): raise RuntimeError('invalid robotd response')
 print(line.decode(),end='')
'''
BUS_MONITOR = '''import json,socket,struct,sys,threading,time
path=sys.argv[1]
raw_lock=threading.Lock()
raw_state={'ts':0.0,'bus':None,'imu_ts':0.0,'imu_g':None}
def _merge(base,cur):
 out=dict(base)
 for k,v in cur.items():
  out[k]=_merge(base.get(k,{}),v) if isinstance(v,dict) and isinstance(base.get(k),dict) else v
 return out
def _decode(buf):
 mv,off=memoryview(buf),0
 def take(n):
  nonlocal off
  if n<0 or off+n>len(mv): raise ValueError('trunc')
  v=mv[off:off+n]; off+=n; return v
 def u32(): return struct.unpack('<I',take(4))[0]
 def s(): return bytes(take(u32())).decode('utf-8')
 def val(d=0):
  if d>64: raise ValueError('deep')
  t=take(1)[0]
  if t<3: return (None,False,True)[t]
  if t in (3,4,5):
   n=struct.unpack({3:'<q',4:'<Q',5:'<d'}[t],take(8))[0]
   return None if t==5 and n!=n else n
  if t==6: return s()
  if t==7: return [val(d+1) for _ in range(u32())]
  if t==8:
   r={}
   for _ in range(u32()):
    k=s(); r[k]=val(d+1)
   return r
  raise ValueError('tag')
 return val()
def _exact(sock,n):
 buf=bytearray()
 while len(buf)<n:
  chunk=sock.recv(n-len(buf))
  if not chunk: raise EOFError()
  buf.extend(chunk)
 return bytes(buf)
def _raw_loop():
 while True:
  try:
   with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as rs:
    rs.settimeout(3)
    rs.connect(path)
    rs.sendall(b'{"jsonrpc":"2.0","id":1,"method":"robot.rawSubscribe","params":{}}\\n')
    line=bytearray()
    while not line.endswith(b'\\n') and len(line)<65536:
     ch=rs.recv(1)
     if not ch: break
     line.extend(ch)
    if not line.endswith(b'\\n'):
     time.sleep(0.2); continue
    ack=json.loads(line.decode('utf-8','replace'))
    res=ack.get('result') if isinstance(ack,dict) else None
    if not isinstance(res,dict) or res.get('accepted') is not True or res.get('schema')!='r17.raw.v1': return
    rs.settimeout(5)
    base={}
    while True:
     sz=struct.unpack('<I',_exact(rs,4))[0]
     if sz<2 or sz>8388608: break
     frame=_exact(rs,sz)
     kind,payload=frame[0],frame[1:]
     if kind==1:
      meta=json.loads(payload.decode('utf-8','replace'))
      ch=meta.get('channels') if isinstance(meta,dict) else None
      if isinstance(ch,dict) and isinstance(ch.get('bus'),dict): base=ch['bus']
     elif kind in (2,4):
      data=_decode(payload)
      if isinstance(data,dict):
       now_m=time.monotonic()
       if isinstance(data.get('bus'),dict):
        merged=_merge(base,data['bus'])
        with raw_lock: raw_state['ts']=now_m; raw_state['bus']=merged
       st=data.get('state')
       if isinstance(st,dict):
        sf=st.get('safety')
        g=sf.get('gravity') if isinstance(sf,dict) else None
        if isinstance(g,list) and len(g)==3 and all(isinstance(v,(int,float)) for v in g):
         with raw_lock: raw_state['imu_ts']=now_m; raw_state['imu_g']=g
  except Exception:
   time.sleep(0.2)
raw_thread=threading.Thread(target=_raw_loop,daemon=True)
raw_thread.start()
with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as s:
 s.settimeout(3)
 s.connect(path)
 with s.makefile('rb') as f:
  for _ in sys.stdin.buffer:
   s.sendall(b'{"jsonrpc":"2.0","id":1,"method":"robot.busStatus","params":{}}\\n')
   line=f.readline(1048577)
   if len(line)>1048576 or not line.endswith(b'\\n'): raise RuntimeError('invalid robotd response')
   try:
    reply=json.loads(line)
    res=reply.get('result') if isinstance(reply,dict) else None
    if isinstance(res,dict) and res.get('mode')=='commissioning' and res.get('last_sample') is None:
     deadline=time.monotonic()+0.5
     while True:
      with raw_lock: rts,rbus=raw_state['ts'],raw_state['bus']
      if isinstance(rbus,dict) and time.monotonic()-rts<2.0 and rbus.get('mode')=='commissioning' and rbus.get('last_sample') is not None:
       reply['result']=rbus
       line=(json.dumps(reply)+'\\n').encode()
       break
      if not raw_thread.is_alive() or time.monotonic()>=deadline:
       break
      time.sleep(0.02)
    elif isinstance(res,dict) and res.get('mode')=='motion' and res.get('imu') is None:
     with raw_lock: its,ig=raw_state['imu_ts'],raw_state['imu_g']
     if isinstance(ig,list) and time.monotonic()-its<2.0:
      res['imu']={'ready':True,'valid':True,'gravity':ig}
      line=(json.dumps(reply)+'\\n').encode()
   except Exception:
    pass
   sys.stdout.buffer.write(line)
   sys.stdout.buffer.flush()
'''


class RobotdRejected(RuntimeError):
    """robotd 明确拒绝了请求，可以确定没有执行。"""


def rpc_result(raw):
    try:
        reply = json.loads(raw)
    except ValueError as error:
        raise RuntimeError('robotd 响应不是有效 JSON，结果未知') from error
    if not isinstance(reply, dict):
        raise RuntimeError('robotd 响应格式不匹配')
    if reply.get('id') != 1 or reply.get('jsonrpc') != '2.0':
        raise RuntimeError('robotd 响应格式不匹配')
    if reply.get('error'):
        detail = reply['error']
        raise RobotdRejected(str(detail.get('message', 'robotd 拒绝请求') if isinstance(detail, dict) else detail))
    if 'result' not in reply:
        raise RuntimeError('robotd 响应缺少 result')
    return reply['result']


def torque_off(bus):
    """只有回读明确显示全部卸力才返回 True；字段缺失一律当作未确认。"""
    if not isinstance(bus, dict) or bus.get('torque_off_pending'):
        return False
    if bus.get('mode') == 'commissioning':
        return bus.get('torque_state') == 'off'
    if bus.get('mode') == 'motion':
        native = bus.get('native')
        return isinstance(native, dict) and native.get('torque_state_confirmed') is False
    return False


def default_state_dir():
    """当前用户的应用配置目录，保存主机指纹和标定备份。"""
    override = os.environ.get('HELLO_MICRODUCK_STATE')
    if override:
        return Path(override)
    if os.name == 'nt':
        return Path(os.environ.get('APPDATA') or Path.home() / 'AppData' / 'Roaming') / 'hello-microduck'
    if sys.platform == 'darwin':
        return Path.home() / 'Library' / 'Application Support' / 'hello-microduck'
    return Path(os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config') / 'hello-microduck'


class BusTelemetry:
    """One read-only SSH channel per login, independent of command channels."""

    def __init__(self, client, path):
        self.client = client
        self.path = path
        self.lock = threading.Lock()
        self.stdin = self.stdout = None
        # 整体替换的 (反馈, 时间)，读取时不需要拿锁
        self.last = (None, 0.0)

    def read(self):
        with self.lock:
            try:
                if self.stdin is None:
                    command = 'python3 -u -c ' + shlex.quote(BUS_MONITOR) + ' ' + shlex.quote(self.path)
                    self.stdin, self.stdout, _ = self.client.exec_command(command, timeout=6)
                self.stdin.write(b'\n')
                self.stdin.flush()
                raw = self.stdout.readline(1048577)
                if len(raw) > 1048576 or not raw.endswith('\n'):
                    raise RuntimeError('robotd 实时反馈通道已中断或响应无效')
                bus = rpc_result(raw)
                if not isinstance(bus, dict):
                    raise RuntimeError('robotd 返回了无效总线状态')
                self.last = (bus, time.monotonic())
                return bus
            except Exception:
                if self.stdin is not None:
                    self.stdin.channel.close()
                    self.stdin = self.stdout = None
                raise

    def recent_bus(self, max_age=0.5):
        # 不拿锁：read() 可能正卡在网络上，卸力不能跟着等。
        bus, at = self.last
        return bus if isinstance(bus, dict) and time.monotonic() - at <= max_age else None

    def close(self):
        # 先关通道，让卡住的 read() 立即返回，再拿锁清理。
        stdin = self.stdin
        if stdin is not None:
            try:
                stdin.channel.close()
            except Exception:
                pass
        with self.lock:
            if self.stdin is not None:
                try:
                    self.stdin.channel.close()
                except Exception:
                    pass
                self.stdin = self.stdout = None
            self.last = (None, 0.0)


class HostKeyRequired(Exception):
    def __init__(self, fingerprint):
        self.fingerprint = fingerprint
        super().__init__('请核对机器人 SSH 主机指纹后确认连接')


class HostKeyChanged(HostKeyRequired):
    def __init__(self, fingerprint, previous):
        super().__init__(fingerprint)
        self.previous = previous
        self.args = ('机器人的 SSH 主机指纹和上次不一样。只有刚重刷过系统卡或换过主板时才应该更新。',)


class BatchError(RuntimeError):
    """批量标定中断；detail 逐颗说明写入情况。"""

    def __init__(self, message, detail):
        super().__init__(message)
        self.detail = detail


class SudoPasswordRequired(RuntimeError):
    """Raised when switching systemd service mode requires a valid sudo password."""


class RobotConnectionError(RuntimeError):
    """A connection-stage error with actionable text for the local console."""


def explain_ssh_failure(error, host, port):
    from paramiko import AuthenticationException, BadHostKeyException, SSHException
    from paramiko.ssh_exception import NoValidConnectionsError

    address = f'{host}:{port}'
    power_check = '先确认机器人主板已通电并完成启动，电脑和机器人在同一局域网，且地址填的是机器人当前的 IP。'
    if isinstance(error, BadHostKeyException):
        return f'SSH 主机指纹与保存的记录不一致（{address}）。请先核对 IP 和机器人的主机公钥指纹。'
    if isinstance(error, AuthenticationException):
        return f'已连到 {address}，但 SSH 认证失败。请核对 SSH 用户名、登录密码或密钥。'
    if isinstance(error, socket.gaierror):
        return f'找不到主机 {host}。{power_check} 如果填的是主机名，可改用机器人当前的 IP。'
    if isinstance(error, SSHException):
        return f'未能完成 SSH 协商（{address}）。请确认主板已启动，并核对该端口上运行的是 SSH 服务。\n{error}'

    failures = list(error.errors.values()) if isinstance(error, NoValidConnectionsError) else [error]
    if any(getattr(failure, 'winerror', None) == 10013 or failure.errno == 10013 for failure in failures):
        return (f'Windows 拒绝本机调试程序连接 {address}（WinError 10013）。\n{power_check}\n'
                f'在 PowerShell 中运行 Test-NetConnection {host} -Port {port}。\n'
                '如果系统 SSH 可以连接，请检查防火墙或安全软件对本机 Python 出站连接的规则。')
    if any(failure.errno in (errno.EACCES, errno.EPERM) for failure in failures):
        return f'系统拒绝本机调试程序连接 {address}。\n{power_check}\n请检查本机的网络访问规则。'
    if failures and all(failure.errno in (errno.ECONNREFUSED, 10061) for failure in failures):
        return f'SSH 端口 {address} 拒绝连接。\n{power_check}\n请确认机器人已启用 SSH，且端口填写正确。'
    return f'无法连接机器人 SSH（{address}）。\n{power_check}\n请再检查 SSH 服务和端口。'


def fingerprint(key):
    return 'SHA256:' + base64.b64encode(hashlib.sha256(key.asbytes()).digest()).decode().rstrip('=')


def number(value, name, low, high):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not low <= value <= high:
        raise ValueError('%s 必须在 %s～%s 之间' % (name, low, high))
    return value


class RobotService:
    def __init__(self, known_hosts=None, state_dir=None):
        base = Path(state_dir) if state_dir else Path(known_hosts).parent if known_hosts else default_state_dir()
        self.known_hosts = Path(known_hosts) if known_hosts else base / 'known_hosts'
        self.backup_dir = base / 'calibration-backups'
        self.client = None
        self.telemetry = None
        self.target = None
        self.socket_path = '/run/robotd.sock'
        self._sudo_password = None
        # 本次运行期间的登录信息，只在内存里，用于掉线重连和补发卸力。
        self._login = None
        self._relaxing = 0
        self._relax_seq = 0
        self.lock = threading.RLock()
        self.command_lock = threading.Lock()

    def connect(self, data):
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('操作进行中，不能更换连接目标')
        try:
            with self.lock:
                if self._relaxing:
                    raise RuntimeError('正在卸力，请等结果出来再更换连接')
            return self._connect(data)
        finally:
            self.command_lock.release()

    def reconnect(self):
        with self.lock:
            login = self._login
        if login is None:
            raise ValueError('没有可用的登录信息，请重新输入密码登录')
        return self.connect(login)

    @staticmethod
    def _login_fields(data):
        target = data.get('target', '')
        if not isinstance(target, str) or not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}@[A-Za-z0-9][A-Za-z0-9_.-]{0,252}', target):
            raise ValueError('地址格式应为 用户名@IP 或 用户名@主机名')
        user, host = target.split('@')
        port = data.get('port', 22)
        if type(port) is not int or not 1 <= port <= 65535:
            raise ValueError('SSH 端口无效')
        path = data.get('socket', '/run/robotd.sock')
        if not isinstance(path, str) or not re.fullmatch(r'/[A-Za-z0-9_./-]{1,200}', path):
            raise ValueError('robotd socket 必须是绝对路径')
        password = data.get('password', '')
        if not isinstance(password, str) or len(password) > 4096:
            raise ValueError('密码格式无效')
        return target, user, host, port, path, password

    def _open(self, data):
        """建立已验证主机指纹的 SSH 连接，返回 (client, 待保存的主机名)。"""
        import paramiko
        target, user, host, port, path, password = self._login_fields(data)
        name = host if port == 22 else f'[{host}]:{port}'
        accepted = data.get('fingerprint')
        client = paramiko.SSHClient()
        if self.known_hosts.exists():
            client.load_host_keys(str(self.known_hosts))
        own = client.get_host_keys()
        replacing = data.get('replace_host_key') is True and isinstance(accepted, str)
        if replacing:
            try:
                while True:
                    del own[name]
            except KeyError:
                pass
        # 本工具自己核对过的记录优先于系统 known_hosts，否则重刷系统后永远连不上。
        elif own.lookup(name) is None:
            client.load_system_host_keys()
        added = []

        class VerifyKey(paramiko.MissingHostKeyPolicy):
            def missing_host_key(policy, connection, hostname, key):
                seen = fingerprint(key)
                if accepted != seen:
                    raise HostKeyRequired(seen)
                added.append((hostname, key))

        client.set_missing_host_key_policy(VerifyKey())
        try:
            client.connect(host, port=port, username=user, password=password or None,
                           allow_agent=not bool(password), look_for_keys=not bool(password),
                           timeout=8, auth_timeout=10, banner_timeout=8)
            client.get_transport().set_keepalive(10)
        except paramiko.BadHostKeyException as error:
            client.close()
            raise HostKeyChanged(fingerprint(error.key), fingerprint(error.expected_key)) from error
        except (OSError, paramiko.SSHException) as error:
            client.close()
            raise RobotConnectionError(explain_ssh_failure(error, host, port)) from error
        except Exception:
            client.close()
            raise
        return client, added

    def _remember_host(self, client, added):
        """登录并读通 robotd 后才保存指纹；返回给用户看的警告。"""
        if not added:
            return None
        keys = client.get_host_keys()
        for hostname, key in added:
            keys.add(hostname, key.get_name(), key)
        try:
            self.known_hosts.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            keys.save(str(self.known_hosts))
            self.known_hosts.chmod(0o600)
        except OSError as error:
            return f'主机指纹没能保存，下次还要再核对一次：{error}'
        return None

    def _connect(self, data):
        import paramiko
        target, user, host, port, path, password = self._login_fields(data)
        client, added = self._open(data)
        try:
            # Connection is reported only after a real robotd request succeeds.
            try:
                report = self._rpc(client, path, 'robot.busStatus', {})
                if not isinstance(report, dict):
                    raise RuntimeError('robotd 返回了无效总线状态')
            except (OSError, RuntimeError, ValueError, paramiko.SSHException) as error:
                raise RobotConnectionError(
                    f'SSH 已登录，但读取 robotd 失败。请检查机器人上的 robotd 服务和套接字 {path}。\n{error}'
                ) from error
            warning = self._remember_host(client, added)
            with self.lock:
                old, self.client = self.client, client
                old_telemetry = self.telemetry
                self.telemetry = BusTelemetry(client, path)
                self.target, self.socket_path = target, path
                self._sudo_password = password or None
                self._login = {'target': target, 'port': port, 'socket': path, 'password': password,
                               'fingerprint': data.get('fingerprint')}
            if old_telemetry:
                old_telemetry.close()
            if old:
                old.close()
            result = {'connected': True, 'target': target, 'bus': report}
            if warning:
                result['warning'] = warning
            return result
        except Exception:
            client.close()
            raise

    def disconnect(self):
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('连接或操作进行中；如需停止运动，请先点击卸力')
        try:
            result = self._disconnect()
            with self.lock:
                self._login = None
            return result
        finally:
            self.command_lock.release()

    def _disconnect(self, expected_telemetry=None):
        with self.lock:
            if self._relaxing:
                raise RuntimeError('正在卸力，暂不断开连接')
            if expected_telemetry is not None and expected_telemetry is not self.telemetry:
                if self.telemetry is not None:
                    raise RuntimeError('SSH 连接已切换，请重新读取反馈')
                return {'connected': False}
            client, self.client = self.client, None
            telemetry, self.telemetry = self.telemetry, None
            self.target = None
            self._sudo_password = None
        if telemetry:
            telemetry.close()
        if client:
            client.close()
        return {'connected': False}

    @staticmethod
    def _run_service_script(client, subcommand, password=None):
        if subcommand not in ('disable', 'enable'):
            raise ValueError('服务模式切换命令无效')
        if password is not None:
            argv = ['sudo', '-S', '-p', '', '--', '/bin/bash', SERVICE_SCRIPT, subcommand]
        else:
            argv = ['sudo', '-n', '--', '/bin/bash', SERVICE_SCRIPT, subcommand]
        stdin, stdout, stderr = client.exec_command(shlex.join(argv), timeout=120)
        try:
            if password is not None:
                stdin.write(password + '\n')
                stdin.flush()
                stdin.channel.shutdown_write()
            out_raw = stdout.read(262144)
            err_raw = stderr.read(262144)
            status = stdout.channel.recv_exit_status()
        finally:
            stdin.close()
            stdout.close()
            stderr.close()

        def clean(raw):
            text = raw.decode('utf-8', 'replace') if isinstance(raw, (bytes, bytearray)) else str(raw)
            if password:
                text = text.replace(password, '[已隐藏]')
            return ANSI_ESCAPE.sub('', text)

        out = clean(out_raw)
        err = clean(err_raw)
        if status != 0:
            lower = (err + '\n' + out).lower()
            if 'service.sh' in lower and any(k in lower for k in ('no such file', 'not found', 'cannot open')):
                raise RuntimeError(
                    '机器人未安装 /opt/robot/feetech-ft5-r5/service.sh，无法自动切换模式；请按所用固件说明手动切换 robotd 到对应模式。'
                )
            if any(k in lower for k in ('password is required', 'a terminal is required')):
                raise SudoPasswordRequired('切换服务模式需要机器人 sudo 密码，请输入后重试')
            if password is not None and any(k in lower for k in ('incorrect password', 'sorry, try again')):
                raise SudoPasswordRequired('机器人 sudo 密码不正确，请重新输入后重试')
            detail = (err.strip() or out.strip())[-1200:]
            raise RuntimeError('切换服务模式失败：' + (detail or f'退出码 {status}'))
        return {'stdout': out.strip(), 'stderr': err.strip()}

    def switch_mode(self, data):
        if data.get('supported') is not True:
            raise ValueError('请先确认机器人已停止运动并可靠支撑')
        target = data.get('target')
        if target not in ('commissioning', 'motion'):
            raise ValueError('目标模式只能是 commissioning 或 motion')
        sudo_password = data.get('sudo_password')
        if sudo_password is not None and (
            not isinstance(sudo_password, str)
            or not 0 < len(sudo_password) <= 256
            or any(c in sudo_password for c in '\r\n\0')
        ):
            raise ValueError('sudo 密码格式无效')
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('已有操作进行中，请等待结果；卸力仍可用')
        try:
            with self.lock:
                client, path = self.client, self.socket_path
                cached_pw, telemetry = self._sudo_password, self.telemetry
            if not client or not client.get_transport() or not client.get_transport().is_active():
                raise RuntimeError('尚未连接机器人，或 SSH 已断开')
            bus = self._rpc(client, path, 'robot.busStatus', {})
            if isinstance(bus, dict) and bus.get('mode') == target:
                if target == 'commissioning':
                    self._send_relax(client, path, True)
                    bus = self._rpc(client, path, 'robot.busStatus', {})
                return {'switched': False, 'already': True, 'mode': target, 'bus': bus,
                        'torque_off': torque_off(bus)}
            if target == 'commissioning' and isinstance(bus, dict) and bus.get('policy_enabled') is True:
                raise ValueError('机器人正在运行动作策略，直接切换会突然倒下。请先停稳；停不下来就托住机身，点「停止并卸力」后再切换。')
            supplied = sudo_password is not None
            effective_pw = sudo_password if supplied else cached_pw
            subcommand = 'disable' if target == 'commissioning' else 'enable'
            if telemetry is not None:
                telemetry.close()
            try:
                self._run_service_script(client, subcommand, effective_pw)
            except SudoPasswordRequired:
                if not supplied:
                    with self.lock:
                        if self._sudo_password == cached_pw:
                            self._sudo_password = None
                raise
            if supplied:
                with self.lock:
                    self._sudo_password = sudo_password
            last_error = None
            bus = None
            for attempt in range(10):
                try:
                    bus = self._rpc(client, path, 'robot.busStatus', {})
                    if isinstance(bus, dict) and bus.get('mode') == target:
                        break
                    last_error = None
                except (OSError, RuntimeError, ValueError) as error:
                    last_error = error
                if attempt < 9:
                    time.sleep(0.25)
            if not isinstance(bus, dict):
                raise RuntimeError(f'模式切换脚本已执行，但重新读取 robotd 状态失败：{last_error}')
            if bus.get('mode') != target:
                raise RuntimeError(f'模式切换脚本已执行，但 robotd 当前仍为 {bus.get("mode") or "未知"} 模式')
            if isinstance(telemetry, BusTelemetry) and (
                (target == 'commissioning' and bus.get('last_sample') is None)
                or (target == 'motion' and bus.get('imu') is None)
            ):
                try:
                    warm = telemetry.read()
                    if isinstance(warm, dict) and warm.get('mode') == target:
                        bus = warm
                except Exception:
                    pass
            # 只有回读到全部卸力才告诉用户可以松手。
            for _ in range(8):
                if target == 'motion' or torque_off(bus):
                    break
                time.sleep(0.25)
                try:
                    fresh = telemetry.read() if isinstance(telemetry, BusTelemetry) else self._rpc(
                        client, path, 'robot.busStatus', {})
                    if isinstance(fresh, dict) and fresh.get('mode') == target:
                        bus = fresh
                except Exception:
                    pass
            return {'switched': True, 'already': False, 'mode': target, 'bus': bus,
                    'torque_off': torque_off(bus)}
        finally:
            self.command_lock.release()

    @staticmethod
    def _rpc(client, path, method, params, timeout=18):
        command = 'python3 -c ' + shlex.quote(REMOTE)
        stdin, stdout, stderr = client.exec_command(command, timeout=timeout)
        try:
            request = {'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}
            stdin.write(json.dumps({'socket': path, 'request': request}) + '\n')
            stdin.flush()
            stdin.channel.shutdown_write()
            raw = stdout.read(1048577)
            detail = stderr.read(4096).decode('utf-8', 'replace')
            if stdout.channel.recv_exit_status() != 0:
                raise RuntimeError('远端连接 robotd 失败：' + detail[-1000:])
            if len(raw) > 1048576:
                raise RuntimeError('robotd 响应过大')
            return rpc_result(raw)
        finally:
            stdin.close()
            stdout.close()
            stderr.close()

    def rpc(self, method, params):
        with self.lock:
            client, path = self.client, self.socket_path
        if not client or not client.get_transport() or not client.get_transport().is_active():
            raise RuntimeError('尚未连接机器人，或 SSH 已断开')
        return self._rpc(client, path, method, params)

    def status(self):
        with self.lock:
            telemetry, target = self.telemetry, self.target
            if telemetry is None:
                return {'connected': False, 'can_reconnect': True} if self._login else {'connected': False}
        started = time.monotonic()
        transport = telemetry.client.get_transport()
        try:
            if transport is None or not transport.is_active():
                raise ConnectionError('SSH transport is inactive')
            bus = telemetry.read()
        except Exception as error:
            if (isinstance(error, (TimeoutError, EOFError, ConnectionError))
                    or transport is None or not transport.is_active()):
                result = self._disconnect(expected_telemetry=telemetry)
                with self.lock:
                    retry = self._login is not None
                return {**result, 'can_reconnect': retry,
                        'reason': 'SSH 已断开，舵机可能仍在上力。请扶住机器人，并确认它已通电。'}
            raise
        with self.lock:
            if telemetry is not self.telemetry:
                raise RuntimeError('SSH 连接已切换，请重新读取反馈')
        return {'connected': True, 'target': target, 'bus': bus,
                'request_ms': round((time.monotonic() - started) * 1000)}

    def calibration(self):
        return self.rpc('robot.busCommand', {'action': 'calibration-status'})

    def _send_relax(self, client, path, commissioning):
        """发一次卸力。标定模式走总线指令，运动模式走 robot.relax，旧固件再互相兜底。"""
        first = ('robot.busCommand', {'action': 'relax'})
        second = ('robot.relax', {})
        if not commissioning:
            first, second = second, first
        try:
            return self._rpc(client, path, *first, timeout=RELAX_RPC_TIMEOUT)
        except RobotdRejected as error:
            message = str(error).lower()
            if not commissioning and not any(k in message for k in ('method', 'not found', 'unknown')):
                raise
            return self._rpc(client, path, *second, timeout=RELAX_RPC_TIMEOUT)

    def relax(self):
        """停止并卸力：不等任何锁，掉线会另建连接补发，回读确认扭矩后才算成功。"""
        with self.lock:
            self._relax_seq += 1
            client, path = self.client, self.socket_path
            telemetry, login = self.telemetry, self._login
            if client is None and login is None:
                raise RuntimeError('尚未连接机器人，卸力指令没有发出')
            self._relaxing += 1
        extra = None
        deadline = time.monotonic() + RELAX_DEADLINE
        try:
            recent = telemetry.recent_bus(max_age=2.0) if telemetry else None
            commissioning = isinstance(recent, dict) and recent.get('mode') == 'commissioning'
            rejected = 0
            while True:
                try:
                    transport = client.get_transport() if client else None
                    if transport is None or not transport.is_active():
                        client = None
                        if login is None:
                            raise RuntimeError('SSH 已断开')
                        if extra is not None:
                            extra.close()
                            extra = None
                        client = extra = self._open(login)[0]
                    reply = self._send_relax(client, path, commissioning)
                    break
                except HostKeyRequired as error:
                    raise RuntimeError(f'卸力指令没有发出：{error}') from error
                except RobotdRejected as error:
                    # 固件说没能确认断扭矩等情况，值得再试两次。
                    last, rejected = error, rejected + 1
                except RuntimeError as error:
                    last = error
                except Exception as error:
                    # 网络或通道故障：换一条新连接再发，重复卸力没有副作用。
                    last = error
                    if login is not None:
                        client = None
                if rejected >= 3 or login is None and client is None or time.monotonic() >= deadline:
                    raise RuntimeError(f'没有收到卸力回执，机器人可能仍在上力：{last or type(last).__name__}') from last
                time.sleep(0.3)
            if isinstance(reply, dict) and reply.get('accepted') is False:
                raise RuntimeError(f'robotd 拒绝卸力：{reply.get("reason") or "未说明原因"}')
            # accepted 只表示收到请求；标定模式的 torque=off 才是固件回读后的确认。
            confirmed = isinstance(reply, dict) and reply.get('torque') == 'off'
            sent = time.monotonic()
            until = sent + RELAX_CONFIRM
            while not confirmed:
                try:
                    confirmed = torque_off(self._rpc(client, path, 'robot.busStatus', {}, timeout=RELAX_RPC_TIMEOUT))
                except Exception:
                    pass
                # 部分固件的 busStatus 停在启动阶段，这时用实时通道里更新的反馈。
                latest, at = telemetry.last if telemetry else (None, 0.0)
                confirmed = confirmed or (at > sent and torque_off(latest))
                if confirmed or time.monotonic() >= until:
                    break
                time.sleep(0.2)
            return {'requested': True, 'confirmed': confirmed, 'torque': 'off' if confirmed else 'unknown'}
        finally:
            with self.lock:
                self._relaxing -= 1
            if extra is not None:
                extra.close()

    def command(self, data):
        if data.get('action') == 'relax':
            return self.relax()
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('已有操作进行中，请等待结果；卸力仍可用')
        try:
            return self._execute(data)
        finally:
            self.command_lock.release()

    def _commissioning_bus(self, data):
        if data.get('supported') is not True:
            raise ValueError('请先确认机器人已停止运动并可靠支撑')
        bus = self.rpc('robot.busStatus', {})
        if not isinstance(bus, dict) or bus.get('mode') != 'commissioning':
            raise ValueError('请先切换到 commissioning 标定模式')
        if not bus.get('last_sample'):
            with self.lock:
                telemetry = self.telemetry
            fresh = None
            if telemetry is not None:
                try:
                    fresh = telemetry.read()
                except Exception:
                    fresh = telemetry.recent_bus(max_age=0.6)
            if isinstance(fresh, dict) and fresh.get('mode') == 'commissioning' and fresh.get('last_sample'):
                bus = fresh
        return bus

    @staticmethod
    def _joint_id(data):
        ident = data.get('id')
        if type(ident) is not int or ident not in JOINTS:
            raise ValueError('请选择已配置的 MicroDuck 舵机 ID')
        return ident

    def _capture_params(self, data, bus):
        ident = self._joint_id(data)
        if bus.get('torque_off_pending') or bus.get('motion'):
            raise ValueError('robotd 正在卸力或执行动作中，请稍候再采集')
        direction = data.get('direction')
        if type(direction) is not int or direction not in (-1, 1):
            raise ValueError('方向必须是 -1 或 +1，请先测方向')
        angle = number(data.get('angle_deg'), '已知物理角度', -360, 360)
        low = number(data.get('min_deg'), '最小角度', -360, 360)
        high = number(data.get('max_deg'), '最大角度', -360, 360)
        if not low < high or not low <= angle <= high:
            raise ValueError('角度范围需满足 最小值 < 最大值，且包含已知角度')
        sample = bus.get('last_sample') or {}
        now, at = bus.get('updated_at_us'), sample.get('at_us')
        if type(now) not in (int, float) or type(at) not in (int, float) or not 0 <= now - at <= 500000:
            raise ValueError('总线反馈过期，无法采集；请检查供电和通信')
        rows = [r for r in sample.get('servos', []) if r.get('id') == ident]
        if (len(rows) != 1 or type(rows[0].get('position_raw')) is not int
                or not 0 <= rows[0]['position_raw'] <= 4095
                or (rows[0].get('joint') or rows[0].get('name')) != JOINTS[ident]):
            raise ValueError('选中舵机没有有效反馈，无法采集')
        return {'action': 'capture', 'id': ident, 'angle_deg': angle,
                'direction': direction, 'min_deg': low, 'max_deg': high}

    def _saved_joints(self):
        """读取机器人上的标定，返回 (完整回读, {id: 关节行})。"""
        status = self.calibration()
        calibration = status.get('calibration') if isinstance(status, dict) else None
        rows = calibration.get('joints') if isinstance(calibration, dict) else None
        if not isinstance(rows, list):
            raise ValueError('没有读到机器人现有标定，为避免误覆盖，本次没有写入')
        return status, {row.get('id'): row for row in rows if isinstance(row, dict)}

    @staticmethod
    def _check_direction(data, rows):
        # 固件给未标定关节的 direction 是占位值 +1，不能当作实测方向。
        if not (rows.get(data.get('id')) or {}).get('calibrated') and data.get('direction_measured') is not True:
            raise ValueError(f'{data.get("id")} 号还没有标定过，请先测方向再写入')

    def _execute(self, data):
        action = data.get('action')
        bus = self._commissioning_bus(data)
        if action == 'verify-imu':
            if data.get('confirmed') is not True:
                raise ValueError('需确认 IMU 安装方向已按固件说明核验')
            params = {'action': action, 'confirmed': True, 'mount_wxyz': []}
        elif action == 'capture':
            params = self._capture_params(data, bus)
            status, rows = self._saved_joints()
            self._check_direction(data, rows)
            self._backup(status)
        elif action == 'center-one':
            ident = self._joint_id(data)
            if data.get('unassembled') is not True:
                raise ValueError('转到中位前必须拆下舵盘并确认舵机未装入骨架')
            _, rows = self._saved_joints()
            if (rows.get(ident) or {}).get('calibrated') and data.get('calibrated_ack') != ident:
                raise ValueError(f'{ident} 号已经标定过，很可能装在机器人上。确实拆下来了，请输入编号再确认一次。')
            params = {'action': 'move', 'id': ident, 'position': 2048, 'duration_ms': 2000}
        else:
            raise ValueError('不支持的操作；本工具不提供直接行走或策略启用')
        return self.rpc('robot.busCommand', params)

    def command_batch(self, data):
        """整批只占一次操作锁；先全部检查再写，按下卸力会停在下一颗之前。"""
        if data.get('action') != 'capture-batch':
            raise ValueError('不支持的批量操作')
        items = data.get('joints')
        if not isinstance(items, list) or not 1 <= len(items) <= len(JOINTS):
            raise ValueError('批量标定必须包含 1 到 15 颗舵机')
        if not all(isinstance(item, dict) for item in items):
            raise ValueError('批量标定参数无效')
        ids = [self._joint_id(item) for item in items]
        if len(set(ids)) != len(ids):
            raise ValueError('批量标定里有重复的舵机 ID')
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('已有操作进行中，请等待结果；卸力仍可用')
        try:
            with self.lock:
                started = self._relax_seq
            bus = self._commissioning_bus(data)
            status, rows = self._saved_joints()
            for item in items:
                try:
                    self._check_direction(item, rows)
                    self._capture_params(item, bus)
                except ValueError as error:
                    raise ValueError(f'ID {item["id"]} 检查未通过，整组都没有写入：{error}') from error
            backup = self._backup(status)
            results = []
            for index, item in enumerate(items):
                try:
                    with self.lock:
                        if self._relax_seq != started:
                            raise ValueError('已按「停止并卸力」，剩余舵机不再写入')
                    params = self._capture_params(item, self._commissioning_bus(data))
                except Exception as error:
                    self._batch_failed(ids, index, error, False)
                try:
                    results.append(self.rpc('robot.busCommand', params))
                except RobotdRejected as error:
                    self._batch_failed(ids, index, error, False)
                except Exception as error:
                    self._batch_failed(ids, index, error, True)
            return {'saved': True, 'count': len(results), 'results': results, 'backup': backup}
        finally:
            self.command_lock.release()

    @staticmethod
    def _batch_failed(ids, index, error, unknown):
        def names(values):
            return '、'.join(str(value) for value in values)
        text = str(error) or ('等待机器人回复超时' if isinstance(error, TimeoutError) else type(error).__name__)
        parts = [f'批量标定停在第 {index + 1}/{len(ids)} 颗（ID {ids[index]}）：{text}']
        parts.append(f'已写入：{names(ids[:index])}' if index else '已写入：无')
        if unknown:
            parts.append(f'结果未知：{ids[index]}，以回读为准')
        if ids[index + (1 if unknown else 0):]:
            parts.append(f'未写入：{names(ids[index + (1 if unknown else 0):])}')
        raise BatchError('。'.join(parts), {
            'written': ids[:index], 'unknown': [ids[index]] if unknown else [],
            'pending': ids[index + (1 if unknown else 0):],
        }) from error

    # ───── 标定备份 ─────
    def _backup_prefix(self):
        with self.lock:
            target = self.target or 'robot'
        return re.sub(r'[^A-Za-z0-9_.-]', '_', target)

    def _backup(self, status):
        """写入前把完整标定存到本机；从未标定过就没有可备份的内容。"""
        rows = status['calibration']['joints']
        if not any(row.get('calibrated') for row in rows):
            return None
        prefix = self._backup_prefix()
        name = f'{prefix}--{time.strftime("%Y%m%d-%H%M%S")}-{time.time_ns() % 10**9:09d}.json'
        try:
            self.backup_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            path = self.backup_dir / name
            path.write_text(json.dumps({'calibration': status['calibration']}, ensure_ascii=False, indent=2),
                            encoding='utf-8')
            for old in sorted(self.backup_dir.glob(prefix + '--*.json'))[:-BACKUP_KEEP]:
                old.unlink()
        except OSError as error:
            raise ValueError(f'标定备份没能保存，本次没有写入：{error}') from error
        return name

    def _read_backup(self, name):
        if not isinstance(name, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,400}\.json', name) or name.startswith('.'):
            raise ValueError('备份名称无效')
        if not name.startswith(self._backup_prefix() + '--'):
            raise ValueError('这份备份不属于当前连接的机器人')
        try:
            rows = json.loads((self.backup_dir / name).read_text(encoding='utf-8'))['calibration']['joints']
            return {row['id']: row for row in rows if row.get('calibrated')}
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            raise ValueError('备份文件读不出来') from error

    def backups(self):
        found = []
        for path in sorted(self.backup_dir.glob(self._backup_prefix() + '--*.json'), reverse=True):
            try:
                count = len(self._read_backup(path.name))
            except ValueError:
                continue
            found.append({'name': path.name, 'saved_at': int(path.stat().st_mtime), 'calibrated': count})
        return {'backups': found}

    def restore(self, data):
        """用固件自己的 capture 把零位、方向和限位写回备份值，逐颗核对回读。"""
        wanted = self._read_backup(data.get('name'))
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('已有操作进行中，请等待结果；卸力仍可用')
        try:
            with self.lock:
                started = self._relax_seq
            self._commissioning_bus(data)
            status, rows = self._saved_joints()
            keys = ('zero_raw', 'direction', 'min_rad', 'max_rad')

            def same(row, target):
                return bool(row) and row.get('calibrated') is True and all(
                    isinstance(row.get(k), (int, float)) and abs(row[k] - target[k]) < 1e-6 for k in keys)
            try:
                todo = [ident for ident in JOINTS if ident in wanted and not same(rows.get(ident), wanted[ident])]
            except (KeyError, TypeError) as error:
                raise ValueError('备份内容不完整，没有写入') from error
            if not todo:
                return {'restored': 0, 'message': '当前标定和这份备份一致，不需要恢复'}
            self._backup(status)
            for index, ident in enumerate(todo):
                target = wanted[ident]
                unknown = False
                try:
                    for _ in range(3):
                        with self.lock:
                            if self._relax_seq != started:
                                raise ValueError('已按「停止并卸力」，剩余舵机不再恢复')
                        bus = self._commissioning_bus(data)
                        low, high = math.degrees(target['min_rad']), math.degrees(target['max_rad'])
                        raw = next((r.get('position_raw') for r in (bus.get('last_sample') or {}).get('servos', [])
                                    if r.get('id') == ident), None)
                        if type(raw) is not int:
                            raise ValueError('没有有效反馈')
                        angle = target['direction'] * (raw - target['zero_raw']) * 360 / 4096
                        if not low <= angle <= high:
                            raise ValueError('当前位置不在备份的限位内，请先把这颗关节掰回零位附近')
                        params = self._capture_params({'id': ident, 'angle_deg': angle, 'direction': target['direction'],
                                                       'min_deg': low, 'max_deg': high}, bus)
                        unknown = True
                        try:
                            self.rpc('robot.busCommand', params)
                        except RobotdRejected:
                            unknown = False
                            raise
                        if same(self._saved_joints()[1].get(ident), target):
                            unknown = False
                            break
                    else:
                        raise RuntimeError('写入后零位和备份对不上，关节可能在动，请扶稳后重试')
                except Exception as error:
                    self._batch_failed(todo, index, error, unknown)
            return {'restored': len(todo), 'message': f'已从备份恢复 {len(todo)} 颗，并逐颗核对'}
        finally:
            self.command_lock.release()
