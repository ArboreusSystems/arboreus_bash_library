#!/usr/bin/env bash
#
# build-gnucobol.sh
#
# Builds the GnuCOBOL runtime (libcob) as a STATIC library for:
#   iOS arm64 (device), iOS Simulator arm64, macOS arm64,
#   Android arm64-v8a + armeabi-v7a
#
# Every dependency lives in its own folder and is linked separately
# (no merged library):
#   dist-gnucobol/<target>/lib/libcob.a + include/   (libcob.h, libcob/*.h)
#   dist-gmp/<target>/...                            (always)
#   dist-bdb | dist-lmdb | dist-libxml2 | dist-cjson | dist-json-c  (features)
# where <target> = ios | ios-simulator | macos | android/arm64-v8a |
#                  android/armeabi-v7a
#
# Standalone: this script builds only libcob. Dependencies are NOT built here;
# build them first (e.g. with build-gmp.sh) and pass their folders:
#
# Usage:
#   ./build-gnucobol.sh [ios] [iossim] [macos] [android] [clean] --gmp=DIR [options]
#
#   no platform given = all platforms (Apple ones skipped on non-macOS hosts)
#   iossim = iOS Simulator arm64, output folder ios-simulator
#
#   --gmp=DIR          GMP (required)
#   --bdb=DIR          Berkeley DB  -> indexed files   (exclusive with --lmdb)
#   --lmdb=DIR         LMDB         -> indexed files   (exclusive with --bdb)
#   --libxml2=DIR      libxml2      -> XML GENERATE / XML PARSE
#   --cjson=DIR        cJSON        -> JSON GENERATE   (exclusive with --json-c)
#   --json-c=DIR       json-c       -> JSON GENERATE   (exclusive with --cjson)
#   --api=N            Android API level (default 30)
#   --work=DIR         build folder  (default: build-gnucobol next to this script)
#   --out=DIR          output folder (default: dist-gnucobol next to this script)
#   --hardening        add compiler/linker hardening flags (each one is
#                      test-compiled first; unsupported ones are skipped):
#                      -D_FORTIFY_SOURCE=3 (else 2) -fstack-protector-strong
#                      -fstack-clash-protection -ftrivial-auto-var-init=zero
#                      -Wformat -Wformat-security
#                      Android: -Wl,-z,relro,-z,now,-z,noexecstack
#                      Android arm64: -mbranch-protection=standard
#   --security         --hardening plus: -fsanitize=bounds (trap mode),
#                      HTTPS-only TLS>=1.2 download, refuses a tarball without
#                      a pinned/--sha256 hash, CALL "SYSTEM" disabled everywhere
#   --sha256=HEX       expected SHA-256 of the GnuCOBOL tarball
#
#   The tarball is always SHA-256 verified, the cached one on every run:
#   pinned hash for the default version, or --sha256=HEX, otherwise the hash
#   recorded on first download in checksums.sha256 (next to the scripts).
#
#   Hardening/security apply to the library each script builds; pass the
#   same option to every build-<dep>.sh to harden the dependencies too.
#
#   A feature is enabled only when its dependency folder is given.
#   Each dependency DIR must contain DIR/<target>/{include,lib} for every
#   platform being built, <target> = ios | ios-simulator | macos | android/arm64-v8a |
#   android/armeabi-v7a (the layout produced by the build-<dep>.sh scripts).
#
# Examples:
#   ./build-gnucobol.sh --gmp=../dist-gmp
#   ./build-gnucobol.sh android --api=33 --gmp=../dist-gmp --lmdb=../dist-lmdb --cjson=../dist-cjson
#
# Requirements: ANDROID_HOME with an NDK in $ANDROID_HOME/ndk/<version>,
#               Xcode (for ios/macos), curl, tar, make, perl
#

set -euo pipefail

# ---------------------------------------------------------------------------
# GnuCOBOL configuration (versions overridable from the environment)
# ---------------------------------------------------------------------------
__A_DEP_NAME="gnucobol"
__A_DEP_VERSION="${__A_GNUCOBOL_VERSION:-3.2}"
__A_DEP_SHA256="${__A_GNUCOBOL_SHA256:-}"
# SHA-256 pinned for the default version (source: Homebrew gnucobol.rb)
__A_PIN_VERSION="3.2"
__A_PIN_SHA256="3bb48af46ced4779facf41fdc2ee60e4ccb86eaa99d010b36685315df39c2ee2"
__A_TARBALL="gnucobol-${__A_DEP_VERSION}.tar.xz"
__A_DEP_URL="https://ftp.gnu.org/gnu/gnucobol/${__A_TARBALL}"
__A_SRC_DIRNAME="gnucobol-${__A_DEP_VERSION}"

# Dependencies / features (from command line; empty = feature off)
__A_GMP_DIR=""
__A_ISAM=""
__A_ISAM_DIR=""
__A_XML=""
__A_XML_DIR=""
__A_JSON=""
__A_JSON_DIR=""

# ---------------------------------------------------------------------------
# Common configuration
# ---------------------------------------------------------------------------
__A_ANDROID_API="30"
__A_IOS_MIN="${__A_IOS_MIN:-13.0}"
__A_MACOS_MIN="${__A_MACOS_MIN:-11.0}"
__A_NDK_DIR="${__A_NDK_DIR:-}"

__A_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
__A_WORK_DIR=""
__A_OUT_DIR=""
__A_DOWNLOAD_DIR=""
__A_BUILD_DIR=""
__A_LOG_DIR=""

# SHA-256 values recorded on first download for files without a pinned hash
__A_PIN_FILE="${__A_ROOT_DIR}/checksums.sha256"

__A_HOST_OS="$(uname -s)"
__A_JOBS="4"

__A_DO_IOS=0
__A_DO_IOSSIM=0
__A_DO_MACOS=0
__A_DO_ANDROID=0

# --hardening / --security (security implies hardening)
__A_HARDENING=0
__A_SECURITY=0

# Current target description (filled by fSetupAppleTarget / fSetupAndroidTarget)
__A_T_NAME=""
__A_T_PLATFORM=""
__A_T_SUBDIR=""
__A_T_HOST=""
__A_T_CC=""
__A_T_CC_BIN=""
__A_T_CFLAGS=""
__A_T_LDFLAGS=""
__A_T_AR=""
__A_T_RANLIB=""
__A_T_NM=""
__A_T_PREFIX=""
__A_T_SDK_PATH=""
__A_T_MIN_VERSION=""
__A_T_ABI=""
__A_T_API=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# @description Print an informational message.
# @arg $* string Message
# @stdout Message prefixed with "==>"
# @exitcode 0 Always
fLog() {
    printf '\033[1;32m==>\033[0m %s\n' "$*"
}

