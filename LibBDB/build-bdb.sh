#!/usr/bin/env bash
#
# build-bdb.sh
#
# Builds Berkeley DB 5.3 (ISAM backend for GnuCOBOL: --bdb=DIR)
#
# License note: 5.3.x is under the Sleepycat license; 6.x+ is AGPL. as a STATIC library.
#
# Platforms / architectures:
#   iOS arm64 (device), iOS Simulator arm64, macOS arm64,
#   Android arm64-v8a + armeabi-v7a
#
# Output (static libraries + headers only):
#   dist-bdb/ios/{lib,include}
#   dist-bdb/ios-simulator/{lib,include}
#   dist-bdb/macos/{lib,include}
#   dist-bdb/android/arm64-v8a/{lib,include}
#   dist-bdb/android/armeabi-v7a/{lib,include}
#
# Usage:
#   ./build-bdb.sh [ios] [iossim] [macos] [android] [clean] [--api=N] [--out=DIR] [--work=DIR]
#                    [--hardening] [--security] [--sha256=HEX]
#     no platform given = all platforms (Apple ones skipped on non-macOS hosts)
#     iossim              iOS Simulator arm64 (output folder ios-simulator)
#     --api=N             Android API level, default 30
#     --hardening         add compiler/linker hardening flags (each one is
#                         test-compiled first; unsupported ones are skipped):
#                         -D_FORTIFY_SOURCE=3 (else 2) -fstack-protector-strong
#                         -fstack-clash-protection -ftrivial-auto-var-init=zero
#                         -Wformat -Wformat-security
#                         Android: -Wl,-z,relro,-z,now,-z,noexecstack
#                         Android arm64: -mbranch-protection=standard
#     Downloads are always SHA-256 verified, cached ones on every run:
#       pinned hash for the default version, or --sha256=HEX, otherwise the
#       hash recorded on first download in checksums.sha256 (next to the scripts)
#     --security          --hardening plus: -fsanitize=bounds (trap mode),
#                         HTTPS-only TLS>=1.2 downloads, refuses files without
#                         a pinned/--sha256 hash, risky features disabled
#                         (BDB: config.sub/guess taken only from local automake)
#
# Requirements: ANDROID_HOME with an NDK in $ANDROID_HOME/ndk/<version>,
#               Xcode (for ios/macos), curl, tar, make, perl
#

set -euo pipefail

# ---------------------------------------------------------------------------
# bdb configuration (versions overridable from the environment)
# ---------------------------------------------------------------------------
__A_DEP_NAME="bdb"
__A_DEP_VERSION="${__A_BDB_VERSION:-5.3.28}"
__A_DEP_SHA256="${__A_BDB_SHA256:-}"
# SHA-256 pinned for the default version (source: Homebrew berkeley-db@5.rb)
__A_PIN_VERSION="5.3.28"
__A_PIN_SHA256="e0a992d740709892e81f9d93f06daf305cf73fb81b545afe72478043172c3628"
__A_TARBALL="db-${__A_DEP_VERSION}.tar.gz"
__A_DEP_URL="https://download.oracle.com/berkeley-db/${__A_TARBALL}"
__A_SRC_DIRNAME="db-${__A_DEP_VERSION}"
__A_EXTRA_TOOLS=""
# BDB 5.3 ships a 2010 config.sub that does not know aarch64 / android.
# A current copy is fetched from the first source that works.
__A_CONFIG_URLS="https://raw.githubusercontent.com/gcc-mirror/gcc/master https://git.savannah.gnu.org/cgit/config.git/plain"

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
# Berkeley DB specific
# ---------------------------------------------------------------------------

# @description Get a current config.sub / config.guess: try each mirror in
#              __A_CONFIG_URLS (short timeouts), then automake's local copy.
# @arg $1 string File name: config.sub | config.guess
# @exitcode 0 File present in the download folder
# @exitcode 1 No source worked
fFetchConfigFile() {
    local __A_NAME="$1"
    local __A_DEST="${__A_DOWNLOAD_DIR}/${__A_NAME}"
    local __A_BASE
    local __A_AM_DIR

    if (( __A_SECURITY )); then
        # files from a moving branch cannot be pinned by SHA-256:
        # use the trusted local automake copy only
        rm -f "${__A_DEST}"
    fi
    [[ -s "${__A_DEST}" ]] && return 0
    mkdir -p "${__A_DOWNLOAD_DIR}"

    for __A_BASE in ${__A_CONFIG_URLS}; do
        if (( __A_SECURITY )); then
            break
        fi
        fLog "downloading ${__A_BASE}/${__A_NAME}"
        if curl -fsSL --connect-timeout 15 --max-time 60 --retry 1 \
                -o "${__A_DEST}.part" "${__A_BASE}/${__A_NAME}" \
            && grep -q 'timestamp=' "${__A_DEST}.part"; then
            mv "${__A_DEST}.part" "${__A_DEST}"
            return 0
        fi
        rm -f "${__A_DEST}.part"
        fWarn "could not get ${__A_NAME} from ${__A_BASE}"
    done

    if command -v automake >/dev/null 2>&1; then
        __A_AM_DIR="$(automake --print-libdir 2>/dev/null || true)"
        if [[ -n "${__A_AM_DIR}" && -s "${__A_AM_DIR}/${__A_NAME}" ]]; then
            fLog "using local ${__A_AM_DIR}/${__A_NAME}"
            cp "${__A_AM_DIR}/${__A_NAME}" "${__A_DEST}"
            return 0
        fi
    fi

    fDie "no source for ${__A_NAME}: download it manually to ${__A_DEST}"
}

