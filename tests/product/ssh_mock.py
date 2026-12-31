#!/usr/bin/env python3
"""Real OpenSSH → embedded Thin, using only owned loopback sockets and ephemeral keys."""
from concurrent.futures import ThreadPoolExecutor
from itertools import zip_longest
import json
import os
from pathlib import Path
import pwd
import re
import socket
import socketserver
import subprocess
import sys
import tempfile
import termios
import threading
import time

import daemon_mock as h

LOOP = '127.0.0.1'
CLIENT_IP = '127.0.0.2'  # Distinct from the listener: verify the actual TCP peer.
RESTORE = b'\x18\x1b[0m\x1b[?2004l\x1b[23;2t\x1b[?2026l\x1b[?25h'


def assert_login_screen(child, project):
    rows = [row.rstrip() for row in child.screen.text().splitlines()]
    title, = [i for i, row in enumerate(rows) if 'Welcome back' in row]
    status, = [i for i, row in enumerate(rows) if 'Connected to Thin via SSH' in row]
    # The fixture grid only keeps ASCII. Check the logo on the wire.
    assert status == title + 2 and '▄█▀'.encode() in child.capture, rows
    expected = [f'Client IP  {CLIENT_IP}', f'Project    {project}', 'Mode       daemon']
    assert rows[status + 2:status + 5] == expected, rows
    assert rows[status + 5].startswith('Model      ' + h.MODEL), rows
    assert all(rows.count(row) == 1 for row in expected)
    assert not any(row.startswith(('Mode:', 'Project:', 'Client IP:')) for row in rows)


def free_port():
    with socket.socket() as s:
        s.bind((LOOP, 0))
        return s.getsockname()[1]


def wait(check, what, seconds=12):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(.04)
    raise AssertionError(what)


