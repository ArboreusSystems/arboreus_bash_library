#!/usr/bin/env bash
#
# build_erl_interface.sh
#
# Cross-compiles Erlang/OTP's erl_interface C library (libei.a, libei_st.a)
# for Android, iOS and macOS. Every download is checked against a SHA-256 hash
# before it is used.
#
# Usage:
#   ./build_erl_interface.sh [options] [all|android|ios|macos|<target>...]
#
# Options:
#   -o, --build-dir DIR    where the finished libraries go     (default ./ei-dist)
#   --work-dir DIR         downloads and temporary build trees (default ./.ei-build)
#   --otp-version VER      OTP release to build, e.g. 28.1     (default: latest)
#   --android-api LEVEL    minimum Android API level           (default 30)
#   --fetch-only           only download and check the sources
#   -h, --help             show this help
# Options can also be written as --name=value.
#
# Targets:
#   android-arm64-v8a  android-armeabi-v7a
#   ios-arm64  iossim-arm64            (iOS: arm64 only, device + simulator)
#   macos-arm64                        (macOS: arm64 only)
#
# Groups: android, ios (device + simulators), macos, all.
# With no platform given, all platforms are built.
# Apple targets need macOS with Xcode. Android targets work on Linux or macOS.
#
# Settings (environment variables; command-line options win):
#   __A_OTP_VERSION      same as --otp-version                 (default: latest)
#   __A_OTP_SHA256       pin the expected SHA-256 of otp_src_<ver>.tar.gz
#   __A_OTP_TRUST_PUBLISHED_SHA256=1
#                        accept the release's SHA256.txt alone when GitHub's
#                        own file digest cannot be fetched (see below)
#
# OTP version and hash: with no version given, the latest OTP release on
# GitHub is used. The tarball's expected SHA-256 comes from, in order:
#   1. __A_OTP_SHA256, if set;
#   2. the hashes built into this script (fKnownOtpSha256);
#   3. the release's SHA256.txt, which must match the SHA-256 that GitHub's
#      API reports for the file. If the API can't be reached, the build stops
#      unless __A_OTP_TRUST_PUBLISHED_SHA256=1.
#   __A_NDK_VERSION      which installed NDK to use, e.g. 27.2.12479018
#                        (a folder name under $ANDROID_HOME/ndk). Default:
#                        the newest one installed.
#   __A_ANDROID_API      same as --android-api                 (default 30)
#
# Android SDK/NDK: never downloaded. The NDK is taken only from the system
# variable ANDROID_HOME (the Android SDK folder), from $ANDROID_HOME/ndk/<ver>
# (installed with Android Studio's SDK Manager or sdkmanager "ndk;<ver>").
# NDK r23 or newer is needed.
#   __A_IOS_MIN          minimum iOS version                   (default 13.0)
#   __A_MACOS_MIN        minimum macOS version                 (default 11.0)
#   __A_OUT_DIR          same as --build-dir
#   __A_WORK_DIR         same as --work-dir
#   __A_JOBS             parallel make jobs                    (default: CPU count)
#   __A_KEEP_BUILD=1     keep the per-target build trees
#
# Build directory layout (per-architecture folders exist only for Android;
# Apple platforms are arm64 only). Every architecture folder holds its own
# include/ (ei.h, ei_connect.h, eicode.h) and lib/ (libei.a, libei_st.a):
#   <build-dir>/android/arm64-v8a/{include,lib}/
#   <build-dir>/android/armeabi-v7a/{include,lib}/
#   <build-dir>/ios/{include,lib}/                (device, arm64)
#   <build-dir>/ios-simulator/{include,lib}/      (simulator, arm64)
#   <build-dir>/macos/{include,lib}/              (arm64)
#   <build-dir>/SHA256SUMS                        (hashes of everything built)
# Only static libraries (.a) and headers are produced; no shared libraries,
# executables or frameworks. Apple per-architecture libraries stay in
# <work-dir>/stage, build logs in <work-dir>/logs/<target>.log.

set -euo pipefail
umask 022

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

# Hashes of releases that have been checked. Add a line to pin another version.
fKnownOtpSha256() {
    case "$1" in
        28.1) echo "c7c6fe06a3bf0031187d4cb10d30e11de119b38bdba7cd277898f75d53bdb218" ;;
        *)    echo "" ;;
    esac
}

__A_OTP_VERSION="${__A_OTP_VERSION:-}"      # empty = latest release
__A_OTP_SHA256="${__A_OTP_SHA256:-}"
__A_OTP_TRUST_PUBLISHED_SHA256="${__A_OTP_TRUST_PUBLISHED_SHA256:-0}"
__A_OTP_REPO="erlang/otp"
# __A_OTP_TARBALL and __A_OTP_BASE_URL are set once the version is known.

