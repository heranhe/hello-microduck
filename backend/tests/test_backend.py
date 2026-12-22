import errno
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.client import HTTPConnection
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from service import (BUS_MONITOR, BatchError, BusTelemetry, HostKeyChanged, HostKeyRequired, JOINTS, REMOTE,
                     RobotConnectionError, RobotdRejected, RobotService, SERVICE_SCRIPT, SudoPasswordRequired,
                     default_state_dir, fingerprint)
from server import make_handler
from http.server import ThreadingHTTPServer


# 测试不碰真实用户目录里的指纹和标定备份
STATE = tempfile.TemporaryDirectory()
os.environ['HELLO_MICRODUCK_STATE'] = STATE.name


def saved(*ids, **extra):
    rows = [{'id': i, 'name': n, 'calibrated': not ids or i in ids, 'zero_raw': 2048, 'direction': 1,
             'min_rad': -1.0, 'max_rad': 1.0, **extra} for i, n in JOINTS.items()]
    return {'calibration': {'joints': rows}}


def full_report(position=2050):
    bus = report()
    bus['torque_state'] = 'off'
    bus['last_sample']['servos'] = [{'id': i, 'joint': n, 'position_raw': position} for i, n in JOINTS.items()]
    return bus


def report():
    return {'mode': 'commissioning', 'updated_at_us': 1000000,
            'last_sample': {'at_us': 900000, 'servos': [
                {'id': 20, 'joint': JOINTS[20], 'position_raw': 2050}]}}


class CommandTests(unittest.TestCase):
    def setUp(self):
        self.service = RobotService()
        self.calls = []
        self.bus = report()
        def rpc(method, params):
            self.calls.append((method, params))
            if params.get('action') == 'calibration-status':
                return self.calibration
            return self.bus if method == 'robot.busStatus' else {'saved': True}
        self.calibration = saved()
        self.service.rpc = rpc
        self.data = {'action': 'capture', 'supported': True, 'id': 20,
                     'angle_deg': 0, 'direction': -1, 'min_deg': -20, 'max_deg': 25}

    def test_capture_sends_verified_parameters_to_real_firmware_api(self):
        self.assertEqual(self.service.command(self.data), {'saved': True})
        self.assertEqual(self.calls[-1], ('robot.busCommand', {
            'action':'capture','id':20,'angle_deg':0,'direction':-1,'min_deg':-20,'max_deg':25}))

    def test_bad_input_never_reaches_write(self):
        for overrides in [{'supported':False}, {'id':1}, {'id':True}, {'direction':True},
                          {'angle_deg':float('nan')}, {'min_deg':30}, {'action':'run-shell'}, {'direction':0}]:
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                self.service.command({**self.data, **overrides})
        self.assertFalse(any(p.get('action') in ('capture', 'move') for _, p in self.calls))

    def test_wrong_mode_stale_and_mismatched_sample_refuse_capture(self):
        for mutate in [lambda b:b.update(mode='motion'),
                       lambda b:b['last_sample'].update(at_us=1),
                       lambda b:b['last_sample']['servos'][0].update(joint='right_knee'),
                       lambda b:b['last_sample']['servos'][0].update(position_raw=-1),
                       lambda b:b['last_sample']['servos'].clear()]:
            self.bus=report(); mutate(self.bus)
            with self.assertRaises(ValueError): self.service.command(self.data)
        self.assertFalse(any(p.get('action') in ('capture', 'move') for _, p in self.calls))

    def test_move_requires_unassembled_and_only_single_joint(self):
        data={'action':'center-one','id':20,'supported':True}
        with self.assertRaises(ValueError): self.service.command(data)
        with self.assertRaisesRegex(ValueError, '已经标定过'):
            self.service.command({**data, 'unassembled': True})
        self.assertFalse(any(p.get('action') == 'move' for _, p in self.calls))
        self.service.command({**data, 'unassembled': True, 'calibrated_ack': 20})
        self.assertEqual(self.calls[-1][1], {'action':'move','id':20,'position':2048,'duration_ms':2000})
        self.calibration = saved(21)
        self.service.command({**data, 'unassembled': True})
        self.assertEqual(self.calls[-1][1]['action'], 'move')

    def test_placeholder_direction_is_refused_until_measured(self):
        self.calibration = saved(21)
        with self.assertRaisesRegex(ValueError, '先测方向'):
            self.service.command(self.data)
        self.service.command({**self.data, 'direction_measured': True})
        self.assertEqual(self.calls[-1][1]['action'], 'capture')

    def test_relax_bypasses_busy_lock_but_other_commands_do_not(self):
        self.service.command_lock.acquire()
        try:
            with self.assertRaises(RuntimeError): self.service.command(self.data)
            self.service.client = Mock()
            self.service._rpc = Mock(return_value={'torque': 'off'})
            self.assertTrue(self.service.command({'action':'relax'})['confirmed'])
            self.assertEqual(self.service._rpc.call_args.args[2:], ('robot.relax', {}))
            with self.assertRaises(RuntimeError): self.service.disconnect()
            with self.assertRaises(RuntimeError): self.service.connect({})
        finally:self.service.command_lock.release()

    def test_failed_write_is_not_retried(self):
        self.service.rpc=Mock(side_effect=[report(),saved(),TimeoutError('unknown result')])
        with self.assertRaises(TimeoutError):self.service.command(self.data)
        self.assertEqual(self.service.rpc.call_count,3)
        self.assertFalse(self.service.command_lock.locked())

    def test_imu_confirmation_is_explicit(self):
        data={'action':'verify-imu','supported':True}
        with self.assertRaises(ValueError):self.service.command(data)
        self.service.command({**data,'confirmed':True})
        self.assertEqual(self.calls[-1][1],{'action':'verify-imu','confirmed':True,'mount_wxyz':[]})


