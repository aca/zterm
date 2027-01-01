# zterm

A terminal that starts your default shell in each window. It is made for tmux users, so it leaves out tabs, splits, and scrollback. Installing tmux is optional.

All three platforms share a Zig core and libghostty-vt. Android (on Termux:X11) and Linux PCs (on native Wayland) render with FreeType and the CPU. Each system handles final screen composition. macOS uses AppKit and Metal.

## Running on a Wayland PC

After installing, run `zterm` from a terminal on the PC. The default window has no title bar; use your window manager's shortcuts to move and resize it. XWayland and `DISPLAY` are not needed.

You can also launch it remotely if the same user account has a Wayland session open and `XDG_RUNTIME_DIR` is set in the SSH environment. In the example below, `root` is the SSH alias for the PC. The window opens on the PC's screen, and the SSH connection stays open until you close the window.

```sh
ssh root zterm
```

If `WAYLAND_DISPLAY` is not set, the default socket `wayland-0` is used. If you use a different socket, specify its actual name, as in `ssh root 'WAYLAND_DISPLAY=wayland-1 zterm'`.

- Dragging over text copies it to the clipboard. If a program is using the mouse, hold `Shift` while dragging. `Ctrl+Shift+C` copies the selection again.
- `Win+V` (Super+V), `Ctrl+Shift+V`, or `Shift+Insert` pastes up to 1 MiB of UTF-8 text, following the program's bracketed paste setting.
- Korean input requires an input method and compositor support for `text-input-v3`. Text being composed is only shown on screen, underlined; only committed text is sent to the PTY.

## Running on macOS

Built for Apple Silicon and macOS 14 or later. Open `dist/ZTerm.app`, or extract it from the ZIP and move it to the Applications folder. It is ad-hoc signed locally and is not notarized by Apple. XQuartz and a separate libghostty installation are not needed.

```sh
open dist/ZTerm.app
dist/ZTerm.app/Contents/MacOS/ZTerm zsh
```

- The title bar and window buttons hide automatically. Move the pointer into the top 5 pt of the window to reveal the title bar. Drag the title bar to move the window, or drag a corner to resize it. Even while the title bar is hidden, `⌘M` minimizes the window and `⌘W` closes it.
- Copy dragged text with `⌘C` and paste with `⌘V` or `Ctrl+Shift+V`. If a program is using the mouse, hold `Shift` while dragging. `Option` is passed to the terminal as the Alt key.
- While composing Korean, the full two-cell width of the current character is underlined. When you commit it, the underline disappears in place. Glyphs are cached as monochrome masks drawn with Core Text, so color emoji support is limited.

## Installing on Android ARM64