# @description Verify config.sub / config.guess against the hash recorded on
#              first use (they come from a moving branch, so no fixed pin).
#              Skipped in --security, where the local automake copy is used.
# @arg $1 string File name: config.sub | config.guess
# @exitcode 0 Verified or recorded
# @exitcode 1 Mismatch (file deleted)
fCheckConfigFile() {
    local __A_NAME="$1"
    local __A_DEST="${__A_DOWNLOAD_DIR}/${__A_NAME}"
    local __A_LABEL="bdb-${__A_NAME}"
    local __A_EXPECTED
    local __A_ACTUAL

    (( __A_SECURITY )) && return 0
    __A_ACTUAL="$(fSha256 "${__A_DEST}")"
    __A_EXPECTED="$(fPinLookup "${__A_LABEL}")"
    if [[ -z "${__A_EXPECTED}" ]]; then
        fPinRecord "${__A_LABEL}" "${__A_ACTUAL}"
        fWarn "${__A_NAME}: first use, recorded ${__A_ACTUAL} in ${__A_PIN_FILE}"
    elif [[ "${__A_ACTUAL}" != "${__A_EXPECTED}" ]]; then
        rm -f "${__A_DEST}"
        fDie "${__A_NAME} changed since first use (expected ${__A_EXPECTED}, got ${__A_ACTUAL}); deleted - re-run to fetch it again, and remove the ${__A_LABEL} line from ${__A_PIN_FILE} if the change is expected"
    else
        fLog "SHA-256 verified: ${__A_NAME} (recorded in ${__A_PIN_FILE})"
    fi
}

# @description Download Berkeley DB sources and current config.sub/config.guess.
# @exitcode 0 Success
fFetchSources() {
    fDownload "${__A_DEP_URL}" "${__A_DOWNLOAD_DIR}/${__A_TARBALL}" "$(fExpectedSha)"
    fFetchConfigFile config.sub
    fCheckConfigFile config.sub
    fFetchConfigFile config.guess
    fCheckConfigFile config.guess
}

# @description Configure, build and install Berkeley DB (static C library only).
# @arg $1 string Source directory
# @arg $2 string Log file
# @exitcode 0 Success
fBuildDep() {
    local __A_SRC="$1"
    local __A_LOGFILE="$2"
    local __A_MAJMIN="${__A_DEP_VERSION%.*}"
    # Old configure tests trip over errors that modern clang enables by default
    local __A_CFLAGS="${__A_T_CFLAGS} -Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=int-conversion -Wno-error=incompatible-pointer-types -Wno-error=incompatible-function-pointer-types"

    install -m 0755 "${__A_DOWNLOAD_DIR}/config.sub" "${__A_SRC}/dist/config.sub"
    install -m 0755 "${__A_DOWNLOAD_DIR}/config.guess" "${__A_SRC}/dist/config.guess"

    # BDB's own __atomic_compare_exchange clashes with the clang builtin
    perl -pi -e 's/__atomic_compare_exchange\b/__atomic_compare_exchange_db/g' \
        "${__A_SRC}/src/dbinc/atomic.h"

    fRun "${__A_SRC}/build_unix" "${__A_LOGFILE}" ../dist/configure \
        --host="${__A_T_HOST}" \
        --prefix="${__A_T_PREFIX}" \
        --enable-static \
        --disable-shared \
        --with-pic \
        --disable-cxx \
        --disable-java \
        --disable-tcl \
        --disable-sql \
        --disable-replication \
        --with-mutex=POSIX/pthreads \
        CC="${__A_T_CC}" \
        CFLAGS="${__A_CFLAGS}" \
        LDFLAGS="${__A_T_LDFLAGS}" \
        AR="${__A_T_AR}" \
        RANLIB="${__A_T_RANLIB}"
    fRun "${__A_SRC}/build_unix" "${__A_LOGFILE}" make -j"${__A_JOBS}"
    fRun "${__A_SRC}/build_unix" "${__A_LOGFILE}" make install_include install_lib

    # Make sure a plain libdb.a exists (as a real file, not a symlink)
    if [[ -f "${__A_T_PREFIX}/lib/libdb-${__A_MAJMIN}.a" ]]; then
        rm -f "${__A_T_PREFIX}/lib/libdb.a"
        cp "${__A_T_PREFIX}/lib/libdb-${__A_MAJMIN}.a" "${__A_T_PREFIX}/lib/libdb.a"
        rm -f "${__A_T_PREFIX}/lib/libdb-${__A_MAJMIN}.a"
    fi
    [[ -f "${__A_T_PREFIX}/lib/libdb.a" ]] || fDie "libdb.a was not produced"
}