class RelayTests(unittest.TestCase):
    @unittest.skipUnless(hasattr(socket, 'AF_UNIX'), 'Unix robot socket relay')
    def test_bus_monitor_reuses_one_robotd_connection_for_multiple_samples(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            path = str(Path(tmp) / 'robotd.sock')
            listener.bind(path)
            listener.listen(4)
            requests = []

            def serve(conn):
                # 监控脚本开两条连接（原始流和状态），先后不定，按 method 分别回复。
                with conn, conn.makefile('rb') as reader:
                    for line in reader:
                        request = json.loads(line)
                        if request['method'] == 'robot.rawSubscribe':
                            reply = {'jsonrpc': '2.0', 'id': request['id'], 'error': {'message': 'method not found'}}
                        else:
                            reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {'frame': len(requests)}}
                            requests.append((conn.fileno(), request))
                        conn.sendall((json.dumps(reply) + '\n').encode())

            def accept():
                while True:
                    try:
                        conn = listener.accept()[0]
                    except OSError:
                        return
                    threading.Thread(target=serve, args=(conn,), daemon=True).start()

            threading.Thread(target=accept, daemon=True).start()
            process = subprocess.run([sys.executable, '-u', '-c', BUS_MONITOR, path], input='\n' * 3,
                                     capture_output=True, text=True, timeout=5)
            self.assertEqual(process.returncode, 0, process.stderr)
            self.assertEqual([json.loads(line)['result']['frame'] for line in process.stdout.splitlines()], [0, 1, 2])
            self.assertEqual([request['method'] for _, request in requests], ['robot.busStatus'] * 3)
            self.assertEqual(len({conn for conn, _ in requests}), 1)

    def test_status_reuses_ssh_channel_and_reopens_after_a_broken_reply(self):
        client = Mock()
        writer, reader, next_writer = Mock(), Mock(), Mock()
        line = json.dumps({'jsonrpc': '2.0', 'id': 1, 'result': report()}) + '\n'
        reader.readline.side_effect = [line, line, '']
        client.exec_command.side_effect = [(writer, reader, Mock()), (next_writer, io.StringIO(line), Mock())]
        service = RobotService()
        service.client = client
        service.telemetry = BusTelemetry(client, '/run/robotd.sock')
        for _ in range(2):
            self.assertEqual(service.status()['bus'], report())
        client.exec_command.assert_called_once()
        with self.assertRaisesRegex(RuntimeError, '实时反馈通道已中断'):
            service.status()
        writer.channel.close.assert_called_once()
        self.assertEqual(service.status()['bus'], report())
        self.assertEqual(client.exec_command.call_count, 2)
        self.assertEqual(writer.flush.call_count, 3)

    def test_status_reports_disconnect_after_ssh_loss_and_discards_the_session(self):
        for active in (False, True):
            with self.subTest(active=active):
                client, telemetry = Mock(), Mock()
                client.get_transport.return_value.is_active.return_value = active
                telemetry.client = client
                telemetry.read.side_effect = TimeoutError('robot stopped responding')
                service = RobotService()
                service.client, service.telemetry = client, telemetry
                service.target = 'radxa@fixture.local'

                status = service.status()
                self.assertFalse(status['connected'])
                self.assertIn('SSH 已断开', status['reason'])
                self.assertEqual(telemetry.read.call_count, int(active))
                self.assertEqual(service.status(), {'connected': False})
                self.assertIsNone(service.target)
                client.close.assert_called_once()

    @unittest.skipUnless(hasattr(socket, 'AF_UNIX'), 'Unix robot socket relay')
    def test_remote_agent_round_trip_with_unix_robotd_fixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=str(Path(tmp)/'robotd.sock')
            listener=socket.socket(socket.AF_UNIX);listener.bind(path);listener.listen(1)
            requests=[]
            def robot():
                with listener.accept()[0] as conn:
                    request=json.loads(conn.makefile('rb').readline());requests.append(request)
                    conn.sendall((json.dumps({'jsonrpc':'2.0','id':request['id'],'result':report()})+'\n').encode())
                listener.close()
            worker=threading.Thread(target=robot);worker.start()
            request={'jsonrpc':'2.0','id':1,'method':'robot.busStatus','params':{}}
            process=subprocess.run([sys.executable,'-c',REMOTE],input=json.dumps({'socket':path,'request':request}),capture_output=True,text=True,timeout=5)
            worker.join(2)
            self.assertEqual(process.returncode,0,process.stderr)
            self.assertEqual(json.loads(process.stdout)['result'],report())
            self.assertEqual(requests,[request])

    def test_rpc_error_and_wrong_id_cannot_look_successful(self):
        for reply in [{'jsonrpc':'2.0','id':1,'error':{'message':'commissioning required'}},
                      {'jsonrpc':'2.0','id':2,'result':{}}, {'jsonrpc':'2.0','id':1}, 'text']:
            client=Mock();stdin=Mock();stdout=Mock();stderr=Mock()
            stdout.read.return_value=json.dumps(reply).encode();stdout.channel.recv_exit_status.return_value=0
            stderr.read.return_value=b'';client.exec_command.return_value=(stdin,stdout,stderr)
            with self.assertRaises(RuntimeError):RobotService._rpc(client,'/run/robotd.sock','robot.busStatus',{})
            self.assertEqual(client.exec_command.call_count,1)
            self.assertIn('robot.busStatus',stdin.write.call_args.args[0])