# @description Print a warning to stderr.
# @arg $* string Message
# @exitcode 0 Always
fWarn() {
    printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2
}

# @description Print an error to stderr and exit.
# @arg $* string Message
# @exitcode 1 Always
fDie() {
    printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
    exit 1
}

# @description ERR trap handler, reports the failing line.
# @arg $1 int Line number
# @exitcode 1 Always
fOnError() {
    fDie "unexpected failure at line $1"
}

# @description Run a command inside a directory, appending all output to a log.
#              On failure prints the log tail (and config.log errors) and exits.
# @arg $1 string Working directory
# @arg $2 string Log file
# @arg $@ string Command and its arguments
# @exitcode 0 Command succeeded
# @exitcode 1 Command failed
fRun() {
    local __A_DIR="$1"
    local __A_LOGFILE="$2"
    shift 2

    printf '\n>>> [%s] %s\n' "${__A_DIR}" "$*" >> "${__A_LOGFILE}"
    if ! ( cd "${__A_DIR}" && "$@" ) >> "${__A_LOGFILE}" 2>&1; then
        fWarn "command failed: $*"
        tail -n 40 "${__A_LOGFILE}" >&2 || true
        if [[ -f "${__A_DIR}/config.log" ]]; then
            fWarn "first errors in ${__A_DIR}/config.log:"
            grep -nE 'error:|cannot |Killed' "${__A_DIR}/config.log" | head -n 15 >&2 || true
        fi
        fDie "full log: ${__A_LOGFILE}"
    fi
}

# @description Detect the number of parallel make jobs.
# @exitcode 0 Always
fDetectJobs() {
    if [[ "${__A_HOST_OS}" == "Darwin" ]]; then
        __A_JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    else
        __A_JOBS="$(nproc 2>/dev/null || echo 4)"
    fi
}

# @description Verify that required host tools exist.
# @arg $* string Tool names
# @exitcode 0 All tools found
# @exitcode 1 A tool is missing
fCheckTools() {
    local __A_TOOL
    for __A_TOOL in "$@"; do
        command -v "${__A_TOOL}" >/dev/null 2>&1 || fDie "required tool not found: ${__A_TOOL}"
    done
}

# @description Compute the SHA-256 of a file.
# @arg $1 string File path
# @stdout Hex digest
# @exitcode 0 Success
fSha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

# @description Print the expected SHA-256 for this script's source tarball:
#              --sha256 / env override, else the hash pinned in this script
#              when the version is the pinned one, else nothing.
# @stdout Hex digest or empty
# @exitcode 0 Always
fExpectedSha() {
    if [[ -n "${__A_DEP_SHA256}" ]]; then
        printf '%s\n' "${__A_DEP_SHA256}"
    elif [[ "${__A_DEP_VERSION}" == "${__A_PIN_VERSION}" ]]; then
        printf '%s\n' "${__A_PIN_SHA256}"
    fi
}

# @description Look up a locally recorded (first-download) SHA-256.
# @arg $1 string File name
# @stdout Hex digest or empty
# @exitcode 0 Always
fPinLookup() {
    if [[ -f "${__A_PIN_FILE}" ]]; then
        awk -v F="$1" '$2 == F { print $1; exit }' "${__A_PIN_FILE}"
    fi
}

# @description Record a first-download SHA-256 in the local pin file.
# @arg $1 string File name
# @arg $2 string Hex digest
# @exitcode 0 Always
fPinRecord() {
    printf '%s  %s\n' "$2" "$1" >> "${__A_PIN_FILE}"
}

# @description Fetch a URL to a file (HTTPS-only + TLS>=1.2 in --security).
# @arg $1 string URL
# @arg $2 string Destination file
# @exitcode 0 Success
# @exitcode 1 Download failed
fFetchUrl() {
    local __A_URL="$1"
    local __A_DEST="$2"

    fLog "downloading ${__A_URL}"
    if (( __A_SECURITY )); then
        curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout 30 --retry 3 -o "${__A_DEST}.part" "${__A_URL}" \
            || fDie "download failed: ${__A_URL}"
    else
        curl -fL --connect-timeout 30 --retry 3 -o "${__A_DEST}.part" "${__A_URL}" \
            || fDie "download failed: ${__A_URL}"
    fi
    mv "${__A_DEST}.part" "${__A_DEST}"
}

# @description Download a file (cached) and verify its SHA-256 on EVERY run,
#              cached or not. Expected hash: argument (pinned / --sha256), else
#              a hash recorded locally on first download. A mismatching file
#              is deleted and downloaded once more before failing.
#              With no known hash the first download is recorded and reported
#              as unverified (refused in --security).
# @arg $1 string URL
# @arg $2 string Destination file
# @arg $3 string Expected SHA-256 (empty = unknown)
# @exitcode 0 File present and verified (or recorded on first download)
# @exitcode 1 Download failed or hash mismatch
fDownload() {
    local __A_URL="$1"
    local __A_DEST="$2"
    local __A_EXPECTED="$3"
    local __A_LABEL="${__A_DEST##*/}"
    local __A_ORIGIN="pinned"
    local __A_ACTUAL
    local __A_TRY

    mkdir -p "$(dirname "${__A_DEST}")"

    if [[ -n "${__A_EXPECTED}" && "${__A_EXPECTED}" == "${__A_DEP_SHA256}" ]]; then
        __A_ORIGIN="--sha256"
    fi
    if [[ -z "${__A_EXPECTED}" ]]; then
        if (( __A_SECURITY )); then
            fDie "--security: no pinned SHA-256 for ${__A_LABEL} (version ${__A_DEP_VERSION}); pass --sha256=HEX"
        fi
        __A_EXPECTED="$(fPinLookup "${__A_LABEL}")"
        __A_ORIGIN="recorded in ${__A_PIN_FILE}"
    fi

    for __A_TRY in 1 2; do
        if [[ ! -f "${__A_DEST}" ]]; then
            fFetchUrl "${__A_URL}" "${__A_DEST}"
        fi
        __A_ACTUAL="$(fSha256 "${__A_DEST}")"

        if [[ -z "${__A_EXPECTED}" ]]; then
            fPinRecord "${__A_LABEL}" "${__A_ACTUAL}"
            fWarn "NOT VERIFIED: no known SHA-256 for ${__A_LABEL}"
            fWarn "  recorded ${__A_ACTUAL} in ${__A_PIN_FILE}"
            fWarn "  check it against the upstream release; later runs are verified against it"
            return 0
        fi
        if [[ "${__A_ACTUAL}" == "${__A_EXPECTED}" ]]; then
            fLog "SHA-256 verified: ${__A_LABEL} (${__A_ORIGIN})"
            return 0
        fi

        fWarn "SHA-256 mismatch for ${__A_LABEL} (try ${__A_TRY}): expected ${__A_EXPECTED}, got ${__A_ACTUAL}"
        rm -f "${__A_DEST}"
    done

    fDie "SHA-256 mismatch for ${__A_LABEL} after a fresh download (expected ${__A_EXPECTED}, got ${__A_ACTUAL}). If the upstream file legitimately changed, remove its line from ${__A_PIN_FILE} or pass --sha256=HEX"
}