class Reply(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(6)
        chunks = bytearray()
        while len(chunks) < 1024 * 1024:
            data = self.request.recv(8192)
            if not data:
                break
            chunks.extend(data)
        if chunks:
            self.request.sendall(b'owned:' + chunks)


def exchange(port, data):
    # A real half-close: the destination will not answer until EOF. Detects
    # dropping buffered input or treating directional EOF as a full disconnect.
    with socket.create_connection((LOOP, port), timeout=8) as sock:
        sock.sendall(data)
        sock.shutdown(socket.SHUT_WR)
        f = sock.makefile('rb')
        with f:
            assert f.read() == b'owned:' + data, 'tunnel payload or half-close lost'


def port_closed(port):
    with socket.socket() as sock:
        sock.settimeout(.3)
        return sock.connect_ex((LOOP, port)) != 0


def plain_boundary(app, root):
    case = h.Case(app, root, 'unix-only')
    try:
        h.run_conflict(app, case.workspace, ['--daemon', '--ssh-listen', '127.0.0.1:2222'], 'retired combined daemon flags')
        daemon = case.start_daemon()
        h.assert_no_tcp_listener(daemon.proc.pid)
    finally:
        case.close()


def ssh_fixture(case):
    ws = case.workspace
    env = ws.env()
    keydir = ws.root / 'keys'
    keydir.mkdir(mode=0o700)
    def cmd(args, timeout=10):
        return subprocess.run(args, cwd=ws.home, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    for name in ('host', 'client', 'limited', 'stranger'):
        assert cmd(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(keydir / name)]).returncode == 0
    auth = keydir / 'authorized_keys'
    def authorize(client=True):
        tmp = keydir / 'next'
        lines = [(keydir / 'client.pub').read_bytes()] if client else []
        lines.append(b'no-port-forwarding ' + (keydir / 'limited.pub').read_bytes())
        tmp.write_bytes(b''.join(lines))
        tmp.chmod(0o600)
        tmp.replace(auth)
    authorize()
    port = free_port()
    env.update(THIN_SSH_AUTHORIZED_KEYS=str(auth), THIN_SSH_HOST_KEY=str(keydir / 'host'))
    known = keydir / 'known_hosts'
    def pin(name):
        known.write_bytes(f'[{LOOP}]:{port} '.encode() + (keydir / f'{name}.pub').read_bytes())
    pin('host')
    user = pwd.getpwuid(os.geteuid()).pw_name
    base = ['-F', '/dev/null', '-b', CLIENT_IP, '-p', str(port), '-l', user, '-o', 'ConnectTimeout=4',
            '-o', 'IdentityAgent=none', '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes',
            '-o', 'UserKnownHostsFile=' + str(known), '-o', 'GlobalKnownHostsFile=/dev/null',
            '-o', 'StrictHostKeyChecking=yes', '-o', 'ExitOnForwardFailure=yes']
    def ssh(opts, key='client', dest=LOOP, command=()):
        return ['ssh', *base, '-i', str(keydir / key), *opts, dest, *command]
    return env, port, cmd, ssh, pin, authorize


def start_ssh(case, env, port):
    ws = case.workspace
    daemon = h.Child(case.app, ['--ssh-listen', f'{LOOP}:{port}'], ws.home, env, 'daemon', ws.logs, False)
    case.children.append(daemon); case.daemon = daemon
    # The control socket is bound before the SSH listener. Wait for this
    # daemon's actual TCP LISTEN inode without opening an extra SSH channel.
    deadline = time.monotonic() + 25
    h.wait_daemon_socket(case)
    proc = Path('/proc') / str(daemon.proc.pid)
    def ssh_listening():
        assert daemon.proc.poll() is None, 'daemon exited before SSH listen'
        for line in (proc / 'net/tcp').read_text().splitlines()[1:]:
            fields = line.split()
            if fields[1] == f'0100007F:{port:04X}' and fields[3] == '0A':
                for fd in (proc / 'fd').iterdir():
                    try:
                        if os.readlink(fd) == f'socket:[{fields[9]}]':
                            return True
                    except FileNotFoundError:
                        continue  # A transient control connection closed.
        return False
    wait(ssh_listening, 'owned SSH listener not ready', deadline - time.monotonic())
    return daemon.proc.pid


def grid_probe(case, args, env, label, initial, resized, *, check_events=False):
    """Compare the actual composer's wrap grid, not the length of its welcome row."""
    child = h.Child(args[0], args[1:], case.workspace.home, env, label, columns=initial)
    case.children.append(child)
    screen = child.screen
    child.pump_until(lambda: child.idle_after(0) and screen.prefix().rstrip() in screen.text(), label)
    if label == 'embedded SSH':
        assert_login_screen(child, case.workspace.home)
    else:
        screen.assert_mode('daemon')
    measured = []
    initial_count = None
    for columns in (initial, resized):
        if columns != initial:
            # The settled empty draft fits at both widths. Keep the screen model's
            # real rows and cursor; never synthesize a product redraw on resize.
            termios.tcsetwinsize(child.slave, (screen.rows, columns))
            screen.grid = [(row + [' '] * columns)[:columns] for row in screen.grid]
            screen.columns = columns
        assert termios.tcgetwinsize(child.slave) == (screen.rows, columns)
        # One small edit gets an ordered response; resize alone is intentionally
        # passive. The following long edit must use the actual new geometry.
        mark = child.mark(); child.send(b'G')
        child.pump_until(lambda: child.frame_after(mark) and
                         ''.join(screen.grid[screen.row]).rstrip() == screen.prefix() + 'G', label + ': prefix')
        prefix = screen.prefix()
        assert screen.text().count(prefix.rstrip()) == 1, (label, columns, 'duplicate prompt after resize')
        width = columns - 1  # chrome reserves one cell; unlike native body wrap
        tail = 'XXXXXXXEND'
        draft = 'G' + 'X' * (width * 2 - len(prefix) - 1) + tail
        mark = child.mark(); child.send(draft[1:].encode())
        child.pump_until(lambda: child.frame_after(mark) and
                         ''.join(screen.grid[screen.row][:screen.col]).endswith('END'),
                         f'{label}: {columns}-column complete draft')
        sample = [''.join(row).rstrip() for row in screen.grid[screen.row - 2:screen.row + 1]]
        sizes = tuple(map(len, sample))
        assert sample == [prefix + draft[:width - len(prefix)], 'X' * width, tail] and screen.col == len(tail), \
            (label, columns, sizes, screen.col)
        measured.append(sizes)
        mark = child.mark(); child.send(b'\x15')
        child.pump_until(lambda: child.idle_after(mark), label + ': cleared')
        if check_events:
            visible = lambda: '\n'.join(''.join(row).rstrip() for row in screen.grid)
            mark = child.mark(); child.send_line('/usage')
            child.pump_until(lambda: child.frame_after(mark) and 'Session tokens' in visible(), 'usage opened')
            mark = child.mark(); child.send(b'\x1b[6~')
            child.pump_until(lambda: child.frame_after(mark) and 'Last change columns:' in visible(), 'SSH event counters')
            panel = visible().splitlines()
            assert f'Initial SSH columns: {initial}' in panel and f'Reported columns: {columns}' in panel
            count, = [int(m[1]) for row in panel if (m := re.fullmatch(r'Window changes: (\d+)', row))]
            assert f'Last change columns: {columns if count else "none"}' in panel
            if initial_count is None:
                initial_count = count
            else:
                assert count > initial_count, 'SSH resize did not advance the connection counter'
            mark = child.mark(); child.send(b'\x1b')
            child.pump_until(lambda: child.idle_after(mark) and 'Last change columns:' not in visible(), 'usage closed')
    child.send(b'\x04')
    assert child.wait_exit(label, 15) == 0
    return measured


def geometry(app, root):
    case = h.Case(app, root, 'geometry')
    try:
        case.start_model(lambda *_: None)  # no inference; these are unsent drafts
        env, port, _, ssh, _, _ = ssh_fixture(case)
        start_ssh(case, env, port)
        for initial, resized in ((128, 210), (160, 128), (210, 160), (181, 187)):
            # Same executable, daemon, project, client TERM and client PTY geometry.
            local = grid_probe(case, [app], env, 'direct PTY', initial, resized)
            remote = grid_probe(case, ssh(['-tt']), env, 'embedded SSH', initial, resized,
                                check_events=(initial, resized) == (181, 187))
            assert remote == local
        assert case.model.count() == 0
    finally:
        case.close()


def assert_no_backend(ws):
    assert not h.session_files(ws.home) and not list((ws.home / '.thin/session-index').glob('*/*.json'))
    assert [p.name for p in h.runtime_sockets(ws.runtime)] == ['daemon.sock'], 'unexpected worker socket'


def transport_process(daemon_pid):
    pid, = h.children_of(daemon_pid)  # recursive: no worker or other descendant
    proc = Path('/proc') / str(pid)
    assert (proc / 'cmdline').read_bytes().split(b'\0')[1:3] == [b'--internal-ssh', str(daemon_pid).encode()]
    return proc


def assert_only_forward_sockets(proc, ssh_port, reverse_port):
    # All sockets in the owned child must be attributable to this connection:
    # incoming SSH TCP, reverse TCP listener, and its deliberately held flow.
    # A connected Unix-domain daemon-control fd would not match these inodes.
    inodes = {v[8:-1] for p in (proc / 'fd').iterdir() if (v := os.readlink(p)).startswith('socket:[')}
    found = set()
    for line in (proc / 'net/tcp').read_text().splitlines()[1:]:
        row = line.split()
        if row[9] in inodes:
            address, port = row[1].split(':')
            assert address == '0100007F'
            found.add((row[9], int(port, 16), row[3]))
    assert {i for i, _, _ in found} == inodes, 'non-fixture socket in forwarding process'
    assert len(found) == 3 and {(p, st) for _, p, st in found} == {
        (ssh_port, '01'), (reverse_port, '0A'), (reverse_port, '01')}, 'forwarding fd attribution'


def credential_free_forward(app, root):
    case = h.Case(app, root, 'without-provider')  # intentionally no start_model/config/credential
    ws = case.workspace
    env, port, cmd, ssh, pin, _ = ssh_fixture(case)
    canary = 'THIN_TEST_DAEMON_ONLY_CANARY'
    master = None
    try:
        assert not (ws.home / '.thin/config.json').exists()
        daemon_pid = start_ssh(case, {**env, canary: 'fixture-only'}, port)
        entry = (canary + '=fixture-only').encode()
        assert entry in (Path('/proc') / str(daemon_pid) / 'environ').read_bytes().split(b'\0')
        with socket.create_connection((LOOP, port), timeout=5) as raw, raw.makefile('rb') as greeting:
            raw.sendall(b'SSH-2.0-fixture\r\n')  # identification only; no authentication
            assert greeting.readline(256).startswith(b'SSH-'), 'handshake did not start'
            proc = transport_process(daemon_pid)
            assert not any(e.startswith(canary.encode() + b'=') for e in (proc / 'environ').read_bytes().split(b'\0')), 'daemon-only environment reached pre-auth child'
        wait(lambda: not h.children_of(daemon_pid), 'incomplete handshake not reaped')

        # Same listed client, different server pin: distinguish server identity
        # failure from the genuinely unlisted client under the restored pin.
        pin('stranger')
        for key in ('client', 'stranger'):
            wrong = cmd(ssh(['-N'], key))
            assert wrong.returncode == 255 and b'Host key verification failed' in wrong.stderr
        pin('host')
        denied = cmd(ssh(['-N'], 'stranger'))
        assert denied.returncode == 255 and b'Permission denied (publickey' in denied.stderr
        assert b'Connected to Thin via SSH' not in denied.stdout + denied.stderr
        wait(lambda: not h.children_of(daemon_pid), 'negative-control child not reaped')

        ctl = str(ws.tmp / 'mux')
        with socket.socket() as dest, tempfile.TemporaryFile(dir=ws.tmp) as forward_output:
            dest.bind((LOOP, 0)); dest.listen(1); dest.settimeout(8)
            master = subprocess.Popen(ssh(['-M', '-S', ctl, '-N']), cwd=ws.home, env=env,
                                      stdin=subprocess.DEVNULL, stdout=forward_output, stderr=subprocess.DEVNULL)
            def ready():
                assert master.poll() is None, 'credential-free -N failed'
                return Path(ctl).exists() and cmd(ssh(['-S', ctl, '-O', 'check'])).returncode == 0
            wait(ready, 'credential-free SSH mux')
            alloc = cmd(ssh(['-S', ctl, '-O', 'forward', '-R', f'{LOOP}:0:{LOOP}:{dest.getsockname()[1]}']))
            assert alloc.returncode == 0 and alloc.stdout.strip().isdigit()
            reverse = int(alloc.stdout.strip())
            with socket.create_connection((LOOP, reverse), timeout=8) as origin:
                accepted, _ = dest.accept()
                with accepted:
                    accepted.settimeout(8)
                    origin.sendall(b'A'); assert accepted.recv(1) == b'A'
                    assert_only_forward_sockets(transport_process(daemon_pid), port, reverse)
                    assert_no_backend(ws)
                    accepted.sendall(b'B'); assert origin.recv(1) == b'B'
                    master.kill(); master.wait(timeout=8)
                    for sock in (origin, accepted):
                        try:
                            assert sock.recv(1) == b'', 'held flow survived disconnect'
                        except ConnectionResetError:
                            pass  # abrupt link loss is also terminal; a timeout is not
            assert os.fstat(forward_output.fileno()).st_size == 0, 'forward-only connection printed interactive output'
            wait(lambda: port_closed(reverse) and not h.children_of(daemon_pid), 'forward-only cleanup')
            assert case.daemon.proc.poll() is None
            assert_no_backend(ws)
    finally:
        if master is not None and master.poll() is None:
            master.kill(); master.wait(timeout=8)
        case.close()


def parallel_views(case, view, turns):
    ws = case.workspace
    a, b = view('client-a'), view('client-b')
    assert a.proc.pid != b.proc.pid

    def turn(child, prompt):
        mark = child.mark(); child.send_line(prompt)
        answer = turns[prompt][1]
        def delivered():
            if not child.idle_after(mark, answer.encode()):
                return False
            if prompt != follow:
                return True
            # The first idle answer can still show the pending default effort.
            # An idle metadata poll retires it after history exists. Snapshot
            # the complete frame with only this fixture's lasting capability hint.
            screen = child.screen
            return screen.row > 0 and ''.join(screen.grid[screen.row - 1]).rstrip() == (
                'Thinking setting not applied. Supported levels unknown.')
        child.pump_until(delivered, 'independent reply: ' + prompt, 30, guard=case.model.check)
        for marker in ('Connected to Thin via SSH', 'Welcome back', CLIENT_IP, 'Mode       daemon'):
            assert marker not in child.screen.text(), 'SSH welcome leaked into the conversation'
        return h.wait_checkpoint(ws.home, answer).stem

    def identity(ident):
        h.assert_live_project(ws.home, ws.home, ident, 'daemon')
        record, = (ws.home / '.thin/session-index').glob(f'*/{ident}.json')
        row = json.loads(record.read_text()); pid = row['pid']; endpoint = row['endpoint']
        assert pid in h.children_of(case.daemon.proc.pid) and Path(endpoint) in h.runtime_sockets(ws.runtime)
        argv = (Path('/proc') / str(pid) / 'cmdline').read_bytes().split(b'\0')
        assert argv[1:5] == [b'--internal-worker', os.fsencode(endpoint), ident.encode(), b'daemon']
        return pid, endpoint

    first, second, follow = turns
    ida, idb = turn(a, first), turn(b, second)
    assert ida != idb and a.proc.poll() is None and b.proc.poll() is None
    wa, wb = identity(ida), identity(idb)
    assert wa[0] != wb[0] and wa[1] != wb[1]
    a.kill(); a.wait_exit('first simultaneous client disconnect', 10)
    assert turn(b, follow) == idb and identity(idb) == wb and identity(ida) == wa
    # Both local OpenSSH stderr and the remote TUI share this PTY. Check the
    # actual handoff on it, in addition to reconnect's separate stderr check.
    assert b.screen.idle()
    prompt_line = ''.join(b.screen.grid[b.screen.row])
    before = b.screen.history + [''.join(row) for row in b.screen.grid[:b.screen.row]]
    mark = b.mark(); b.send(b'\x04'); assert b.wait_exit('second simultaneous client exit', 15) == 0
    b.drain()
    b.assert_termios_restored()
    rows = b.screen.history + [''.join(row) for row in b.screen.grid]
    closed = f'Connection to {LOOP} closed.'
    at = len(b.screen.history) + b.screen.row
    balance = 'Balance: unavailable'  # The fixture channel has no account balance provider.
    exit_bytes = b.capture[mark:]
    assert exit_bytes.count(RESTORE) == 1 and RESTORE + b'\r\n\x1b[K\r\n\x1b[K\x1b[38;5;245m' + balance.encode() + b'\x1b[0m\r\n\x1b[K\r\n\x1b[K' in exit_bytes, 'lost SSH terminal handoff'
    assert at >= 5 and b.screen.col == 0 and not rows[at].strip()
    assert rows[at - 5] == prompt_line, 'SSH exit changed the final prompt'
    assert [row.rstrip() for row in rows[at - 4:at]] == ['', balance, '', closed], 'balance must precede the SSH close notice'
    assert sum(row.rstrip() == balance for row in rows) == 1
    assert sum(closed in line for line in rows) == 1
    # Compare the displayed transcript, not a guessed representation of each turn.
    # Scrolling one row at the bottom may move it into native history.
    after = rows[:at - 5]
    assert after == before, ('SSH exit changed the displayed transcript (row, before, after)', [
        (i, old, new) for i, (old, new) in enumerate(zip_longest(before, after)) if old != new])


def forwarding_after_shell(case, view, env, cmd, ssh, target):
    # A dedicated -N master wants to stay connected even after its mux TUI
    # exits. That distinguishes server close from a normal client disconnect.
    ws = case.workspace
    for kind in ('refused', 'reverse', 'direct'):
        label = 'mux-' + kind
        ctl = str(ws.tmp / label)
        args = ssh(['-M', '-S', ctl, '-N'])
        master = h.Child(args[0], args[1:], ws.home, env, label, ws.logs, False)
        case.children.append(master)
        def control(*opts): return cmd(ssh(['-S', ctl, '-O', *opts]))
        def ready():
            assert master.proc.poll() is None, 'forwarding control master exited'
            return Path(ctl).exists() and control('check').returncode == 0
        wait(ready, label)
        # The echo server already occupies target; a failed bind must not latch
        # forwarding ownership. A successful dynamic bind must return its port.
        flag = '-L' if kind == 'direct' else '-R'
        if kind == 'direct':
            assigned = free_port()
            spec = f'{LOOP}:{assigned}:{LOOP}:{target}'
            assert control('forward', flag, spec).returncode == 0
            # A client-side listener alone has no server-side SSH channel.
            exchange(assigned, b'confirm-direct-channel-before-shell-exit')
        elif kind == 'reverse':
            spec = f'localhost:0:{LOOP}:{target}'
            reply = control('forward', flag, spec)
            assert reply.returncode == 0 and reply.stdout.strip().isdigit(), 'missing assigned port'
            assigned = int(reply.stdout.strip())
        else:
            reply = control('forward', flag, f'{LOOP}:{target}:{LOOP}:{target}')
            assert reply.returncode != 0, 'occupied reverse port was accepted'
        # Forbid a fallback standalone connection if the master disappears.
        c = view(label + '-shell', ['-S', ctl, '-o', 'ProxyCommand=false'])
        c.send(b'\x04'); assert c.wait_exit('mux TUI exit', 15) == 0
        if kind != 'refused':
            exchange(assigned, b'confirmed-listener-after-shell-exit')
            assert control('cancel', flag, spec).returncode == 0
            wait(lambda: port_closed(assigned), 'listener survived confirmed cancel')
            assert control('exit').returncode == 0
        master.wait_exit(label, 10)


def integration(app, root):
    case = h.Case(app, root, 'embedded')
    ws = case.workspace
    prompt = 'Complete the isolated SSH disconnect check.'
    answer = 'Owned task continued after transport disconnect.'
    arrived, release = threading.Event(), threading.Event()
    detach_prompt = 'Complete the keyboard detach check.'
    detach_answer = 'Owned task continued after keyboard detach.'
    detach_arrived, detach_release = threading.Event(), threading.Event()
    turns = {'Alpha SSH request': (['Alpha SSH request'], 'Alpha worker replied.'),
             'Beta SSH request': (['Beta SSH request'], 'Beta worker replied.'),
             'Continue beta': (['Beta SSH request', 'Continue beta'], 'Beta still attached.')}

    def plan(model, state, body):
        assert CLIENT_IP not in json.dumps(body), 'terminal peer address leaked into an inference request'
        users = h.real_users(body)
        if users and users[-1] in turns:
            history, reply = turns[users[-1]]
            assert users == history, 'SSH client histories crossed or disappeared'
            return h.text_answer(reply)
        if users == [detach_prompt]:
            detach_arrived.set()
            assert detach_release.wait(40), 'keyboard detach gate'
            return h.text_answer(detach_answer)
        assert model.count() == 1 and prompt in users
        arrived.set()
        assert release.wait(40), 'disconnect gate'
        return h.text_answer(answer)

    def view(label, opts=(), stderr=None, columns=110, rows=30):
        args = ssh(['-tt', *opts])
        if stderr is not None:
            # Keep OpenSSH's real stdin/stdout PTY but record its *local* fd 2
            # separately from Thin's terminal bytes. No -q or log filtering.
            args = ['/bin/sh', '-c', 'exec "$@" 2>"$0"', str(stderr), *args]
        child = h.Child(args[0], args[1:], ws.home, env, label, columns=columns, rows=rows)
        case.children.append(child)
        child.pump_until(lambda: child.frame_after(0) and child.screen.idle(), 'real SSH TUI', 25, guard=case.model.check)
        assert_login_screen(child, ws.home)
        return child
    master = None
    try:
        # Bind the HTTP fixture before choosing the SSH listener port; choosing
        # then closing a probe socket does not reserve that port for Thin.
        case.start_model(plan)
        env, port, cmd, ssh, _, authorize = ssh_fixture(case)
        start_ssh(case, env, port)
        assert cmd(ssh(['-N'], 'stranger')).returncode == 255, 'unlisted identity accepted'
        assert cmd(ssh([], command=['true'])).returncode != 0, 'exec must not be provided'
        assert cmd(ssh(['-N', '-R', '127.0.0.1:0:127.0.0.1:1'], 'limited')).returncode != 0
        assert cmd(ssh(['-N', '-R', '0.0.0.0:0:127.0.0.1:1'])).returncode != 0, 'wildcard reverse listen accepted'
        assert cmd(ssh(['-s'], command=['sftp'])).returncode != 0
        with socketserver.ThreadingTCPServer((LOOP, 0), Reply) as echo:
            echo.daemon_threads = True
            threading.Thread(target=echo.serve_forever, daemon=True).start()
            target = echo.server_address[1]
            local, remote = free_port(), free_port()
            while remote == local: remote = free_port()
            local_spec = f'{LOOP}:{local}:{LOOP}:{target}'; remote_spec = f'{LOOP}:{remote}:{LOOP}:{target}'
            ctl = str(ws.tmp / 'mux')
            master = subprocess.Popen(ssh(['-M', '-S', ctl, '-N', '-L', local_spec, '-R', remote_spec]), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            def ctlcmd(*args): return cmd(ssh(['-S', ctl, *args]))
            def ready():
                assert master.poll() is None, 'forward-only client failed'
                return Path(ctl).exists() and ctlcmd('-O', 'check').returncode == 0
            wait(ready, 'authenticated -N control master not ready')
            with ThreadPoolExecutor(max_workers=4) as pool:
                transfers = [pool.submit(exchange, p, os.urandom(131072)) for p in (local, remote, remote, local)]
                for transfer in transfers: transfer.result(timeout=15)
            assert cmd(ssh(['-W', f'{LOOP}:{target}'], 'limited')).returncode != 0, 'restricted key opened a direct channel'
            assert ctlcmd('-O', 'cancel', '-R', remote_spec).returncode == 0
            wait(lambda: port_closed(remote), 'reverse listener leaked after cancel')
            allocated = ctlcmd('-O', 'forward', '-R', f'{LOOP}:0:{LOOP}:{target}')
            assert allocated.returncode == 0 and allocated.stdout.strip().isdigit()
            assigned = int(allocated.stdout.strip()); exchange(assigned, b'allocated-on-server')
            assert not h.session_files(ws.home) and not list((ws.home / '.thin' / 'session-index').glob('*/*.json')), 'forward-only created a session'
            assert case.model.count() == 0
            authorize(False)
            assert cmd(ssh(['-N'])).returncode == 255, 'revoked key admitted on new connection'
            exchange(local, b'old-connection-is-still-owned')
            authorize()
            master.terminate(); master.wait(timeout=8); master = None
            wait(lambda: port_closed(assigned), 'connection close retained reverse port')
            (ws.home / 'browse proof').mkdir()
            c = view('tui-tunnel', ['-L', local_spec, '-R', remote_spec], columns=187, rows=39)
            # The mock screen consumes DSR without replying. Deliver the CPR only
            # now, after view() observed the complete idle prompt over OpenSSH.
            assert b'\x1b[6n' in c.capture, 'no startup DSR before the first complete SSH prompt'
            mark = c.mark()
            c.send(b'\x1b[1;1R')
            c.send(b'/')
            visible = lambda: '\n'.join(''.join(row) for row in c.screen.grid)
            def no_inference():
                case.model.check()
                assert case.model.count() == 0, 'unsent slash triggered inference'
            c.pump_until(lambda: c.frame_after(mark) and '\n> /model ' in visible() and '\n  /login ' in visible(),
                         'first slash after late CPR shows /model and /login without Enter', guard=no_inference)
            mark = c.mark(); c.send_line('usage')  # complete the existing slash draft
            c.pump_until(lambda: c.frame_after(mark) and 'Session tokens' in visible(),
                         'opened usage panel', guard=case.model.check)
            mark = c.mark(); c.send(b'\x1b[6~')  # terminal diagnostics are on the last page
            expected = ('Terminal: embedded SSH', 'Reported columns: 187',
                        'Layout columns: 187', 'Editor/tool columns: 186')
            c.pump_until(lambda: c.frame_after(mark) and all(s in visible() for s in expected),
                         'SSH terminal geometry in local usage panel', guard=case.model.check)
            mark = c.mark(); c.send(b'\x04')
            c.pump_until(lambda: c.frame_after(mark) and c.screen.idle() and expected[0] not in visible(),
                         'Ctrl+D returned from usage without closing SSH', guard=case.model.check)
            def nonempty_rows():
                return [row.strip() for row in visible().splitlines() if row.strip()]

            for attempt in (1, 2):
                mark = c.mark(); c.send_line('/cd')
                c.pump_until(lambda: c.idle_after(mark) and nonempty_rows().count(str(ws.home)) == attempt,
                             'SSH current directory after /usage', guard=no_inference)
                lines = nonempty_rows()
                welcome, = [i for i, row in enumerate(lines) if 'Welcome back' in row]
                assert_login_screen(c, ws.home)
                assert welcome < lines.index('Mode       daemon') < lines.index('/usage')
                assert [row for row in lines if row in ('/usage', '/cd', str(ws.home))] == [
                    '/usage', *(['/cd', str(ws.home)] * attempt)], lines
            mark = c.mark(); c.send(b'/cd   bro')
            c.pump_until(lambda: c.frame_after(mark) and 'browse proof' in c.screen.text(),
                         'real SSH directory picker with repeated spaces', guard=case.model.check)
            mark = c.mark(); c.send(b'\x1b')
            c.pump_until(lambda: c.frame_after(mark) and 'browse proof' not in c.screen.text(),
                         'SSH directory picker dismissed', guard=case.model.check)
            mark = c.mark(); c.send(b'\x15')
            c.pump_until(lambda: c.frame_after(mark) and c.screen.idle(), 'cleared SSH draft', guard=case.model.check)
            assert case.model.count() == 0
            exchange(local, b'with-tui-local'); exchange(remote, b'with-tui-remote')
            c.send_line(prompt)
            c.pump_until(arrived.is_set, 'owned request arrived', 20, guard=case.model.check)
            c.proc.kill(); c.wait_exit('abrupt link loss', 10)
            release.set()
            h.wait_checkpoint(ws.home, answer)
            wait(lambda: port_closed(remote), 'TUI tunnel leaked')
            ident = h.session_id(ws.home)
            stderr = ws.logs / 'reconnect.ssh.stderr'
            c = view('reconnect', stderr=stderr)
            case.pick_session(c, ws.home, ident, prompt)
            mark = c.mark(); c.send(b'\r')
            c.pump_until(lambda: c.frame_after(mark, answer.encode()) and c.screen.idle(), 'restored surviving task', 25, guard=case.model.check)
            assert case.model.count() == 1
            mark = c.mark(); c.send(b'\x04')
            code = c.wait_exit('normal SSH exit', 15)
            c.drain()
            diagnostic = stderr.read_bytes().splitlines()
            assert code == 0 and diagnostic == [f'Connection to {LOOP} closed.'.encode()], (code, diagnostic)
            assert RESTORE in c.capture[mark:], 'lost terminal restore tail'
            assert sum(row.rstrip() == 'Balance: unavailable' for row in c.screen.text().splitlines()) == 1, 'missing SSH exit balance'
            d = view('keyboard-detach')
            d.send_line(detach_prompt)
            d.pump_until(detach_arrived.is_set, 'keyboard detach request arrived', guard=case.model.check)
            detach_id = h.wait_checkpoint(ws.home, detach_prompt).stem
            observer = view('observe-live-task', columns=160)
            def inspect_running(attached):
                mark = observer.mark(); observer.send_line('/resume')
                def observed():
                    for row in observer.screen.grid:
                        line = ''.join(row)
                        if (detach_prompt in line or detach_id[:8] in line) and 'Running' in line:
                            return ('Attached' in line) == attached and observer.frame_after(mark)
                    return False
                observer.pump_until(observed, 'observed running task and its controller', guard=case.model.check)
                mark = observer.mark(); observer.send(b'\x1b')
                # A running row animates above the otherwise idle composer. Wait
                # for the picker itself to disappear, not just the next frame.
                observer.pump_until(lambda: observer.idle_after(mark) and not any(
                    detach_prompt in ''.join(row) or detach_id[:8] in ''.join(row) for row in observer.screen.grid),
                    'closed read-only picker', guard=case.model.check)
            inspect_running(True)
            mark = d.mark(); d.send(b'\x04')
            d.pump_until(lambda: d.frame_after(mark, b'Press Ctrl+D again to disconnect.'),
                         'first Ctrl+D offered detach', guard=case.model.check)
            d.send(b'\x04')
            assert d.wait_exit('busy SSH keyboard detach', 10) == 0
            d.assert_termios_restored()
            inspect_running(False)
            observer.send(b'\x04'); assert observer.wait_exit('observer exit', 10) == 0
            detach_release.set()  # No reply until the SSH process is gone.
            detach_id = h.wait_checkpoint(ws.home, detach_answer).stem
            d = view('after-keyboard-detach')
            case.pick_session(d, ws.home, detach_id, detach_prompt)
            mark = d.mark(); d.send(b'\r')
            d.pump_until(lambda: d.idle_after(mark, detach_answer.encode()), 'resumed keyboard-detached task', guard=case.model.check)
            assert case.model.count() == 2
            d.send(b'\x04'); assert d.wait_exit('resumed client exit', 10) == 0
            forwarding_after_shell(case, view, env, cmd, ssh, target)
            echo.shutdown()
        parallel_views(case, view, turns)
        assert case.model.count() == 5
    finally:
        detach_release.set()
        release.set()
        if master is not None and master.poll() is None:
            master.kill(); master.wait(timeout=8)
        case.close()


if __name__ == '__main__':
    app = str(Path(sys.argv[1]).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='thin-ssh-', dir='/tmp') as tmp:
        plain_boundary(app, tmp)
        geometry(app, tmp)
        credential_free_forward(app, tmp)
        integration(app, tmp)
    print('PASS embedded SSH: 128/160/210-column PTY geometry and resize parity, wrong-pin and unlisted-key refusal, credential-free -N, key reload, PTY + -L/-R, distinct live workers and reconnect without replay')
