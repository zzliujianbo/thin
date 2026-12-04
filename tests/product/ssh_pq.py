#!/usr/bin/env python3
"""Require an authenticated hybrid KEX on a real Thin listener (no model, user keys or external sockets)."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

import ssh_mock as fixture

HYBRIDS = ('sntrup761x25519-sha512@openssh.com', 'sntrup761x25519-sha512',
           'mlkem768x25519-sha256', 'mlkem768nistp256-sha256', 'mlkem1024nistp384-sha384')


def verify(case, ssh, cmd, env, forced):
    root = case.workspace.tmp
    log = root / ('forced.log' if forced else 'default.log')
    control = str(root / 'mux')
    options = ['-v', '-E', str(log), '-M', '-S', control, '-N']
    if forced:
        options += ['-o', 'KexAlgorithms=' + forced]
    master = subprocess.Popen(ssh(options), cwd=case.workspace.home, env=env,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        def ready():
            if master.poll() is not None:
                raise RuntimeError(f'OpenSSH exited before authenticated control socket: {master.returncode}')
            return Path(control).exists() and cmd(ssh(['-S', control, '-O', 'check'])).returncode == 0
        fixture.wait(ready, 'authenticated OpenSSH control socket')
        trace = log.read_text()
        selected = re.findall(r'^debug1: kex: algorithm: (\S+)$', trace, re.M)
        if len(selected) != 1 or selected[0] not in HYBRIDS or (forced and selected != [forced]):
            raise RuntimeError(f'expected hybrid key exchange, negotiated {selected!r}')
        if not re.search(r'^Authenticated to .* using "publickey"\.', trace, re.M):
            raise RuntimeError('no completed public-key authentication in OpenSSH trace')
        fixture.assert_no_backend(case.workspace)
        print(f'PASS {"forced" if forced else "default"}: kex={selected[0]} auth=publickey', flush=True)
    finally:
        if master.poll() is None:
            master.terminate()
            try:
                master.wait(timeout=5)
            except subprocess.TimeoutExpired:
                master.kill(); master.wait(timeout=5)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('thin', type=Path)
    parser.add_argument('--force', choices=HYBRIDS, help='also connect with exactly this KEX enabled')
    args = parser.parse_args()
    binary = args.thin.resolve(strict=True)
    needed = subprocess.check_output(['readelf', '-dW', binary], env={'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'}, text=True)
    if re.search(r'\(NEEDED\).*\[([^]]*/)?libssh[^]]*\]', needed):
        raise RuntimeError('release unexpectedly depends on a shared libssh')
    with tempfile.TemporaryDirectory(prefix='thin-pq-', dir='/tmp') as tmp:
        case = fixture.h.Case(str(binary), tmp, 'kex')
        try:
            env, port, cmd, ssh, _, _ = fixture.ssh_fixture(case)
            fixture.start_ssh(case, env, port)
            verify(case, ssh, cmd, env, None)
            if args.force:
                verify(case, ssh, cmd, env, args.force)
        finally:
            case.close()
