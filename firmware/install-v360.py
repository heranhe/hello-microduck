#!/usr/bin/env python3
"""Update a supported R3 system and preserve the Hello camera calibration page."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tarfile
import tempfile
import time

HERE = Path(__file__).resolve().parent
HELLO = Path('/usr/local/lib/hello-microduck')
CONTROL = Path('/opt/robot/feetech-ft5-r5')
CALIBRATION = Path('/etc/robot/camera-calibration.json')
CAMERA_UNIT = 'mediad.service'
HELLO_UNIT = 'hello-camera.service'
SYSTEMD = Path('/etc/systemd/system')
DROPIN = SYSTEMD / (CAMERA_UNIT + '.d/zzzzzz-hello-camera.conf')
BUILD = '65d6914-feetech-ft6-control.138'
BUNDLE = 'Microduck-Robotd-FT6-R17'
BUNDLE_SHA256 = '71b7541c349f08a58909fff04244f1c692225c38932ff19a3b863f5bb866fa47'


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT, timeout=30).strip()


def systemctl(*args):
    return run('systemctl', *args)


def install(path, data, mode):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        temporary = Path(out.name)
        try:
            out.write(data)
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.fsync(out.fileno())
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def unit_command():
    description = systemctl('show', CAMERA_UNIT, '-p', 'ExecStart', '--value')
    match = re.search(r'argv\[\]=(.*?)\s*;\s*ignore_errors=', description)
    if not match:
        raise RuntimeError('无法识别摄像头服务的启动命令')
    binary, *args = shlex.split(match[1])
    if Path(binary) not in (HELLO / 'mediad', CONTROL / 'mediad'):
        raise RuntimeError('当前摄像头不是 R3 V360 或 Hello 的 mediad')
    if any(re.search(r'[\r\n\0]', arg) for arg in args):
        raise RuntimeError('摄像头启动参数不能安全保留')
    quoted = [json.dumps(arg.replace('%', '%%').replace('$', '$$'), ensure_ascii=False)
              for arg in [str(HELLO / 'mediad'), *args]]
    return ('[Service]\nRuntimeDirectory=mediad\nSupplementaryGroups=robot\n'
            'ExecStart=\nExecStart=' + ' '.join(quoted) + '\n').encode()


def verify_running(path):
    pid = systemctl('show', CAMERA_UNIT, '-p', 'MainPID', '--value')
    if not pid.isdecimal() or int(pid) <= 0 or not path.samefile(f'/proc/{pid}/exe'):
        raise RuntimeError('摄像头服务未使用新安装的程序')
    systemctl('is-active', '--quiet', CAMERA_UNIT)


def upgrade_core(archive, current):
    match = re.search(r'-control\.(\d+)$', current)
    if not match or not 127 <= int(match[1]) <= 138:
        raise RuntimeError('需要已有 R3 系统卡（control.127–138）；原 Hello R1 卡仍走原流程')
    with archive.open('rb') as payload:
        if hashlib.sha256(payload.read()).hexdigest() != BUNDLE_SHA256:
            raise RuntimeError('V360 原始运行包的 SHA-256 不匹配')
        payload.seek(0)
        with tempfile.TemporaryDirectory(prefix='hello-v360-', dir='/var/tmp') as stage:
            with tarfile.open(fileobj=payload, mode='r:gz') as bundle:
                # This archive was pinned above and contains regular files/directories.
                bundle.extractall(stage)
            source = Path(stage) / BUNDLE
            subprocess.run(['python3', str(source / 'package-preflight.py'), str(source)],
                           check=True, timeout=600)
            backup = Path(tempfile.mkdtemp(prefix='hello-before-v360-', dir='/var/backups'))
            for path in (Path('/etc/robot'), CONTROL, Path('/var/lib/robot/feetech-ft5/r5'),
                         HELLO, DROPIN, Path('/usr/local/libexec/microduck-setup-portal.py')):
                if not path.exists():
                    continue
                target = backup / path.relative_to('/')
                if path.is_dir():
                    shutil.copytree(path, target, symlinks=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(path, target)
            print(f'标定、配置、旧固件及自定义模型已备份到 {backup}', flush=True)

            # Let the stock installer verify its camera path. The Hello unit is
            # installed again after control.138 starts, with the same settings.
            previous_dropin = DROPIN.read_bytes() if DROPIN.is_file() else None
            if previous_dropin is not None:
                if str(HELLO / 'mediad').encode() not in previous_dropin:
                    raise RuntimeError('发现自定义摄像头启动配置，需要先核对该配置的兼容性')
            try:
                if previous_dropin is not None:
                    DROPIN.unlink()
                    systemctl('daemon-reload')
                # The stock ordinary upgrade preserves installed models. Its
                # reset-models path removes local models and resets slots.
                subprocess.run(['bash', str(source / 'service.sh'), 'upgrade'],
                               check=True, timeout=900)
            except Exception:
                if previous_dropin is not None:
                    install(DROPIN, previous_dropin, 0o644)
                    systemctl('daemon-reload')
                    systemctl('restart', CAMERA_UNIT)
                raise


def upgrade(archive=None):
    manifest = CONTROL / 'BUILD.json'
    if not manifest.is_file():
        raise RuntimeError('未找到 R3 固件清单；原 Hello R1 使用原系统卡')
    current = json.loads(manifest.read_text()).get('build', '')

    def installed():
        marker = CONTROL / '.control-138-installed'
        return marker.is_file() and marker.read_text().strip() == BUILD

    if current != BUILD or not installed():
        if archive is None:
            raise RuntimeError('请传入 V360 的 Microduck-Robotd-FT6-R17.tar.gz，或先完成 R3 / control.138 升级')
        upgrade_core(archive, current)
        if not installed():
            raise RuntimeError('R3 升级未完成，未应用 Hello 摄像头加装包')
    pid = systemctl('show', 'robotd.service', '-p', 'MainPID', '--value')
    if not pid.isdecimal() or int(pid) <= 0 or not (CONTROL / 'robotd').samefile(f'/proc/{pid}/exe'):
        raise RuntimeError('运行中的 robotd 未使用 R3 V360 固件')
    binary = HERE / 'mediad'
    # Test the existing board's dynamic libraries and calibration plugins before replacing files.
    if run(str(binary), '--version').split()[-1] != '0.23.2':
        raise RuntimeError('需要 Hello mediad 0.23.2')
    if not CALIBRATION.exists():
        run(str(binary), '--check-calibration', '--calibration', str(HERE / CALIBRATION.name))
    else:
        run(str(binary), '--check-calibration')
    files = {HELLO / 'mediad': (binary.read_bytes(), 0o755), DROPIN: (unit_command(), 0o644)}
    for name in ('backend.py', 'index.html'):
        path = HELLO / name
        if not path.exists():
            files[path] = ((HERE / name).read_bytes(), 0o644)
    if not CALIBRATION.exists():
        files[CALIBRATION] = ((HERE / CALIBRATION.name).read_bytes(), 0o644)
    if not (SYSTEMD / HELLO_UNIT).exists():
        files[SYSTEMD / HELLO_UNIT] = ((HERE / HELLO_UNIT).read_bytes(), 0o644)
    previous = {path: (path.read_bytes(), path.stat().st_mode & 0o777)
                for path in files if path.is_file()}
    was_enabled = (SYSTEMD / 'multi-user.target.wants' / HELLO_UNIT).is_symlink()
    try:
        for path, (data, mode) in files.items():
            install(path, data, mode)
        systemctl('daemon-reload')
        systemctl('restart', CAMERA_UNIT)
        time.sleep(3)
        verify_running(HELLO / 'mediad')
        systemctl('enable', '--now', HELLO_UNIT)
        systemctl('is-active', '--quiet', HELLO_UNIT)
    except Exception:
        if not was_enabled:
            subprocess.run(['systemctl', 'disable', '--now', HELLO_UNIT], check=False)
        for path in files:
            if path in previous:
                install(path, *previous[path])
            else:
                path.unlink(missing_ok=True)
        systemctl('daemon-reload')
        systemctl('restart', CAMERA_UNIT)
        raise
    print('Hello 摄像头标定与 R3 0.23.2 摄像头已就绪。')


if __name__ == '__main__':
    if os.geteuid() != 0:
        raise SystemExit('请使用 sudo python3 install-v360.py')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream-bundle', type=Path,
                        help='V360 releases/updates 目录中的原始 R3 固件包')
    args = parser.parse_args()
    with Path('/run/lock/hello-microduck-v360.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        upgrade(args.upstream_bundle)
