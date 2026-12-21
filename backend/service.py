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


def rpc_result(raw):
    reply = json.loads(raw)
    if reply.get('id') != 1 or reply.get('jsonrpc') != '2.0':
        raise RuntimeError('robotd 响应格式不匹配')
    if reply.get('error'):
        raise RuntimeError(str(reply['error'].get('message', 'robotd 拒绝请求')))
    if 'result' not in reply:
        raise RuntimeError('robotd 响应缺少 result')
    return reply['result']


class BusTelemetry:
    """One read-only SSH channel per login, independent of command channels."""

    def __init__(self, client, path):
        self.client = client
        self.path = path
        self.lock = threading.Lock()
        self.stdin = self.stdout = None
        self.last_bus = None
        self.last_bus_at = 0.0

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
                self.last_bus = bus
                self.last_bus_at = time.monotonic()
                return bus
            except Exception:
                if self.stdin is not None:
                    self.stdin.channel.close()
                    self.stdin = self.stdout = None
                raise

    def recent_bus(self, max_age=0.5):
        with self.lock:
            if isinstance(self.last_bus, dict) and time.monotonic() - self.last_bus_at <= max_age:
                return self.last_bus
            return None

    def close(self):
        with self.lock:
            if self.stdin is not None:
                try:
                    self.stdin.channel.close()
                except Exception:
                    pass
                self.stdin = self.stdout = None
            self.last_bus = None
            self.last_bus_at = 0.0


