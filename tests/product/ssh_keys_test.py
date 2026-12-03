#!/usr/bin/env python3
"""Offline Linux SSH key policy checks. No system SSH keys or SSH daemon needed."""
import ctypes as C
import os
from pathlib import Path
import pwd
import shutil
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SRC = Path(__file__).resolve().parents[2] / 'src/daemon'
AUTH, HOST = 'THIN_SSH_AUTHORIZED_KEYS', 'THIN_SSH_HOST_KEY'
PTR, STR, INT = C.c_void_p, C.c_char_p, C.c_int


def compile_fixture(output, *sources, flags=()):
    include = os.environ.get('THIN_TEST_SSH_INCLUDE')
    library = os.environ.get('THIN_TEST_SSH_LIBRARY') or '-lssh'
    subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', *flags,
                    *(['-isystem', include] if include else []), *sources,
                    library, '-lanl', '-o', output], check=True)


class TerminalCallbacks(unittest.TestCase):
    def test_parent_identity_and_raw_pty_size(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
            probe = Path(tmp) / 'terminal-check'
            compile_fixture(probe, Path(__file__).with_name('ssh_terminal_test.c'),
                            SRC / 'ssh_keys.c', SRC / 'ssh_forward.c')
            subprocess.run([probe], check=True, timeout=5)


class Keys(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.auth = self.root / 'authorized_keys'
        self.host = self.root / 'host'
        obj = self.root / 'keys.so'
        compile_fixture(obj, SRC / 'ssh_keys.c', flags=('-shared', '-fPIC'))
        self.lib = C.CDLL(str(obj))
        for name, args, result in [
            ('ssh_init', [], INT), ('ssh_key_free', [PTR], None),
            ('ssh_pki_import_pubkey_file', [STR, C.POINTER(PTR)], INT),
            ('thin_ssh_load_host', [INT, C.POINTER(PTR)], INT),
            ('thin_ssh_auth_key', [STR, PTR, C.POINTER(INT), C.POINTER(INT)], INT),
            ('thin_ssh_listen', [STR, STR], INT), ('thin_ssh_accept', [INT], INT),
        ]:
            fn = getattr(self.lib, name)
            fn.argtypes, fn.restype = args, result
        self.assertEqual(self.lib.ssh_init(), 0)
        for key in ['client', 'host']:
            subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', self.root / key], check=True)
        self.line = (self.root / 'client.pub').read_text().strip()
        self.auth.write_text(self.line + '\n')
        self.auth.chmod(0o644)
        self.candidate = PTR()
        self.assertEqual(self.lib.ssh_pki_import_pubkey_file(os.fsencode(self.root / 'client.pub'), C.byref(self.candidate)), 0)
        self.addCleanup(self.lib.ssh_key_free, self.candidate)
        self.user = os.fsencode(pwd.getpwuid(os.geteuid()).pw_name)
        env = patch.dict(os.environ, {AUTH: str(self.auth), HOST: str(self.host), 'HOME': '/ignored'})
        env.start()
        self.addCleanup(env.stop)

    def auth_result(self, user=None):
        f, p = INT(8), INT(9)
        rc = self.lib.thin_ssh_auth_key(self.user if user is None else user, self.candidate, C.byref(f), C.byref(p))
        return rc, f.value, p.value

    def load(self):
        key = PTR()
        rc = self.lib.thin_ssh_load_host(1, C.byref(key))
        self.assertEqual(bool(key), rc == 0)
        self.lib.ssh_key_free(key)
        return rc

    def listen(self):
        with socket.socket() as reserve:
            reserve.bind(('127.0.0.1', 0))
            port = reserve.getsockname()[1]
        return self.lib.thin_ssh_listen(f'127.0.0.1:{port}'.encode(), b'/ignored'), port

    def test_auth_policy_and_reread(self):
        for prefix, result in [('', (1, 1, 1)), ('no-pty ', (1, 1, 0)), ('no-port-forwarding ', (1, 0, 1)),
                               ('no-pty,no-agent-forwarding,no-port-forwarding,no-X11-forwarding,no-user-rc\t', (1, 0, 0)),
                               ('restrict ', (0, 0, 0)), ('from="example" ', (0, 0, 0)), ('cert-authority ', (0, 0, 0)),
                               ('command="echo ' + self.line + '" ', (0, 0, 0)), ('no-pty, ', (0, 0, 0)),
                               ('no-pty,restrict ', (0, 0, 0)), ('no-pty,,no-port-forwarding ', (0, 0, 0))]:
            with self.subTest(prefix=prefix):
                self.auth.write_bytes(f'  # ignored\n\t{prefix}{self.line}\r\n'.encode())
                self.assertEqual(self.auth_result(), result)
        self.auth.write_text(f'from="x y" {self.line}\nno-pty {self.line}\n{self.line}\n')
        self.assertEqual(self.auth_result(), (1, 1, 0))
        self.assertEqual(self.auth_result(b'not-' + self.user), (0, 0, 0))
        self.auth.write_bytes((self.root / 'host.pub').read_bytes())
        self.assertEqual(self.auth_result(), (0, 0, 0))

    def test_paths_and_listener(self):
        fd, port = self.listen()
        self.assertGreaterEqual(fd, 0)
        try:
            self.assertEqual(self.lib.thin_ssh_accept(fd), -2)
            with socket.create_connection(('127.0.0.1', port), timeout=1):
                peer = self.lib.thin_ssh_accept(fd)
                self.assertGreaterEqual(peer, 0)
                self.assertFalse(os.get_blocking(peer))
                self.assertFalse(os.get_inheritable(peer))
                os.close(peer)
        finally:
            os.close(fd)
        self.assertEqual(self.load(), 0)
        self.host.chmod(0o644)
        self.assertNotEqual(self.load(), 0)
        self.host.chmod(0o600)
        self.auth.chmod(0o662)
        self.assertEqual(self.auth_result(), (0, 0, 0))
        self.auth.chmod(0o600)
        sub = self.root / 'private'; sub.mkdir(mode=0o700)
        dst = sub / 'keys'; self.auth.rename(dst)
        self.auth.symlink_to(dst)
        self.assertEqual(self.auth_result(), (0, 0, 0))
        alias = self.root / 'alias'; alias.symlink_to(sub)
        with patch.dict(os.environ, {AUTH: str(alias / 'keys')}):
            self.assertEqual(self.auth_result(), (0, 0, 0))
        self.auth.unlink(); dst.rename(self.auth)
        self.root.chmod(0o755)  # /tmp exception needs a private first descendant
        try:
            self.assertEqual(self.auth_result(), (0, 0, 0))
        finally:
            self.root.chmod(0o700)
        self.auth.write_text('restrict ' + self.line + '\n')
        self.assertLess(self.listen()[0], 0)
        self.auth.unlink(); os.mkfifo(self.auth, 0o600)
        self.assertEqual(self.auth_result(), (0, 0, 0))
        self.host.unlink()
        self.assertNotEqual(self.load(), 0)
        self.assertFalse(self.host.exists())
        for k in [AUTH, HOST]:
            with patch.dict(os.environ):
                del os.environ[k]
                self.assertNotEqual(self.load(), 0)
                self.assertEqual(self.auth_result(), (0, 0, 0))

    @unittest.skipUnless(os.geteuid() == 0, 'needs root for disposable chroot and uid drop')
    def test_default_paths_in_disposable_chroot(self):
        # Remove overrides only INSIDE a fresh chroot; /etc/ssh and both homes
        # below are test-owned. No default path is looked up on the host.
        jail = self.root / 'jail'; jail.mkdir(mode=0o755)
        etc = jail / 'etc'; etc.mkdir(); (etc / 'ssh').mkdir()
        (etc / 'passwd').write_text('root:x:0:0::/root:/bin/sh\ntest:x:65534:65534::/home/test:/bin/sh\n')
        (etc / 'nsswitch.conf').write_text('passwd: files\n')
        # The full suite runs root without DAC override. Reclaim directories
        # top-down before TemporaryDirectory removes the disposable account.
        def reclaim():
            home = jail / 'home/test'
            for path in (home, home / '.ssh', home / '.thin'):
                if path.exists():
                    os.chown(path, 0, 0)
        self.addCleanup(reclaim)
        for home, uid in [(jail / 'root', 0), (jail / 'home/test', 65534)]:
            home.mkdir(parents=True); (home / '.ssh').mkdir(mode=0o700)
            auth = home / '.ssh/authorized_keys'; auth.write_text(self.line + '\n')
            for path in [auth, home / '.ssh', home]:
                os.chown(path, uid, uid)
        # Inside the private jail, model system traversal and NSS access even
        # under a service umask of 077. Leave the key files and homes private.
        for path in (jail, etc, jail / 'home'):
            path.chmod(0o755)
        for path in (etc / 'passwd', etc / 'nsswitch.conf'):
            path.chmod(0o644)
        supplied = jail / 'fixture'; shutil.copy2(self.host, supplied)
        for uid in [0, 65534]:
            child = os.fork()
            if child == 0:
                try:
                    os.chroot(jail); os.chdir('/'); os.setgroups([]); os.setgid(uid); os.setuid(uid)
                    del os.environ[AUTH]; del os.environ[HOST]
                    self.user = b'test' if uid else b'root'
                    self.assertEqual(self.auth_result(), (1, 1, 1))
                    self.assertEqual(self.auth_result(b'other'), (0, 0, 0))
                    host = Path('/home/test/.thin/ssh_host_ed25519_key' if uid else '/etc/ssh/ssh_host_ed25519_key')
                    if not uid:
                        self.assertNotEqual(self.load(), 0); self.assertFalse(host.exists())
                        host.symlink_to('/fixture')
                        self.assertNotEqual(self.load(), 0); self.assertTrue(host.is_symlink())
                        host.unlink(); Path('/fixture').rename(host)
                    self.assertEqual(self.load(), 0)
                    data, st = host.read_bytes(), host.stat()
                    self.assertEqual(st.st_mode & 0o777, 0o600)
                    self.assertEqual(self.load(), 0); self.assertEqual(host.read_bytes(), data)
                    self.assertEqual(host.stat().st_ino, st.st_ino)
                    home = Path('/home/test' if uid else '/root')
                    home.chmod(0o770)
                    self.assertEqual(self.auth_result(), (0, 0, 0))
                    if uid:
                        self.assertNotEqual(self.load(), 0)
                except BaseException:
                    import traceback
                    traceback.print_exc()
                    os._exit(1)
                os._exit(0)
            self.assertEqual(os.waitpid(child, 0)[1], 0)


if __name__ == '__main__':
    unittest.main()