Install the Android app by following the [Termux:X11 setup instructions](https://github.com/termux/termux-x11#setup-instructions). Move `dist/zterm_0.3.6_aarch64.deb` to your Termux home directory, then run the commands below. The package uses the standard Termux path, `/data/data/com.termux/files/usr`.

```sh
cd ~
pkg update
pkg install x11-repo
pkg install termux-x11-nightly
apt install ./zterm_0.3.6_aarch64.deb
termux-x11 :1 -xstartup "zterm"
```

If an X server is already running on `:1`, open it with `DISPLAY=:1 zterm`. Without a window manager, it fills the X screen and follows screen size changes. With a window manager, it starts in a window of at most 96 columns by 28 rows.

## Usage

When run without arguments, it opens the shell specified by `$SHELL`. If that is unset or empty, it runs `sh`. ZTerm does not create or attach to tmux sessions automatically.

To use tmux, run `tmux` in the shell that opens. You can also pass the program to run as arguments to ZTerm.

```sh
DISPLAY=:1 zterm
DISPLAY=:1 zterm tmux
dist/ZTerm.app/Contents/MacOS/ZTerm tmux
```

- Press `⌘N` on macOS or `Super+N` (Win+N) on Wayland and X11 to open a new window with your default shell. Each window runs in its own process. If your window manager reserves `Super+N`, change that binding to let ZTerm receive it.
- Press `Ctrl+-` to decrease the font size or `Ctrl+=` to increase it by one step (8–64). The window stays the same size. New windows start at the size set by `ZTERM_PX`.
- In tmux with the default key bindings, press `Ctrl+b` then `[` to view history, and `q` to leave it. `Ctrl+b` then `d` detaches and returns you to the shell. If you passed tmux as an argument to ZTerm, detaching closes the window.
- Clicks, drags, and wheel events are passed to programs that enable mouse reporting. To use this in tmux, run `tmux set -g mouse on`.
- On Termux:X11, dragging over text copies it to the X11 primary selection and the clipboard. If a program is using the mouse, hold `Shift` while dragging. `Ctrl+Shift+C` copies the selection again.
- On Termux:X11, `Win+V` (Super+V) or `Ctrl+Shift+V` pastes the clipboard and `Shift+Insert` pastes the primary selection, following the program's bracketed paste setting. Ordinary keyboard paste accepts UTF-8 text up to 1 MiB and does not handle X11 INCR transfers.
- It starts with `TERM=xterm-256color` and `COLORTERM=truecolor`. Korean text uses the Fontconfig fallback font. If your system has no Korean font, install one in `~/.local/share/fonts/` and run ZTerm again. Support for complex text shaping and color emoji is limited.

## OSC 8 hyperlinks

ZTerm underlines OSC 8 links. Hold `Ctrl` and click a link (`⌘` on macOS) to open an HTTP or HTTPS URL, even when the program has mouse reporting enabled. The link label can differ from the destination. Plain URL text is not detected automatically.

Linux uses `xdg-open`, Android uses `termux-open-url`, and macOS uses the default browser. You can test it with this command.

```sh
printf '\033]8;;https://example.org\033\\Example\033]8;;\033\\\n'
```

If tmux strips the link, start it with `tmux -T hyperlinks` or reconnect with `tmux -T hyperlinks attach`. For a persistent setting, add `set -as terminal-features ',xterm-256color:hyperlinks'` to `~/.tmux.conf` if all your `xterm-256color` terminals support OSC 8.

## Terminal clipboard access

### Images and text with OSC 5522

ZTerm supports the [Kitty clipboard protocol](https://sw.kovidgoyal.net/kitty/clipboard/) for `image/png` and `text/plain` on the standard clipboard. A program can list the available formats and write a PNG, text, or both. The limit is 16 MiB per write or PNG read and 4 MiB per text representation, before Base64 encoding.

When a program enables paste events (mode 5522), use `Ctrl+Shift+V` or `⌘V` on macOS. ZTerm sends the list of formats and a one-use password so the program can request the data. Ordinary `Ctrl+V` still goes to the application.

For applications that accept pasted image paths, the [aca/tmux fork](https://github.com/aca/tmux) with OSC 5522 capture can handle the event. Connect with `ssh host` directly from ZTerm, then start the patched tmux on the host. It saves a PNG in the server's `/tmp`, pastes its path and removes it when the pane is destroyed. Starting the patched tmux locally before SSH would create the file on the local machine. Paste events work with the default clipboard permissions.

By default, a direct OSC 5522 read without a paste grant returns `EPERM`. To allow direct reads for a trusted SSH session, start a dedicated window from the local machine.

```sh
ZTERM_OSC5522_READ=1 zterm ssh host
```

This setting lets any program in that window read clipboard images and text without a prompt. On the remote host, run these commands outside tmux with `kitten` installed.

```sh
kitten clipboard -g -m . /dev/stdout  # List available formats
kitten clipboard -g screenshot.png    # Save the local clipboard image remotely
kitten clipboard screenshot.png       # Copy a remote PNG to the local clipboard
```

The tmux capture feature handles user-initiated paste events only. Run direct OSC 5522 reads such as `kitten clipboard -g` outside tmux. The tmux settings below apply to OSC 52.

### Text with OSC 52

ZTerm allows programs to read and write the system clipboard with OSC 52 by default. This includes programs running over SSH. Only use this feature with hosts and programs you trust. Each transfer supports up to 4 MiB of text before Base64 encoding. Larger transfers are ignored. The keyboard paste limit is separate.

For tmux, use `set -s set-clipboard on` and `set -s get-clipboard request` on versions that support it. ZTerm advertises clipboard support in its primary device attributes. On Wayland, ZTerm uses `ext-data-control-v1` for OSC 52 and OSC 5522 writes when available. Other compositors may require a recent keyboard or pointer event before accepting a write.

## Kitty graphics

ZTerm accepts RGB, RGBA and PNG images streamed through the PTY. It supports image placement, scaling, cropping, transparency, layering and animation. The storage limit is 64 MiB per terminal screen. Ordinary file transfers (`t=f`) are disabled.

Local programs can also send temporary files (`t=t`) or use POSIX shared memory (`t=s`, macOS and Linux only). libghostty checks the resolved temporary file path for `tty-graphics-protocol` and limits it to `TMPDIR`, `/tmp`, `/dev/shm` and, on macOS, `/private/tmp`. ZTerm ignores relative, unresolved or root `TMPDIR` values.

These transfers can delete matching temporary files and unlink shared memory objects by name. Terminal output from remote hosts can also request these operations. Start ZTerm with `ZTERM_KITTY_LOCAL=0` to allow only PTY streaming.

Try these commands directly in ZTerm with the corresponding tools installed. Inside tmux, the program and multiplexer also need to support forwarding graphics.

```sh
kitten icat --transfer-mode=stream photo.png
mpv --vo=kitty --vo-kitty-use-shm=yes video.mp4  # Local macOS or Linux
mpv --vo=kitty --vo-kitty-use-shm=no video.mp4   # Streaming, including SSH and Termux
```

Use libghostty-vt with Kitty graphics enabled. If you built the local library before this change, rebuild it with `make -B vt` before building ZTerm.

## Colors

The default colors are designed for OLED screens. The background and ANSI black are pure black (`#000000`), so those pixels stay off. Text is a soft warm gray, and the ANSI accents sit halfway between [zenbones](https://github.com/zenbones-theme/zenbones.nvim) dark and its Seoul256 variant, seoulbones dark. Bright black and bright white are adjusted for legibility on black. The rest of the 256-color palette is standard. Programs can still set their own colors, including the background. The defaults are in `src/Theme.zig`.

## Power and performance

Key input is written to the PTY immediately, and up to three screen updates within 50 ms after that bypass the FPS limit for regular output. This leaves room for another tmux pane that updates before the reply arrives. The PTY offers no way to tell a response to input apart from other output that happens at the same time. When a program requests synchronized output, screen updates are held for up to 150 ms.

When nothing changes, ZTerm waits for events with no cursor blinking or periodic redraws. When the system reports that the window is hidden or fully covered, ZTerm keeps processing PTY output but pauses drawing. The libghostty-vt scrollback limit is fixed at 0 bytes. If you need earlier output, let tmux or another program manage the history.

ZTerm tells programs that it supports left and right margins, so tmux can scroll side-by-side panes without resending every line.

On all three platforms, continuous output is processed with a time budget of 0.5 ms per pass. The time is checked after each chunk of data is processed, so a single batch can exceed this value. The read loop exits immediately when a priority frame becomes ready or when there is a response to send to the program. If the frame is still waiting to be drawn on the next pass, reading resumes with the regular time budget. On macOS, if the PTY is momentarily empty after a pass has read at least 1 KiB, ZTerm waits up to 50 µs for more data to arrive.

All three renderers cache unstyled single- and double-width characters. Within each row, cells with the same style can reuse the resolved colors and attributes.

On macOS, Metal redraws changed cells and the rows spanned by current and previous images. The renderer records which columns changed while packing those cells for the GPU. The arrays that carry changed cells and combining characters are reused in the next frame. Mask positions for regular ASCII characters are looked up directly for each font style. A 512-entry cache speeds up repeated Unicode glyphs without combining marks. The cells are drawn straight onto the image that macOS displays. Input is still processed during drawing, and once the GPU work for the previous frame finishes, the changes that accumulated in the meantime are handled together.

Metal stores glyph masks in a texture called an atlas. When it fills up, the renderer can reclaim up to a quarter of its slots, preserving regular ASCII and every mask already referenced by the current frame. If more space is needed, drawing continues with a new texture. The GPU retains the earlier texture until it finishes drawing.

Up to 3 IOSurface images are used in turn, so new input can be drawn while macOS is still displaying an earlier frame. Each image remembers which columns of each row changed while it was not in use, and only those are copied from the newest image before drawing. An image that macOS is still reading is never modified. The memory for each image depends on the window's actual pixel count.

In addition to basic ASCII, Termux:X11 and Wayland cache up to 256 glyphs that differ in color, weight, slant, or width. Korean text and tmux borders use this cache too. Pixel memory is allocated only when needed. If only the two ends of the status line change, the area in between is skipped, and when the same range changes in adjacent rows, it is sent in one transfer.

On Wayland, `wl_shm` buffers are reused. If the compositor is still reading the previous buffer, a second one is allocated. When switching buffers, only the accumulated changed regions are copied; if the region list overflows, the whole buffer is synchronized. Regular output waits for the frame callback, while the first response to key input is submitted immediately if a buffer is free.

On Termux:X11 with MIT-SHM, PTY processing continues while the X server reads the previous frame. If shared memory cannot be attached, ZTerm falls back to XPutImage.

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `ZTERM_FPS` | `60` | Maximum refresh rate during heavy output, 1–240 |
| `ZTERM_PX` | Mac 14, X11/Wayland 18 | Font size, 8–64; points on Mac, pixels on X11, logical pixels on Wayland |
| `ZTERM_FONT` | IosevkaTermSlab Nerd Font | Monospace font name. If the default font is not installed, Mac uses Menlo and X11/Wayland uses DejaVu Sans Mono |
| `ZTERM_OSC5522_READ` | `0` | Set to `1` to allow direct OSC 5522 reads without a user paste |
| `ZTERM_KITTY_LOCAL` | `1` | Set to `0` to disable Kitty temporary file and shared memory transfers |
| `ZTERM_SHM` | Automatic | Set to `0` to disable shared memory between ZTerm and the X11 server |

```sh
DISPLAY=:1 ZTERM_FPS=30 ZTERM_PX=22 zterm
```

## Building from source

### Nix

With flakes enabled, run these commands from the checkout on Linux Wayland (x86_64 or ARM64) or Apple Silicon macOS. Nix supplies Zig and libghostty-vt. On macOS, install Xcode Command Line Tools for Swift and code signing.

```sh
nix build       # result/bin/zterm
nix run .       # launch ZTerm
nix develop     # enter the build environment
```

On macOS the app is also available at `result/Applications/ZTerm.app`. Inside `nix develop`, use `make mac` or `make wayland` to rebuild after editing the source.

### macOS

Uses Zig 0.17.1, Xcode Command Line Tools, and an adjacent `../ghostty` source tree. For a different path, set `GHOSTTY=/path/to/ghostty`. The tested Ghostty revision is `277bf810a`.

```sh
make mac
make mac-test
make mac-video-test mac-shm-test  # Optional, requires mpv with Kitty output
make mac-zip
```

`make` builds the Mac app, and `make install` copies it to `~/Applications/ZTerm.app`.

### Linux Wayland

Requires Zig 0.17.1, a C compiler, make, pkg-config, libghostty-vt 1.1, wayland-client, wayland-cursor, wayland-scanner, wayland-protocols, xkbcommon, Fontconfig, FreeType, and libpng. The Wayland protocol code is generated at build time.

```sh
make wayland
./zterm-wayland
make wayland-install PREFIX="$HOME/.local"
```

If libghostty-vt is not installed on the system but you have an adjacent `../ghostty` source tree or a prebuilt `build/vt`, set `LOCAL_VT=1`. On a NixOS PC with Zig on the PATH, you can build and install with the following command.

```sh
nix-shell -p pkg-config wayland wayland-scanner wayland-protocols libxkbcommon fontconfig freetype libpng \
  --run 'make LOCAL_VT=1 wayland-install PREFIX="$HOME/.local"'
```

### Termux

Build in a source directory inside your Termux home. These instructions are based on Zig 0.17.1 and libghostty-vt 1.1. Zig is not needed to run the installed package.

```sh
pkg install x11-repo
pkg install zig clang make pkg-config libghostty-vt libx11 libxext libandroid-shmem fontconfig freetype libpng ttf-dejavu
make -j2
make install PREFIX="$PREFIX"
```

The app implementation and rendering tests are written in Zig. At build time, `zig translate-c` reads the external headers collected in `src/imports.h` to generate bindings, and the system linker links the result. After updating library headers, run `make clean` and rebuild.

`make deb` creates a package for the device. When working on another system with an adjacent Ghostty source tree, have the Zig version that matches that checkout and the X11, Xext, Fontconfig, FreeType, and libpng development packages ready. `make LOCAL_VT=1` statically links a libghostty-vt built from `../ghostty` with only the required features enabled. If you modify the adjacent Ghostty source, run `make clean` to remove the old library, then rebuild.

### Source layout

| File | Role |
| --- | --- |
| `src/main.zig`, `src/Pty.zig` | Event waiting and frame limiting, child process and PTY communication |
| `src/Session.zig`, `src/Controls.zig` | libghostty-vt options, frame priority, input queue and encoders |
| `src/Clipboard.zig` | OSC 52 and OSC 5522 requests, paste events and MIME formats |
| `src/Theme.zig` | Default OLED colors |
| `src/mac.zig`, `src/MetalGrid.zig` | macOS bridge and changed-cell list |
| `macos/` | Swift-based AppKit window, input method, Core Text and Metal |
| `src/wayland.zig`, `src/WlView.zig` | Wayland event loop, frame callbacks and shared memory buffers |
| `src/WlInput.zig`, `src/WlText.zig`, `src/WlClipboard.zig` | Wayland keyboard, mouse, input method and clipboard |
| `src/Input.zig` | Keyboard, XIM, mouse and clipboard |
| `src/Kitty.zig`, `src/Image.h` | Image placement, clipping and CPU compositing |
| `src/Renderer.zig`, `src/Font.zig` | Changed-region calculation, glyph cache and CPU rendering |
| `src/View.zig` | X11 window and image transfer |

## Verification

Both Linux test suites exercise a PNG paste with a single-use grant. With `kitten` installed they also verify PNG reads and writes against the native clipboard.

- `make mac-ime-test` checks the underline width during Korean composition, and the display after commit and cancel, in the Metal output without needing the Mac's display to be on.
- All three platforms check the default shell, the `sh` fallback, and explicitly specified commands and arguments. Tests of real tmux splits and reattaching run only when tmux is installed.
- On Mac, `make test` checks a real window, Metal pixels, the PTY, and delivery of composed strings. It requires Python 3. Keep the display on and the test window visible during the test. It sets the regular output cap to 1 FPS and has the PTY child echo back 30 synthetic key events. It measures from the test window's `keyDown` call until the finished image is set on the window's layer. macOS composition time, the physical keyboard, panel response, and tmux's own latency are not included. It also checks that incrementally drawn frames match full redraws pixel for pixel.
- `make wayland-test` checks a real PTY, keyboard input, Korean, the clipboard, screen colors, resizing, and tmux in a separate Sway session with XWayland disabled. It requires Python 3, Sway, wtype, grim, and wl-clipboard. The underline during Korean composition and cancellation are verified separately using renderer pixels.
- `make bench` and `make wayland-bench` verify rendering, then repeat output updates on a 120×40 screen: a single cell, 40 rows, both ends of the status line, a scrolling log, and output mixing colors and Korean. They print CPU time per frame and, for some workloads, the updated area. Screen transfer time and device power are not included.
- `make x11-test` verifies CPU rendering, that scrollback stays at 0 rows after 10,000 lines of output, input prioritization, and X11 input. It requires Python 3, Xvfb, xdotool, xwd, xclip, and a UTF-8 locale. It uses a separate X server and a temporary tmux socket.
- `make OPT=safe test` runs the tests with Zig runtime safety checks enabled. The default build is `OPT=fast`. If you use an adjacent Ghostty, set `LOCAL_VT=1` for tests and benchmarks too.

### Comparing with Alacritty on Mac

Build with `make mac` and have `alacritty` on your PATH. When the test windows open, do not type in them or resize them.

```sh
python3 tests/bench_mac.py > direct.json
python3 tests/bench_mac.py --tmux > tmux.json
python3 tests/bench_mac.py --load --tmux > tmux-load.json
```

The two apps are run in alternating order. The benchmark sends the space key only to the test window and records when the PTY reads it and when the color change appears in WindowServer. Measuring input requires the Accessibility and Screen Recording permissions. No images are saved. `--tmux` measures only input, on a temporary server. `--pty` measures only output, without either permission.

`--redraw` sends alternating full screens of ASCII and Korean at 100 updates per second with ZTerm capped at 240 FPS. It reports terminal CPU milliseconds per update sent, including any coalescing. Keep the windows visible. This mode requires no screen or keyboard access.

`--load` measures input latency while sending 8 KiB of scrolling output every 4 ms in the upper part of the screen. Adding `--baseline /path/to/ZTerm.app/Contents/MacOS/ZTerm` compares against the specified ZTerm executable instead of Alacritty.

Output time runs from the start of sending 65,536 lines to the cursor position response. CPU time covers only the terminal process. In the JSON, `summary` contains the median and 95th percentile in milliseconds, and `runs` contains the individual measurements.

## Rebuilding the ARM64 package on a PC

On the host, have Zig 0.17.1, Clang with AArch64 support, LLD, llvm-readelf, make, and dpkg-deb ready. Download the `.deb` files for the packages below from the Termux ARM64 repository and collect them in an empty directory. Use packages from the same repository snapshot.

```text
ndk-sysroot ndk-multilib libcompiler-rt libghostty-vt
libx11 libxext xorgproto libandroid-shmem freetype fontconfig libpng
```

This example assumes the files are in `packages/` at the project root.

```sh
mkdir -p build/android
for file in packages/*.deb; do
    dpkg-deb -x "$file" build/android
done
sh termux/cross-aarch64.sh "$PWD/build/android/data/data/com.termux/files/usr"
```

The result is `dist/zterm_<version>_aarch64.deb`. This process is not needed if you build directly on the device.
