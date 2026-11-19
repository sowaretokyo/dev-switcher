"""実プロセスでログ容量・寿命・保存先保護を確認する。実Dockerは使わない。"""
import fcntl
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


def launch_collector(binary, directory, limit=1024, append=False):
    descriptors = []
    for _ in range(3):
        pair = os.pipe()
        descriptors.extend(fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10) for fd in pair)
        for fd in pair:
            os.close(fd)
    actions = [(os.POSIX_SPAWN_DUP2, descriptors[i], target)
               for i, target in [(0, 3), (2, 4), (5, 5)]]
    actions += [(os.POSIX_SPAWN_CLOSE, fd) for fd in descriptors]
    actions += [(os.POSIX_SPAWN_OPEN, fd, '/dev/null', os.O_RDWR, 0) for fd in range(3)]
    pid = os.posix_spawn(str(binary), [str(binary), str(directory / 'out.log'), str(directory / 'err.log'),
                                     'append' if append else 'reset', str(limit)],
                         {'PATH': '/usr/bin:/bin'}, file_actions=actions, setsid=True)
    for i in [0, 2, 5]:
        os.close(descriptors[i])
    try:
        if not select.select([descriptors[4]], [], [], 5)[0]:
            raise AssertionError('Log writer did not become ready')
        data = os.read(descriptors[4], 4)
        status = struct.unpack('i', data)[0] if len(data) == 4 else -1
    finally:
        os.close(descriptors[4])
    return pid, descriptors[1], descriptors[3], status


def finish(pid, *descriptors):
    for fd in descriptors:
        os.close(fd)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        child, status = os.waitpid(pid, os.WNOHANG)
        if child:
            return os.waitstatus_to_exitcode(status)
        time.sleep(.01)
    os.kill(pid, 9)
    os.waitpid(pid, 0)
    raise AssertionError('Log writer remained alive after EOF')


class LogWriterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix='dev-switcher-log-tests-')
        cls.binary = Path(cls.build.name) / 'DevSwitcherLogWriter'
        subprocess.run(['xcrun', 'clang', '-Wall', '-Wextra', '-Werror',
                        str(ROOT / 'Sources/DevSwitcherLogWriter/main.c'), '-o', str(cls.binary)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='dev-switcher-log-fixture-')
        self.directory = Path(self.temp.name).resolve()
        self.addCleanup(self.temp.cleanup)

    def test_bounds_both_streams_and_keeps_latest_bytes(self):
        pid, out, err, ready = launch_collector(self.binary, self.directory)
        self.assertEqual(ready, 0)
        stdout = bytes(range(256)) * 20 + b'last-out'
        stderr = b'error\n' * 900 + b'last-err'
        os.write(out, stdout)
        os.write(err, stderr)
        self.assertEqual(finish(pid, out, err), 0)
        for name, expected in [('out.log', stdout), ('err.log', stderr)]:
            files = [self.directory / (name + '.1'), self.directory / name]
            actual = b''.join(p.read_bytes() for p in files)
            self.assertTrue(expected.endswith(actual))
            self.assertGreater(len(actual), 1024)
            self.assertLessEqual(len(actual), 2048)
            for path in files:
                self.assertLessEqual(path.stat().st_size, 1024)
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.directory.stat().st_mode & 0o777, 0o700)

    def test_concurrent_stop_command_does_not_lose_output(self):
        a, out_a, err_a, ready_a = launch_collector(self.binary, self.directory, limit=65536)
        b, out_b, err_b, ready_b = launch_collector(self.binary, self.directory, limit=65536, append=True)
        self.assertEqual((ready_a, ready_b), (0, 0))
        threads = [threading.Thread(target=lambda fd=fd, byte=byte: os.write(fd, byte * 8000))
                   for fd, byte in [(out_a, b'A'), (out_b, b'B')]]
        for thread in threads: thread.start()
        for thread in threads: thread.join()
        self.assertEqual(finish(a, out_a, err_a), 0)
        self.assertEqual(finish(b, out_b, err_b), 0)
        data = (self.directory / 'out.log').read_bytes()
        self.assertEqual((data.count(b'A'), data.count(b'B'), len(data)), (8000, 8000, 16000))

    def test_rejects_symlink_and_hardlink_before_truncating(self):
        for hard in [False, True]:
            with self.subTest(hardlink=hard):
                victim = self.directory / 'private.txt'
                victim.write_bytes(b'keep')
                linked = self.directory / 'out.log'
                if hard: os.link(victim, linked)
                else: linked.symlink_to(victim)
                pid, out, err, ready = launch_collector(self.binary, self.directory)
                self.assertNotEqual(ready, 0)
                self.assertNotEqual(finish(pid, out, err), 0)
                self.assertEqual(victim.read_bytes(), b'keep')
                linked.unlink()

    def test_runtime_failure_is_recorded(self):
        pid, out, err, ready = launch_collector(self.binary, self.directory)
        self.assertEqual(ready, 0)
        output = self.directory / 'out.log'
        output.unlink()
        output.symlink_to(self.directory / 'private.txt')
        os.write(out, b'do not follow')
        self.assertNotEqual(finish(pid, out, err), 0)
        self.assertTrue((self.directory / 'out.log.error').read_bytes())
        self.assertFalse((self.directory / 'private.txt').exists())

    def test_append_bounds_an_oversized_legacy_log(self):
        old = bytes(range(256)) * 300
        (self.directory / 'out.log').write_bytes(old)
        pid, out, err, ready = launch_collector(self.binary, self.directory, append=True)
        self.assertEqual(ready, 0)
        os.write(out, b'new')
        self.assertEqual(finish(pid, out, err), 0)
        actual = (self.directory / 'out.log.1').read_bytes() + (self.directory / 'out.log').read_bytes()
        self.assertEqual(actual, old[-1024:] + b'new')

    def test_writer_survives_launcher_exit(self):
        # アプリに相当する親を実際に終了させ、残った開発プロセスから出力する。
        code = r'''
import importlib.util, os, subprocess, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('log_test_support', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pid, out, err, ready = m.launch_collector(Path(sys.argv[2]), Path(sys.argv[3]))
assert ready == 0
producer = "import os,sys,time;from pathlib import Path;time.sleep(.2);os.write(int(sys.argv[1]), b'x'*6000+b'AFTER_EXIT');os.close(int(sys.argv[1]));os.close(int(sys.argv[2]));Path(sys.argv[3]).write_text('done')"
subprocess.Popen([sys.executable, '-c', producer, str(out), str(err), str(Path(sys.argv[3])/'done')],
                 pass_fds=(out,err), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
os.close(out); os.close(err)
'''
        subprocess.run([sys.executable, '-c', code, __file__, str(self.binary), str(self.directory)], check=True, timeout=10)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            output = self.directory / 'out.log'
            if (self.directory / 'done').exists() and output.read_bytes().endswith(b'AFTER_EXIT'):
                break
            time.sleep(.02)
        else:
            self.fail('Output after launcher exit was not persisted')
        self.assertLessEqual(sum(p.stat().st_size for p in self.directory.glob('*.log*') if p.is_file()), 4096)


if __name__ == '__main__':
    unittest.main()