# @description Expand a leading ~ in a path option (the shell does not do it
#              for --opt=~/path) and print the result.
# @arg $1 string Path
# @stdout Path with ~ replaced by $HOME
# @exitcode 0 Always
fExpandPath() {
    case "$1" in
        "~")   printf '%s\n' "${HOME}" ;;
        "~/"*) printf '%s\n' "${HOME}/${1#\~/}" ;;
        *)     printf '%s\n' "$1" ;;
    esac
}

# @description Validate and store the Android API level.
# @arg $1 string API level
# @exitcode 0 Valid
# @exitcode 1 Invalid
fSetAndroidApi() {
    [[ "$1" =~ ^[0-9]+$ ]] || fDie "invalid Android API level: $1"
    (( $1 >= 21 )) || fDie "Android API level must be >= 21 (got $1)"
    __A_ANDROID_API="$1"
}

# @description Derive work/output directories from __A_DEP_NAME unless set.
# @exitcode 0 Always
fInitDirs() {
    [[ -n "${__A_WORK_DIR}" ]] || __A_WORK_DIR="${__A_ROOT_DIR}/build-${__A_DEP_NAME}"
    [[ -n "${__A_OUT_DIR}" ]] || __A_OUT_DIR="${__A_ROOT_DIR}/dist-${__A_DEP_NAME}"
    __A_DOWNLOAD_DIR="${__A_WORK_DIR}/downloads"
    __A_BUILD_DIR="${__A_WORK_DIR}/build"
    __A_LOG_DIR="${__A_WORK_DIR}/logs"
}

# @description Select all platforms when none was requested (Apple only on macOS)
#              and reject Apple platforms on non-macOS hosts.
# @exitcode 0 Success
# @exitcode 1 Apple platform requested on non-macOS host
fResolvePlatforms() {
    if (( __A_DO_IOS + __A_DO_IOSSIM + __A_DO_MACOS + __A_DO_ANDROID == 0 )); then
        fLog "no platform given - building all: ios iossim macos android"
        __A_DO_IOS=1
        __A_DO_IOSSIM=1
        __A_DO_MACOS=1
        __A_DO_ANDROID=1
        if [[ "${__A_HOST_OS}" != "Darwin" ]]; then
            fWarn "host is ${__A_HOST_OS}, not macOS - skipping ios, iossim and macos"
            __A_DO_IOS=0
            __A_DO_IOSSIM=0
__A_DO_IOSSIM=0
            __A_DO_MACOS=0
        fi
    fi
    if (( __A_DO_IOS + __A_DO_IOSSIM + __A_DO_MACOS > 0 )) && [[ "${__A_HOST_OS}" != "Darwin" ]]; then
        fDie "ios/iossim/macos can only be built on macOS"
    fi
}

# @description Turn on hardening/security from the parsed options.
# @exitcode 0 Always
fResolveSecurity() {
    if (( __A_SECURITY )); then
        __A_HARDENING=1
        fLog "security mode: hardening flags, bounds traps, HTTPS-only + SHA-256 verified downloads"
    elif (( __A_HARDENING )); then
        fLog "hardening mode: compiler/linker hardening flags"
    fi
}

# @description Test whether the current target compiler accepts flags.
# @arg $* string Flags to test together
# @exitcode 0 Supported
# @exitcode 1 Not supported
fFlagSupported() {
    local __A_TMP="${__A_WORK_DIR}/flagtest"
    local -a __A_CC_WORDS

    mkdir -p "${__A_TMP}"
    printf 'int main(void) { return 0; }\n' > "${__A_TMP}/t.c"
    read -r -a __A_CC_WORDS <<< "${__A_T_CC}"
    # shellcheck disable=SC2086
    "${__A_CC_WORDS[@]}" ${__A_T_CFLAGS} "$@" \
        -Werror=unused-command-line-argument -Werror=unknown-warning-option \
        -c "${__A_TMP}/t.c" -o "${__A_TMP}/t.o" >/dev/null 2>&1
}