__A_ANDROID_API="${__A_ANDROID_API:-30}"
__A_IOS_MIN="${__A_IOS_MIN:-13.0}"
__A_MACOS_MIN="${__A_MACOS_MIN:-11.0}"
__A_NDK_VERSION="${__A_NDK_VERSION:-}"
__A_NDK_DIR=""   # set by fSetupNdk from ANDROID_HOME

__A_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
__A_WORK_DIR="${__A_WORK_DIR:-$__A_SCRIPT_DIR/.ei-build}"
__A_OUT_DIR="${__A_OUT_DIR:-$__A_SCRIPT_DIR/ei-dist}"
__A_KEEP_BUILD="${__A_KEEP_BUILD:-0}"
# __A_DL_DIR, __A_BUILD_DIR and __A_STAGE_DIR are set in main() after
# the options are parsed.

__A_HOST_OS="$(uname -s)"
if [ -z "${__A_JOBS:-}" ]; then
    __A_JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
fi

__A_ALL_ANDROID="android-arm64-v8a android-armeabi-v7a"
__A_ALL_IOS="ios-arm64 iossim-arm64"
__A_ALL_MACOS="macos-arm64"

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

fLog()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
fWarn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
fDie()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

fNeed() { command -v "$1" >/dev/null 2>&1 || fDie "required tool not found: $1"; }

# fFileHash <sha256|sha1> <file>
fFileHash() {
    local __A_ALGO="$1" __A_FILE="$2"
    local __A_BITS="${__A_ALGO#sha}"
    if command -v "${__A_ALGO}sum" >/dev/null 2>&1; then
        "${__A_ALGO}sum" "$__A_FILE" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a "$__A_BITS" "$__A_FILE" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst "-$__A_ALGO" "$__A_FILE" | awk '{print $NF}'
    else
        fDie "no ${__A_ALGO} tool found (fNeed ${__A_ALGO}sum, shasum or openssl)"
    fi
}

fLower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# fVerifyHash <sha256|sha1> <file> <expected>
fVerifyHash() {
    local __A_ALGO="$1" __A_FILE="$2" __A_EXPECTED __A_ACTUAL
    __A_EXPECTED="$(fLower "$3")"
    case "$__A_ALGO" in
        sha256) [[ "$__A_EXPECTED" =~ ^[0-9a-f]{64}$ ]] || fDie "malformed SHA-256 for $(basename "$__A_FILE"): '$3'" ;;
        sha1)   [[ "$__A_EXPECTED" =~ ^[0-9a-f]{40}$ ]] || fDie "malformed SHA-1 for $(basename "$__A_FILE"): '$3'" ;;
        *)      fDie "unsupported hash algorithm: $__A_ALGO" ;;
    esac
    __A_ACTUAL="$(fLower "$(fFileHash "$__A_ALGO" "$__A_FILE")")"
    if [ "$__A_ACTUAL" != "$__A_EXPECTED" ]; then
        printf '%s mismatch for %s\n  expected: %s\n  actual:   %s\n' \
            "$__A_ALGO" "$__A_FILE" "$__A_EXPECTED" "$__A_ACTUAL" >&2
        return 1
    fi
    fLog "$__A_ALGO OK: $(basename "$__A_FILE")"
}

# fHttpsGet <url> <dest>: HTTPS only, including redirects; TLS 1.2 or newer.
fHttpsGet() {
    local __A_URL="$1" __A_DEST="$2"
    case "$__A_URL" in https://*) ;; *) fDie "refusing non-HTTPS URL: $__A_URL" ;; esac
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
         --fail --location --silent --show-error \
         --retry 4 --retry-delay 3 --connect-timeout 30 \
         --output "$__A_DEST" "$__A_URL"
}

# fFetchVerified <url> <dest> <algo> <expected-hash>
# Downloads to a .part file and only moves it into place after the hash
# matches. A cached copy is checked again on every run.
fFetchVerified() {
    local __A_URL="$1" __A_DEST="$2" __A_ALGO="$3" __A_EXPECTED="$4"
    mkdir -p "$(dirname "$__A_DEST")"
    if [ -f "$__A_DEST" ]; then
        if fVerifyHash "$__A_ALGO" "$__A_DEST" "$__A_EXPECTED"; then
            return 0
        fi
        fWarn "cached $(basename "$__A_DEST") does not match, downloading again"
        rm -f "$__A_DEST"
    fi
    fLog "downloading $__A_URL"
    rm -f "$__A_DEST.part"
    fHttpsGet "$__A_URL" "$__A_DEST.part"
    if ! fVerifyHash "$__A_ALGO" "$__A_DEST.part" "$__A_EXPECTED"; then
        rm -f "$__A_DEST.part"
        fDie "hash check failed for $__A_URL; file deleted"
    fi
    mv "$__A_DEST.part" "$__A_DEST"
}

