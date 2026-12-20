import errno
import io
import json
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from http.client import HTTPConnection
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from service import BUS_MONITOR, BusTelemetry, HostKeyRequired, JOINTS, REMOTE, RobotConnectionError, RobotService, SERVICE_SCRIPT, SudoPasswordRequired, fingerprint
from server import make_handler
from http.server import ThreadingHTTPServer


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
            return self.bus if method == 'robot.busStatus' else {'saved': True}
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
        self.assertFalse(any(m == 'robot.busCommand' for m, _ in self.calls))

    def test_wrong_mode_stale_and_mismatched_sample_refuse_capture(self):
        for mutate in [lambda b:b.update(mode='motion'),
                       lambda b:b['last_sample'].update(at_us=1),
                       lambda b:b['last_sample']['servos'][0].update(joint='right_knee'),
                       lambda b:b['last_sample']['servos'][0].update(position_raw=-1),
                       lambda b:b['last_sample']['servos'].clear()]:
            self.bus=report(); mutate(self.bus)
            with self.assertRaises(ValueError): self.service.command(self.data)
        self.assertFalse(any(m == 'robot.busCommand' for m, _ in self.calls))

    def test_move_requires_unassembled_and_only_single_joint(self):
        data={'action':'center-one','id':20,'supported':True}
        with self.assertRaises(ValueError): self.service.command(data)
        self.service.command({**data,'unassembled':True})
        self.assertEqual(self.calls[-1][1], {'action':'move','id':20,'position':2048,'duration_ms':2000})

    def test_relax_bypasses_busy_lock_but_other_commands_do_not(self):
        self.service.command_lock.acquire()
        try:
            with self.assertRaises(RuntimeError): self.service.command(self.data)
            self.assertEqual(self.service.command({'action':'relax'}), {'saved':True})
            self.assertEqual(self.calls[-1], ('robot.relax', {}))
            with self.assertRaises(RuntimeError): self.service.disconnect()
            with self.assertRaises(RuntimeError): self.service.connect({})
        finally:self.service.command_lock.release()

    def test_failed_write_is_not_retried(self):
        self.service.rpc=Mock(side_effect=[report(),TimeoutError('unknown result')])
        with self.assertRaises(TimeoutError):self.service.command(self.data)
        self.assertEqual(self.service.rpc.call_count,2)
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
            listener.listen(1)
            listener.settimeout(3)
            requests = []

            def robot():
                with listener.accept()[0] as conn, conn.makefile('rb') as reader:
                    conn.settimeout(3)
                    for frame in range(3):
                        request = json.loads(reader.readline())
                        requests.append(request)
                        reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {'frame': frame}}
                        conn.sendall((json.dumps(reply) + '\n').encode())

            worker = threading.Thread(target=robot, daemon=True)
            worker.start()
            process = subprocess.run([sys.executable, '-u', '-c', BUS_MONITOR, path], input='\n' * 3,
                                     capture_output=True, text=True, timeout=5)
            worker.join(3)
            self.assertEqual(process.returncode, 0, process.stderr)
            self.assertEqual([json.loads(line)['result']['frame'] for line in process.stdout.splitlines()], [0, 1, 2])
            self.assertEqual(requests, [{'jsonrpc': '2.0', 'id': 1, 'method': 'robot.busStatus', 'params': {}}] * 3)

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
                      {'jsonrpc':'2.0','id':2,'result':{}}, {'jsonrpc':'2.0','id':1}]:
            client=Mock();stdin=Mock();stdout=Mock();stderr=Mock()
            stdout.read.return_value=json.dumps(reply).encode();stdout.channel.recv_exit_status.return_value=0
            stderr.read.return_value=b'';client.exec_command.return_value=(stdin,stdout,stderr)
            with self.assertRaises(RuntimeError):RobotService._rpc(client,'/run/robotd.sock','robot.busStatus',{})
            self.assertEqual(client.exec_command.call_count,1)
            self.assertIn('robot.busStatus',stdin.write.call_args.args[0])