# @description Pick the highest supported _FORTIFY_SOURCE level for the current
#              target: 3 needs __builtin_dynamic_object_size in the compiler and
#              the SDK's <string.h> must build with it; otherwise 2.
# @stdout 3, 2 or nothing (not supported at all)
# @exitcode 0 Always
fFortifyLevel() {
    local __A_TMP="${__A_WORK_DIR}/flagtest"
    local __A_LEVEL
    local -a __A_CC_WORDS

    mkdir -p "${__A_TMP}"
    cat > "${__A_TMP}/fortify.c" <<'EOF'
#include <string.h>
#if defined(__has_builtin)
#  if !__has_builtin(__builtin_dynamic_object_size)
#    error "no __builtin_dynamic_object_size"
#  endif
#else
#  error "no __has_builtin"
#endif
int fortify_test(char *d, const char *s, size_t n) { memcpy(d, s, n); return (int) strlen(d); }
EOF
    read -r -a __A_CC_WORDS <<< "${__A_T_CC}"

    for __A_LEVEL in 3 2; do
        if [[ "${__A_LEVEL}" == "2" ]]; then
            # level 2 does not need the dynamic builtin
            printf '#include <string.h>\nint fortify_test(char *d, const char *s, size_t n) { memcpy(d, s, n); return (int) strlen(d); }\n' \
                > "${__A_TMP}/fortify.c"
        fi
        # shellcheck disable=SC2086
        if "${__A_CC_WORDS[@]}" ${__A_T_CFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE="${__A_LEVEL}" \
                -Werror -c "${__A_TMP}/fortify.c" -o "${__A_TMP}/fortify.o" >/dev/null 2>&1; then
            printf '%s\n' "${__A_LEVEL}"
            return 0
        fi
    done
}

# @description Append hardening (and security) flags supported by the current
#              target compiler to __A_T_CFLAGS / __A_T_LDFLAGS.
#              Groups joined with "@" are tested and added together.
# @exitcode 0 Always
fApplyHardening() {
    local __A_LIST
    local __A_GROUP
    local __A_FLAGS
    local __A_ADDED=""
    local __A_SKIPPED=""
    local __A_FORTIFY

    (( __A_HARDENING )) || return 0

    __A_FORTIFY="$(fFortifyLevel)"
    if [[ -n "${__A_FORTIFY}" ]]; then
        __A_T_CFLAGS="${__A_T_CFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=${__A_FORTIFY}"
        __A_ADDED="${__A_ADDED} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=${__A_FORTIFY}"
    else
        __A_SKIPPED="${__A_SKIPPED} -D_FORTIFY_SOURCE"
    fi

    __A_LIST="-fstack-protector-strong"
    __A_LIST="${__A_LIST} -fstack-clash-protection"
    __A_LIST="${__A_LIST} -ftrivial-auto-var-init=zero"
    __A_LIST="${__A_LIST} -Wformat@-Wformat-security"
    if [[ "${__A_T_PLATFORM}" == "android" && "${__A_T_ABI}" == "arm64-v8a" ]]; then
        __A_LIST="${__A_LIST} -mbranch-protection=standard"
    fi
    if (( __A_SECURITY )); then
        # out-of-bounds array access traps instead of corrupting memory;
        # trap mode needs no sanitizer runtime in the final app
        __A_LIST="${__A_LIST} -fsanitize=bounds@-fsanitize-trap=bounds"
    fi

    for __A_GROUP in ${__A_LIST}; do
        __A_FLAGS="${__A_GROUP//@/ }"
        # shellcheck disable=SC2086
        if fFlagSupported ${__A_FLAGS}; then
            __A_T_CFLAGS="${__A_T_CFLAGS} ${__A_FLAGS}"
            __A_ADDED="${__A_ADDED} ${__A_FLAGS}"
        else
            __A_SKIPPED="${__A_SKIPPED} ${__A_FLAGS}"
        fi
    done

    if [[ "${__A_T_PLATFORM}" == "android" ]]; then
        __A_T_LDFLAGS="${__A_T_LDFLAGS} -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack"
        __A_ADDED="${__A_ADDED} -Wl,-z,relro,-z,now,-z,noexecstack"
    fi

    fLog "[${__A_T_NAME}] hardening flags:${__A_ADDED}"
    if [[ -n "${__A_SKIPPED}" ]]; then
        fWarn "[${__A_T_NAME}] not supported by this compiler, skipped:${__A_SKIPPED}"
    fi
}

# ---------------------------------------------------------------------------
# Toolchains
# ---------------------------------------------------------------------------

# @description Fill __A_T_* for an Apple arm64 target (no arch subfolder).
# @arg $1 string Platform: ios | iossim | macos
# @exitcode 0 Success
# @exitcode 1 Unknown platform or SDK missing
fSetupAppleTarget() {
    local __A_PLATFORM="$1"
    local __A_SDK_NAME
    local __A_MIN_FLAG
    local __A_SUBDIR="${__A_PLATFORM}"

    case "${__A_PLATFORM}" in
        ios)
            __A_SDK_NAME="iphoneos"
            __A_T_MIN_VERSION="${__A_IOS_MIN}"
            __A_MIN_FLAG="-miphoneos-version-min=${__A_IOS_MIN}"
            ;;
        iossim)
            # iOS Simulator, arm64 only (Apple Silicon Macs)
            __A_SDK_NAME="iphonesimulator"
            __A_T_MIN_VERSION="${__A_IOS_MIN}"
            __A_MIN_FLAG="-mios-simulator-version-min=${__A_IOS_MIN}"
            __A_SUBDIR="ios-simulator"
            ;;
        macos)
            __A_SDK_NAME="macosx"
            __A_T_MIN_VERSION="${__A_MACOS_MIN}"
            __A_MIN_FLAG="-mmacosx-version-min=${__A_MACOS_MIN}"
            ;;
        *)
            fDie "unknown Apple platform: ${__A_PLATFORM}"
            ;;
    esac

    __A_T_SDK_PATH="$(xcrun --sdk "${__A_SDK_NAME}" --show-sdk-path)" \
        || fDie "SDK not found: ${__A_SDK_NAME}"

    __A_T_NAME="${__A_SUBDIR}"
    __A_T_PLATFORM="${__A_PLATFORM}"
    __A_T_SUBDIR="${__A_SUBDIR}"
    __A_T_HOST="aarch64-apple-darwin"
    __A_T_CC_BIN="$(xcrun --sdk "${__A_SDK_NAME}" -f clang)"
    # Target flags live in CC itself: some configure checks run the compiler /
    # preprocessor with CPPFLAGS only (no CFLAGS), which would lose the SDK.
    __A_T_CC="${__A_T_CC_BIN} -arch arm64 -isysroot ${__A_T_SDK_PATH} ${__A_MIN_FLAG}"
    __A_T_CFLAGS="-O2 -fPIC"
    __A_T_LDFLAGS=""
    __A_T_AR="$(xcrun --sdk "${__A_SDK_NAME}" -f ar)"
    __A_T_RANLIB="$(xcrun --sdk "${__A_SDK_NAME}" -f ranlib)"
    __A_T_NM="$(xcrun --sdk "${__A_SDK_NAME}" -f nm)"
    __A_T_ABI="arm64"
    __A_T_API=""
    __A_T_PREFIX="${__A_OUT_DIR}/${__A_T_SUBDIR}"
    fApplyHardening
}