# Rejects archive member names that are absolute, contain "..", or are
# outside the expected top-level directory.
fCheckMemberPaths() {
    local __A_PREFIX="$1" __A_BAD
    __A_BAD="$(awk -v __A_P="$__A_PREFIX" '
        /^\// || /(^|\/)\.\.(\/|$)/ { print; next }
        index($0, __A_P) != 1 && $0 != substr(__A_P, 1, length(__A_P) - 1) { print }
    ')" || true
    [ -z "$__A_BAD" ] || fDie "archive has unsafe member paths:
$(printf '%s\n' "$__A_BAD" | head -5)"
}

# --------------------------------------------------------------------------
# Sources
# --------------------------------------------------------------------------

# fGithubApi <path>: GET https://api.github.com/repos/<repo>/<path> to stdout.
fGithubApi() {
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
         --fail --location --silent --show-error \
         --retry 2 --connect-timeout 30 \
         -H 'Accept: application/vnd.github+json' \
         "https://api.github.com/repos/$__A_OTP_REPO/$1"
}

# Accepts 28.1, 27.3.4.3, 29.0-rc1 and the like.
fValidOtpVersion() {
    [[ "$1" =~ ^[0-9]+(\.[0-9]+){0,4}(-rc[0-9]+)?$ ]]
}

# fResolveOtpVersion: uses --otp-version / __A_OTP_VERSION if given,
# otherwise asks GitHub for the latest release.
fResolveOtpVersion() {
    if [ -z "$__A_OTP_VERSION" ]; then
        fLog "looking up the latest OTP release"
        local __A_URL __A_TAG=""
        # github.com/<repo>/releases/latest redirects to .../releases/tag/OTP-x.y.z
        __A_URL="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
                        -fsSL -o /dev/null -w '%{url_effective}' \
                        "https://github.com/$__A_OTP_REPO/releases/latest" 2>/dev/null)" || __A_URL=""
        case "$__A_URL" in */tag/OTP-*) __A_TAG="${__A_URL##*/tag/}" ;; esac
        if [ -z "$__A_TAG" ]; then
            # Backup: the GitHub API.
            __A_TAG="$(fGithubApi releases/latest 2>/dev/null \
                | sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -1)" || __A_TAG=""
        fi
        [ -n "$__A_TAG" ] || fDie "could not find the latest OTP release on GitHub; use --otp-version"
        __A_OTP_VERSION="${__A_TAG#OTP-}"
        fLog "latest OTP release: $__A_OTP_VERSION"
    fi
    fValidOtpVersion "$__A_OTP_VERSION" || fDie "invalid OTP version: '$__A_OTP_VERSION' (expected e.g. 28.1)"
    __A_OTP_TARBALL="otp_src_${__A_OTP_VERSION}.tar.gz"
    __A_OTP_BASE_URL="https://github.com/$__A_OTP_REPO/releases/download/OTP-${__A_OTP_VERSION}"
}

# fGithubAssetDigest: the SHA-256 GitHub reports for the tarball (computed
# by GitHub when the file was uploaded). Empty if unavailable.
fGithubAssetDigest() {
    fGithubApi "releases/tags/OTP-$__A_OTP_VERSION" 2>/dev/null | awk -v __A_F="$__A_OTP_TARBALL" '
        /"name":/   { __A_N = ($0 ~ "\"name\": *\"" __A_F "\"") }
        /"digest":/ && __A_N {
            if (match($0, /sha256:[0-9a-fA-F]+/)) { print substr($0, RSTART + 7, RLENGTH - 7); exit }
        }' || true
}

