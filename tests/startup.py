"""Shared checks for the shipped app's default shell and command override."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


# Report horizontal scrolling (21) so tmux uses margins for side-by-side panes.
ATTRIBUTES = """
import os, sys, tty
tty.setraw(0)
os.write(1, b"\\033[c")
data = b""
while not data.endswith(b"c"):
    data += os.read(0, 64)
open(sys.argv[1], "wb").write(data)
"""


def check_startup(app):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        log = root / "invocations"
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
                   SHELL=str(root / "my shell"), ZTERM_TEST_LOG=str(log))
        # Catch even an attempted automatic tmux invocation followed by a fallback.
        for name in ("my shell", "sh", "tmux"):
            program = root / name
            program.write_text(f'#!{shutil.which("sh")}\n'
                               'test -t 0 && test -t 1 || exit 1\n'
                               'printf "%s:%s\\n" "${0##*/}" "$*" >> "$ZTERM_TEST_LOG"\n')
            program.chmod(0o700)

        def check(expected, *args):
            log.write_text("")
            subprocess.run([app, *args], env=env, timeout=8, check=True)
            assert log.read_text() == expected + "\n", (args, log.read_text())

        check("my shell:")
        check("tmux:attach -t work", "tmux", "attach", "-t", "work")
        env["SHELL"] = ""
        check("sh:", "--")
        del env["SHELL"]
        check("sh:")
        print("default shell, explicit tmux and sh fallback passed")
        subprocess.run([app, "--", sys.executable, "-c", ATTRIBUTES, str(log)], timeout=8, check=True)
        assert log.read_bytes() == b"\033[?62;21;22c", log.read_bytes()
        print("device attributes passed")