# @description Locate the Android NDK (newest under $ANDROID_HOME/ndk).
# @exitcode 0 NDK found, __A_NDK_DIR set
# @exitcode 1 NDK not found
fFindNdk() {
    if [[ -n "${__A_NDK_DIR}" ]]; then
        [[ -d "${__A_NDK_DIR}" ]] || fDie "__A_NDK_DIR does not exist: ${__A_NDK_DIR}"
        return 0
    fi

    [[ -n "${ANDROID_HOME:-}" ]] || fDie "ANDROID_HOME is not set"

    if [[ -d "${ANDROID_HOME}/ndk" ]]; then
        __A_NDK_DIR="$(find "${ANDROID_HOME}/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
    fi
    if [[ -z "${__A_NDK_DIR}" && -d "${ANDROID_HOME}/ndk-bundle" ]]; then
        __A_NDK_DIR="${ANDROID_HOME}/ndk-bundle"
    fi

    [[ -n "${__A_NDK_DIR}" ]] || fDie "no NDK found in ${ANDROID_HOME}/ndk"
    fLog "using NDK: ${__A_NDK_DIR}"
}

# @description Print the NDK prebuilt toolchain directory for this host.
# @stdout Toolchain directory
# @exitcode 0 Success
# @exitcode 1 Unsupported host or toolchain missing
fNdkToolchainDir() {
    local __A_TAG
    local __A_DIR

    case "${__A_HOST_OS}" in
        Darwin) __A_TAG="darwin-x86_64" ;;
        Linux)  __A_TAG="linux-x86_64" ;;
        *)      fDie "unsupported host for Android NDK: ${__A_HOST_OS}" ;;
    esac

    __A_DIR="${__A_NDK_DIR}/toolchains/llvm/prebuilt/${__A_TAG}"
    [[ -d "${__A_DIR}" ]] || fDie "NDK toolchain not found: ${__A_DIR}"
    printf '%s\n' "${__A_DIR}"
}

# @description Fill __A_T_* for an Android ABI.
# @arg $1 string ABI: arm64-v8a | armeabi-v7a
# @exitcode 0 Success
# @exitcode 1 Unknown ABI or compiler missing
fSetupAndroidTarget() {
    local __A_ABI="$1"
    local __A_TC
    local __A_CLANG_TRIPLE
    local __A_EXTRA_CFLAGS=""

    __A_TC="$(fNdkToolchainDir)"

    case "${__A_ABI}" in
        arm64-v8a)
            __A_T_HOST="aarch64-linux-android"
            __A_CLANG_TRIPLE="aarch64-linux-android"
            ;;
        armeabi-v7a)
            __A_T_HOST="arm-linux-androideabi"
            __A_CLANG_TRIPLE="armv7a-linux-androideabi"
            __A_EXTRA_CFLAGS=" -mthumb"
            ;;
        *)
            fDie "unknown Android ABI: ${__A_ABI}"
            ;;
    esac

    __A_T_NAME="android-${__A_ABI}"
    __A_T_PLATFORM="android"
    __A_T_SUBDIR="android/${__A_ABI}"
    __A_T_CC_BIN="${__A_TC}/bin/${__A_CLANG_TRIPLE}${__A_ANDROID_API}-clang"
    __A_T_CC="${__A_T_CC_BIN}"
    __A_T_CFLAGS="-O2 -fPIC -DANDROID${__A_EXTRA_CFLAGS}"
    __A_T_LDFLAGS=""
    __A_T_AR="${__A_TC}/bin/llvm-ar"
    __A_T_RANLIB="${__A_TC}/bin/llvm-ranlib"
    __A_T_NM="${__A_TC}/bin/llvm-nm"
    __A_T_SDK_PATH=""
    __A_T_MIN_VERSION=""
    __A_T_ABI="${__A_ABI}"
    __A_T_API="${__A_ANDROID_API}"
    __A_T_PREFIX="${__A_OUT_DIR}/${__A_T_SUBDIR}"

    [[ -x "${__A_T_CC_BIN}" ]] \
        || fDie "compiler not found: ${__A_T_CC_BIN} (API ${__A_ANDROID_API} supported by this NDK?)"
    fApplyHardening
}

# @description Remove work and output directories.
# @exitcode 0 Always
fClean() {
    fLog "removing ${__A_WORK_DIR} and ${__A_OUT_DIR}"
    rm -rf "${__A_WORK_DIR}" "${__A_OUT_DIR}"
}

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

# @description Fail if an exclusive feature (ISAM / JSON) is already set.
# @arg $1 string Current value of the feature (empty if unset)
# @arg $2 string Option group label for errors (e.g. "--bdb/--lmdb")
# @exitcode 0 Not set yet
# @exitcode 1 Already set
fCheckExclusive() {
    [[ -z "$1" ]] || fDie "only one of $2 may be given"
}

# @description Make a dependency folder absolute; it must exist.
# @arg $1 string Option name (for errors)
# @arg $2 string Directory
# @stdout Absolute path
# @exitcode 0 Exists
# @exitcode 1 Missing
fAbsDepDir() {
    [[ -d "$2" ]] || fDie "--$1: folder not found: $2"
    (cd "$2" && pwd)
}

# @description Check a dependency folder has include/ and lib/<library> for
#              every platform that will be built, before anything is compiled.
# @arg $1 string Dependency name
# @arg $2 string Dependency root folder
# @arg $3 string Library file expected in lib/ (e.g. libgmp.a)
# @exitcode 0 All present
# @exitcode 1 Something missing
fCheckDepForPlatforms() {
    local __A_NAME="$1"
    local __A_ROOT="$2"
    local __A_LIB="$3"
    local __A_SUB
    local __A_SUBS=""

    if (( __A_DO_IOS )); then __A_SUBS="${__A_SUBS} ios"; fi
    if (( __A_DO_IOSSIM )); then __A_SUBS="${__A_SUBS} ios-simulator"; fi
    if (( __A_DO_MACOS )); then __A_SUBS="${__A_SUBS} macos"; fi
    if (( __A_DO_ANDROID )); then __A_SUBS="${__A_SUBS} android/arm64-v8a android/armeabi-v7a"; fi

    for __A_SUB in ${__A_SUBS}; do
        [[ -d "${__A_ROOT}/${__A_SUB}/include" ]] \
            || fDie "--${__A_NAME}: missing ${__A_ROOT}/${__A_SUB}/include"
        [[ -f "${__A_ROOT}/${__A_SUB}/lib/${__A_LIB}" ]] \
            || fDie "--${__A_NAME}: missing ${__A_ROOT}/${__A_SUB}/lib/${__A_LIB}"
    done
}