class HostKeyTests(unittest.TestCase):
    def fixture(self, presented, trusted=None):
        """模拟 paramiko 的核对顺序：系统记录、自己的记录，都没有才问策略。"""
        import paramiko
        client, own = Mock(), paramiko.HostKeys()
        client.get_host_keys.return_value = own
        client.load_host_keys.side_effect = own.load

        def connect(host, **kwargs):
            known = own.lookup(host)
            if known is None:
                client.set_missing_host_key_policy.call_args.args[0].missing_host_key(client, host, presented)
            elif known[presented.get_name()] != presented:
                raise paramiko.BadHostKeyException(host, presented, known[presented.get_name()])
            client.authenticated = kwargs['password']
        client.connect.side_effect = connect
        client.authenticated = None
        return client

    def test_unknown_key_needs_confirmation_before_the_password_is_sent(self):
        import paramiko
        key = paramiko.RSAKey.generate(1024)
        client = self.fixture(key)
        with tempfile.TemporaryDirectory() as tmp, patch('paramiko.SSHClient', return_value=client):
            path = Path(tmp) / 'known_hosts'
            service = RobotService(path)
            service._rpc = Mock(return_value=report())
            data = {'target': 'radxa@duck.local', 'password': 'secret'}
            with self.assertRaises(HostKeyRequired) as raised:
                service.connect(data)
            self.assertEqual(raised.exception.fingerprint, fingerprint(key))
            self.assertIsNone(client.authenticated)
            self.assertFalse(path.exists())
            service.connect({**data, 'fingerprint': fingerprint(key)})
            self.assertEqual(client.authenticated, 'secret')
            self.assertIn('duck.local', path.read_text())
            self.assertNotIn('secret', path.read_text())

    def test_changed_key_reports_both_fingerprints_and_can_be_replaced(self):
        import paramiko
        old, new = paramiko.RSAKey.generate(1024), paramiko.RSAKey.generate(1024)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'known_hosts'
            stored = paramiko.HostKeys()
            stored.add('duck.local', old.get_name(), old)
            stored.save(str(path))
            service = RobotService(path)
            service._rpc = Mock(return_value=report())
            data = {'target': 'radxa@duck.local', 'password': 'secret'}
            with patch('paramiko.SSHClient', return_value=self.fixture(new)), self.assertRaises(HostKeyChanged) as raised:
                service.connect(data)
            self.assertEqual((raised.exception.previous, raised.exception.fingerprint), (fingerprint(old), fingerprint(new)))
            with patch('paramiko.SSHClient', return_value=self.fixture(new)):
                service.connect({**data, 'fingerprint': fingerprint(new), 'replace_host_key': True})
            saved_keys = paramiko.HostKeys(str(path)).lookup('duck.local')
            self.assertEqual(saved_keys[new.get_name()], new)

    def test_failed_robotd_probe_does_not_save_new_key(self):
        import paramiko
        key = paramiko.RSAKey.generate(1024)
        client = self.fixture(key)
        with tempfile.TemporaryDirectory() as tmp, patch('paramiko.SSHClient', return_value=client):
            path = Path(tmp) / 'known_hosts'
            service = RobotService(path)
            service._rpc = Mock(side_effect=RuntimeError('no socket'))
            with self.assertRaisesRegex(RobotConnectionError, 'SSH 已登录，但读取 robotd 失败'):
                service.connect({'target': 'radxa@duck.local', 'fingerprint': fingerprint(key)})
            self.assertFalse(path.exists())
            self.assertIsNone(service.client)
            client.close.assert_called()

    def test_state_lives_in_the_user_profile_not_the_project(self):
        with patch.dict(os.environ, {'HELLO_MICRODUCK_STATE': '', 'XDG_CONFIG_HOME': ''}):
            folder = default_state_dir()
        self.assertEqual(folder.name, 'hello-microduck')
        self.assertNotEqual(folder, Path.cwd() / 'hello-microduck')
        self.assertTrue(folder.is_absolute())


