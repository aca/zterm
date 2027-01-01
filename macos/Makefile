# Native Mac builds use the adjacent Ghostty library and system frameworks.
MAC_ARCH := $(shell uname -m)
MAC_CPU := $(if $(filter arm64,$(MAC_ARCH)),aarch64,x86_64)
MAC_OUT = build/mac-$(OPT)
MAC_APP = $(if $(filter fast,$(OPT)),dist,$(MAC_OUT))/ZTerm.app
MAC_BIN = $(MAC_APP)/Contents/MacOS/ZTerm
MAC_VT ?= build/vt
MAC_LIB = $(MAC_VT)/lib/libghostty-vt.a
MAC_SWIFT = $(filter-out macos/App.swift,$(wildcard macos/*.swift))
MAC_ZIG = -target $(MAC_CPU)-macos.14.0 -O $(OPT)
SWIFTC ?= /usr/bin/swiftc
SWIFT_FLAGS = -target $(MAC_ARCH)-apple-macosx14.0 -import-objc-header macos/Bridge.h -O -whole-module-optimization

.PHONY: mac mac-test mac-ime-test mac-video-test mac-shm-test mac-zip
mac: $(MAC_BIN)

$(MAC_OUT)/c.zig: src/imports.h src/Image.h macos/Bridge.h $(MAC_LIB) macos/Makefile
	@mkdir -p $(MAC_OUT)
	$(ZIG) translate-c -lc -DZTERM_MAC=1 -I$(MAC_VT)/include $< > $@.tmp
	mv $@.tmp $@

$(MAC_OUT)/mac.o: src/mac.zig $(MODULES) $(MAC_OUT)/c.zig macos/Makefile
	$(ZIG) build-obj -lc -fllvm -fPIC -fstrip -femit-bin=$@ \
		$(MAC_ZIG) --dep c -Mroot=$< $(MAC_ZIG) -Mc=$(MAC_OUT)/c.zig

$(MAC_BIN): macos/App.swift $(MAC_SWIFT) $(MAC_OUT)/mac.o $(MAC_LIB) macos/Info.plist.in Makefile
	@mkdir -p $(MAC_APP)/Contents/MacOS
	sed 's/@VERSION@/$(VERSION)/g' macos/Info.plist.in > $(MAC_APP)/Contents/Info.plist
	$(SWIFTC) $(SWIFT_FLAGS) macos/App.swift $(MAC_SWIFT) $(MAC_OUT)/mac.o $(MAC_LIB) -o $@
	/usr/bin/codesign --force --sign - $(MAC_APP)

mac-zip: mac
	/usr/bin/codesign --verify --strict $(MAC_APP)
	/usr/bin/ditto -c -k --keepParent $(MAC_APP) dist/zterm-$(VERSION)-macos-$(MAC_ARCH).zip

$(MAC_OUT)/test: tests/MacTests.swift $(MAC_SWIFT) $(MAC_OUT)/mac.o $(MAC_LIB)
	$(SWIFTC) $(SWIFT_FLAGS) -D ZTERM_TEST $^ -o $@

mac-test: mac $(MAC_OUT)/test
	python3 tests/mac.py $(MAC_OUT)/test $(MAC_BIN)

# Verify the Metal texture without needing a visible window or a live IME.
mac-ime-test: $(MAC_OUT)/test
	ZTERM_FPS=1 $(MAC_OUT)/test compose "$$(command -v python3)" "$(CURDIR)/tests/mac.py" --compose

# A changing hue gives every frame a distinct scanline without a media file.
mac-video-test: KITTY_SHM = no
mac-shm-test: KITTY_SHM = yes
mac-video-test mac-shm-test: $(MAC_OUT)/test
	$(MAC_OUT)/test video "$$(command -v mpv)" --no-config --no-audio --vo=kitty --vo-kitty-use-shm=$(KITTY_SHM) \
		--vo-kitty-width=320 --vo-kitty-height=180 'av://lavfi:color=red:size=320x180:rate=12:duration=1.5,hue=H=2*PI*t'
