"""Private PTY echo, native window, Metal presentation and tmux integration."""
import base64
import os
import pathlib
import random
import shutil
import subprocess as sp
import sys
import tempfile
import tty

from startup import check_startup


def burst():
    """Check that replies stay ordered through multiple PTY read batches."""
    tty.setraw(0)
    line = "\033[32mINFO\033[0m 한글 터미널 출력 테스트\r\n".encode()
    data = bytearray()
    expected = bytearray()
    for i in range(32):
        data.extend(line * 256)
        # Vary the alignment of multibyte characters across 1 KiB boundaries.
        data.extend(b" " * ((-len(data) - 4 - i % 3) % 1024))
        data.extend(b"\033[H" + "한".encode() + b"x" * i + b"\033[6n")
        expected.extend(f"\033[1;{i + 3}R".encode())
    tail = memoryview(data)
    while tail:
        tail = tail[os.write(1, tail):]
    received = bytearray()
    while len(received) < len(expected):
        chunk = os.read(0, 1024)
        assert chunk
        received.extend(chunk)
    assert received == expected
    pathlib.Path(sys.argv[2]).touch()


def check_burst(root, app):
    done = root / "burst-ok"
    sp.run([app, "--", sys.executable, __file__, "--burst", str(done)], check=True, timeout=10)
    assert done.exists()
    print("ANSI, Hangul and ordered cursor replies across PTY batches passed")


def child():
    tty.setraw(0)
    os.write(1, "\033[?25l\033[2J\033[H\033[48;2;33;66;99mAZ한B\033[0m한한X"
                "\033[?1h\033[?2004h\033[?1002h\033[?1006h\033[6n".encode())
    data = b""
    size = os.get_terminal_size()
    prefix = (b"\033[1;11R\x02\033OA\r\x7f\033x\x00" + "한글".encode()
              + "\033[200~한글 paste\033[201~".encode() * 4
              + b"\x16\033[<0;1;1M\033[<0;1;1m")
    while True:
        data += os.read(0, 8192)
        if len(data) < len(prefix):
            continue
        if not data.startswith(prefix):
            pathlib.Path(sys.argv[2]).write_text(repr(data))
            return
        if data.endswith(b"q"):
            assert os.get_terminal_size().columns < size.columns
            pathlib.Path(sys.argv[2]).write_bytes(data[len(prefix):])
            return
        if len(data) > len(prefix):
            os.write(1, b"\033[2;1H" + data[-1:])


def kitty():
    tty.setraw(0)
    green = b"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"
    for data in [
        b"\033[?25l\033[H\033_Ga=T,q=2,C=1,i=1,c=2,r=1,f=24,s=1,v=1;/wAA\033\\",
        b"\033_Ga=T,q=2,C=1,i=2,z=1,c=1,r=1,f=32,s=1,v=1;AAD/gA==\033\\",
        b"\033_Ga=d,d=A,q=2\033\\",
        b"\033_Ga=T,q=2,C=1,i=3,z=-1,c=1,r=1,f=100;" + green + b"\033\\",
    ]:
        os.write(1, data)
        assert os.read(0, 1) == b" "