fResolveOtpHash() {
    if [ -n "$__A_OTP_SHA256" ]; then
        fLog "using pinned SHA-256 from __A_OTP_SHA256"
        return 0
    fi
    __A_OTP_SHA256="$(fKnownOtpSha256 "$__A_OTP_VERSION")"
    if [ -n "$__A_OTP_SHA256" ]; then
        fLog "using SHA-256 built into this script for OTP $__A_OTP_VERSION"
        return 0
    fi

    fLog "fetching published checksums for OTP $__A_OTP_VERSION"
    local __A_SUMS="$__A_DL_DIR/SHA256-OTP-$__A_OTP_VERSION.txt" __A_PUB __A_GH
    fHttpsGet "$__A_OTP_BASE_URL/SHA256.txt" "$__A_SUMS.part" \
        || fDie "could not download $__A_OTP_BASE_URL/SHA256.txt"
    mv "$__A_SUMS.part" "$__A_SUMS"
    __A_PUB="$(awk -v __A_F="$__A_OTP_TARBALL" '$2 == __A_F || $2 == "*"__A_F {print $1}' "$__A_SUMS" | head -1)"
    [ -n "$__A_PUB" ] || fDie "$__A_OTP_TARBALL is not listed in SHA256.txt"
    __A_PUB="$(fLower "$__A_PUB")"

    __A_GH="$(fLower "$(fGithubAssetDigest)")"
    if [ -n "$__A_GH" ]; then
        [ "$__A_GH" = "$__A_PUB" ] || fDie "checksum sources disagree for $__A_OTP_TARBALL:
  SHA256.txt:     $__A_PUB
  GitHub digest:  $__A_GH"
        fLog "SHA256.txt matches GitHub's digest: $__A_PUB"
    elif [ "$__A_OTP_TRUST_PUBLISHED_SHA256" = "1" ]; then
        fWarn "GitHub's digest is unavailable; trusting SHA256.txt alone (__A_OTP_TRUST_PUBLISHED_SHA256=1)"
    else
        fDie "could not get GitHub's digest to cross-check SHA256.txt (API unreachable or rate-limited).
Pin the hash with __A_OTP_SHA256=$__A_PUB after checking it,
or set __A_OTP_TRUST_PUBLISHED_SHA256=1 to accept SHA256.txt alone."
    fi
    __A_OTP_SHA256="$__A_PUB"
    fLog "to pin this version: --otp-version $__A_OTP_VERSION with __A_OTP_SHA256=$__A_OTP_SHA256"
}

fFetchOtp() {
    fResolveOtpVersion
    fResolveOtpHash
    fFetchVerified "$__A_OTP_BASE_URL/$__A_OTP_TARBALL" "$__A_DL_DIR/$__A_OTP_TARBALL" sha256 "$__A_OTP_SHA256"
    fLog "checking archive member paths"
    tar -tzf "$__A_DL_DIR/$__A_OTP_TARBALL" | fCheckMemberPaths "otp_src_${__A_OTP_VERSION}/"
}

# fExtractOtp <dir>: unpacks a fresh source tree for one target. Each target
# gets its own tree because configure writes into the shared make/ directory.
fExtractOtp() {
    local __A_DIR="$1"
    rm -rf "$__A_DIR"
    mkdir -p "$__A_DIR"
    tar -xzf "$__A_DL_DIR/$__A_OTP_TARBALL" -C "$__A_DIR" --no-same-owner \
        "otp_src_${__A_OTP_VERSION}/make" \
        "otp_src_${__A_OTP_VERSION}/lib/erl_interface"
}

# fSetupNdk: finds the NDK inside the SDK named by ANDROID_HOME. Nothing is
# downloaded. Sets __A_NDK_DIR.
fSetupNdk() {
    [ -n "$__A_NDK_DIR" ] && return 0
    [ -n "${ANDROID_HOME:-}" ] \
        || fDie "ANDROID_HOME is not set. Point it at your Android SDK folder, e.g.
  export ANDROID_HOME=\$HOME/Library/Android/sdk   (macOS)
  export ANDROID_HOME=\$HOME/Android/Sdk           (Linux)"
    [ -d "$ANDROID_HOME" ] || fDie "ANDROID_HOME does not exist: $ANDROID_HOME"

    local __A_NDK_ROOT="$ANDROID_HOME/ndk"
    if [ -n "$__A_NDK_VERSION" ]; then
        __A_NDK_DIR="$__A_NDK_ROOT/$__A_NDK_VERSION"
        [ -d "$__A_NDK_DIR" ] || fDie "NDK $__A_NDK_VERSION is not installed in $__A_NDK_ROOT
installed: $(ls "$__A_NDK_ROOT" 2>/dev/null | tr '\n' ' ')"
    else
        # Newest installed version (numeric sort on each dotted field).
        local __A_NEWEST
        __A_NEWEST="$(ls "$__A_NDK_ROOT" 2>/dev/null \
            | grep -E '^[0-9]+(\.[0-9]+)*$' \
            | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1)" || true
        if [ -n "$__A_NEWEST" ]; then
            __A_NDK_DIR="$__A_NDK_ROOT/$__A_NEWEST"
        elif [ -d "$ANDROID_HOME/ndk-bundle" ]; then
            __A_NDK_DIR="$ANDROID_HOME/ndk-bundle"   # old single-NDK layout
        else
            fDie "no NDK found in $__A_NDK_ROOT. Install one with Android Studio's SDK Manager
or: sdkmanager \"ndk;<version>\""
        fi
    fi
    [ -d "$__A_NDK_DIR/toolchains/llvm/prebuilt" ] \
        || fDie "$__A_NDK_DIR does not look like an NDK r23 or newer"
    fLog "using NDK: $__A_NDK_DIR"
}