# @description Validate dependency parameters: GMP is required, every given
#              folder must exist and cover all selected platforms.
# @exitcode 0 Valid
# @exitcode 1 Invalid
fValidateDeps() {
    [[ -n "${__A_GMP_DIR}" ]] || fDie "--gmp=DIR is required (build it with build-gmp.sh)"

    __A_GMP_DIR="$(fAbsDepDir gmp "${__A_GMP_DIR}")"
    fCheckDepForPlatforms gmp "${__A_GMP_DIR}" libgmp.a

    case "${__A_ISAM}" in
        bdb)
            __A_ISAM_DIR="$(fAbsDepDir bdb "${__A_ISAM_DIR}")"
            fCheckDepForPlatforms bdb "${__A_ISAM_DIR}" libdb.a
            ;;
        lmdb)
            __A_ISAM_DIR="$(fAbsDepDir lmdb "${__A_ISAM_DIR}")"
            fCheckDepForPlatforms lmdb "${__A_ISAM_DIR}" liblmdb.a
            ;;
    esac
    if [[ -n "${__A_XML}" ]]; then
        __A_XML_DIR="$(fAbsDepDir libxml2 "${__A_XML_DIR}")"
        fCheckDepForPlatforms libxml2 "${__A_XML_DIR}" libxml2.a
    fi
    case "${__A_JSON}" in
        cjson)
            __A_JSON_DIR="$(fAbsDepDir cjson "${__A_JSON_DIR}")"
            fCheckDepForPlatforms cjson "${__A_JSON_DIR}" libcjson.a
            ;;
        json-c)
            __A_JSON_DIR="$(fAbsDepDir json-c "${__A_JSON_DIR}")"
            fCheckDepForPlatforms json-c "${__A_JSON_DIR}" libjson-c.a
            ;;
    esac
}

# @description Check that a dependency prefix for the current target exists.
# @arg $1 string Dependency name
# @arg $2 string Prefix directory
# @exitcode 0 Present
# @exitcode 1 Missing
fCheckDepPrefix() {
    [[ -d "$2/include" && -d "$2/lib" ]] \
        || fDie "$1 for ${__A_T_NAME} not found (expected $2/include and $2/lib)"
}

# @description Make sure this GnuCOBOL's configure knows a --with-<name> option.
# @arg $1 string GnuCOBOL source directory
# @arg $2 string Option name (db, lmdb, xml2, json)
# @exitcode 0 Supported
# @exitcode 1 Not supported
fCheckConfigureOption() {
    local __A_HELP
    __A_HELP="$(cd "$1" && ./configure --help)"
    grep -qE -- "--with(out)?-$2([^a-z0-9-]|$)" <<< "${__A_HELP}" \
        || fDie "GnuCOBOL ${__A_DEP_VERSION} configure has no --with-$2 option"
}

# ---------------------------------------------------------------------------
# GnuCOBOL build steps
# ---------------------------------------------------------------------------

