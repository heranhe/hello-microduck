#!/usr/bin/env python3
"""没有机器人时启动中控页面：真实的网页和 HTTP 接口，加一台内存里的模拟机器人。

只供 tests/browser-smoke.mjs 和看界面用，不建立 SSH 连接：python3 tests/fake_console.py 18099
"""
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'backend'))
from server import ConsoleServer, make_handler  # noqa: E402
from service import JOINTS, HostKeyRequired  # noqa: E402


class FakeRobot:
    def __init__(self):
        self.lock = threading.Lock()
        self.on = False
        self.mode = 'motion'
        self.torque = True
        self.moved = 0
        self.rows = [{'id': i, 'name': n, 'zero_raw': 2048, 'direction': 1, 'calibrated': i != 23,
                      'min_rad': -1.2 if i != 23 else None, 'max_rad': 1.2 if i != 23 else None}
                     for i, n in JOINTS.items()]

    def bus(self):
        now = int(time.monotonic() * 1e6)
        if self.mode == 'motion':
            return {'mode': 'motion', 'phase': 'control', 'cycle': now, 'fresh_sample': True,
                    'native': {'sample_age_ms': 5, 'torque_state_confirmed': self.torque, 'joints': [
                        {'id': i, 'name': n, 'position_raw': 2048, 'position_rad': 0.0, 'feedback_fresh': True,
                         'sample_age_ms': 5, 'volts': 7.4, 'temperature_c': 31} for i, n in JOINTS.items()]}}
        # 23 号每次请求都往读数减少的方向转一点，模拟用手掰动
        return {'mode': 'commissioning', 'phase': 'ready', 'torque_state': 'single_joint_enabled' if self.torque else 'off',
                'updated_at_us': now, 'last_sample': {'at_us': now - 20000, 'imu': {
                    'ready': True, 'valid': True, 'gravity': [0, 0, -1]}, 'servos': [
                    {'id': i, 'joint': n, 'position_raw': (2048 - self.moved) % 4096 if i == 23 else 2048,
                     'voltage_v': 7.4, 'temperature_c': 31} for i, n in JOINTS.items()]}}

    def connect(self, data):
        if data.get('fingerprint') != 'SHA256:fixture-fingerprint-for-layout-check-0123456':
            raise HostKeyRequired('SHA256:fixture-fingerprint-for-layout-check-0123456')
        self.on = True
        return self.status()

    reconnect = status = lambda self: {'connected': True, 'target': 'radxa@duck.local', 'bus': self._tick()} \
        if self.on else {'connected': False}

    def _tick(self):
        with self.lock:
            if self.mode == 'commissioning':
                # 一直往同一方向转并按单圈回绕；若到头就停，慢机器上开始测方向时已经转完了
                self.moved += 12
            return self.bus()

    def disconnect(self):
        self.on = False
        return {'connected': False}

    def calibration(self):
        return {'calibration': {'joints': self.rows, 'imu_mount_verified': True}}

    def switch_mode(self, data):
        self.mode, self.torque = data['target'], data['target'] == 'motion'
        return {'switched': True, 'mode': self.mode, 'bus': self.bus(), 'torque_off': not self.torque}

    def command(self, data):
        if data.get('action') == 'relax':
            time.sleep(0.2)
            self.torque = False
            return {'requested': True, 'confirmed': True, 'torque': 'off'}
        return {'saved': True}

    def command_batch(self, data):
        return {'saved': True, 'count': len(data['joints'])}

    def backups(self):
        return {'backups': [{'name': 'a--1.json', 'saved_at': 1790000000, 'calibrated': 15}]}

    def restore(self, data):
        return {'restored': 0, 'message': '当前标定和这份备份一致，不需要恢复'}


if __name__ == '__main__':
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18099
    print('http://127.0.0.1:%s/' % port, flush=True)
    ConsoleServer(('127.0.0.1', port), make_handler(FakeRobot(), 'fixture-token')).serve_forever()