# --------------------------------------------------------------------------
# Building one target
# --------------------------------------------------------------------------

# fBuildOne <name> <dest-dir> <host-triple> <CC> <CFLAGS> <AR> <RANLIB> <sysroot>
#           [extra configure options, space-separated]
fBuildOne() {
    local __A_NAME="$1" __A_DEST="$2" __A_HOST="$3" __A_CC="$4" __A_CFLAGS="$5" \
          __A_AR="$6" __A_RANLIB="$7" __A_SYSROOT="$8" __A_EXTRA_CONF="${9:-}"
    local __A_WDIR="$__A_BUILD_DIR/$__A_NAME"
    local __A_TOP="$__A_WDIR/otp_src_${__A_OTP_VERSION}"
    local __A_LOGF="$__A_WDIR/build.log"

    fLog "[$__A_NAME] unpacking sources"
    fExtractOtp "$__A_WDIR"
    : > "$__A_LOGF"

    # erl_interface's makefiles include make/output.mk, which the top-level
    # configure normally generates. Only one placeholder needs filling, so it
    # is written here and the full OTP configure (all of ERTS) is skipped.
    sed -e 's/@DEFAULT_VERBOSITY@/0/' "$__A_TOP/make/output.mk.in" > "$__A_TOP/make/output.mk"

    local __A_BUILD_TRIPLE
    __A_BUILD_TRIPLE="$(sh "$__A_TOP/make/autoconf/config.guess")"

    # ERL_TOP and erl_xcomp_* are names OTP's build system reads; they cannot
    # carry the __A_ prefix. They are set only for the configure/make commands.
    fLog "[$__A_NAME] configure (--host=$__A_HOST)"
    (
        cd "$__A_TOP/lib/erl_interface"
        ERL_TOP="$__A_TOP" \
        erl_xcomp_sysroot="$__A_SYSROOT" erl_xcomp_isysroot="$__A_SYSROOT" \
        ./configure \
            --build="$__A_BUILD_TRIPLE" \
            --host="$__A_HOST" \
            --disable-ei-dynamic-lib \
            ${__A_EXTRA_CONF} \
            CC="$__A_CC" \
            CFLAGS="$__A_CFLAGS" \
            LD="$__A_CC" \
            AR="$__A_AR" \
            RANLIB="$__A_RANLIB"
    ) >>"$__A_LOGF" 2>&1 || { tail -40 "$__A_LOGF" >&2; fDie "[$__A_NAME] configure failed, full log: $__A_LOGF"; }

    # configure writes src/<canonical host>/Makefile; use the directory it made.
    local __A_TARGET_DIR="" __A_D
    for __A_D in "$__A_TOP/lib/erl_interface/src"/*/; do
        if [ -f "$__A_D/Makefile" ] && [ -f "$__A_D/eidefs.mk" ]; then
            __A_TARGET_DIR="$(basename "$__A_D")"
        fi
    done
    [ -n "$__A_TARGET_DIR" ] || fDie "[$__A_NAME] configure did not create src/<host>/Makefile"

    # Build only the static libraries, not erl_call or the test programs.
    # ($(OBJ_TARGETS) is a make variable defined by OTP's Makefile.)
    cat > "$__A_WDIR/ei_libs.mk" <<'EOF'
.PHONY: ei_libs
ei_libs: $(OBJ_TARGETS)
	@echo "built: $(OBJ_TARGETS)"
EOF

    fLog "[$__A_NAME] make (TARGET=$__A_TARGET_DIR)"
    (
        cd "$__A_TOP/lib/erl_interface/src"
        ERL_TOP="$__A_TOP" make -j"$__A_JOBS" \
            -f "$__A_TARGET_DIR/Makefile" -f "$__A_WDIR/ei_libs.mk" \
            ERL_TOP="$__A_TOP" TARGET="$__A_TARGET_DIR" TYPE=opt V=1 \
            ei_libs
    ) >>"$__A_LOGF" 2>&1 || { tail -40 "$__A_LOGF" >&2; fDie "[$__A_NAME] make failed, full log: $__A_LOGF"; }

    local __A_OBJDIR="$__A_TOP/lib/erl_interface/obj/$__A_TARGET_DIR"
    rm -rf "$__A_DEST"
    mkdir -p "$__A_DEST/lib" "$__A_DEST/include"
    local __A_LIB __A_FOUND=0
    for __A_LIB in libei.a libei_st.a; do
        if [ -f "$__A_OBJDIR/$__A_LIB" ]; then
            # Static archives start with the "!<arch>" magic.
            [ "$(head -c 7 "$__A_OBJDIR/$__A_LIB")" = '!<arch>' ] \
                || fDie "[$__A_NAME] $__A_LIB is not a static archive"
            cp "$__A_OBJDIR/$__A_LIB" "$__A_DEST/lib/"
            __A_FOUND=1
        fi
    done
    [ "$__A_FOUND" = 1 ] || fDie "[$__A_NAME] no static libraries found in $__A_OBJDIR"
    cp "$__A_TOP/lib/erl_interface/include/"*.h "$__A_DEST/include/"

    # Logs stay in the work dir so the build dir holds only libraries + headers.
    mkdir -p "$__A_WORK_DIR/logs"
    cp "$__A_LOGF" "$__A_WORK_DIR/logs/$__A_NAME.log"

    fLog "[$__A_NAME] done -> $__A_DEST"
    [ "$__A_KEEP_BUILD" = 1 ] || rm -rf "$__A_WDIR"
}

# --------------------------------------------------------------------------
# Toolchains
# --------------------------------------------------------------------------

fBuildAndroid() {
    local __A_ABI="$1"
    fSetupNdk
    local __A_PREBUILT __A_TAG
    __A_PREBUILT="$(ls -d "$__A_NDK_DIR"/toolchains/llvm/prebuilt/*/ 2>/dev/null | head -1)"
    [ -n "$__A_PREBUILT" ] || fDie "no LLVM toolchain under $__A_NDK_DIR/toolchains/llvm/prebuilt"
    __A_PREBUILT="${__A_PREBUILT%/}"
    __A_TAG="$(basename "$__A_PREBUILT")"
    local __A_BIN="$__A_PREBUILT/bin" __A_SYSROOT="$__A_PREBUILT/sysroot"

    local __A_HOST __A_CC __A_CFLAGS __A_EXTRA=""
    case "$__A_ABI" in
        arm64-v8a)
            __A_HOST=aarch64-linux-android
            __A_CC="$__A_BIN/aarch64-linux-android${__A_ANDROID_API}-clang"
            __A_CFLAGS="-O2 -fPIC -fstack-protector-strong -D_FORTIFY_SOURCE=2"
            ;;
        armeabi-v7a)
            __A_HOST=arm-linux-androideabi
            __A_CC="$__A_BIN/armv7a-linux-androideabi${__A_ANDROID_API}-clang"
            __A_CFLAGS="-O2 -fPIC -march=armv7-a -mthumb -fstack-protector-strong -D_FORTIFY_SOURCE=2"
            # 32-bit Android only has a 32-bit time_t (bionic has no 64-bit
            # time_t option), so newer autoconf's year-2038 check must be
            # turned off or configure stops.
            __A_EXTRA="--disable-year2038"
            ;;
        *) fDie "unknown Android ABI: $__A_ABI" ;;
    esac
    [ -x "$__A_CC" ] \
        || fDie "compiler not found: $__A_CC (does this NDK on $__A_TAG support API $__A_ANDROID_API?)"

    fLog "[android-$__A_ABI] minimum API level $__A_ANDROID_API"
    fBuildOne "android-$__A_ABI" "$__A_OUT_DIR/android/$__A_ABI" "$__A_HOST" "$__A_CC" "$__A_CFLAGS" \
        "$__A_BIN/llvm-ar" "$__A_BIN/llvm-ranlib" "$__A_SYSROOT" "$__A_EXTRA"
}

