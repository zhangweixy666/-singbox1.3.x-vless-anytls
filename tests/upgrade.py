"""Exercise the embedded updater, including its real download verifier, entirely offline."""
import hashlib
from pathlib import Path
import subprocess
import tarfile
import tempfile
import types
import unittest
from unittest.mock import patch, Mock

manager = Path('singbox-manager.sh').read_text()
transaction = types.ModuleType('sb_upgrade')
exec(manager.split('# BEGIN core transaction\n')[1].split('# END core transaction')[0], transaction.__dict__)


class Upgrade(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = d = Path(tmp.name)
        self.binary = d / 'sing-box'
        self.script = d / 'singbox-manager.sh'
        self.source = d / 'incoming'
        self.cfg = d / 'config.json'
        self.cfg.write_text('custom config')
        self.binary.write_text('old')
        self.script.write_text('old manager')
        self.source.write_text('#!/bin/sh\nexit 0\n')
        self.release = d / 'test.tgz'
        exe = d / 'candidate'
        exe.write_text('#!/bin/sh\ncase "$1" in version) echo "sing-box version new";; check) grep -q custom "$3";; esac\n')
        with tarfile.open(self.release, 'w:gz') as tar:
            tar.add(exe, arcname='linux/sing-box')
        self.expected = hashlib.sha256(self.release.read_bytes()).hexdigest()
        original_run = transaction.run

        def run(*args, **kw):
            if args[0] == 'curl':
                Path(args[-2]).write_bytes(self.release.read_bytes())
                return ''
            return original_run(*args, **kw)

        self.restart = Mock()
        self.active = Mock(return_value=True)
        stubs = patch.multiple(transaction, run=run, restart=self.restart, state=self.active,
                               running_binary=Mock(return_value=42))
        stubs.start()
        self.addCleanup(stubs.stop)

    def update(self, version='new'):
        transaction.main([self.d, self.binary, self.script, self.source, version, self.expected,
                          'fixture', self.cfg, 'systemd', 'test', '5', '20'])

    def original(self):
        self.assertEqual(self.binary.read_text(), 'old')
        self.assertEqual(self.script.read_text(), 'old manager')
        self.assertFalse(list(self.d.glob('.sing-box-new-*')))

    def test_preflight(self):
        with self.assertRaises(ValueError):
            self.update('bad')
        self.cfg.write_text('invalid')
        with self.assertRaisesRegex(RuntimeError, '配置'):
            self.update()
        self.expected = 'bad'
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            self.update()
        self.original()
        self.restart.assert_not_called()

    def test_active_and_repeat(self):
        self.update()
        self.update()
        self.restart.assert_called_once()
        self.assertEqual((self.d / '.sing-box-previous/sing-box').read_text(), 'old')
        self.assertEqual(self.cfg.read_text(), 'custom config')
        self.assertEqual(self.script.read_bytes(), self.source.read_bytes())
        self.assertTrue((self.d / 'sb').samefile(self.script))

    def test_inactive(self):
        self.active.return_value = False
        self.update()
        self.restart.assert_not_called()
        self.assertNotEqual(self.binary.read_text(), 'old')

    def test_clean_install(self):
        self.active.return_value = False
        for path in (self.cfg, self.script, self.binary):
            path.unlink()
        self.update()
        self.assertFalse(self.cfg.exists())
        self.assertTrue(self.binary.is_file())
        self.restart.assert_not_called()

    def test_rollback(self):
        self.restart.side_effect = [RuntimeError('restart'), None]
        with self.assertRaisesRegex(RuntimeError, '已回滚'):
            self.update()
        self.original()
        self.assertEqual(self.restart.call_count, 2)
        self.assertFalse((self.d / 'sb').is_symlink())

    def test_partial_failure(self):
        self.restart.side_effect = subprocess.TimeoutExpired('test', 1)
        with self.assertRaisesRegex(RuntimeError, '回滚未完成'):
            self.update()
        self.original()
        self.assertTrue((self.d / '.sing-box-previous/sing-box').is_file())

    def test_failed_backup(self):
        with patch.object(transaction.shutil, 'copy2', side_effect=OSError('disk full')):
            with self.assertRaises(OSError):
                self.update()
        self.original()
        self.restart.assert_not_called()


if __name__ == '__main__':
    unittest.main()
