import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

path = Path(__file__).resolve().parents[1] / 'install-v360.py'
spec = importlib.util.spec_from_file_location('install_v360', path)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class V360InstallTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.bundle = self.root / 'bundle'
        self.hello = self.root / 'hello'
        self.control = self.root / 'control'
        self.systemd = self.root / 'systemd'
        self.calibration = self.root / 'robot/calibration.json'
        self.dropin = self.systemd / 'mediad.service.d/zzzzzz-hello-camera.conf'
        for directory in (self.bundle, self.hello, self.control, self.calibration.parent):
            directory.mkdir()
        (self.control / 'BUILD.json').write_text(json.dumps({'build': installer.BUILD}))
        (self.control / '.control-138-installed').write_text(installer.BUILD + '\n')
        for filename in ('mediad', 'backend.py', 'hello-camera.service', 'index.html'):
            (self.bundle / filename).write_text('new ' + filename)
        self.calibration.write_text('my calibration')
        (self.hello / 'index.html').write_text('my UI')
        patcher = patch.multiple(installer, HERE=self.bundle, HELLO=self.hello,
                                CONTROL=self.control, SYSTEMD=self.systemd,
                                CALIBRATION=self.calibration, DROPIN=self.dropin)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_install(self, camera_error=None):
        def systemctl(*args):
            if args[:2] == ('show', 'robotd.service'):
                return '123'
            if args[:2] == ('show', 'mediad.service'):
                return '{ argv[]=' + str(self.control / 'mediad') + ' --camera ; ignore_errors=no ; }'
            return ''

        with patch.object(installer, 'systemctl', side_effect=systemctl), \
                patch.object(installer, 'run', return_value='mediad 0.23.2'), \
                patch.object(installer, 'verify_running', side_effect=camera_error), \
                patch.object(installer.time, 'sleep'), \
                patch.object(Path, 'samefile', return_value=True), \
                patch.object(installer.subprocess, 'run'):
            installer.upgrade()

    def test_retains_existing_ui_and_calibration(self):
        self.run_install()
        self.assertEqual((self.hello / 'index.html').read_text(), 'my UI')
        self.assertEqual(self.calibration.read_text(), 'my calibration')
        self.assertEqual((self.hello / 'mediad').read_text(), 'new mediad')
        self.assertIn('"--camera"', self.dropin.read_text())

    def test_startup_failure_restores_old_binary_and_unit(self):
        (self.hello / 'mediad').write_text('old camera')
        self.dropin.parent.mkdir(parents=True)
        self.dropin.write_text('old service')
        with self.assertRaisesRegex(RuntimeError, 'no camera'):
            self.run_install(RuntimeError('no camera'))
        self.assertEqual(self.dropin.read_text(), 'old service')
        self.assertEqual((self.hello / 'mediad').read_text(), 'old camera')
        self.assertFalse((self.hello / 'backend.py').exists())
        self.assertEqual((self.hello / 'index.html').read_text(), 'my UI')