class ConnectionErrorTests(unittest.TestCase):
    def test_ssh_failures_explain_the_stage_and_only_suggest_power_checks_when_relevant(self):
        import paramiko
        from paramiko.ssh_exception import NoValidConnectionsError

        windows_error = PermissionError(errno.EACCES, 'access denied')
        windows_error.winerror = 10013
        address = ('192.168.31.37', 22)
        cases = [
            (windows_error, 'WinError 10013', True),
            (NoValidConnectionsError({address: windows_error}), 'WinError 10013', True),
            (NoValidConnectionsError({address: ConnectionRefusedError(errno.ECONNREFUSED, 'refused')}), '拒绝连接', True),
            (socket.timeout('timed out'), '无法连接机器人 SSH', True),
            (socket.gaierror(socket.EAI_NONAME, 'unknown host'), '找不到主机', True),
            (paramiko.AuthenticationException('invalid credentials'), 'SSH 认证失败', False),
        ]
        for failure, expected, power_check in cases:
            with self.subTest(expected=expected), patch('paramiko.SSHClient') as factory:
                client = factory.return_value
                client.get_host_keys.return_value = paramiko.HostKeys()
                client.connect.side_effect = failure
                service = RobotService()
                service._rpc = Mock()
                with self.assertRaisesRegex(RobotConnectionError, expected) as raised:
                    service.connect({'target': 'radxa@192.168.31.37'})
                self.assertEqual('主板已通电' in str(raised.exception), power_check)
                client.close.assert_called_once()
                service._rpc.assert_not_called()
                self.assertIsNone(service.client)


class HTTPTests(unittest.TestCase):
    def setUp(self):
        self.service=Mock();self.service.status.return_value={'connected':False}
        self.service.command.return_value={'torque':'off'}
        self.server=ThreadingHTTPServer(('127.0.0.1',0),make_handler(self.service,'test-token'))
        self.thread=threading.Thread(target=self.server.serve_forever,daemon=True);self.thread.start()
        self.origin='http://127.0.0.1:%s'%self.server.server_port

    def tearDown(self):self.server.shutdown();self.server.server_close();self.thread.join()

    def request(self,path,body=None,headers=None):
        conn=HTTPConnection('127.0.0.1',self.server.server_port,timeout=3)
        conn.request('GET' if body is None else 'POST',path,body=None if body is None else json.dumps(body),headers=headers or {})
        response=conn.getresponse();data=response.read();status=response.status;head=dict(response.getheaders());conn.close()
        return status,data,head

    def valid_headers(self):return {'Origin':self.origin,'X-Session-Token':'test-token','Content-Type':'application/json'}

    def test_static_session_and_real_disconnected_status(self):
        status,body,headers=self.request('/')
        self.assertEqual(status,200);self.assertIn('MicroDuck 本机标定'.encode(),body)
        self.assertIn("frame-ancestors 'none'",headers['Content-Security-Policy'])
        status,body,_=self.request('/api/session');self.assertEqual(json.loads(body)['mode'],'real')
        status,body,_=self.request('/api/status',{},self.valid_headers())
        self.assertEqual(status,200);self.assertEqual(json.loads(body)['result'],{'connected':False})

    def test_console_serves_one_guide_with_local_assets_and_no_demo_routes(self):
        status, body, headers = self.request('/')
        self.assertEqual(status, 200)
        self.assertIn(b'<script src="/live.js"></script>', body)
        self.assertIn('>体验演示</button>'.encode(), body)
        self.assertNotIn(b'<iframe', body)
        self.assertNotIn(b'https://cdn.jsdelivr.net', body)
        self.assertNotIn(b'https://fonts.googleapis.com', body)
        self.assertIn('摄像头与 ToF'.encode(), body)
        self.assertIn(b'"three":"/three/three.module.min.js"', body)
        csp = headers['Content-Security-Policy']
        nonce = csp.split("'nonce-")[1].split("'")[0]
        self.assertIn(('nonce="' + nonce + '"').encode(), body)
        self.assertIn("connect-src 'self'", csp)
        for path in ('/live.js', '/three/three.module.min.js', '/three/utils/BufferGeometryUtils.js', '/three/environments/RoomEnvironment.js'):
            self.assertEqual(self.request(path)[0], 200)
        for path in ('/index.html', '/preview/', '/app.js', '/style.css'):
            self.assertEqual(self.request(path)[0], 404)

    def test_cross_origin_missing_token_and_rebinding_are_rejected(self):
        for headers in [{}, {**self.valid_headers(),'Origin':'https://attacker.example'},
                        {**self.valid_headers(),'X-Session-Token':'wrong'},
                        {**self.valid_headers(),'Host':'attacker.example'},
                        {**self.valid_headers(),'Sec-Fetch-Site':'cross-site'}]:
            self.assertEqual(self.request('/api/command',{'action':'relax'},headers)[0],403)
        self.service.command.assert_not_called()
        self.assertEqual(self.request('/api/session',headers={'Host':'attacker.example'})[0],403)

    def test_invalid_payload_and_unknown_routes_never_execute(self):
        self.assertEqual(self.request('/api/command',[],self.valid_headers())[0],400)
        self.assertEqual(self.request('/api/command',{}, {**self.valid_headers(),'Content-Type':'text/plain'})[0],400)
        self.assertEqual(self.request('/api/shell',{},self.valid_headers())[0],404)
        self.assertEqual(self.request('/../../service.py')[0],404)
        self.service.command.assert_not_called()

    def test_backend_error_is_visible_and_only_sent_once(self):
        self.service.command.side_effect=RuntimeError('firmware method unavailable')
        status,body,_=self.request('/api/command',{'action':'relax'},self.valid_headers())
        self.assertEqual(status,502);self.assertIn('firmware method unavailable',json.loads(body)['error'])
        self.service.command.assert_called_once()

    def test_batch_details_timeouts_and_changed_host_keys_reach_the_page(self):
        self.service.command_batch.side_effect = BatchError('停在第 2 颗', {'written': [20], 'unknown': [21], 'pending': []})
        status, body, _ = self.request('/api/command-batch', {'x': 1}, self.valid_headers())
        self.assertEqual((status, json.loads(body)['batch']['written']), (502, [20]))
        self.service.command.side_effect = TimeoutError()
        self.assertIn('超时', json.loads(self.request('/api/command', {'x': 1}, self.valid_headers())[1])['error'])
        self.service.connect.side_effect = HostKeyChanged('SHA256:new', 'SHA256:old')
        status, body, _ = self.request('/api/connect', {'x': 1}, self.valid_headers())
        self.assertEqual((status, json.loads(body)['previous_fingerprint']), (409, 'SHA256:old'))

    def test_localhost_redirects_to_the_fixed_address(self):
        port = self.server.server_port
        status, _, headers = self.request('/', headers={'Host': 'localhost:%s' % port})
        self.assertEqual((status, headers['Location']), (302, 'http://127.0.0.1:%s/' % port))
        self.assertEqual(self.request('/api/session', headers={'Host': 'localhost:%s' % port})[0], 403)

    def test_connect_forwards_actionable_error_without_internal_exception_prefix(self):
        self.service.connect.side_effect = RobotConnectionError('连接失败。请检查主板是否通电。')
        status, body, _ = self.request('/api/connect', {'target':'radxa@duck.local'}, self.valid_headers())
        self.assertEqual(status, 502)
        self.assertEqual(json.loads(body), {'error':'连接失败。请检查主板是否通电。'})

    def test_switch_mode_returns_409_with_sudo_required_flag(self):
        self.service.switch_mode.side_effect = SudoPasswordRequired('需要 sudo 密码')
        status, body, _ = self.request('/api/switch-mode', {'target':'commissioning','supported':True}, self.valid_headers())
        self.assertEqual(status, 409)
        self.assertEqual(json.loads(body), {'error':'需要 sudo 密码', 'sudo_required':True})