fRequireXcode() {
    [ "$__A_HOST_OS" = Darwin ] || fDie "Apple targets need macOS with Xcode"
    fNeed xcrun
}

# fBuildApple <name> <platform> <host> <sdk> <arch> <clang-target>
# Per-arch results go to the stage dir; fPackageApple merges them into the
# build directory.
fBuildApple() {
    local __A_NAME="$1" __A_PLATFORM="$2" __A_HOST="$3" __A_SDK="$4" __A_ARCH="$5" __A_CTARGET="$6"
    fRequireXcode
    local __A_SDKROOT __A_CLANG __A_AR __A_RANLIB
    __A_SDKROOT="$(xcrun --sdk "$__A_SDK" --show-sdk-path)"
    __A_CLANG="$(xcrun --sdk "$__A_SDK" -f clang)"
    __A_AR="$(xcrun --sdk "$__A_SDK" -f ar)"
    __A_RANLIB="$(xcrun --sdk "$__A_SDK" -f ranlib)"
    # Target and sysroot go into CC so configure's preprocessor checks
    # ($CC -E) see the right SDK headers too.
    fBuildOne "$__A_NAME" "$__A_STAGE_DIR/$__A_PLATFORM/$__A_ARCH" "$__A_HOST" \
        "$__A_CLANG -arch $__A_ARCH -target $__A_CTARGET -isysroot $__A_SDKROOT" \
        "-O2 -fPIC -fno-common -fstack-protector-strong" \
        "$__A_AR" "$__A_RANLIB" "$__A_SDKROOT"
}

