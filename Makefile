CC ?= cc
PKG_CONFIG ?= pkg-config
ZIG ?= zig
GHOSTTY ?= ../ghostty
PREFIX ?= /usr/local
VERSION = 0.3.6
DEB_ARCH ?= $(shell dpkg --print-architecture)
DEB_BIN ?= zterm
OPT ?= fast
PKGS = x11 xext fontconfig freetype2 libpng
OBJDIR ?= build/$(if $(filter 1,$(LOCAL_VT)),local,system)-$(OPT)
MODULES = $(filter-out src/main.zig src/check.zig,$(wildcard src/*.zig))

ifeq ($(LOCAL_VT),1)
  VT = build/vt/lib/libghostty-vt.a
  VT_FLAGS = -Ibuild/vt/include
else
  PKGS += libghostty-vt
endif
LIBS = $(VT) $(shell $(PKG_CONFIG) --libs $(PKGS)) $(EXTRA_LIBS)

# Use the same Termux headers and Android ABI on device and when cross-building.
ifneq ($(wildcard /system/bin/linker64),)
  ANDROID_PREFIX ?= $(PREFIX)
endif
ifdef ANDROID_PREFIX
  ANDROID_ARCH ?= $(shell uname -m)
  TARGET = -target $(ANDROID_ARCH)-linux-android.24
  HEADERS = -I$(ANDROID_PREFIX)/include -I$(ANDROID_PREFIX)/include/$(ANDROID_ARCH)-linux-android \
            -I$(ANDROID_PREFIX)/include/freetype2 -D__ANDROID_MIN_SDK_VERSION__=24
  ifeq ($(shell uname -s),Darwin)
    # Prevent bionic's include_next from pulling in macOS machine/limits.h.
    HEADERS += -D_LIMITS_H_
  endif
  EXTRA_LIBS = -landroid-shmem
else
  HEADERS = -lc $(shell $(PKG_CONFIG) --cflags $(PKGS))
  ifeq ($(shell uname -s),Linux)
    EXTRA_LIBS = -lutil
  endif
endif

.PHONY: all clean install test vt bench deb zterm build/check
ifeq ($(shell uname -s),Darwin)
all: mac
test: mac-test
install: mac
	/usr/bin/ditto $(MAC_APP) "$(DESTDIR)$(HOME)/Applications/ZTerm.app"
else
all: zterm
test: x11-test
install: x11-install
endif

include macos/Makefile

zterm: $(OBJDIR)/main.o
build/check: $(OBJDIR)/check.o
zterm build/check:
	$(CC) $(LDFLAGS) -o $@ $< $(LIBS) $(LDLIBS)

$(OBJDIR)/c.zig: src/imports.h src/Image.h Makefile $(VT)
	@mkdir -p $(OBJDIR)
	$(ZIG) translate-c $(TARGET) $(VT_FLAGS) $(HEADERS) $< > $@.tmp
	mv $@.tmp $@

$(OBJDIR)/%.o: src/%.zig $(MODULES) $(OBJDIR)/c.zig Makefile
	$(ZIG) build-obj -lc -fllvm -fPIC -fstrip -femit-bin=$@ \
		$(TARGET) -O $(OPT) --dep c -Mroot=$< $(TARGET) -O $(OPT) -Mc=$(OBJDIR)/c.zig

# Optional trimmed static library from the adjacent Ghostty checkout.
vt: build/vt/lib/libghostty-vt.a
build/vt/lib/libghostty-vt.a:
	cd "$(GHOSTTY)" && $(ZIG) build -Demit-lib-vt -Doptimize=ReleaseFast -Dstrip \
		-Dvt-features=-all,+render-state,+input-encode,+color,+grid-introspection,+selection,+formatter,+kitty-graphics \
		--prefix "$(CURDIR)/build/vt"

.PHONY: x11-install
x11-install: zterm
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m755 zterm "$(DESTDIR)$(PREFIX)/bin/zterm"

deb: $(DEB_BIN)
	@case "$(DEB_ARCH)" in aarch64|arm|i686|x86_64) ;; *) echo "Build on Termux or specify DEB_ARCH and DEB_BIN" >&2; exit 1;; esac
	@mkdir -p dist build/pkg/DEBIAN build/pkg/data/data/com.termux/files/usr/bin
	install -m755 $(DEB_BIN) build/pkg/data/data/com.termux/files/usr/bin/zterm
	sed -e 's/@ARCH@/$(DEB_ARCH)/' -e 's/@VERSION@/$(VERSION)/' termux/control.in > build/pkg/DEBIAN/control
	dpkg-deb --root-owner-group -Zxz --build build/pkg dist/zterm_$(VERSION)_$(DEB_ARCH).deb

clean:
	rm -rf build zterm zterm-wayland

.PHONY: x11-test
x11-test: zterm build/check
	./build/check
	python3 tests/integration.py

bench: build/check
	./build/check --bench

# Native Linux client. Keep X11 and Wayland dependencies separate.
WL_DIR = build/wl-$(if $(filter 1,$(LOCAL_VT)),local,system)-$(OPT)
WL_PKGS = wayland-client wayland-cursor xkbcommon fontconfig freetype2 libpng $(filter libghostty-vt,$(PKGS))
WL_XML := $(if $(filter wayland% zterm-wayland build/wl-%,$(MAKECMDGOALS)),$(shell $(PKG_CONFIG) --variable=pkgdatadir wayland-protocols))
WL_PROTOCOLS = xdg-shell text-input ext-data-control
WL_OBJECTS = $(addprefix $(WL_DIR)/,$(addsuffix .o,$(WL_PROTOCOLS)))
WL_HEADERS = $(WL_OBJECTS:.o=.h)

$(WL_DIR)/xdg-shell.h $(WL_DIR)/xdg-shell.c: $(WL_XML)/stable/xdg-shell/xdg-shell.xml
$(WL_DIR)/text-input.h $(WL_DIR)/text-input.c: $(WL_XML)/unstable/text-input/text-input-unstable-v3.xml
$(WL_DIR)/ext-data-control.h $(WL_DIR)/ext-data-control.c: $(WL_XML)/staging/ext-data-control/ext-data-control-v1.xml
$(WL_HEADERS):
	@mkdir -p $(@D)
	wayland-scanner client-header $< $@
$(WL_OBJECTS:.o=.c):
	@mkdir -p $(@D)
	wayland-scanner private-code $< $@
$(WL_OBJECTS): %.o: %.c
	$(CC) -fPIC -O2 $(shell $(PKG_CONFIG) --cflags wayland-client) -c -o $@ $<

$(WL_DIR)/c.zig: src/imports.h src/Image.h Makefile $(VT) $(WL_HEADERS)
	$(ZIG) translate-c -lc -DZTERM_WAYLAND=1 $(VT_FLAGS) -I$(WL_DIR) $(shell $(PKG_CONFIG) --cflags $(WL_PKGS)) $< > $@.tmp
	mv $@.tmp $@

$(WL_DIR)/%.o: src/%.zig $(MODULES) $(WL_DIR)/c.zig Makefile
	$(ZIG) build-obj -lc -fllvm -fPIC -fstrip -femit-bin=$@ \
		-O $(OPT) --dep c -Mroot=$< -O $(OPT) -Mc=$(WL_DIR)/c.zig

.PHONY: wayland wayland-install wayland-test wayland-bench zterm-wayland
wayland: zterm-wayland
zterm-wayland: $(WL_DIR)/wayland.o $(WL_OBJECTS) $(VT)
$(WL_DIR)/check: $(WL_DIR)/check.o $(WL_OBJECTS) $(VT)
zterm-wayland $(WL_DIR)/check:
	$(CC) $(LDFLAGS) -o $@ $^ $(shell $(PKG_CONFIG) --libs $(WL_PKGS)) -lutil $(LDLIBS)

wayland-install: zterm-wayland
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m755 $< "$(DESTDIR)$(PREFIX)/bin/zterm"

wayland-bench: $(WL_DIR)/check
	$(WL_DIR)/check --bench

wayland-test: zterm-wayland $(WL_DIR)/check
	$(WL_DIR)/check
	python3 tests/wayland.py