class HostKeyTests(unittest.TestCase):
    def test_unknown_key_is_accepted_and_persists_after_login(self):
        import paramiko
        key=paramiko.RSAKey.generate(1024)
        client=Mock();host_keys=paramiko.HostKeys()
        client.get_host_keys.return_value=host_keys
        def save(path):host_keys.save(path)
        client.save_host_keys.side_effect=save
        def connect(host,**kwargs):client.set_missing_host_key_policy.call_args.args[0].missing_host_key(client,host,key)
        client.connect.side_effect=connect
        with tempfile.TemporaryDirectory() as tmp, patch('paramiko.SSHClient',return_value=client):
            path=Path(tmp)/'known_hosts';service=RobotService(path);service._rpc=Mock(return_value=report())
            service.connect({'target':'radxa@duck.local','password':'secret'})
            self.assertTrue(path.exists());self.assertIn('duck.local',path.read_text())
            self.assertNotIn('secret',path.read_text())
            self.assertTrue(client.connect.call_args.kwargs['password']=='secret')

    def test_failed_robotd_probe_does_not_save_new_key(self):
        import paramiko
        key=paramiko.RSAKey.generate(1024);client=Mock()
        client.connect.side_effect=lambda host,**kw:client.set_missing_host_key_policy.call_args.args[0].missing_host_key(client,host,key)
        with tempfile.TemporaryDirectory() as tmp, patch('paramiko.SSHClient',return_value=client):
            path=Path(tmp)/'known_hosts';service=RobotService(path);service._rpc=Mock(side_effect=RuntimeError('no socket'))
            with self.assertRaisesRegex(RobotConnectionError, 'SSH 已登录，但读取 robotd 失败'):
                service.connect({'target':'radxa@duck.local','fingerprint':fingerprint(key)})
            self.assertFalse(path.exists());self.assertIsNone(service.client);client.close.assert_called()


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
        self.assertEqual(result['bus']['torque_state'], 'off')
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
            bus = {**report(), **extra}
            service.rpc = Mock(return_value=bus)
            with self.assertRaises(ValueError):
                service.command(data)

    def test_command_batch_reports_succeeded_and_failing_ids(self):
        service = RobotService()
        service.command = Mock(side_effect=[{'saved': True}, {'saved': True}, ValueError('超出边界')])
        items = [
            {'id': 20, 'supported': True, 'angle_deg': 0, 'direction': -1, 'min_deg': -25, 'max_deg': 30},
            {'id': 21, 'supported': True, 'angle_deg': 0, 'direction': -1, 'min_deg': -22, 'max_deg': 22},
            {'id': 22, 'supported': True, 'angle_deg': 0, 'direction': -1, 'min_deg': -90, 'max_deg': 90},
        ]
        with self.assertRaisesRegex(ValueError, r'第 3/3 颗（ID 22）标定失败：超出边界；此前已写入 2 颗（ID 20,21）'):
            service.command_batch({'action': 'capture-batch', 'joints': items})

    def test_capture_falls_back_to_recent_telemetry_when_bus_status_is_configuring_bus(self):
        service = RobotService()
        telemetry = Mock()
        telemetry.read.return_value = {
            'mode': 'commissioning', 'updated_at_us': 1000000,
            'last_sample': {'at_us': 950000, 'servos': [
                {'id': 10, 'joint': JOINTS[10], 'position_raw': 2270},
                {'id': 11, 'joint': JOINTS[11], 'position_raw': 2330},
            ]},
        }
        telemetry.recent_bus.return_value = None
        service.telemetry = telemetry
        calls = []
        def rpc(method, params):
            calls.append((method, params))
            if method == 'robot.busStatus':
                return {'build': '1fa843-feetech-ft6-control.102', 'mode': 'commissioning', 'phase': 'configuring_bus', 'port': '/dev/ttyS2'}
            return {'saved': True}
        service.rpc = rpc
        items = [
            {'id': 10, 'supported': True, 'angle_deg': 0, 'direction': -1, 'min_deg': -30, 'max_deg': 25},
            {'id': 11, 'supported': True, 'angle_deg': 0, 'direction': -1, 'min_deg': -22, 'max_deg': 22},
        ]
        result = service.command_batch({'action': 'capture-batch', 'joints': items})
        self.assertTrue(result['saved'])
        self.assertEqual(result['count'], 2)
        self.assertEqual(telemetry.read.call_count, 2)
        capture_ids = [p['id'] for m, p in calls if m == 'robot.busCommand' and p.get('action') == 'capture']
        self.assertEqual(capture_ids, [10, 11])

    def test_relax_uses_bus_command_in_commissioning_mode(self):
        service = RobotService()
        telemetry = Mock()
        telemetry.recent_bus.return_value = {'mode': 'commissioning', 'torque_state': 'on'}
        service.telemetry = telemetry
        service.rpc = Mock(return_value={'torque': 'off'})
        self.assertEqual(service.command({'action': 'relax'}), {'torque': 'off'})
        service.rpc.assert_called_once_with('robot.busCommand', {'action': 'relax'})


if __name__=='__main__':unittest.main()