# @description Replace system() calls in libcob with a stub returning -1, so
#              CALL "SYSTEM" cannot run shell commands. Needed on iOS device and
#              simulator (system() is unavailable) and everywhere with --security. Called
#              after configure, so configure runs with unchanged flags.
# @arg $1 string GnuCOBOL source directory
# @exitcode 0 Success
fPatchNoSystem() {
    local __A_SRC="$1"
    local __A_FILE
    local __A_TMP

    while IFS= read -r __A_FILE; do
        __A_TMP="${__A_FILE}.ios"
        {
            printf '/* added by build-gnucobol.sh: system() disabled (iOS / --security) */\n'
            printf 'static int cob_ios_no_system (const char *cmd) { (void) cmd; return -1; }\n'
            perl -pe 's/(?<![A-Za-z0-9_])system(\s*)\(/cob_ios_no_system$1(/g' "${__A_FILE}"
        } > "${__A_TMP}"
        mv "${__A_TMP}" "${__A_FILE}"
    done < <(grep -lE '(^|[^A-Za-z0-9_])system[[:space:]]*\(' "${__A_SRC}"/libcob/*.c || true)
}

# @description Configure GnuCOBOL with the selected features and build/install
#              only the runtime (libcob) as a static library.
# @arg $1 string GnuCOBOL source directory
# @arg $2 string Log file
# @exitcode 0 Success
fBuildLibcob() {
    local __A_SRC="$1"
    local __A_LOGFILE="$2"
    local __A_GMP_P="${__A_GMP_DIR}/${__A_T_SUBDIR}"
    local __A_CPPFLAGS="-I${__A_GMP_P}/include"
    local __A_LDFLAGS="-L${__A_GMP_P}/lib"
    local __A_P
    local __A_XML_LIBS
    local -a __A_CONF_ARGS

    fCheckDepPrefix gmp "${__A_GMP_P}"

    __A_CONF_ARGS=(
        --host="${__A_T_HOST}"
        --prefix="${__A_T_PREFIX}"
        --enable-static
        --disable-shared
        --with-pic
        --disable-nls
        --disable-rpath
        --with-curses=no
        CC="${__A_T_CC}"
        CFLAGS="${__A_T_CFLAGS}"
        AR="${__A_T_AR}"
        RANLIB="${__A_T_RANLIB}"
        NM="${__A_T_NM}"
        PKG_CONFIG_LIBDIR="/nonexistent"
        GMP_CFLAGS="-I${__A_GMP_P}/include"
        GMP_LIBS="-L${__A_GMP_P}/lib -lgmp"
    )

    # --- ISAM
    case "${__A_ISAM}" in
        bdb)
            __A_P="${__A_ISAM_DIR}/${__A_T_SUBDIR}"
            fCheckDepPrefix bdb "${__A_P}"
            fCheckConfigureOption "${__A_SRC}" db
            __A_CONF_ARGS+=(
                --with-db
                BDB_CFLAGS="-I${__A_P}/include"
                BDB_LIBS="-L${__A_P}/lib -ldb"
            )
            __A_CPPFLAGS="${__A_CPPFLAGS} -I${__A_P}/include"
            __A_LDFLAGS="${__A_LDFLAGS} -L${__A_P}/lib"
            ;;
        lmdb)
            __A_P="${__A_ISAM_DIR}/${__A_T_SUBDIR}"
            fCheckDepPrefix lmdb "${__A_P}"
            fCheckConfigureOption "${__A_SRC}" lmdb
            __A_CONF_ARGS+=( --without-db --with-lmdb )
            __A_CPPFLAGS="${__A_CPPFLAGS} -I${__A_P}/include"
            __A_LDFLAGS="${__A_LDFLAGS} -L${__A_P}/lib"
            ;;
        *)
            __A_CONF_ARGS+=( --without-db )
            ;;
    esac

    # --- XML
    case "${__A_XML}" in
        libxml2)
            __A_P="${__A_XML_DIR}/${__A_T_SUBDIR}"
            fCheckDepPrefix libxml2 "${__A_P}"
            fCheckConfigureOption "${__A_SRC}" xml2
            __A_XML_LIBS="-L${__A_P}/lib -lxml2 -lm"
            if [[ "${__A_T_PLATFORM}" != "android" ]]; then
                __A_XML_LIBS="${__A_XML_LIBS} -liconv"
            fi
            __A_CONF_ARGS+=(
                --with-xml2
                XML2_CFLAGS="-I${__A_P}/include/libxml2"
                XML2_LIBS="${__A_XML_LIBS}"
            )
            ;;
        *)
            __A_CONF_ARGS+=( --without-xml2 )
            ;;
    esac

    # --- JSON
    case "${__A_JSON}" in
        cjson)
            __A_P="${__A_JSON_DIR}/${__A_T_SUBDIR}"
            fCheckDepPrefix cjson "${__A_P}"
            fCheckConfigureOption "${__A_SRC}" json
            __A_CONF_ARGS+=(
                --with-json=cjson
                CJSON_CFLAGS="-I${__A_P}/include -I${__A_P}/include/cjson"
                CJSON_LIBS="-L${__A_P}/lib -lcjson"
            )
            __A_CPPFLAGS="${__A_CPPFLAGS} -I${__A_P}/include"
            __A_LDFLAGS="${__A_LDFLAGS} -L${__A_P}/lib"
            ;;
        json-c)
            __A_P="${__A_JSON_DIR}/${__A_T_SUBDIR}"
            fCheckDepPrefix json-c "${__A_P}"
            fCheckConfigureOption "${__A_SRC}" json
            __A_CONF_ARGS+=(
                --with-json=json-c
                JSON_C_CFLAGS="-I${__A_P}/include -I${__A_P}/include/json-c"
                JSON_C_LIBS="-L${__A_P}/lib -ljson-c"
            )
            __A_CPPFLAGS="${__A_CPPFLAGS} -I${__A_P}/include"
            __A_LDFLAGS="${__A_LDFLAGS} -L${__A_P}/lib"
            ;;
        *)
            __A_CONF_ARGS+=( --without-json )
            ;;
    esac

    __A_CONF_ARGS+=(
        CPPFLAGS="${__A_CPPFLAGS}"
        LDFLAGS="${__A_T_LDFLAGS} ${__A_LDFLAGS}"
    )

    fLog "[${__A_T_NAME}] configuring GnuCOBOL ${__A_DEP_VERSION} (isam=${__A_ISAM:-none} xml=${__A_XML:-none} json=${__A_JSON:-none})"
    fRun "${__A_SRC}" "${__A_LOGFILE}" ./configure "${__A_CONF_ARGS[@]}"

    if [[ "${__A_T_PLATFORM}" == "ios" || "${__A_T_PLATFORM}" == "iossim" ]] || (( __A_SECURITY )); then
        fPatchNoSystem "${__A_SRC}"
    fi

    # Only the runtime library is needed on device; cobc stays on the host.
    fLog "[${__A_T_NAME}] building libcob"
    fRun "${__A_SRC}" "${__A_LOGFILE}" make -C libcob -j"${__A_JOBS}"
    fRun "${__A_SRC}" "${__A_LOGFILE}" make -C libcob install

    if [[ -f "${__A_SRC}/libcob.h" ]]; then
        install -m 0644 "${__A_SRC}/libcob.h" "${__A_T_PREFIX}/include/libcob.h"
    fi
}

# @description Full GnuCOBOL build for the current target.
# @exitcode 0 Success
fBuildTarget() {
    local __A_SRC_ROOT="${__A_BUILD_DIR}/${__A_T_NAME}"
    local __A_LOGFILE="${__A_LOG_DIR}/${__A_T_NAME}.log"

    rm -rf "${__A_SRC_ROOT}" "${__A_T_PREFIX}"
    mkdir -p "${__A_SRC_ROOT}" "${__A_T_PREFIX}" "${__A_LOG_DIR}"
    : > "${__A_LOGFILE}"

    fLog "[${__A_T_NAME}] extracting GnuCOBOL"
    tar -xf "${__A_DOWNLOAD_DIR}/${__A_TARBALL}" -C "${__A_SRC_ROOT}"

    fBuildLibcob "${__A_SRC_ROOT}/${__A_SRC_DIRNAME}" "${__A_LOGFILE}"

    # Keep only the static library and headers
    rm -rf "${__A_T_PREFIX}/share" "${__A_T_PREFIX}/bin" "${__A_T_PREFIX}/lib/pkgconfig"
    rm -f "${__A_T_PREFIX}"/lib/*.la

    fLog "[${__A_T_NAME}] done -> ${__A_T_PREFIX}"
}

# @description Build an Apple platform.
# @arg $1 string Platform: ios | iossim | macos
# @exitcode 0 Success
fBuildApple() {
    fCheckTools xcrun
    fSetupAppleTarget "$1"
    fBuildTarget
}

# @description Build all Android ABIs.
# @exitcode 0 Success
fBuildAndroid() {
    local __A_ABI
    fFindNdk
    for __A_ABI in arm64-v8a armeabi-v7a; do
        fSetupAndroidTarget "${__A_ABI}"
        fBuildTarget
    done
}

# @description Print which libraries to link, in order, per target.
# @stdout Link summary
# @exitcode 0 Always
fPrintSummary() {
    local __A_LIBS="libcob.a"
    local __A_SYS=""

    case "${__A_ISAM}" in
        bdb)  __A_LIBS="${__A_LIBS}  libdb.a" ;;
        lmdb) __A_LIBS="${__A_LIBS}  liblmdb.a" ;;
    esac
    if [[ -n "${__A_XML}" ]]; then
        __A_LIBS="${__A_LIBS}  libxml2.a"
        __A_SYS=" (+ -liconv on iOS/macOS)"
    fi
    case "${__A_JSON}" in
        cjson)  __A_LIBS="${__A_LIBS}  libcjson.a" ;;
        json-c) __A_LIBS="${__A_LIBS}  libjson-c.a" ;;
    esac
    __A_LIBS="${__A_LIBS}  libgmp.a"

    fLog "link in this order: ${__A_LIBS}"
    fLog "system libs: Android -lm -ldl${__A_SYS}"
    fLog "libcob: ${__A_OUT_DIR}"
    fLog "gmp:    ${__A_GMP_DIR}"
    if [[ -n "${__A_ISAM}" ]]; then fLog "${__A_ISAM}: ${__A_ISAM_DIR}"; fi
    if [[ -n "${__A_XML}" ]]; then fLog "${__A_XML}: ${__A_XML_DIR}"; fi
    if [[ -n "${__A_JSON}" ]]; then fLog "${__A_JSON}: ${__A_JSON_DIR}"; fi
    find "${__A_OUT_DIR}" -name '*.a' -print | sort
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

# @description Print usage.
# @stdout Usage text
# @exitcode 0 Always
fUsage() {
    printf 'Usage: %s [ios] [iossim] [macos] [android] [clean] --gmp=DIR [options]\n' "$(basename "$0")"
    printf '  no platform given = build all platforms (ios, iossim, macos, android)\n'
    printf '  iossim = iOS Simulator arm64 (output folder ios-simulator)\n'
    printf '  --gmp=DIR       GMP (required)\n'
    printf '  --bdb=DIR       Berkeley DB -> indexed files (or --lmdb)\n'
    printf '  --lmdb=DIR      LMDB        -> indexed files (or --bdb)\n'
    printf '  --libxml2=DIR   libxml2     -> XML support\n'
    printf '  --cjson=DIR     cJSON       -> JSON support (or --json-c)\n'
    printf '  --json-c=DIR    json-c      -> JSON support (or --cjson)\n'
    printf '  --api=N         Android API level (default 30)\n'
    printf '  --work=DIR      build folder  (default build-gnucobol)\n'
    printf '  --out=DIR       output folder (default dist-gnucobol)\n'
    printf '  --hardening     compiler/linker hardening flags (FORTIFY, stack protector, ...)\n'
    printf '  --security      --hardening + bounds traps, HTTPS-only, pinned hash required,\n'
    printf '                  CALL "SYSTEM" disabled on all platforms\n'
    printf '  --sha256=HEX    expected SHA-256 of the GnuCOBOL tarball (default: pinned)\n'
    printf '  dependency DIR layout: DIR/<ios|ios-simulator|macos|android/<abi>>/{include,lib}\n'
}

# @description Parse arguments, validate dependencies, build libcob.
# @arg $@ string Platforms and options
# @exitcode 0 Success
# @exitcode 1 Failure
fMain() {
    local __A_ARG
    local __A_DO_CLEAN=0

    for __A_ARG in "$@"; do
        case "${__A_ARG}" in
            ios)          __A_DO_IOS=1 ;;
            iossim)       __A_DO_IOSSIM=1 ;;
            macos)        __A_DO_MACOS=1 ;;
            android)      __A_DO_ANDROID=1 ;;
            clean)        __A_DO_CLEAN=1 ;;
            --api=*)      fSetAndroidApi "${__A_ARG#--api=}" ;;
            --work=*)     __A_WORK_DIR="$(fExpandPath "${__A_ARG#--work=}")" ;;
            --out=*)      __A_OUT_DIR="$(fExpandPath "${__A_ARG#--out=}")" ;;
            --gmp=*)      __A_GMP_DIR="$(fExpandPath "${__A_ARG#--gmp=}")" ;;
            --sha256=*)   __A_DEP_SHA256="${__A_ARG#--sha256=}" ;;
            --hardening)  __A_HARDENING=1 ;;
            --security)   __A_SECURITY=1 ;;
            --bdb=*)
                fCheckExclusive "${__A_ISAM}" "--bdb/--lmdb"
                __A_ISAM="bdb"
                __A_ISAM_DIR="$(fExpandPath "${__A_ARG#--bdb=}")"
                ;;
            --lmdb=*)
                fCheckExclusive "${__A_ISAM}" "--bdb/--lmdb"
                __A_ISAM="lmdb"
                __A_ISAM_DIR="$(fExpandPath "${__A_ARG#--lmdb=}")"
                ;;
            --libxml2=*)
                __A_XML="libxml2"
                __A_XML_DIR="$(fExpandPath "${__A_ARG#--libxml2=}")"
                ;;
            --cjson=*)
                fCheckExclusive "${__A_JSON}" "--cjson/--json-c"
                __A_JSON="cjson"
                __A_JSON_DIR="$(fExpandPath "${__A_ARG#--cjson=}")"
                ;;
            --json-c=*)
                fCheckExclusive "${__A_JSON}" "--cjson/--json-c"
                __A_JSON="json-c"
                __A_JSON_DIR="$(fExpandPath "${__A_ARG#--json-c=}")"
                ;;
            -h|--help)    fUsage; return 0 ;;
            *)            fUsage; fDie "unknown argument: ${__A_ARG}" ;;
        esac
    done

    if [[ -n "${__A_WORK_DIR}" ]]; then
        mkdir -p "${__A_WORK_DIR}"
        __A_WORK_DIR="$(cd "${__A_WORK_DIR}" && pwd)"
    fi
    if [[ -n "${__A_OUT_DIR}" ]]; then
        mkdir -p "${__A_OUT_DIR}"
        __A_OUT_DIR="$(cd "${__A_OUT_DIR}" && pwd)"
    fi
    fInitDirs
    if (( __A_DO_CLEAN )); then
        fClean
        return 0
    fi

    fResolvePlatforms
    fResolveSecurity
    fValidateDeps

    fCheckTools curl tar make perl awk
    fDetectJobs
    fLog "Android API: ${__A_ANDROID_API}"
    fLog "features: isam=${__A_ISAM:-none} xml=${__A_XML:-none} json=${__A_JSON:-none}"

    fDownload "${__A_DEP_URL}" "${__A_DOWNLOAD_DIR}/${__A_TARBALL}" "$(fExpectedSha)"

    if (( __A_DO_IOS )); then fBuildApple ios; fi
    if (( __A_DO_IOSSIM )); then fBuildApple iossim; fi
    if (( __A_DO_MACOS )); then fBuildApple macos; fi
    if (( __A_DO_ANDROID )); then fBuildAndroid; fi

    fPrintSummary
}

trap 'fOnError ${LINENO}' ERR
fMain "$@"