# ---------------------------------------------------------------------------
# Build driver
# ---------------------------------------------------------------------------

# @description Full build for the current target: extract sources, build, tidy.
# @exitcode 0 Success
fBuildTarget() {
    local __A_SRC_ROOT="${__A_BUILD_DIR}/${__A_T_NAME}"
    local __A_LOGFILE="${__A_LOG_DIR}/${__A_T_NAME}.log"

    rm -rf "${__A_SRC_ROOT}" "${__A_T_PREFIX}"
    mkdir -p "${__A_SRC_ROOT}" "${__A_T_PREFIX}/lib" "${__A_T_PREFIX}/include" "${__A_LOG_DIR}"
    : > "${__A_LOGFILE}"

    fLog "[${__A_T_NAME}] extracting ${__A_DEP_NAME}"
    tar -xf "${__A_DOWNLOAD_DIR}/${__A_TARBALL}" -C "${__A_SRC_ROOT}"

    fLog "[${__A_T_NAME}] building ${__A_DEP_NAME} ${__A_DEP_VERSION}"
    fBuildDep "${__A_SRC_ROOT}/${__A_SRC_DIRNAME}" "${__A_LOGFILE}"

    # Keep only static libraries and headers
    rm -rf "${__A_T_PREFIX}/share" "${__A_T_PREFIX}/bin" "${__A_T_PREFIX}/docs" \
        "${__A_T_PREFIX}/lib/pkgconfig" "${__A_T_PREFIX}/lib/cmake"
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

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

# @description Print usage.
# @stdout Usage text
# @exitcode 0 Always
fUsage() {
    printf 'Usage: %s [ios] [iossim] [macos] [android] [clean] [--api=N] [--out=DIR] [--work=DIR]\n' "$(basename "$0")"
    printf '       [--hardening] [--security] [--sha256=HEX]\n'
    printf '  no platform given = build all platforms (ios, iossim, macos, android)\n'
    printf '  iossim = iOS Simulator arm64 (output folder ios-simulator)\n'
    printf '  --api=N    Android API level (default 30)\n'
    printf '  --out=DIR  output directory (default: dist-%s next to this script)\n' "${__A_DEP_NAME}"
    printf '  --work=DIR work directory   (default: build-%s next to this script)\n' "${__A_DEP_NAME}"
    printf '  --hardening  compiler/linker hardening flags (FORTIFY, stack protector, ...)\n'
    printf '  --security   --hardening + bounds traps, HTTPS-only, pinned hash required,\n'
    printf '               risky features off\n'
    printf '  --sha256=HEX expected SHA-256 of the source tarball (default: pinned\n'
    printf '               for the default version, else recorded on first download)\n'
}

# @description Parse arguments and run the requested builds.
# @arg $@ string Platforms and options
# @exitcode 0 Success
# @exitcode 1 Failure
fMain() {
    local __A_ARG
    local __A_DO_CLEAN=0

    for __A_ARG in "$@"; do
        case "${__A_ARG}" in
            ios)        __A_DO_IOS=1 ;;
            iossim)     __A_DO_IOSSIM=1 ;;
            macos)      __A_DO_MACOS=1 ;;
            android)    __A_DO_ANDROID=1 ;;
            clean)      __A_DO_CLEAN=1 ;;
            --api=*)    fSetAndroidApi "${__A_ARG#--api=}" ;;
            --out=*)    __A_OUT_DIR="$(fExpandPath "${__A_ARG#--out=}")" ;;
            --work=*)   __A_WORK_DIR="$(fExpandPath "${__A_ARG#--work=}")" ;;
            --sha256=*) __A_DEP_SHA256="${__A_ARG#--sha256=}" ;;
            --hardening) __A_HARDENING=1 ;;
            --security) __A_SECURITY=1 ;;
            -h|--help)  fUsage; return 0 ;;
            *)          fUsage; fDie "unknown argument: ${__A_ARG}" ;;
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

    fCheckTools curl tar make perl awk ${__A_EXTRA_TOOLS}
    fDetectJobs
    fFetchSources

    if (( __A_DO_IOS )); then fBuildApple ios; fi
    if (( __A_DO_IOSSIM )); then fBuildApple iossim; fi
    if (( __A_DO_MACOS )); then fBuildApple macos; fi
    if (( __A_DO_ANDROID )); then fBuildAndroid; fi

    fLog "${__A_DEP_NAME} static libraries:"
    find "${__A_OUT_DIR}" -name '*.a' -print | sort
}

trap 'fOnError ${LINENO}' ERR
fMain "$@"
