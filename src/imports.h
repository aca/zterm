#ifdef ZTERM_WAYLAND
#define _GNU_SOURCE
#endif
#define BIONIC_IOCTL_NO_SIGNEDNESS_OVERLOAD 1
#include <ghostty/vt.h>
#ifdef ZTERM_MAC
#include <sys/select.h>
#include "../macos/Bridge.h"
#else
#ifdef ZTERM_WAYLAND
#include <sys/mman.h>
#include <wayland-client.h>
#include <wayland-cursor.h>
#include <xkbcommon/xkbcommon.h>
#include <xkbcommon/xkbcommon-compose.h>
#include "xdg-shell.h"
#include "text-input.h"
#include "ext-data-control.h"
#else
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XShm.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#endif
#include "Image.h"
#include <png.h>
#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_SYNTHESIS_H
#endif
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif
