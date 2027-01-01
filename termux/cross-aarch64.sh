#!/bin/sh
# Run from the project root with a Termux prefix extracted from ARM64 packages.
set -eu
prefix=$1
ndk="$prefix/opt/ndk-multilib/aarch64-linux-android/lib"
make build/android-fast/main.o OBJDIR=build/android-fast LOCAL_VT=0 \
    ANDROID_PREFIX="$prefix" ANDROID_ARCH=aarch64 OPT=fast
clang --target=aarch64-linux-android24 --sysroot="$prefix" \
    -pie -fuse-ld=lld -nostdlib \
    -o build/zterm-aarch64 "$prefix/lib/crtbegin_dynamic.o" build/android-fast/main.o \
    -L"$prefix/lib" -L"$ndk" -lX11 -lXext -lfontconfig -lfreetype -lpng -lghostty-vt \
    -landroid-shmem -lc -lm "$prefix"/lib/clang/*/lib/linux/libclang_rt.builtins-aarch64-android.a \
    "$prefix/lib/crtend_android.o" -Wl,--dynamic-linker=/system/bin/linker64 \
    -Wl,-z,max-page-size=16384,-z,relro,-z,now,-s,--no-undefined,-rpath,/data/data/com.termux/files/usr/lib
llvm-readelf -l build/zterm-aarch64 | grep -F '/system/bin/linker64'
make deb DEB_ARCH=aarch64 DEB_BIN=build/zterm-aarch64