class SwitchModeAndBatchTests(unittest.TestCase):
    def _mock_exec(self, stdout_text='', stderr_text='', exit_status=0):
        stdin, stdout, stderr = Mock(), Mock(), Mock()
        stdout.read.return_value = stdout_text.encode('utf-8')
        stderr.read.return_value = stderr_text.encode('utf-8')
        stdout.channel.recv_exit_status.return_value = exit_status
        return stdin, stdout, stderr

    def _service_with_client(self, sudo_password='pw-secret'):
        service = RobotService()
        client = Mock()
        client.get_transport.return_value.is_active.return_value = True
        telemetry = Mock()
        service.client = client
        service.telemetry = telemetry
        service._sudo_password = sudo_password
        return service, client, telemetry

    def test_switch_mode_validates_inputs(self):
        service, _, _ = self._service_with_client()
        for payload in [
            {'target': 'commissioning', 'supported': False},
            {'target': 'other', 'supported': True},
            {'target': 'commissioning', 'supported': True, 'sudo_password': 'bad\npassword'},
            {'target': 'commissioning', 'supported': True, 'sudo_password': ''},
        ]:
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                service.switch_mode(payload)

    def test_switch_mode_to_commissioning_runs_fixed_script_with_stdin_password_and_closes_telemetry(self):
        service, client, telemetry = self._service_with_client('pw-secret')
        stdin, stdout, stderr = self._mock_exec('ok\n', '', 0)
        client.exec_command.return_value = (stdin, stdout, stderr)
        service._rpc = Mock(side_effect=[
            {'mode': 'motion'},
            RuntimeError('socket restarting'),
            {'mode': 'commissioning', 'torque_state': 'off'},
        ])
        with patch('service.time.sleep'):
            result = service.switch_mode({'target': 'commissioning', 'supported': True})
        self.assertTrue(result['switched'])
        self.assertEqual(result['mode'], 'commissioning')
        self.assertTrue(result['torque_off'])
        cmd = client.exec_command.call_args.args[0]
        self.assertIn(SERVICE_SCRIPT, cmd)
        self.assertIn('disable', cmd)
        self.assertNotIn('pw-secret', cmd)
        stdin.write.assert_called_once_with('pw-secret\n')
        stdin.channel.shutdown_write.assert_called_once()
        telemetry.close.assert_called_once()

    def test_switch_mode_to_motion_runs_enable(self):
        service, client, telemetry = self._service_with_client(None)
        stdin, stdout, stderr = self._mock_exec('ok\n', '', 0)
        client.exec_command.return_value = (stdin, stdout, stderr)
        service._rpc = Mock(side_effect=[{'mode': 'commissioning'}, {'mode': 'motion'}])
        result = service.switch_mode({'target': 'motion', 'supported': True})
        self.assertTrue(result['switched'])
        self.assertEqual(result['mode'], 'motion')
        cmd = client.exec_command.call_args.args[0]
        self.assertIn('sudo -n', cmd)
        self.assertIn('enable', cmd)
        stdin.write.assert_not_called()
        telemetry.close.assert_called_once()

    def test_switch_mode_already_in_commissioning_relaxes_without_running_script(self):
        service, client, _ = self._service_with_client('pw-secret')
        service._rpc = Mock(side_effect=[
            {'mode': 'commissioning', 'torque_state': 'on'},
            {'ok': True},
            {'mode': 'commissioning', 'torque_state': 'off'},
        ])
        result = service.switch_mode({'target': 'commissioning', 'supported': True})
        self.assertFalse(result['switched'])
        self.assertTrue(result['already'])
        self.assertEqual(result['bus']['torque_state'], 'off')
        client.exec_command.assert_not_called()

    def test_switch_mode_missing_script_and_wrong_sudo_password_scrub_secrets_and_clear_cache(self):
        service, client, _ = self._service_with_client('pw-secret')
        client.exec_command.return_value = self._mock_exec('', f'bash: {SERVICE_SCRIPT}: No such file or directory', 127)
        service._rpc = Mock(return_value={'mode': 'motion'})
        with self.assertRaisesRegex(RuntimeError, '未安装'):
            service.switch_mode({'target': 'commissioning', 'supported': True})

        client.exec_command.return_value = self._mock_exec('', 'Sorry, try again. pw-secret', 1)
        with self.assertRaises(SudoPasswordRequired) as raised:
            service.switch_mode({'target': 'commissioning', 'supported': True})
        self.assertNotIn('pw-secret', str(raised.exception))
        self.assertIsNone(service._sudo_password)

    def test_disconnect_clears_cached_sudo_password(self):
        service, _, telemetry = self._service_with_client('pw-secret')
        service.disconnect()
        self.assertIsNone(service._sudo_password)
        telemetry.close.assert_called_once()

    def test_capture_rejects_pending_torque_off_and_active_motion(self):
        service = RobotService()
        data = {'action': 'capture', 'supported': True, 'id': 20, 'angle_deg': 0, 'direction': -1, 'min_deg': -20, 'max_deg': 25}
        for extra in [{'torque_off_pending': True}, {'motion': {'action': 'move'}}]:
            service.rpc = Mock(return_value={**report(), **extra})
            with self.assertRaisesRegex(ValueError, '请稍候'):
                service.command(data)

    def test_switch_to_commissioning_refuses_while_a_policy_is_driving(self):
        service, client, _ = self._service_with_client()
        service._rpc = Mock(return_value={'mode': 'motion', 'policy_enabled': True})
        with self.assertRaisesRegex(ValueError, '先停稳'):
            service.switch_mode({'target': 'commissioning', 'supported': True})
        client.exec_command.assert_not_called()

    def test_switch_reports_when_torque_off_was_not_confirmed(self):
        service, client, _ = self._service_with_client()
        client.exec_command.return_value = self._mock_exec('ok')
        service._rpc = Mock(side_effect=[{'mode': 'motion'}] + [{'mode': 'commissioning', 'phase': 'waiting_for_bus'}] * 9)
        with patch('service.time.sleep'):
            self.assertFalse(service.switch_mode({'target': 'commissioning', 'supported': True})['torque_off'])


class BatchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.service = RobotService(state_dir=self.tmp.name)
        self.service.target = 'radxa@duck'
        self.written, self.fail, self.after = [], {}, lambda ident: None
        self.calibration, self.bus = saved(), full_report()

        def rpc(method, params):
            if method == 'robot.busStatus':
                return self.bus
            if params['action'] == 'calibration-status':
                return json.loads(json.dumps(self.calibration))
            if params['id'] in self.fail:
                raise self.fail[params['id']]
            self.written.append(params['id'])
            self.apply(params)
            self.after(params['id'])
            return {'saved': True}
        self.service.rpc = rpc

    def apply(self, params):
        """和固件 capture 相同的零位算法。"""
        row = next(r for r in self.calibration['calibration']['joints'] if r['id'] == params['id'])
        raw = next(r for r in self.bus['last_sample']['servos'] if r['id'] == params['id'])['position_raw']
        row.update(calibrated=True, direction=params['direction'],
                   zero_raw=round(raw - params['direction'] * params['angle_deg'] / 360 * 4096),
                   min_rad=params['min_deg'] * 3.141592653589793 / 180, max_rad=params['max_deg'] * 3.141592653589793 / 180)

    def batch(self, ids=(20, 21, 22, 23), **extra):
        return self.service.command_batch({'action': 'capture-batch', 'supported': True, 'joints': [
            {'id': i, 'angle_deg': 0, 'direction': 1, 'min_deg': -20, 'max_deg': 20, **extra} for i in ids]})

    def test_failure_lists_written_unknown_and_pending_ids(self):
        for error, unknown, pending in [(TimeoutError(), [22], [23]), (RobotdRejected('越界'), [], [22, 23])]:
            with self.subTest(error=error):
                self.written.clear()
                self.fail = {22: error}
                with self.assertRaises(BatchError) as raised:
                    self.batch()
                self.assertEqual(raised.exception.detail, {'written': [20, 21], 'unknown': unknown, 'pending': pending})
                self.assertIn('已写入：20、21', str(raised.exception))
        self.assertFalse(self.service.command_lock.locked())

    def test_nothing_is_written_when_any_joint_fails_the_precheck(self):
        self.bus['last_sample']['servos'][3]['position_raw'] = -5
        with self.assertRaisesRegex(ValueError, '整组都没有写入'):
            self.batch()
        self.calibration = saved(20)
        with self.assertRaisesRegex(ValueError, '先测方向'):
            self.batch(ids=(20, 21))
        self.assertEqual(self.written, [])

    def test_relax_stops_the_batch_and_other_operations_cannot_cut_in(self):
        self.service.client = Mock()
        self.service._rpc = Mock(return_value={'torque': 'off'})
        blocked = []

        def after(ident):
            for call in (self.service.disconnect, lambda: self.service.switch_mode({'target': 'motion', 'supported': True})):
                with self.assertRaises(RuntimeError):
                    call()
                blocked.append(ident)
            if ident == 21:
                self.service.command({'action': 'relax'})
        self.after = after
        with self.assertRaisesRegex(BatchError, '已按「停止并卸力」'):
            self.batch()
        self.assertEqual(self.written, [20, 21])
        self.assertEqual(blocked, [20, 20, 21, 21])

    def test_backup_is_taken_once_per_batch_and_restores_exact_values(self):
        before = json.loads(json.dumps(self.calibration))
        name = self.batch()['backup']
        listed = self.service.backups()['backups']
        self.assertEqual([(item['name'], item['calibrated']) for item in listed], [(name, 15)])
        self.assertNotEqual(self.calibration, before)
        for row in self.bus['last_sample']['servos']:
            row['position_raw'] = 2100
        result = self.service.restore({'name': name, 'supported': True})
        self.assertEqual(result['restored'], 4)
        for row, old in zip(self.calibration['calibration']['joints'], before['calibration']['joints']):
            self.assertEqual((row['zero_raw'], row['direction']), (old['zero_raw'], old['direction']))
            self.assertAlmostEqual(row['min_rad'], old['min_rad'])
        self.assertEqual(self.service.restore({'name': name, 'supported': True})['restored'], 0)

    def test_restore_rejects_other_robots_paths_and_out_of_range_positions(self):
        name = self.batch()['backup']
        for bad in ['../x.json', '/etc/passwd', None, 'radxa_other--1.json', 'radxa_duck--missing.json']:
            with self.assertRaises(ValueError):
                self.service.restore({'name': bad, 'supported': True})
        for row in self.bus['last_sample']['servos']:
            row['position_raw'] = 4000
        self.written.clear()
        with self.assertRaisesRegex(BatchError, '掰回零位附近'):
            self.service.restore({'name': name, 'supported': True})
        self.assertEqual(self.written, [])

    def test_capture_uses_live_telemetry_when_bus_status_is_stuck_in_configuring_bus(self):
        live = self.bus
        self.bus = {'build': '1fa843-feetech-ft6-control.102', 'mode': 'commissioning', 'phase': 'configuring_bus'}
        self.service.telemetry = Mock()
        self.service.telemetry.read.return_value = live
        self.apply = lambda params: None
        self.assertEqual(self.batch(ids=(10, 11))['count'], 2)
        self.assertEqual(self.written, [10, 11])

    def test_no_write_when_the_backup_cannot_be_saved(self):
        self.service.backup_dir = Path(self.tmp.name) / 'file'
        self.service.backup_dir.write_text('占位')
        with self.assertRaisesRegex(ValueError, '没有写入'):
            self.batch()
        self.assertEqual(self.written, [])


class RelaxTests(unittest.TestCase):
    MOTION_ON = {'mode': 'motion', 'native': {'torque_state_confirmed': True}}
    MOTION_OFF = {'mode': 'motion', 'native': {'torque_state_confirmed': False}}

    def service_with(self, rpc, login=True):
        service = RobotService()
        service.client = Mock()
        if login:
            service._login = {'target': 'radxa@duck', 'password': 'x'}
        service._rpc = rpc
        return service

    def test_accepted_is_not_confirmation(self):
        states = [self.MOTION_ON, self.MOTION_ON, self.MOTION_OFF]
        service = self.service_with(lambda c, p, method, params, timeout=0:
                                    {'accepted': True} if method == 'robot.relax' else states.pop(0))
        with patch('service.time.sleep'):
            self.assertTrue(service.relax()['confirmed'])
        self.assertEqual(states, [])
        stuck = self.service_with(lambda c, p, method, params, timeout=0:
                                  {'accepted': True} if method == 'robot.relax' else self.MOTION_ON)
        with patch('service.RELAX_CONFIRM', 0.05), patch('service.time.sleep'):
            self.assertEqual(stuck.relax(), {'requested': True, 'confirmed': False, 'torque': 'unknown'})

    def test_commissioning_uses_the_bus_command_first(self):
        service = self.service_with(Mock(return_value={'torque': 'off'}))
        service.telemetry = BusTelemetry(service.client, '/x')
        service.telemetry.last = ({'mode': 'commissioning'}, time.monotonic())
        self.assertTrue(service.relax()['confirmed'])
        self.assertEqual(service._rpc.call_args.args[2:], ('robot.busCommand', {'action': 'relax'}))
        service._rpc.assert_called_once()

    def test_relax_does_not_wait_for_stalled_feedback_and_keeps_the_session(self):
        release, sent = threading.Event(), []
        service = self.service_with(None)
        telemetry = service.telemetry = BusTelemetry(service.client, '/x')
        telemetry.stdin, telemetry.stdout = Mock(), Mock()

        def stall(_):
            release.wait(3)
            raise TimeoutError()
        telemetry.stdout.readline.side_effect = stall
        errors = []

        def rpc(client, path, method, params, timeout=0):
            sent.append(method)
            release.set()  # 反馈此刻超时，状态轮询会想断开连接
            poll.join(2)
            return {'torque': 'off'}
        service._rpc = rpc

        def status():
            try:
                service.status()
            except RuntimeError as error:
                errors.append(str(error))
        poll = threading.Thread(target=status)
        poll.start()
        time.sleep(0.05)
        started = time.monotonic()
        self.assertTrue(service.relax()['confirmed'])
        self.assertLess(time.monotonic() - started, 1)
        self.assertEqual(sent, ['robot.relax'])
        self.assertIsNotNone(service.client)
        self.assertIn('正在卸力', errors[0])

    def test_lost_connection_is_reopened_and_relax_is_sent_again(self):
        sent, fresh = [], Mock()

        def rpc(client, path, method, params, timeout=0):
            sent.append(client)
            if client is not fresh:
                raise TimeoutError()
            return {'torque': 'off'}
        service = self.service_with(rpc)
        service._open = Mock(return_value=(fresh, []))
        with patch('service.time.sleep'):
            self.assertTrue(service.relax()['confirmed'])
        self.assertEqual(sent[-1], fresh)
        fresh.close.assert_called_once()
        # 状态轮询已经断开后，仍能用内存里的登录信息补发
        service.client = None
        self.assertTrue(service.relax()['confirmed'])

    def test_failure_is_reported_when_no_receipt_arrives(self):
        service = self.service_with(Mock(side_effect=RobotdRejected('torque-off not confirmed')))
        with patch('service.time.sleep'), self.assertRaisesRegex(RuntimeError, '可能仍在上力'):
            service.relax()
        self.assertEqual(service._relaxing, 0)
        with self.assertRaisesRegex(RuntimeError, '没有发出'):
            RobotService().relax()

    def test_explicit_disconnect_forgets_the_login(self):
        service = self.service_with(None)
        service.disconnect()
        self.assertEqual(service.status(), {'connected': False})
        with self.assertRaises(ValueError):
            service.reconnect()


if __name__ == '__main__':
    unittest.main()