def kitty_local():
    import _posixshmem
    import mmap

    tty.setraw(0)
    enabled = os.environ["ZTERM_KITTY_LOCAL"] == "1"

    def transmit(medium, name, expected):
        payload = base64.b64encode(os.fsencode(name))
        os.write(1, f"\033_Ga=t,i=9,f=24,s=1,v=1,t={medium};".encode() + payload + b"\033\\")
        reply = bytearray()
        while not reply.endswith(b"\033\\"):
            reply.extend(os.read(0, 256))
        assert reply.startswith(b"\033_Gi=9;") and reply.endswith(b";OK\033\\") == expected, reply

    root = pathlib.Path(sys.argv[2])
    regular = root / "ordinary"
    regular.write_bytes(b"RGB")
    transmit("f", regular, False)
    transmit("t", regular, False)
    assert regular.read_bytes() == b"RGB"
    temp = root / "tty-graphics-protocol-image"
    temp.write_bytes(b"RGB")
    transmit("t", temp, enabled)
    assert temp.exists() != enabled

    name = "/zt-" + os.urandom(8).hex()
    fd = _posixshmem.shm_open(name, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
    try:
        os.ftruncate(fd, mmap.PAGESIZE)
        with mmap.mmap(fd, mmap.PAGESIZE) as mem:
            mem[:3] = b"RGB"
            transmit("s", name, enabled)
    finally:
        os.close(fd)
        try:
            _posixshmem.shm_unlink(name)
            removed = False
        except FileNotFoundError:
            removed = True
    assert removed == enabled
    (root / "passed").touch()


def frames():
    """Send one screen change per key: line feeds, regions, inserts and noise."""
    tty.setraw(0)
    rng = random.Random(7)
    rows = os.get_terminal_size().lines
    count = 0

    def line():
        nonlocal count
        count += 1
        return rng.choice([
            f"{count} plain text",
            f"\033[1;3{count % 8}m{count} bold\033[0m 한글 e\u0301 \033[4;44munder\033[0m",
            "", f"\033[48;2;{count % 256};30;60m{count}\033[K\033[0m"])

    # Synchronized output makes each step exactly one frame.
    os.write(1, ("\033[?2026h\033[2J\033[H" + "\r\n".join(line() for _ in range(rows - 1))
                 + f"\033[{rows};1H\033[7mstatus\033[0m\033[1;{rows - 1}r\033[?2026l").encode())
    for step in range(400):
        assert os.read(0, 1) == b" "
        n = rng.randint(1, 6)
        at = rng.randint(1, rows - 4)
        out = rng.choice([
            f"\033[{rows - 1};1H" + "".join("\r\n" + line() for _ in range(n)),
            f"\033[1;1H\033[{n}L" + "\r\n".join(line() for _ in range(n)),
            f"\033[{at};1H\033[{n}M", f"\033[{at};1H\033[{n}L" + line(),
            f"\033[{at};{rng.randint(1, 40)}H" + line(),
            f"\033[{n}S", f"\033[{n}T\033[{at};3H",
            f"\033]11;#{step % 256:02x}2030\033\\",
        ])
        # Always produce a visible change, even if only blank rows moved.
        os.write(1, ("\033[?2026h" + out + f"\0337\033[{rows};10H{step}\0338\033[?2026l").encode())


def main(root, test, app):
    check_startup(app)
    check_burst(root, app)
    for local in ("1", "0"):
        directory = root / ("kitty-" + local)
        directory.mkdir()
        env = dict(os.environ, TMPDIR=str(directory), ZTERM_KITTY_LOCAL=local)
        sp.run([app, "--", sys.executable, __file__, "--kitty-local", str(directory)],
               env=env, check=True, timeout=10)
        assert (directory / "passed").exists()
    print("Kitty temporary files, shared memory, cleanup and opt-out passed")
    log = root / "received"
    env = dict(os.environ, HOME=str(root), SHELL="/bin/sh", ZTERM_FPS="1")
    sp.run([test, "compose", sys.executable, __file__, "--compose"], env=env, check=True, timeout=15)
    sp.run([test, "kitty", sys.executable, __file__, "--kitty"], env=dict(env, ZTERM_FPS="60"), check=True, timeout=15)
    sp.run([test, "frames", sys.executable, __file__, "--frames"], env=dict(env, ZTERM_FPS="240"), check=True, timeout=15)
    run = sp.run([test, "echo", sys.executable, __file__, "--child", str(log)], env=env, timeout=15)
    assert log.exists() and log.read_bytes() == b"ab" * 15 + b"q", log.read_bytes() if log.exists() else run
    run.check_returncode()
    print("keyboard, composition, selection, bracketed paste, mouse, PTY resize passed")
    if shutil.which("tmux"):
        tmux_test(root, test, env)
    sp.run([app, "--", "/bin/sh", "-c", "printf 'ZTerm'; sleep 0.2"], env=env, timeout=6, check=True)
    print("app launch and child exit passed")


def tmux_test(root, test, env):
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    command = ["tmux", "-S", str(root / "tmux.sock"), "-f", "/dev/null"]
    start = [*command, "new-session", "-A", "-s", "main"]
    try:
        for mode in ["split", "reattach"]:
            sp.run([test, mode, *start], env=env, check=True, timeout=12)
            panes = sp.check_output([*command, "list-panes", "-t", "main"])
            assert len(panes.splitlines()) == 2, panes
        print("tmux split, detach, reattach passed")
    finally:
        sp.run([*command, "kill-server"], stderr=sp.DEVNULL)


if __name__ == "__main__":
    if sys.argv[1] == "--compose":
        tty.setraw(0)
        os.write(1, "\033[2J\033[H한".encode())
        committed = os.read(0, 64)
        assert committed == "글".encode(), committed
        os.write(1, committed)
        os.read(0, 1)  # Keep the PTY open until Metal readback completes.
    elif sys.argv[1] == "--kitty-local":
        kitty_local()
    elif sys.argv[1] == "--kitty":
        kitty()
    elif sys.argv[1] == "--frames":
        frames()
    elif sys.argv[1] == "--burst":
        burst()
    elif sys.argv[1] == "--child":
        child()
    else:
        with tempfile.TemporaryDirectory() as directory:
            main(pathlib.Path(directory), *sys.argv[1:])