fBuildTarget() {
    case "$1" in
        android-arm64-v8a)   fBuildAndroid arm64-v8a ;;
        android-armeabi-v7a) fBuildAndroid armeabi-v7a ;;
        ios-arm64)     fBuildApple "$1" ios    aarch64-apple-ios          iphoneos        arm64  "arm64-apple-ios${__A_IOS_MIN}" ;;
        iossim-arm64)  fBuildApple "$1" ios-simulator aarch64-apple-iossimulator iphonesimulator arm64  "arm64-apple-ios${__A_IOS_MIN}-simulator" ;;
        macos-arm64)   fBuildApple "$1" macos  aarch64-apple-darwin       macosx          arm64  "arm64-apple-macos${__A_MACOS_MIN}" ;;
        *) fDie "unknown target: $1" ;;
    esac
}

# --------------------------------------------------------------------------
# Apple packaging: universal libraries (no XCFramework)
# --------------------------------------------------------------------------

# fMergePlatform <platform>: combines $__A_STAGE_DIR/<platform>/<arch>/lib/*.a
# into one library per name in $__A_OUT_DIR/<platform>/lib/ and copies the
# headers to $__A_OUT_DIR/<platform>/include/.
fMergePlatform() {
    local __A_PLATFORM="$1"
    local __A_SRC="$__A_STAGE_DIR/$1" __A_DST="$__A_OUT_DIR/$1" __A_LIB __A_HDRS=""
    [ -d "$__A_SRC" ] || return 0
    rm -rf "$__A_DST"
    mkdir -p "$__A_DST/lib" "$__A_DST/include"
    for __A_LIB in libei.a libei_st.a; do
        local __A_INPUTS=()
        local __A_IN
        for __A_IN in "$__A_SRC"/*/lib/"$__A_LIB"; do
            [ -f "$__A_IN" ] && __A_INPUTS+=("$__A_IN")
        done
        [ "${#__A_INPUTS[@]}" -gt 0 ] || continue
        xcrun lipo -create "${__A_INPUTS[@]}" -output "$__A_DST/lib/$__A_LIB"
    done
    for __A_IN in "$__A_SRC"/*/include; do
        [ -d "$__A_IN" ] && { __A_HDRS="$__A_IN"; break; }
    done
    [ -n "$__A_HDRS" ] || fDie "[$__A_PLATFORM] no headers found in $__A_SRC"
    cp "$__A_HDRS"/*.h "$__A_DST/include/"
    fLog "[$__A_PLATFORM] $(xcrun lipo -archs "$__A_DST/lib/libei.a" 2>/dev/null || echo '?') -> $__A_DST"
}

fPackageApple() {
    [ "$__A_HOST_OS" = Darwin ] || return 0
    [ -d "$__A_STAGE_DIR" ] || return 0
    fLog "merging Apple architectures"
    local __A_P
    for __A_P in ios ios-simulator macos; do
        fMergePlatform "$__A_P"
    done
}

fWriteChecksums() {
    fLog "writing $__A_OUT_DIR/SHA256SUMS"
    (
        cd "$__A_OUT_DIR"
        find . -type f \( -name '*.a' -o -name '*.h' \) ! -path './SHA256SUMS' | LC_ALL=C sort |
        while IFS= read -r __A_F; do
            printf '%s  %s\n' "$(fFileHash sha256 "$__A_F")" "${__A_F#./}"
        done > SHA256SUMS
    )
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

fUsage() {
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

# fAbsPath <dir>: absolute path, creating the directory if needed.
fAbsPath() {
    mkdir -p "$1" || fDie "cannot create directory: $1"
    (cd "$1" && pwd)
}

# fOptionValue <option> <remaining-arg-count> <value>: checks a value exists.
fOptionValue() {
    [ "$2" -ge 2 ] && [ -n "$3" ] || fDie "$1 needs a value"
}

fMain() {
    local __A_FETCH_ONLY=0 __A_TARGETS=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -o|--build-dir)  fOptionValue "$1" $# "${2:-}"; __A_OUT_DIR="$2"; shift ;;
            --build-dir=*)   __A_OUT_DIR="${1#*=}" ;;
            --work-dir)      fOptionValue "$1" $# "${2:-}"; __A_WORK_DIR="$2"; shift ;;
            --work-dir=*)    __A_WORK_DIR="${1#*=}" ;;
            --otp-version)   fOptionValue "$1" $# "${2:-}"; __A_OTP_VERSION="$2"; shift ;;
            --otp-version=*) __A_OTP_VERSION="${1#*=}" ;;
            --android-api)   fOptionValue "$1" $# "${2:-}"; __A_ANDROID_API="$2"; shift ;;
            --android-api=*) __A_ANDROID_API="${1#*=}" ;;
            --fetch-only)    __A_FETCH_ONLY=1 ;;
            -h|--help)       fUsage; exit 0 ;;
            all)     __A_TARGETS="$__A_TARGETS $__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS" ;;
            android) __A_TARGETS="$__A_TARGETS $__A_ALL_ANDROID" ;;
            ios)     __A_TARGETS="$__A_TARGETS $__A_ALL_IOS" ;;
            macos)   __A_TARGETS="$__A_TARGETS $__A_ALL_MACOS" ;;
            -*)      fDie "unknown option: $1 (see --help)" ;;
            *)       __A_TARGETS="$__A_TARGETS $1" ;;
        esac
        shift
    done

    [ -n "$__A_OUT_DIR" ]  || fDie "build directory must not be empty"
    [ -n "$__A_WORK_DIR" ] || fDie "work directory must not be empty"

    # The NDK has no compilers below API 21 (and 64-bit ABIs need 21+).
    [[ "$__A_ANDROID_API" =~ ^[0-9]+$ ]] \
        || fDie "Android API level must be a number, got '$__A_ANDROID_API'"
    [ "$__A_ANDROID_API" -ge 21 ] \
        || fDie "Android API level must be 21 or higher, got $__A_ANDROID_API"

    # No platform given: build every platform.
    [ -n "$__A_TARGETS" ] || __A_TARGETS="$__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS"

    # Reject unknown target names on every host.
    local __A_CHECK
    for __A_CHECK in $__A_TARGETS; do
        case " $__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS " in
            *" $__A_CHECK "*) ;;
            *) fDie "unknown target: $__A_CHECK
valid targets: $__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS" ;;
        esac
    done

    # Apple targets can only be built on macOS; skip them elsewhere.
    if [ "$__A_HOST_OS" != Darwin ]; then
        local __A_T __A_KEPT="" __A_SKIPPED=""
        for __A_T in $__A_TARGETS; do
            case "$__A_T" in
                android-*) __A_KEPT="$__A_KEPT $__A_T" ;;
                *)         __A_SKIPPED="$__A_SKIPPED $__A_T" ;;
            esac
        done
        [ -z "$__A_SKIPPED" ] || fWarn "not on macOS (no Xcode), skipping:$__A_SKIPPED"
        __A_TARGETS="$__A_KEPT"
        [ -n "$__A_TARGETS" ] || [ "$__A_FETCH_ONLY" = 1 ] || fDie "nothing to build on $__A_HOST_OS"
    fi

    fNeed curl; fNeed tar; fNeed make; fNeed awk; fNeed sed

    # Check the Android NDK before downloading anything.
    case "$__A_TARGETS" in
        *android-*) [ "$__A_FETCH_ONLY" = 1 ] || fSetupNdk ;;
    esac

    __A_WORK_DIR="$(fAbsPath "$__A_WORK_DIR")"
    __A_DL_DIR="$__A_WORK_DIR/downloads"
    __A_BUILD_DIR="$__A_WORK_DIR/build"
    __A_STAGE_DIR="$__A_WORK_DIR/stage"
    mkdir -p "$__A_DL_DIR" "$__A_BUILD_DIR"

    fFetchOtp
    if [ "$__A_FETCH_ONLY" = 1 ]; then
        fLog "sources downloaded and checked; stopping (--fetch-only)"
        exit 0
    fi

    __A_OUT_DIR="$(fAbsPath "$__A_OUT_DIR")"
    fLog "build directory: $__A_OUT_DIR"
    # Headers now live in each architecture folder; drop the old shared copy.
    rm -rf "$__A_OUT_DIR/include"
    rm -rf "$__A_STAGE_DIR"
    local __A_TGT
    for __A_TGT in $__A_TARGETS; do
        fBuildTarget "$__A_TGT"
    done

    fPackageApple
    fWriteChecksums
    fLog "finished. Output: $__A_OUT_DIR"
}

fMain "$@"
