#!/bin/bash
# P0 v3 (corrected): OpenJDK8(aarch32-port-jdk8u) HotSpot ZERO -> armv7 iOS 6.1, on GH Actions macOS runner.
# FIX vs v2: ld64 (Xcode15/16) DROPPED pure armv7 -> must use -arch armv7s for BOTH compile & link
#   (evidence: work/ios6/build-ci.sh lines 246-249: "archive member ...o is not mach-o for architecture armv7s").
#   A4 (iPhone4) is armv7/VFPv3-D16, so constrain CODEGEN with -mcpu=cortex-a8 -mfpu=vfp3-d16 (no VFPv4/NEON)
#   while the Mach-O arch TAG is armv7s to satisfy ld64. Same trick your Rust build uses (llvm-target keeps
#   armv7s, codegen driven by cpu+features).
# Also from build-ci.sh: compiler = `xcrun --sdk macosx -f clang`; iOS6.1 SDK needs -Wl,-U pass-throughs.
set -euo pipefail

JDK_SRC="${JDK_SRC:-$HOME/aarch32-port-jdk8u}"
IOS_SDK="${IOS_SDK:-$PWD/sdk/iPhoneOS6.1.sdk}"
BOOT_JDK="${BOOT_JDK:-$JAVA_HOME}"
MIN_IOS="6.0"
LINK_ARCH="armv7s"                       # ld64 token (armv7 rejected)
CPU_FLAGS="-march=armv7-a -mcpu=cortex-a8 -mfpu=vfp3-d16 -mfloat-abi=softfp"  # A4-safe codegen: -march=armv7-a hard-forbids VFPv4/NEON that -arch armv7s would otherwise allow
TARGET_TRIPLE="arm-apple-darwin11"       # -> macosx + arm + 32bit
CLANG="$(xcrun --sdk macosx -f clang)"
CLANGXX="$(xcrun --sdk macosx -f clang++)"
# iOS 6.1 SDK missing-symbol pass-throughs (from build-ci.sh; 8.1 SDK already has the *at ones)
IOS61_UNDEF="-Wl,-U,__tlv_bootstrap -Wl,-U,__tlv_atexit -Wl,-U,_openat -Wl,-U,_fstatat -Wl,-U,_renameat -Wl,-U,_unlinkat"
ARCH_FLAGS="-arch $LINK_ARCH -miphoneos-version-min=$MIN_IOS -isysroot $IOS_SDK -Qunused-arguments $CPU_FLAGS"

echo "[0] sanity"
test -d "$JDK_SRC/hotspot/src/os_cpu/bsd_zero" || { echo "no bsd_zero"; exit 1; }
test -d "$IOS_SDK" || { echo "IOS_SDK not found: $IOS_SDK"; exit 1; }
test -x "$BOOT_JDK/bin/java" || { echo "BOOT_JDK not found (BOOT_JDK/JAVA_HOME)"; exit 1; }
grep -q armv7 "$IOS_SDK/usr/lib/libSystem.tbd" 2>/dev/null && echo "  SDK armv7 slice: OK" || echo "  WARN: libSystem.tbd no armv7"

echo "[1] CC/CXX wrappers (armv7s tag + A4-safe codegen + iOS sysroot)"
WRAP="$JDK_SRC/build-ios6-wrap"; mkdir -p "$WRAP"
printf '#!/bin/sh\nexec %s %s "$@"\n' "$CLANG"   "$ARCH_FLAGS" > "$WRAP/ios-cc"
printf '#!/bin/sh\nexec %s %s "$@"\n' "$CLANGXX" "$ARCH_FLAGS" > "$WRAP/ios-cxx"
chmod +x "$WRAP/ios-cc" "$WRAP/ios-cxx"

echo "[2] patch macOS version-min -> iOS (flags.m4:670-677 + platform.m4:358 libjli); backup once"
FL="$JDK_SRC/common/autoconf/flags.m4"; PL="$JDK_SRC/common/autoconf/platform.m4"
[ -f "$FL.orig" ] || cp "$FL" "$FL.orig"; [ -f "$PL.orig" ] || cp "$PL" "$PL.orig"
sed -i.bak2 's/-mmacosx-version-min=\\\$(MACOSX_VERSION_MIN)/-miphoneos-version-min='"$MIN_IOS"'/g' "$FL" "$PL"
sed -i.bak3 's/ -DMAC_OS_X_VERSION_MAX_ALLOWED=\\\$(subst \.,,\\\$(MACOSX_VERSION_MIN))//g' "$FL"
grep -q miphoneos-version-min "$FL" && grep -q miphoneos-version-min "$PL" && echo "  patched" || echo "  WARN: patch not applied"

echo "[3] autogen"
( cd "$JDK_SRC" && sh ./autogen.sh )

echo "[4] configure (armv7s/iOS6.1, ZERO only)"
( cd "$JDK_SRC" && CC="$WRAP/ios-cc" CXX="$WRAP/ios-cxx" BUILD_CC=cc BUILD_LD=cc \
  bash ./configure \
    --openjdk-target="$TARGET_TRIPLE" \
    --with-sys-root="$IOS_SDK" \
    --with-boot-jdk="$BOOT_JDK" \
    --with-jvm-variants=zero \
    --with-toolchain-type=clang \
    --with-debug-level=release \
    --disable-precompiled-headers --disable-ccache \
    --with-extra-cflags="$ARCH_FLAGS" \
    --with-extra-cxxflags="$ARCH_FLAGS" \
    --with-extra-ldflags="-arch $LINK_ARCH -miphoneos-version-min=$MIN_IOS -isysroot $IOS_SDK $IOS61_UNDEF" \
    "$@" )

echo "[5] build HotSpot only (no freetype/X)"
CONF="${CONF:-$(ls "$JDK_SRC/build" 2>/dev/null | head -1 || true)}"
echo "  CONF=$CONF (override CONF=...)"
( cd "$JDK_SRC" && make CONF="$CONF" hotspot )

echo "[6] verify"
for L in $(find "$JDK_SRC/build" \( -name 'libjvm.dylib' -o -name 'libjli.dylib' \) 2>/dev/null); do
  echo "  $L"; file "$L"; otool -l "$L" | grep -A3 -E 'LC_VERSION_MIN_IPHONEOS|LC_BUILD_VERSION' || true
done
echo "NOTE: hotspot make/bsd may still inject -arch x86_64/universal -> if so, patch ABS_OS_MAKEFILE arch to armv7s."
echo "NOTE: armv7s TAG is validated — your working astral-tund-ios6 is CPU_SUBTYPE_ARM_V7S and runs on A4."
echo "NOTE: still verify codegen leaked no VFPv4/NEON: objdump -d libjvm.dylib | grep -Ei 'vmls|vmla|vfma|vdiv|vld1|vst1|neon' -> expect empty (A4-safe)."