class HostKeyRequired(Exception):
    def __init__(self, fingerprint):
        self.fingerprint = fingerprint
        super().__init__('请核对机器人 SSH 主机指纹后确认连接')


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
    def __init__(self, known_hosts=None):
        # The source tree may be owned by the launcher or a sandbox account on
        # Windows.  Keep the SSH host-key cache in the current user's profile
        # so a normal desktop launch can always update it.
        # TEMP is writable in the packaged Windows launcher even when the
        # extracted project directory is owned by the sandbox installer.
        default_state = Path(os.environ.get('TEMP') or os.environ.get('TMP') or Path.cwd()) / 'hello-microduck' / 'known_hosts'
        self.known_hosts = Path(known_hosts or default_state)
        self.client = None
        self.telemetry = None
        self.target = None
        self.socket_path = '/run/robotd.sock'
        self._sudo_password = None
        self.lock = threading.RLock()
        self.command_lock = threading.Lock()

    def connect(self, data):
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('操作进行中，不能更换连接目标')
        try:
            return self._connect(data)
        finally:
            self.command_lock.release()

    def _connect(self, data):
        import paramiko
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
        client = paramiko.SSHClient()
        client.load_system_host_keys()
        if self.known_hosts.exists():
            client.load_host_keys(str(self.known_hosts))
        new_keys = []

        class VerifyKey(paramiko.MissingHostKeyPolicy):
            def missing_host_key(policy, connection, hostname, key):
                new_keys.append((hostname, key))

        client.set_missing_host_key_policy(VerifyKey())
        try:
            try:
                client.connect(host, port=port, username=user, password=password or None,
                               allow_agent=not bool(password), look_for_keys=not bool(password),
                               timeout=8, auth_timeout=10, banner_timeout=8)
            except (OSError, paramiko.SSHException) as error:
                raise RobotConnectionError(explain_ssh_failure(error, host, port)) from error
            # Connection is reported only after a real robotd request succeeds.
            try:
                client.get_transport().set_keepalive(10)
                report = self._rpc(client, path, 'robot.busStatus', {})
                if not isinstance(report, dict):
                    raise RuntimeError('robotd 返回了无效总线状态')
            except (OSError, RuntimeError, ValueError, paramiko.SSHException) as error:
                raise RobotConnectionError(
                    f'SSH 已登录，但读取 robotd 失败。请检查机器人上的 robotd 服务和套接字 {path}。\n{error}'
                ) from error
            if new_keys:
                self.known_hosts.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                for hostname, key in new_keys:
                    client.get_host_keys().add(hostname, key.get_name(), key)
                client.save_host_keys(str(self.known_hosts))
                self.known_hosts.chmod(0o600)
            with self.lock:
                old, self.client = self.client, client
                old_telemetry = self.telemetry
                self.telemetry = BusTelemetry(client, path)
                self.target, self.socket_path = target, path
                self._sudo_password = password or None
            if old_telemetry:
                old_telemetry.close()
            if old:
                old.close()
            return {'connected': True, 'target': target, 'bus': report}
        except Exception:
            client.close()
            raise

    def disconnect(self):
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('连接或操作进行中；如需停止运动，请先点击卸力')
        try:
            return self._disconnect()
        finally:
            self.command_lock.release()

    def _disconnect(self, expected_telemetry=None):
        with self.lock:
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

    def _relax_via_rpc(self, client, path):
        # Newer robotd exposes torque-off as robot.relax. Older Feetech
        # builds used the commissioning bus command. Prefer the direct RPC
        # because it is specifically allowed while motion is running, and
        # only fall back when that method is absent.
        try:
            return self._rpc(client, path, 'robot.relax', {})
        except RuntimeError as error:
            message = str(error).lower()
            if 'method' not in message and 'not found' not in message and 'unknown' not in message:
                raise
            return self._rpc(client, path, 'robot.busCommand', {'action': 'relax'})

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
                    self._relax_via_rpc(client, path)
                    bus = self._rpc(client, path, 'robot.busStatus', {})
                return {'switched': False, 'already': True, 'mode': target, 'bus': bus}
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
            return {'switched': True, 'already': False, 'mode': target, 'bus': bus}
        finally:
            self.command_lock.release()

    @staticmethod
    def _rpc(client, path, method, params):
        command = 'python3 -c ' + shlex.quote(REMOTE)
        stdin, stdout, stderr = client.exec_command(command, timeout=18)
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
                return {'connected': False}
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
                return {**result, 'reason': 'SSH 已断开。请确认机器人已通电，然后重连。'}
            raise
        with self.lock:
            if telemetry is not self.telemetry:
                raise RuntimeError('SSH 连接已切换，请重新读取反馈')
        return {'connected': True, 'target': target, 'bus': bus,
                'request_ms': round((time.monotonic() - started) * 1000)}

    def calibration(self):
        return self.rpc('robot.busCommand', {'action': 'calibration-status'})

    def command(self, data):
        action = data.get('action')
        if action == 'relax':
            # In commissioning mode, robot.busCommand {action: relax} interrupts
            # bus motion and confirms torque-off; in motion mode, robot.relax is
            # the direct RPC allowed while control is running.
            with self.lock:
                telemetry = self.telemetry
            recent = telemetry.recent_bus(max_age=2.0) if telemetry and hasattr(telemetry, 'recent_bus') else None
            if isinstance(recent, dict) and recent.get('mode') == 'commissioning':
                try:
                    return self.rpc('robot.busCommand', {'action': 'relax'})
                except RuntimeError:
                    return self.rpc('robot.relax', {})
            try:
                return self.rpc('robot.relax', {})
            except RuntimeError as error:
                message = str(error).lower()
                if 'method' not in message and 'not found' not in message and 'unknown' not in message:
                    raise
                return self.rpc('robot.busCommand', {'action': 'relax'})
        if not self.command_lock.acquire(blocking=False):
            raise RuntimeError('已有操作进行中，请等待结果；卸力仍可用')
        try:
            if data.get('supported') is not True:
                raise ValueError('请先确认机器人已停止运动并可靠支撑')
            bus = self.rpc('robot.busStatus', {})
            if bus.get('mode') != 'commissioning':
                raise ValueError('robotd 必须已处于 commissioning 标定模式；本工具不会自动切换服务')
            if not bus.get('last_sample'):
                with self.lock:
                    telemetry = self.telemetry
                fresh_bus = None
                if telemetry is not None:
                    if hasattr(telemetry, 'read'):
                        try:
                            fresh_bus = telemetry.read()
                        except Exception:
                            fresh_bus = None
                    if (not (isinstance(fresh_bus, dict) and fresh_bus.get('last_sample'))
                            and hasattr(telemetry, 'recent_bus')):
                        fresh_bus = telemetry.recent_bus(max_age=0.6)
                if (isinstance(fresh_bus, dict) and fresh_bus.get('mode') == 'commissioning'
                        and fresh_bus.get('last_sample')):
                    bus = fresh_bus
            if action == 'verify-imu':
                if data.get('confirmed') is not True:
                    raise ValueError('需确认 IMU 安装方向已按固件说明核验')
                params = {'action': action, 'confirmed': True, 'mount_wxyz': []}
            else:
                ident = data.get('id')
                if type(ident) is not int or ident not in JOINTS:
                    raise ValueError('请选择已配置的 MicroDuck 舵机 ID')
                if action == 'capture':
                    if bus.get('torque_off_pending') is True or bus.get('motion'):
                        raise ValueError('robotd 正在卸力或执行动作中，请稍候再采集')
                    direction = data.get('direction')
                    if type(direction) is not int or direction not in (-1, 1):
                        raise ValueError('方向必须是 -1 或 +1，请按装配测量填写')
                    angle = number(data.get('angle_deg'), '已知物理角度', -360, 360)
                    low = number(data.get('min_deg'), '最小角度', -360, 360)
                    high = number(data.get('max_deg'), '最大角度', -360, 360)
                    if not low < high or not low <= angle <= high:
                        raise ValueError('角度范围需满足 最小值 < 最大值，且包含已知角度')
                    sample = bus.get('last_sample') or {}
                    now, at = bus.get('updated_at_us'), sample.get('at_us')
                    if (type(now) not in (int, float) or type(at) not in (int, float)
                            or not 0 <= now - at <= 500000):
                        raise ValueError('总线反馈过期，无法采集；请检查供电和通信')
                    rows = [r for r in sample.get('servos', []) if r.get('id') == ident]
                    if (len(rows) != 1 or type(rows[0].get('position_raw')) is not int
                            or not 0 <= rows[0]['position_raw'] <= 4095
                            or (rows[0].get('joint') or rows[0].get('name')) != JOINTS[ident]):
                        raise ValueError('选中舵机没有有效反馈，无法采集')
                    params = {'action': action, 'id': ident, 'angle_deg': angle,
                              'direction': direction, 'min_deg': low, 'max_deg': high}
                elif action == 'center-one':
                    if data.get('unassembled') is not True:
                        raise ValueError('转到中位前必须拆下舵盘并确认舵机未装入骨架')
                    params = {'action': 'move', 'id': ident, 'position': 2048, 'duration_ms': 2000}
                else:
                    raise ValueError('不支持的操作；本工具不提供直接行走或策略启用')
            return self.rpc('robot.busCommand', params)
        finally:
            self.command_lock.release()

    def command_batch(self, data):
        """Write a group of real servo calibrations through robotd.

        Each item is validated and sent through the same single-joint path as
        the individual button. A failure stops the batch and leaves the
        already acknowledged items reported to the caller.
        """
        if data.get('action') != 'capture-batch':
            raise ValueError('不支持的批量操作')
        items = data.get('joints')
        if not isinstance(items, list) or not 1 <= len(items) <= len(JOINTS):
            raise ValueError('批量标定必须包含 1 到 15 颗舵机')
        results = []
        succeeded_ids = []
        for index, item in enumerate(items):
            if not isinstance(item, dict):
                raise ValueError(f'第 {index + 1} 项标定参数无效')
            payload = dict(item)
            payload['action'] = 'capture'
            try:
                result = self.command(payload)
            except (ValueError, RuntimeError) as error:
                suffix = (f'；此前已写入 {len(succeeded_ids)} 颗（ID {",".join(str(i) for i in succeeded_ids)}）'
                          if succeeded_ids else '')
                raise type(error)(f'第 {index + 1}/{len(items)} 颗（ID {item.get("id")}）标定失败：{error}{suffix}') from error
            results.append(result)
            succeeded_ids.append(payload.get('id'))
        return {'saved': True, 'count': len(results), 'results': results}
