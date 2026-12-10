#!/usr/bin/env bash
# =============================================================================
# build_libfuzzer.sh — build libFuzzer (LLVM compiler-rt) static libraries for:
#
#     ios-arm64             (arm64-apple-ios,     needs macOS + Xcode)
#     ios-sim-arm64         (arm64-apple-ios-simulator, needs macOS + Xcode)
#     macos-arm64           (arm64-apple-macos,   needs macOS + Xcode)
#     android-arm64-v8a     (aarch64-linux-android,     Android NDK)
#     android-armeabi-v7a   (armv7a-linux-androideabi,  Android NDK)
#
# Security model (fail-closed: any check that fails aborts the build):
#   * The script re-executes itself in an empty environment (env -i) with a fixed
#     PATH, so stray CFLAGS/LDFLAGS/CC/LD_PRELOAD/DYLD_* etc. cannot leak in.
#   * It refuses to run as root.
#   * Sources come only from the official LLVM release tarball, downloaded over
#     HTTPS only (TLS 1.2+, no protocol downgrade, no plain-HTTP redirects).
#   * The tarball must carry a valid OpenPGP signature made by a PINNED LLVM
#     release-manager key fingerprint. Verification happens in a throw-away
#     GnuPG home so your personal keyring/trust settings are never consulted.
#   * The tarball must ALSO match a PINNED SHA-256. If no hash is pinned yet,
#     the script verifies the signature, prints the hash, and stops so that you
#     can review and pin it (it never builds from an unpinned source).
#   * Only compiler-rt/lib/fuzzer and FuzzedDataProvider.h are extracted, after
#     rejecting absolute paths, "..", links and device files in the archive.
#   * Toolchains are resolved to absolute paths (xcrun / pinned NDK layout) and
#     the NDK revision is checked against a minimum.
#   * libFuzzer is compiled with hardening flags (stack protector, FORTIFY,
#     PIC; on arm64 Android also PAC/BTI and stack-clash protection) and
#     archived deterministically; BUILD_INFO.txt records provenance + SHA-256
#     of every produced artifact.
#
# Output layout:
#   <output-dir>/
#     BUILD_INFO.txt
#     android/arm64-v8a/{lib,include}    android/armeabi-v7a/{lib,include}
#     ios/arm64/{lib,include}            ios-simulator/arm64/{lib,include}
#     macos/arm64/{lib,include}
#   lib/libFuzzer.a (with main)  lib/libFuzzerNoMain.a  include/fuzzer/FuzzedDataProvider.h
#
# Usage:
#   ./build_libfuzzer.sh [options] [platform ...]
#
# Options:
#   -o, --output-dir DIR   output directory (default: ./Build)
#   -p, --platform LIST    platform(s) to build; repeatable and/or comma-
#                          separated. Without any platform, ALL are built.
#   -t, --tarball FILE     use an already-downloaded
#                          llvm-project-<ver>.src.tar.xz (FILE.sig must sit
#                          next to it); still fully verified
#   -k, --keys FILE        OpenPGP key file (ASCII-armored) instead of fetching
#                          keys; signatures are still checked against the
#                          pinned fingerprints
#   --no-shell-probe       never read ANDROID_* from your login shell's
#                          startup files (implied when CI is set)
#   -h, --help             help
#
# Platforms:
#   ios-arm64  ios-sim-arm64  macos-arm64  android-arm64-v8a  android-armeabi-v7a
#   groups: all, apple (ios+ios-sim+macos), ios, ios-sim, macos,
#           android (both ABIs), arm64-v8a, armeabi-v7a
#
# Examples:
#   ./build_libfuzzer.sh                                # everything
#   ./build_libfuzzer.sh --output-dir ~/fuzz/libs       # everything, custom dir
#   ./build_libfuzzer.sh -p android -o out              # both Android ABIs
#   ./build_libfuzzer.sh --platform=ios,ios-sim         # iOS device + simulator
#   ./build_libfuzzer.sh macos-arm64 android-arm64-v8a  # positional also works
#
# Environment (only these variables survive the environment scrub):
#   ANDROID_NDK_HOME / ANDROID_NDK_ROOT  path to the Android NDK (r26+); if unset,
#                                        the newest NDK under $ANDROID_HOME/ndk,
#                                        $ANDROID_SDK_ROOT/ndk or the Android
#                                        Studio SDK (~/Library/Android/sdk/ndk,
#                                        ~/Android/Sdk/ndk) or Homebrew's
#                                        android-ndk cask is used
#   ANDROID_HOME / ANDROID_SDK_ROOT      Android SDK; its newest ndk/<ver> is used.
#                                        If none of the ANDROID_* variables is set
#                                        in the calling shell, they are read from
#                                        "launchctl getenv" (macOS) and then from
#                                        your login shell's startup files
#                                        (~/.zprofile, ~/.zshrc, ~/.bash_profile…)
#   DEVELOPER_DIR                        Xcode to use (default: xcode-select)
#   LLVM_VERSION, LLVM_SHA256            override the pinned release / hash
#   ANDROID_API                          min Android API level (default 24)
#   IOS_MIN, MACOS_MIN                   deployment targets (default 14.0 / 11.0)
#   JOBS                                 parallel compile jobs
#   GPG                                  absolute path to gpg, if not in a
#                                        standard location
#   CI                                   when set (as on GitHub Actions, GitLab,
#                                        ...), shell startup files are never read;
#                                        pass ANDROID_NDK_HOME explicitly in CI
#
# With no platform given, ALL platforms are built (on Linux: Android only);
# a missing toolchain is an error, never a silent skip.
# =============================================================================
#
# Naming conventions used in this file:
#   __A_NAME    global variable
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __0_NAME    function-scope (local) variable
#   fCamelCase  function
# Exceptions: environment variables that are part of the user interface
# (ANDROID_HOME, LLVM_SHA256, ...) or are read by tools (GNUPGHOME,
# SOURCE_DATE_EPOCH, PATH, HOME, IFS) keep their standard names.
# =============================================================================

# --------------------------
# @fReexecClean
# @description Re-execute the script under an empty environment that holds
#   only a fixed PATH, HOME, a C locale and the documented configuration
#   variables. This keeps CFLAGS, CXXFLAGS, CC, LD_PRELOAD, DYLD_* and other
#   inherited settings from influencing the build. Does nothing when the
#   environment has already been scrubbed (marker __A_CLEAN_ENV is set).
#
# @arg $@ string Original command-line arguments, passed through unchanged.
#
# @exitcode 0 When already running in the scrubbed environment.
# @exitcode * Never returns otherwise (the process is replaced via exec).

fReexecClean() {

    local -a __0_KEEP=()
    local __0_VAR
    if [[ -n "${__A_CLEAN_ENV:-}" ]]; then return 0; fi
    for __0_VAR in SHELL GPG ANDROID_NDK_HOME ANDROID_NDK_ROOT ANDROID_HOME \
                   ANDROID_SDK_ROOT DEVELOPER_DIR LLVM_VERSION LLVM_SHA256 \
                   ANDROID_API IOS_MIN MACOS_MIN JOBS TMPDIR TERM CI; do
        # "set" includes set-but-empty, so LLVM_SHA256= can clear the pinned hash.
        if [[ -n "${!__0_VAR+x}" ]]; then __0_KEEP+=("${__0_VAR}=${!__0_VAR}"); fi
    done
    exec /usr/bin/env -i \
        __A_CLEAN_ENV=1 \
        HOME="${HOME:?HOME is not set}" \
        PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/local/MacGPG2/bin" \
        LC_ALL=C LANG=C \
        "${__0_KEEP[@]}" \
        /bin/bash "$0" "$@"
}

fReexecClean "$@"

set -Eeuo pipefail
shopt -s inherit_errexit 2>/dev/null || true   # bash >= 4.4
IFS=$'\n\t'
umask 022

# ----------------------------------------------------------------------------
# Pinned trust anchors and defaults — REVIEW THESE before first use
# ----------------------------------------------------------------------------
# LLVM release to build. Update together with __A_LLVM_SHA256.
__A_LLVM_VERSION="${LLVM_VERSION:-21.1.8}"

# SHA-256 of llvm-project-${__A_LLVM_VERSION}.src.tar.xz.
# Empty (or LLVM_SHA256= in the environment): the script verifies the GPG
# signature, prints the hash and exits.
# llvm-project-21.1.8.src.tar.xz, GPG-verified (FFB33689…64CACBA5):
__A_LLVM_SHA256="${LLVM_SHA256-4633a23617fa31a3ea51242586ea7fb1da7140e426bd62fc164261fe036aa142}"

# Fingerprints of LLVM release managers' signing keys, as published at
# https://releases.llvm.org/release-keys.asc and in the LLVM docs.
__A_LLVM_RELEASE_KEY_FPRS=(
    "474E22316ABF4785A88C6E8EA2C794A986419D8A"   # Tom Stellard
    "D574BD5D1D0E98895E3BF90044F2485E45D59042"   # Tobias Hieta
    "FFB3368980F3E6BB5737145A316C56D064CACBA5"   # Douglas Yung (signs 21.1.x;
                                                 # confirmed in releases.llvm.org/release-keys.asc)
)

__A_KEYSERVERS=("hkps://keyserver.ubuntu.com" "hkps://keys.openpgp.org")
__A_MIN_NDK_MAJOR=26

__A_ANDROID_API="${ANDROID_API:-24}"
__A_IOS_MIN="${IOS_MIN:-14.0}"
__A_MACOS_MIN="${MACOS_MIN:-11.0}"
__A_JOBS="${JOBS:-}"
__A_GPG="${GPG:-}"
__A_USER_SHELL="${SHELL:-}"
__A_TMP_ROOT="${TMPDIR:-/tmp}"

# Android variables (may be completed later from launchctl / shell config).
__A_ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-}"
__A_ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT:-}"
__A_ANDROID_HOME="${ANDROID_HOME:-}"
__A_ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-}"
__A_ANDROID_VARS="ANDROID_NDK_HOME ANDROID_NDK_ROOT ANDROID_HOME ANDROID_SDK_ROOT"

__A_ALL_TARGETS=(ios-arm64 ios-sim-arm64 macos-arm64 android-arm64-v8a android-armeabi-v7a)

# Runtime state (filled in by the functions below).
__A_HOST_OS="$(uname -s)"
__A_OUT_DIR="$PWD/Build"
__A_TARBALL_IN=""
__A_KEYFILE_IN=""
__A_SHELL_PROBE=1
if [[ -n "${CI:-}" && "${CI:-}" != false && "${CI:-}" != 0 ]]; then __A_SHELL_PROBE=0; fi
__A_REQ_PLATFORMS=()
__A_TARGETS=()
__A_NDK=""
__A_NDK_BIN=""
__A_NDK_REV=""
__A_NDK_CHECKED=0
__A_GPG_BIN=""
__A_GNUPG_TMP=""
__A_WORK=""
__A_TARNAME=""
__A_TARBALL=""
__A_SIGFILE=""
__A_SIGNER=""
__A_ACTUAL_SHA=""
__A_SRC=""
__A_FUZZ_SRC=""
__A_WANT_FUZZER=""
__A_WANT_HDR=""
__A_SOURCES=()
__A_COMMON_FLAGS=()


# ============================================================================
# Logging
# ============================================================================

# --------------------------
# @fLog
# @description Print a timestamped, colored log line.
#
# @arg $1 string ANSI color escape sequence (may be empty).
# @arg $2 string Log level label (INFO, OK, WARN, ERROR).
# @arg $@ string Message text.
#
# @stderr Formatted log line.
# @exitcode 0 Always.

fLog() {

    local __IN_COLOR="$1" __IN_LEVEL="$2"; shift 2
    local __IN_MESSAGE="$*"
    local __0_RESET="" __0_TIME
    __0_TIME="$(date '+%H:%M:%S')"
    if [[ -n "$__IN_COLOR" ]]; then __0_RESET=$'\033[0m'; fi
    printf '%s[%s] [libfuzzer] %-5s%s %s\n' \
        "$__IN_COLOR" "$__0_TIME" "$__IN_LEVEL" "$__0_RESET" "$__IN_MESSAGE" >&2
    return 0
}

# --------------------------
# @fColor
# @description Return an ANSI color sequence for a log level, or nothing when
#   stderr is not a terminal (so redirected logs stay free of escape codes).
#
# @arg $1 string Log level label (INFO, OK, WARN, ERROR).
#
# @stdout ANSI escape sequence, or empty.
# @exitcode 0 Always.

fColor() {

    local __IN_LEVEL="$1"
    if [[ ! -t 2 ]]; then return 0; fi
    case "$__IN_LEVEL" in
        INFO)  printf '\033[1;34m' ;;
        OK)    printf '\033[1;32m' ;;
        WARN)  printf '\033[1;33m' ;;
        ERROR) printf '\033[1;31m' ;;
    esac
    return 0
}


# --------------------------
# @fLogInfo
# @description Log an informational message.
#
# @arg $@ string Message text.
#
# @stderr Formatted INFO log line.
# @exitcode 0 Always.

fLogInfo() {

	fLog "$(fColor INFO)" INFO "$*";
}


# --------------------------
# @fLogOk
# @description Log a success message.
#
# @arg $@ string Message text.
#
# @stderr Formatted OK log line.
# @exitcode 0 Always.

fLogOk() {

	fLog "$(fColor OK)" OK "$*";
}


# --------------------------
# @fLogWarn
# @description Log a warning message.
#
# @arg $@ string Message text.
#
# @stderr Formatted WARN log line.
# @exitcode 0 Always.

fLogWarn() {

	fLog "$(fColor WARN)" WARN "$*";
}


# --------------------------
# @fDie
# @description Log an error message and terminate the script. The EXIT trap
#   then stops running jobs and removes all temporary files.
#
# @arg $@ string Error message text.
#
# @stderr Formatted ERROR log line.
# @exitcode 1 Always (the script exits).

fDie() {

	fLog "$(fColor ERROR)" ERROR "$*"; exit 1;
}


trap 'fDie "failed at line ${LINENO}: ${BASH_COMMAND}"' ERR

# ============================================================================
# Generic helpers
# ============================================================================

# --------------------------
# @fUsage
# @description Print the help text (the header comment of this file).
#
# @arg $1 int Exit code to terminate with (default 0).
#
# @stdout Help text.
# @exitcode $1 Always exits with the given code.

fUsage() {

    local __IN_CODE="${1:-0}"
    sed -n '3,/^# a missing toolchain is an error/p' "$0" | sed 's/^# \{0,1\}//'
    exit "$__IN_CODE"
}


# --------------------------
# @fJoin
# @description Join all arguments into one space-separated string
#   (independent of the script-wide IFS, which does not contain a space).
#
# @arg $@ string Words to join.
#
# @stdout The joined string, without a trailing newline.
# @exitcode 0 Always.

fJoin() {

	local IFS=' '; printf '%s' "$*";
}


# --------------------------
# @fInList
# @description Check whether a value is one of the following arguments.
#
# @arg $1 string Value to look for.
# @arg $@ string List to search (remaining arguments).
#
# @exitcode 0 Value found.
# @exitcode 1 Value not found.

fInList() {

    local __IN_VALUE="$1"; shift
    local __0_ITEM
    for __0_ITEM in "$@"; do
        if [[ "$__0_ITEM" == "$__IN_VALUE" ]]; then return 0; fi
    done
    return 1
}


# --------------------------
# @fOutSubdir
# @description Map a target name to its output sub-directory
#   (<platform>/<arch>, e.g. android-arm64-v8a -> android/arm64-v8a).
#
# @arg $1 string Target name (one of __A_ALL_TARGETS).
#
# @stdout Relative output directory.
# @exitcode 0 Known target.
# @exitcode 1 Unknown target (script terminates via fDie).

fOutSubdir() {

    local __IN_TARGET="$1"
    case "$__IN_TARGET" in
        ios-arm64)           echo "ios/arm64" ;;
        ios-sim-arm64)       echo "ios-simulator/arm64" ;;
        macos-arm64)         echo "macos/arm64" ;;
        android-arm64-v8a)   echo "android/arm64-v8a" ;;
        android-armeabi-v7a) echo "android/armeabi-v7a" ;;
        *) fDie "no output dir for $__IN_TARGET" ;;
    esac
}


# --------------------------
# @fNeed
# @description Ensure a required command is available in PATH; on failure
#   print an install hint for well-known tools.
#
# @arg $1 string Command name.
#
# @stderr Error message when the command is missing.
# @exitcode 0 Command found.
# @exitcode 1 Command missing (script terminates via fDie).

fNeed() {

    local __IN_TOOL="$1"
    local __0_HINT=""
    if command -v "$__IN_TOOL" >/dev/null 2>&1; then return 0; fi
    if [[ "$__A_HOST_OS" == Darwin ]]; then
        case "$__IN_TOOL" in gpg) __0_HINT=" (install: brew install gnupg)" ;; esac
    else
        case "$__IN_TOOL" in gpg) __0_HINT=" (install: apt-get install gnupg / dnf install gnupg2)" ;; esac
    fi
    fDie "required tool not found: $__IN_TOOL$__0_HINT"
}


# --------------------------
# @fSha256Of
# @description Compute the SHA-256 of a file with sha256sum (Linux) or
#   shasum (macOS).
#
# @arg $1 string Path of the file.
#
# @stdout Lowercase hex digest.
# @exitcode 0 Success.
# @exitcode >0 The file could not be read.

fSha256Of() {

    local __IN_FILE="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$__IN_FILE" | awk '{print $1}'
    else
        shasum -a 256 "$__IN_FILE" | awk '{print $1}'
    fi
}


# --------------------------
# @fNumJobs
# @description Determine the number of parallel compile jobs: $JOBS if set,
#   otherwise the number of CPUs (nproc / sysctl), falling back to 4.
#
# @noargs
#
# @stdout Number of jobs.
# @exitcode 0 Always.

fNumJobs() {

    if [[ -n "$__A_JOBS" ]]; then printf '%s' "$__A_JOBS"
    elif command -v nproc >/dev/null 2>&1; then nproc
    else sysctl -n hw.ncpu 2>/dev/null || echo 4; fi
}


# --------------------------
# @fFetch
# @description Hardened HTTPS download: HTTPS only (also for redirects),
#   TLS >= 1.2, fail on HTTP errors, bounded redirects and retries, and no
#   .curlrc / .netrc are read.
#
# @arg $1 string URL (must start with https://).
# @arg $2 string Destination file path.
#
# @stderr curl error messages.
# @exitcode 0 Download succeeded.
# @exitcode >0 Download failed (curl exit code) or URL not HTTPS (fDie).

fFetch() {

    local __IN_URL="$1" __IN_OUT="$2"
    [[ "$__IN_URL" == https://* ]] || fDie "refusing non-HTTPS URL: $__IN_URL"
    curl --disable --proto '=https' --proto-redir '=https' --tlsv1.2 \
         --fail --silent --show-error --location --max-redirs 5 \
         --retry 3 --retry-delay 2 --connect-timeout 30 \
         --output "$__IN_OUT" "$__IN_URL"
}


# ============================================================================
# Command line
# ============================================================================

# --------------------------
# @fAddPlatform
# @description Add one platform name or group to the requested platforms.
#
# @arg $1 string Platform (ios-arm64, ...) or group (all, apple, ios, ios-sim,
#   macos, android, arm64-v8a, armeabi-v7a).
#
# @set __A_REQ_PLATFORMS Requested platforms (appended).
# @exitcode 0 Platform accepted.
# @exitcode 1 Unknown platform (script terminates via fDie).

fAddPlatform() {

    local __IN_PLATFORM="$1"
    case "$__IN_PLATFORM" in
        all)                   __A_REQ_PLATFORMS+=("${__A_ALL_TARGETS[@]}") ;;
        apple)                 __A_REQ_PLATFORMS+=(ios-arm64 ios-sim-arm64 macos-arm64) ;;
        ios)                   __A_REQ_PLATFORMS+=(ios-arm64) ;;
        ios-sim|ios-simulator) __A_REQ_PLATFORMS+=(ios-sim-arm64) ;;
        macos|osx)             __A_REQ_PLATFORMS+=(macos-arm64) ;;
        android)               __A_REQ_PLATFORMS+=(android-arm64-v8a android-armeabi-v7a) ;;
        arm64-v8a)             __A_REQ_PLATFORMS+=(android-arm64-v8a) ;;
        armeabi-v7a)           __A_REQ_PLATFORMS+=(android-armeabi-v7a) ;;
        *)
            fInList "$__IN_PLATFORM" "${__A_ALL_TARGETS[@]}" \
                || fDie "unknown platform '$__IN_PLATFORM' (valid: $(fJoin "${__A_ALL_TARGETS[@]}"), or a group: all apple ios ios-sim macos android arm64-v8a armeabi-v7a)"
            __A_REQ_PLATFORMS+=("$__IN_PLATFORM") ;;
    esac
}


# --------------------------
# @fAddPlatformList
# @description Add a comma- and/or space-separated list of platforms.
#
# @arg $1 string List, e.g. "ios,ios-sim" or "android macos".
#
# @set __A_REQ_PLATFORMS Requested platforms (appended).
# @exitcode 0 All entries accepted.
# @exitcode 1 An entry is unknown (script terminates via fDie).

fAddPlatformList() {

    local __IN_LIST="$1"
    local __0_ITEMS __0_ITEM
    __0_ITEMS="$(printf '%s' "$__IN_LIST" | tr ', ' '\n\n')"
    for __0_ITEM in $__0_ITEMS; do fAddPlatform "$__0_ITEM"; done
}


# --------------------------
# @fOptVal
# @description Ensure an option that takes a value is followed by one.
#
# @arg $1 string Option name (for the error message).
# @arg $2 int Number of arguments remaining, including the option itself.
#
# @exitcode 0 A value follows.
# @exitcode 1 Value missing (script terminates via fDie).

fOptVal() {

    local __IN_OPTION="$1" __IN_REMAINING="$2"
    [[ "$__IN_REMAINING" -ge 2 ]] || fDie "option $__IN_OPTION needs a value"
}


# --------------------------
# @fParseArgs
# @description Parse command-line options and positional platforms.
#
# @arg $@ string Command-line arguments (see --help).
#
# @set __A_OUT_DIR Output directory (with ~ expanded).
# @set __A_TARBALL_IN Pre-downloaded tarball path (optional).
# @set __A_KEYFILE_IN OpenPGP key file path (optional).
# @set __A_REQ_PLATFORMS Requested platforms.
# @set __A_SHELL_PROBE 0 with --no-shell-probe.
# @stdout Help text for -h/--help.
# @exitcode 0 Arguments valid.
# @exitcode 1 Invalid arguments (script terminates via fDie).

fParseArgs() {

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o|--output-dir|--output|--out-dir)    fOptVal "$1" $#; __A_OUT_DIR="$2"; shift 2 ;;
            --output-dir=*|--output=*|--out-dir=*) __A_OUT_DIR="${1#*=}"; shift ;;
            -p|--platform|--platforms)             fOptVal "$1" $#; fAddPlatformList "$2"; shift 2 ;;
            --platform=*|--platforms=*)            fAddPlatformList "${1#*=}"; shift ;;
            -t|--tarball)                          fOptVal "$1" $#; __A_TARBALL_IN="$2"; shift 2 ;;
            --tarball=*)                           __A_TARBALL_IN="${1#*=}"; shift ;;
            -k|--keys)                             fOptVal "$1" $#; __A_KEYFILE_IN="$2"; shift 2 ;;
            --no-shell-probe)                      __A_SHELL_PROBE=0; shift ;;
            --keys=*)                              __A_KEYFILE_IN="${1#*=}"; shift ;;
            -h|--help)                             fUsage 0 ;;
            --)                                    shift
                                                   while [[ $# -gt 0 ]]; do fAddPlatformList "$1"; shift; done ;;
            -*)                                    fDie "unknown option: $1 (see --help)" ;;
            *)                                     fAddPlatformList "$1"; shift ;;
        esac
    done
    [[ -n "$__A_OUT_DIR" ]] || fDie "output directory must not be empty"
    # "--output-dir=~/x" is not tilde-expanded by the shell; do it here.
    case "$__A_OUT_DIR" in
        "~")   __A_OUT_DIR="$HOME" ;;
        "~/"*) __A_OUT_DIR="$HOME/${__A_OUT_DIR#\~/}" ;;
    esac
}


# --------------------------
# @fValidateConfig
# @description Refuse to run as root and validate the configuration values
#   (version, API level, deployment targets, pinned hash format).
#
# @noargs
#
# @exitcode 0 Configuration valid.
# @exitcode 1 Invalid configuration (script terminates via fDie).

fValidateConfig() {

    [[ "$(id -u)" -ne 0 ]] || fDie "do not run this script as root"
    [[ "$__A_LLVM_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fDie "bad LLVM_VERSION: $__A_LLVM_VERSION"
    [[ "$__A_ANDROID_API" =~ ^[0-9]+$ ]] || fDie "bad ANDROID_API: $__A_ANDROID_API"
    [[ "$__A_IOS_MIN" =~ ^[0-9]+(\.[0-9]+)*$ && "$__A_MACOS_MIN" =~ ^[0-9]+(\.[0-9]+)*$ ]] \
        || fDie "bad deployment target"
    [[ -z "$__A_LLVM_SHA256" || "$__A_LLVM_SHA256" =~ ^[0-9a-f]{64}$ ]] \
        || fDie "LLVM_SHA256 must be 64 lowercase hex chars"
    [[ -z "$__A_JOBS" || "$__A_JOBS" =~ ^[1-9][0-9]*$ ]] || fDie "bad JOBS: $__A_JOBS"
}


# ============================================================================
# Android SDK / NDK discovery
# ============================================================================

# --------------------------
# @fIsValidDir
# @description Check that a value is an absolute path to an existing directory.
#
# @arg $1 string Candidate path.
#
# @exitcode 0 Valid.
# @exitcode 1 Not absolute or not a directory.

fIsValidDir() {

    local __IN_PATH="$1"
    [[ "$__IN_PATH" == /* && -d "$__IN_PATH" ]]
}


# --------------------------
# @fSetAndroidVar
# @description Set one Android variable (stored as __A_<NAME>) if it is still
#   empty and the value is a valid directory, and log where it came from.
#
# @arg $1 string Variable name without prefix (e.g. ANDROID_HOME).
# @arg $2 string Value (path).
# @arg $3 string Description of the source (for the log).
#
# @set __A_<NAME> The Android variable, when accepted.
# @stderr Log line when the value is accepted.
# @exitcode 0 Always.

fSetAndroidVar() {

    local __IN_NAME="$1" __IN_VALUE="$2" __IN_SOURCE="$3"
    local __0_GLOBAL="__A_${__IN_NAME}"
    if [[ -z "${!__0_GLOBAL:-}" ]] && fIsValidDir "$__IN_VALUE"; then
        printf -v "$__0_GLOBAL" '%s' "$__IN_VALUE"
        fLogInfo "$__IN_NAME=$__IN_VALUE (from $__IN_SOURCE)"
    fi
    return 0
}


# --------------------------
# @fAnyAndroidVarSet
# @description Check whether any of the Android SDK/NDK variables is set.
#
# @noargs
#
# @exitcode 0 At least one is set.
# @exitcode 1 None is set.

fAnyAndroidVarSet() {

    local __0_NAME __0_GLOBAL
    for __0_NAME in $(printf '%s' "$__A_ANDROID_VARS" | tr ' ' '\n'); do
        __0_GLOBAL="__A_${__0_NAME}"
        if [[ -n "${!__0_GLOBAL:-}" ]]; then return 0; fi
    done
    return 1
}


# --------------------------
# @fNeedsAndroid
# @description Check whether the requested platforms include Android (no
#   explicit platform means all platforms, which includes Android).
#
# @noargs
#
# @exitcode 0 Android is needed.
# @exitcode 1 Android is not needed.

fNeedsAndroid() {

    local __0_TARGET
    if [[ ${#__A_REQ_PLATFORMS[@]} -eq 0 ]]; then return 0; fi
    for __0_TARGET in "${__A_REQ_PLATFORMS[@]}"; do
        case "$__0_TARGET" in android-*) return 0 ;; esac
    done
    return 1
}


# --------------------------
# @fProbeLoginShell
# @description Read the Android variables from the user's login shell
#   configuration (~/.zprofile, ~/.zshrc, ~/.bash_profile, ...). Only a shell
#   listed in /etc/shells is used; it runs with an empty environment, no stdin
#   and a 15 s time limit. Only tagged printf output is parsed; nothing is
#   evaluated by this script.
#
# @noargs
#
# @set __A_<NAME> Android variables found in the shell configuration.
# @stderr Log lines for accepted values.
# @exitcode 0 Always (missing values are not an error here).

fProbeLoginShell() {

    local __0_OUT __0_CMD __0_PID __0_WATCHDOG __0_LINE __0_KV __0_NAME __0_VALUE
    if [[ "$__A_USER_SHELL" != /* || ! -x "$__A_USER_SHELL" ]]; then return 0; fi
    if ! grep -Fxq -- "$__A_USER_SHELL" /etc/shells 2>/dev/null; then return 0; fi

    __0_OUT="$(mktemp "$__A_TMP_ROOT/lfenv.XXXXXXXX")"
    # Runs inside the user's shell, not here.
    __0_CMD='for __0_V in '"$__A_ANDROID_VARS"'; do eval "__0_X=\${$__0_V:-}"; printf "\n__LFENV__%s=%s\n" "$__0_V" "$__0_X"; done'
    /usr/bin/env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" TERM=dumb \
        PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        "$__A_USER_SHELL" -l -i -c "$__0_CMD" </dev/null >"$__0_OUT" 2>/dev/null &
    __0_PID=$!
    ( sleep 15; kill "$__0_PID" 2>/dev/null ) >/dev/null 2>&1 &
    __0_WATCHDOG=$!
    wait "$__0_PID" 2>/dev/null || true
    pkill -P "$__0_WATCHDOG" 2>/dev/null || true   # its sleep
    kill "$__0_WATCHDOG" 2>/dev/null || true
    wait "$__0_WATCHDOG" 2>/dev/null || true

    while IFS= read -r __0_LINE; do
        case "$__0_LINE" in
            __LFENV__*=*)
                __0_KV="${__0_LINE#__LFENV__}"
                __0_NAME="${__0_KV%%=*}"
                __0_VALUE="${__0_KV#*=}"
                case " $__A_ANDROID_VARS " in
                    *" $__0_NAME "*) fSetAndroidVar "$__0_NAME" "$__0_VALUE" "$__A_USER_SHELL config" ;;
                esac ;;
        esac
    done < "$__0_OUT"
    rm -f -- "$__0_OUT"
    return 0
}


# --------------------------
# @fResolveAndroidEnv
# @description When Android is needed and none of the Android variables is set
#   in the calling shell, read them from launchctl (macOS) and then from the
#   user's login shell configuration. The latter runs the user's dotfiles, so
#   it is skipped with --no-shell-probe and whenever CI is set.
#
# @noargs
#
# @set __A_ANDROID_NDK_HOME, __A_ANDROID_NDK_ROOT, __A_ANDROID_HOME,
#   __A_ANDROID_SDK_ROOT When found.
# @stderr Log lines for accepted values.
# @exitcode 0 Always.

fResolveAndroidEnv() {

    local __0_NAME
    if ! fNeedsAndroid || fAnyAndroidVarSet; then return 0; fi
    # 1) macOS launchd user environment (launchctl setenv ANDROID_HOME ...)
    if [[ "$__A_HOST_OS" == Darwin ]] && command -v launchctl >/dev/null 2>&1; then
        for __0_NAME in $(printf '%s' "$__A_ANDROID_VARS" | tr ' ' '\n'); do
            fSetAndroidVar "$__0_NAME" "$(launchctl getenv "$__0_NAME" 2>/dev/null || true)" "launchctl"
        done
    fi
    # 2) the user's login shell configuration (never in CI / when disabled)
    if ! fAnyAndroidVarSet; then
        if [[ $__A_SHELL_PROBE -eq 1 ]]; then
            fProbeLoginShell
        else
            fLogInfo "not reading shell startup files (CI or --no-shell-probe); set ANDROID_NDK_HOME"
        fi
    fi
    return 0
}


# --------------------------
# @fFindNdk
# @description Locate the Android NDK: ANDROID_NDK_HOME / ANDROID_NDK_ROOT,
#   else the newest <sdk>/ndk/<version> under ANDROID_HOME, ANDROID_SDK_ROOT
#   or the default Android Studio SDK folders, else Homebrew's android-ndk.
#
# @noargs
#
# @set __A_NDK NDK root directory, or empty when none was found.
# @exitcode 0 Always (a missing NDK is reported by fPreflight).

fFindNdk() {

    local __0_SDK __0_CAND __0_DIR
    __A_NDK="${__A_ANDROID_NDK_HOME:-${__A_ANDROID_NDK_ROOT:-}}"
    if [[ -z "$__A_NDK" ]]; then
        for __0_SDK in "$__A_ANDROID_HOME" "$__A_ANDROID_SDK_ROOT" \
                       "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
            [[ -n "$__0_SDK" && -d "$__0_SDK/ndk" ]] || continue
            __0_CAND="$(find "$__0_SDK/ndk" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -print \
                        | awk -F/ '{print $NF "\t" $0}' \
                        | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 | cut -f2)"
            if [[ -n "$__0_CAND" && -f "$__0_CAND/source.properties" ]]; then
                __A_NDK="$__0_CAND"; break
            fi
        done
    fi
    # Homebrew cask "android-ndk" installs a single NDK here.
    if [[ -z "$__A_NDK" ]]; then
        for __0_DIR in /opt/homebrew/share/android-ndk /usr/local/share/android-ndk; do
            if [[ -f "$__0_DIR/source.properties" ]]; then __A_NDK="$__0_DIR"; break; fi
        done
    fi
    return 0
}


# --------------------------
# @fCheckNdk
# @description Validate the NDK once: it must exist, be r${__A_MIN_NDK_MAJOR}
#   or newer and contain clang++ and llvm-ar for this host.
#
# @noargs
#
# @set __A_NDK Canonical (symlink-resolved) NDK path.
# @set __A_NDK_BIN NDK toolchain bin directory.
# @set __A_NDK_REV NDK revision string.
# @set __A_NDK_CHECKED 1 after the first successful check.
# @stderr Log line naming the NDK in use.
# @exitcode 0 NDK usable.
# @exitcode 1 NDK missing/unsupported (script terminates via fDie).

fCheckNdk() {

    local __0_MAJOR __0_TAG
    if [[ $__A_NDK_CHECKED -eq 1 ]]; then return 0; fi
    [[ -n "$__A_NDK" && -d "$__A_NDK" ]] || fDie "Android NDK not found. Install one (Android Studio > Settings >
  Languages & Frameworks > Android SDK > SDK Tools > NDK (Side by side), or
  'brew install --cask android-ndk'), or set ANDROID_NDK_HOME=/path/to/ndk"
    __A_NDK="$(cd -P -- "$__A_NDK" && pwd)"
    __A_NDK_REV="$(awk -F' *= *' '$1=="Pkg.Revision"{print $2}' "$__A_NDK/source.properties" 2>/dev/null || true)"
    __0_MAJOR="${__A_NDK_REV%%.*}"
    [[ "$__0_MAJOR" =~ ^[0-9]+$ && "$__0_MAJOR" -ge $__A_MIN_NDK_MAJOR ]] \
        || fDie "NDK r$__A_MIN_NDK_MAJOR+ required (found '${__A_NDK_REV:-unknown}')"
    case "$__A_HOST_OS" in
        Linux)  __0_TAG=linux-x86_64 ;;
        Darwin) __0_TAG=darwin-x86_64 ;;   # universal binary, also on Apple Silicon
        *) fDie "unsupported host for NDK: $__A_HOST_OS" ;;
    esac
    __A_NDK_BIN="$__A_NDK/toolchains/llvm/prebuilt/$__0_TAG/bin"
    [[ -x "$__A_NDK_BIN/clang++" && -x "$__A_NDK_BIN/llvm-ar" ]] \
        || fDie "NDK toolchain missing in $__A_NDK_BIN"
    fLogInfo "using Android NDK $__A_NDK_REV at $__A_NDK"
    __A_NDK_CHECKED=1
}


# ============================================================================
# Target selection and preflight
# ============================================================================

# --------------------------
# @fSelectTargets
# @description Compute the final, de-duplicated target list in canonical
#   order. With no requested platform: all targets on macOS, Android only
#   elsewhere. Apple targets are rejected on non-macOS hosts.
#
# @noargs
#
# @set __A_TARGETS Targets to build.
# @stderr Log lines with the platforms and output directory.
# @exitcode 0 Selection valid.
# @exitcode 1 Apple target on a non-macOS host (script terminates via fDie).

fSelectTargets() {

    local __0_TARGET
    __A_TARGETS=()
    if [[ ${#__A_REQ_PLATFORMS[@]} -eq 0 ]]; then
        if [[ "$__A_HOST_OS" == Darwin ]]; then
            __A_TARGETS=("${__A_ALL_TARGETS[@]}")
        else
            __A_TARGETS=(android-arm64-v8a android-armeabi-v7a)
            fLogWarn "not on macOS: building the Android platforms only"
        fi
    else
        for __0_TARGET in "${__A_ALL_TARGETS[@]}"; do
            if fInList "$__0_TARGET" "${__A_REQ_PLATFORMS[@]}"; then __A_TARGETS+=("$__0_TARGET"); fi
        done
    fi
    fLogInfo "platforms: $(fJoin "${__A_TARGETS[@]}")"
    fLogInfo "output dir: $__A_OUT_DIR"
    for __0_TARGET in "${__A_TARGETS[@]}"; do
        if [[ "$__0_TARGET" == ios-* || "$__0_TARGET" == macos-* ]]; then
            [[ "$__A_HOST_OS" == Darwin ]] || fDie "$__0_TARGET can only be built on macOS"
        fi
    done
}


# --------------------------
# @fPreflight
# @description Check required tools and every selected toolchain before the
#   large download, so that a missing NDK or SDK fails immediately.
#
# @noargs
#
# @exitcode 0 Everything required is present.
# @exitcode 1 Something is missing (script terminates via fDie).

fPreflight() {

    local __0_TARGET
    fNeed curl; fNeed tar; fNeed awk; fNeed find
    for __0_TARGET in "${__A_TARGETS[@]}"; do
        case "$__0_TARGET" in
            android-*)
                [[ -n "$__A_NDK" && -d "$__A_NDK" ]] || fDie "Android NDK not found (needed for $__0_TARGET). Install one
  (Android Studio > Settings > Languages & Frameworks > Android SDK > SDK Tools >
  NDK (Side by side), or 'brew install --cask android-ndk'), or set
  ANDROID_NDK_HOME=/path/to/ndk. To skip Android, name the platforms explicitly." ;;
            ios-sim-*)
                xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1 \
                    || fDie "iOS Simulator SDK not found (needed for $__0_TARGET); install Xcode's iOS platform" ;;
            ios-*)
                xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 \
                    || fDie "iOS SDK not found (needed for $__0_TARGET); install Xcode's iOS platform" ;;
            macos-*)
                xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 \
                    || fDie "macOS SDK not found (needed for $__0_TARGET); install Xcode" ;;
        esac
    done
}

# --------------------------
# @fFindGpg
# @description Resolve the gpg binary: $GPG (must be an absolute path to an
#   executable), else gpg or gpg2 from the fixed PATH.
#
# @noargs
#
# @set __A_GPG_BIN Absolute path of gpg.
# @exitcode 0 gpg found and runs.
# @exitcode 1 gpg missing or broken (script terminates via fDie).

fFindGpg() {

    if [[ -n "$__A_GPG" ]]; then
        [[ "$__A_GPG" == /* && -x "$__A_GPG" && ! -d "$__A_GPG" ]] \
            || fDie "GPG must be an absolute path to an executable: $__A_GPG"
        __A_GPG_BIN="$__A_GPG"
    elif command -v gpg >/dev/null 2>&1; then
        __A_GPG_BIN="$(command -v gpg)"
    elif command -v gpg2 >/dev/null 2>&1; then
        __A_GPG_BIN="$(command -v gpg2)"
    else
        fNeed gpg
    fi
    "$__A_GPG_BIN" --version >/dev/null 2>&1 || fDie "$__A_GPG_BIN does not run"
}

# ============================================================================
# Work directory and cleanup
# ============================================================================

# --------------------------
# @fStopJobs
# @description Kill and reap all background jobs of this shell (compile jobs),
#   so that no process still writes into files that are about to be deleted.
#
# @noargs
#
# @exitcode 0 Always.

fStopJobs() {

    local __0_JOB
    for __0_JOB in $(jobs -p); do kill "$__0_JOB" 2>/dev/null || true; done
    wait 2>/dev/null || true
    return 0
}

# --------------------------
# @fCleanupGpg
# @description Stop the gpg-agent/dirmngr of the temporary GnuPG home created
#   by fImportReleaseKeys and delete it. Only that directory is ever touched,
#   never a GnuPG home the script did not create.
#
# @noargs
#
# @exitcode 0 Always.

fCleanupGpg() {

    if [[ -n "$__A_GNUPG_TMP" && -d "$__A_GNUPG_TMP" ]]; then
        if command -v gpgconf >/dev/null 2>&1; then
            GNUPGHOME="$__A_GNUPG_TMP" gpgconf --kill all >/dev/null 2>&1 || true
        fi
        rm -rf -- "$__A_GNUPG_TMP"
    fi
    return 0
}

# --------------------------
# @fCleanup
# @description EXIT handler: stop background jobs, remove the temporary GnuPG
#   home and the private work directory.
#
# @noargs
#
# @exitcode 0 Always.

fCleanup() {

    fStopJobs
    fCleanupGpg
    if [[ -n "${__A_WORK:-}" && -d "$__A_WORK" ]]; then rm -rf -- "$__A_WORK"; fi
    return 0
}

# --------------------------
# @fCreateWorkDir
# @description Create the private (mode 700) work directory and install the
#   cleanup handlers.
#
# @noargs
#
# @set __A_WORK Work directory path.
# @exitcode 0 Success.

fCreateWorkDir() {

    __A_WORK="$(mktemp -d "$__A_TMP_ROOT/libfuzzer-build.XXXXXXXXXX")"
    chmod 700 "$__A_WORK"
    trap fCleanup EXIT
    trap 'exit 130' INT TERM
}

# ============================================================================
# Source download and verification
# ============================================================================

# --------------------------
# @fFetchSources
# @description Obtain the LLVM source tarball and its detached signature,
#   either from the official GitHub release (HTTPS) or from a local copy
#   given with --tarball.
#
# @noargs
#
# @set __A_TARNAME Tarball file name.
# @set __A_TARBALL Path of the tarball in the work directory.
# @set __A_SIGFILE Path of its .sig file.
# @stderr Progress log line.
# @exitcode 0 Both files present.
# @exitcode 1 Download failed or local files missing (fDie / errexit).

fFetchSources() {

    local __0_BASE_URL
    __A_TARNAME="llvm-project-${__A_LLVM_VERSION}.src.tar.xz"
    __A_TARBALL="$__A_WORK/$__A_TARNAME"
    __A_SIGFILE="$__A_TARBALL.sig"
    __0_BASE_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${__A_LLVM_VERSION}"

    if [[ -n "$__A_TARBALL_IN" ]]; then
        [[ -f "$__A_TARBALL_IN" && -f "$__A_TARBALL_IN.sig" ]] \
            || fDie "need both $__A_TARBALL_IN and $__A_TARBALL_IN.sig"
        cp -- "$__A_TARBALL_IN" "$__A_TARBALL"
        cp -- "$__A_TARBALL_IN.sig" "$__A_SIGFILE"
    else
        fLogInfo "downloading $__A_TARNAME (+ signature)"
        fFetch "$__0_BASE_URL/$__A_TARNAME"     "$__A_TARBALL"
        fFetch "$__0_BASE_URL/$__A_TARNAME.sig" "$__A_SIGFILE"
    fi
}

# --------------------------
# @fGnupgBaseDir
# @description Choose the parent directory for the temporary GnuPG home.
#   gpg-agent/dirmngr/keyboxd put UNIX sockets inside GNUPGHOME, and macOS
#   limits socket paths to 104 bytes (Linux: 108). $TMPDIR is preferred; /tmp
#   is used only if the longest socket path under $TMPDIR would not fit.
#   Either way the directory is created with mktemp -d (atomic, mode 0700).
#
# @noargs
#
# @stdout Base directory without trailing slash.
# @exitcode 0 Always.

fGnupgBaseDir() {

    local __0_BASE="${__A_TMP_ROOT%/}"
    # base + "/lfgpg.XXXXXXXX" (15) + "/S.gpg-agent.browser" (20), plus margin
    if [[ "$__0_BASE" == /* && -d "$__0_BASE" && $(( ${#__0_BASE} + 15 + 20 )) -le 100 ]]; then
        printf '%s' "$__0_BASE"
    else
        printf '/tmp'
    fi
}

# --------------------------
# @fHavePinnedKey
# @description Check whether at least one pinned release key is present in
#   the isolated keyring.
#
# @noargs
#
# @exitcode 0 A pinned key is present.
# @exitcode 1 No pinned key is present.

fHavePinnedKey() {

    local __0_FPR
    for __0_FPR in "${__A_LLVM_RELEASE_KEY_FPRS[@]}"; do
        if "$__A_GPG_BIN" --batch --list-keys "$__0_FPR" >/dev/null 2>&1; then return 0; fi
    done
    return 1
}


# --------------------------
# @fImportReleaseKeys
# @description Create an isolated GnuPG home and load the LLVM release keys
#   from --keys, else from releases.llvm.org over HTTPS, else from keyservers.
#   Where the keys come from does not affect trust: only signatures by the
#   pinned fingerprints are accepted by fVerifySignature.
#
# @noargs
#
# @set __A_GNUPG_TMP Temporary GnuPG home (removed by fCleanupGpg).
# @set GNUPGHOME Same path, exported for gpg.
# @stderr Progress log; gpg messages if no pinned key could be loaded.
# @exitcode 0 A pinned key is available.
# @exitcode 1 No pinned key could be loaded (script terminates via fDie).

fImportReleaseKeys() {

    local __0_KEYLOG __0_KS __0_FPR
    __A_GNUPG_TMP="$(mktemp -d "$(fGnupgBaseDir)/lfgpg.XXXXXXXX")"
    chmod 700 "$__A_GNUPG_TMP"
    GNUPGHOME="$__A_GNUPG_TMP"
    export GNUPGHOME
    printf 'no-auto-key-retrieve\n' > "$GNUPGHOME/gpg.conf"
    __0_KEYLOG="$__A_WORK/gpg-keys.log"
    : > "$__0_KEYLOG"

    if [[ -n "$__A_KEYFILE_IN" ]]; then
        "$__A_GPG_BIN" --batch --import "$__A_KEYFILE_IN" >>"$__0_KEYLOG" 2>&1 || true
    else
        fLogInfo "fetching LLVM release keys"
        if fFetch "https://releases.llvm.org/release-keys.asc" "$__A_WORK/release-keys.asc" 2>>"$__0_KEYLOG"; then
            "$__A_GPG_BIN" --batch --import "$__A_WORK/release-keys.asc" >>"$__0_KEYLOG" 2>&1 || true
        fi
        if ! fHavePinnedKey; then
            for __0_KS in "${__A_KEYSERVERS[@]}"; do
                for __0_FPR in "${__A_LLVM_RELEASE_KEY_FPRS[@]}"; do
                    "$__A_GPG_BIN" --batch --keyserver "$__0_KS" --recv-keys "$__0_FPR" >>"$__0_KEYLOG" 2>&1 || true
                done
                if fHavePinnedKey; then break; fi
            done
        fi
    fi
    if ! fHavePinnedKey; then
        cat "$__0_KEYLOG" >&2
        fDie "none of the pinned LLVM release keys could be loaded.
  Download https://releases.llvm.org/release-keys.asc in a browser and run:
      ./build_libfuzzer.sh -k /path/to/release-keys.asc"
    fi
}

# --------------------------
# @fVerifySignature
# @description Verify the tarball's OpenPGP signature. Requires exactly one
#   VALIDSIG, no BADSIG/ERRSIG/EXPKEYSIG/REVKEYSIG/NO_PUBKEY, and a primary
#   key fingerprint that is in __A_LLVM_RELEASE_KEY_FPRS.
#
# @noargs
#
# @set __A_SIGNER Primary fingerprint of the signing key.
# @stderr Progress log; gpg output on failure.
#   Trust is anchored on the PRIMARY key fingerprint (VALIDSIG field 12), so
#   a release manager switching to a new signing subkey of the same primary
#   key needs no change; a brand-new primary key must be added to
#   __A_LLVM_RELEASE_KEY_FPRS after verifying it (the script fails closed and
#   explains how).
# @exitcode 0 Signature valid and made by a pinned key.
# @exitcode 1 Verification failed (script terminates via fDie).

fVerifySignature() {

    local __0_STATUS="$__A_WORK/gpg.status" __0_LOG="$__A_WORK/gpg.log"
    local __0_RC=0 __0_KEYID
    fLogInfo "verifying OpenPGP signature"
    "$__A_GPG_BIN" --batch --no-tty --status-fd 3 --verify "$__A_SIGFILE" "$__A_TARBALL" \
        3>"$__0_STATUS" 2>"$__0_LOG" || __0_RC=$?

    # Signed by a key we do not have: most likely a new release-manager key.
    __0_KEYID="$(awk '$2=="NO_PUBKEY"{print $3; exit}' "$__0_STATUS")"
    if [[ -n "$__0_KEYID" ]]; then
        cat "$__0_LOG" >&2
        fDie "tarball is signed by key $__0_KEYID, which is not among the pinned LLVM release keys.
  If LLVM has a new release manager / key: confirm the key is listed in
  https://releases.llvm.org/release-keys.asc (gpg --show-keys release-keys.asc),
  add its PRIMARY fingerprint to __A_LLVM_RELEASE_KEY_FPRS, and run again with
  -k release-keys.asc."
    fi
    if [[ $__0_RC -ne 0 ]] || grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|EXPKEYSIG|REVKEYSIG)' "$__0_STATUS"; then
        cat "$__0_LOG" >&2
        fDie "signature verification FAILED (tampered download, or expired/revoked key)"
    fi

    # VALIDSIG <sig-fpr> ... field 12 = primary key fingerprint
    __A_SIGNER="$(awk '$2=="VALIDSIG"{print $12}' "$__0_STATUS")"
    [[ -n "$__A_SIGNER" && "$(grep -c '^\[GNUPG:\] VALIDSIG' "$__0_STATUS")" -eq 1 ]] \
        || fDie "expected exactly one valid signature"
    fInList "$__A_SIGNER" "${__A_LLVM_RELEASE_KEY_FPRS[@]}" \
        || fDie "tarball signed by UNPINNED primary key $__A_SIGNER.
  Verify it independently (e.g. in https://releases.llvm.org/release-keys.asc)
  and add it to __A_LLVM_RELEASE_KEY_FPRS if it is a genuine LLVM release key."
    fLogOk "good signature from pinned key $__A_SIGNER"
}

# --------------------------
# @fVerifyChecksum
# @description Compare the tarball's SHA-256 with the pinned value. With no
#   pinned value, print the computed hash and stop (exit 2) so it can be
#   reviewed and pinned; the script never builds from an unpinned source.
#
# @noargs
#
# @set __A_ACTUAL_SHA Computed SHA-256 of the tarball.
# @stderr Result log; the hash to pin when none is pinned.
# @exitcode 0 Hash matches.
# @exitcode 1 Hash mismatch (script terminates via fDie).
# @exitcode 2 No hash pinned (script exits).

fVerifyChecksum() {

    __A_ACTUAL_SHA="$(fSha256Of "$__A_TARBALL")"
    if [[ -z "$__A_LLVM_SHA256" ]]; then
        fLogWarn "no SHA-256 pinned for $__A_TARNAME."
        fLogWarn "signature is valid; computed SHA-256 is:"
        printf '\n    LLVM_SHA256="%s"\n\n' "$__A_ACTUAL_SHA" >&2
        fLogWarn "verify this value independently, pin it in the script (or env), and re-run."
        exit 2
    fi
    [[ "$__A_ACTUAL_SHA" == "$__A_LLVM_SHA256" ]] \
        || fDie "SHA-256 mismatch: expected $__A_LLVM_SHA256, got $__A_ACTUAL_SHA"
    fLogOk "SHA-256 matches pinned value"
}


# --------------------------
# @fExtractSources
# @description Safely extract only compiler-rt/lib/fuzzer and
#   FuzzedDataProvider.h: reject absolute paths and ".." anywhere in the
#   archive, links and special files in the extracted subtree, don't restore
#   owners, and re-check file types after extraction.
#
# @noargs
#
# @set __A_SRC Extraction root.
# @set __A_FUZZ_SRC libFuzzer source directory.
# @set __A_WANT_FUZZER Archive path of the libFuzzer directory.
# @set __A_WANT_HDR Archive path of FuzzedDataProvider.h.
# @set __A_SOURCES libFuzzer .cpp files (sorted).
# @stderr Progress log.
# @exitcode 0 Sources extracted.
# @exitcode 1 Unsafe archive or sources missing (script terminates via fDie).

fExtractSources() {

    local __0_TOP __0_FILE
    __0_TOP="llvm-project-${__A_LLVM_VERSION}.src"
    __A_WANT_FUZZER="$__0_TOP/compiler-rt/lib/fuzzer"
    __A_WANT_HDR="$__0_TOP/compiler-rt/include/fuzzer/FuzzedDataProvider.h"

    fLogInfo "inspecting archive members"
    tar -tvf "$__A_TARBALL" > "$__A_WORK/listing"
    tar -tf  "$__A_TARBALL" > "$__A_WORK/names"
    if grep -Eq '(^/|(^|/)\.\.(/|$))' "$__A_WORK/names"; then
        fDie "archive contains unsafe paths"
    fi
    if awk -v a="$__A_WANT_FUZZER" -v b="$__A_WANT_HDR" \
         '(index($0,a) || index($0,b)) && substr($1,1,1) !~ /[-d]/ {bad=1} END{exit !bad}' \
         "$__A_WORK/listing"; then
        fDie "archive has links/special files in the libFuzzer subtree"
    fi

    __A_SRC="$__A_WORK/src"
    mkdir "$__A_SRC"
    tar -xf "$__A_TARBALL" -C "$__A_SRC" --no-same-owner "$__A_WANT_FUZZER" "$__A_WANT_HDR"
    __A_FUZZ_SRC="$__A_SRC/$__A_WANT_FUZZER"
    [[ -z "$(find "$__A_SRC" ! -type f ! -type d -print -quit)" ]] \
        || fDie "unexpected file types after extraction"

    __A_SOURCES=()
    while IFS= read -r -d '' __0_FILE; do __A_SOURCES+=("$__0_FILE"); done \
        < <(find "$__A_FUZZ_SRC" -maxdepth 1 -type f -name 'Fuzzer*.cpp' -print0 | sort -z)
    [[ ${#__A_SOURCES[@]} -gt 10 ]] || fDie "libFuzzer sources not found"
}

# ============================================================================
# Build
# ============================================================================

# --------------------------
# @fSetCompilerFlags
# @description Define the hardened compiler flags shared by all targets and
#   make builds reproducible.
#
# @noargs
#
# @set __A_COMMON_FLAGS Common compiler flags.
# @set SOURCE_DATE_EPOCH 0 (exported; read by the toolchain).
# @exitcode 0 Always.

fSetCompilerFlags() {

    export SOURCE_DATE_EPOCH=0
    __A_COMMON_FLAGS=(
        -std=c++17 -O2 -g
        -fPIC
        -fno-omit-frame-pointer
        -fvisibility=hidden              # only ATTRIBUTE_INTERFACE symbols are exported
        -fstack-protector-strong
        -D_FORTIFY_SOURCE=2
        -fno-sanitize=all                # libFuzzer itself must not be instrumented
        -Wall -Wformat -Wformat-security
        -ffile-prefix-map="$__A_SRC"=.   # don't leak build paths into debug info
        -I"$__A_FUZZ_SRC"
    )
}


# --------------------------
# @fMakeArchive
# @description Create a deterministic static library (fixed timestamps, uid,
#   gid and modes) with Apple libtool or llvm-ar.
#
# @arg $1 string Archiver: "apple" (xcrun libtool) or path to llvm-ar.
# @arg $2 string Output .a path.
# @arg $@ string Object files (remaining arguments).
#
# @exitcode 0 Archive created.
# @exitcode >0 Archiver failed.

fMakeArchive() {

    local __IN_ARCHIVER="$1" __IN_OUT="$2"; shift 2
    rm -f -- "$__IN_OUT"
    case "$__IN_ARCHIVER" in
        apple) xcrun libtool -static -D -no_warning_for_no_symbols -o "$__IN_OUT" "$@" ;;
        *)     "$__IN_ARCHIVER" rcsD "$__IN_OUT" "$@" ;;
    esac
}

# --------------------------
# @fBuildTarget
# @description Compile all libFuzzer sources for one target in parallel
#   (bash 3.2-safe job queue), then create libFuzzer.a (with main) and
#   libFuzzerNoMain.a (without main, for LLVMFuzzerRunDriver) and copy
#   FuzzedDataProvider.h. The destination is emptied first.
#
# @arg $1 string Target name.
# @arg $2 string Absolute path of the C++ compiler.
# @arg $3 string Archiver for fMakeArchive ("apple" or path to llvm-ar).
# @arg $@ string Target-specific compiler flags (remaining arguments).
#
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 Target built.
# @exitcode 1 Compile or archive failure (script terminates via fDie).

fBuildTarget() {

    local __IN_NAME="$1" __IN_CXX="$2" __IN_ARCHIVER="$3"; shift 3
    local -a __IN_FLAGS=("$@")
    local __0_OBJ_DIR="$__A_WORK/obj/$__IN_NAME" __0_DST
    local -a __0_PIDS=() __0_OBJS=() __0_NOMAIN=()
    local __0_HEAD=0 __0_FAILED=0 __0_JOBS __0_SRC_FILE __0_OBJ

    __0_DST="$__A_OUT_DIR/$(fOutSubdir "$__IN_NAME")"
    rm -rf -- "$__0_DST"
    mkdir -p "$__0_OBJ_DIR" "$__0_DST/lib" "$__0_DST/include/fuzzer"
    [[ -x "$__IN_CXX" ]] || fDie "compiler not executable: $__IN_CXX"

    fLogInfo "[$__IN_NAME] compiling ${#__A_SOURCES[@]} files with $("$__IN_CXX" --version | head -n1)"
    __0_JOBS="$(fNumJobs)"
    for __0_SRC_FILE in "${__A_SOURCES[@]}"; do
        __0_OBJ="$__0_OBJ_DIR/$(basename "${__0_SRC_FILE%.cpp}").o"
        __0_OBJS+=("$__0_OBJ")
        "$__IN_CXX" "${__A_COMMON_FLAGS[@]}" "${__IN_FLAGS[@]}" -c "$__0_SRC_FILE" -o "$__0_OBJ" &
        __0_PIDS+=($!)
        if [[ $(( ${#__0_PIDS[@]} - __0_HEAD )) -ge $__0_JOBS ]]; then
            wait "${__0_PIDS[$__0_HEAD]}" || __0_FAILED=1
            __0_HEAD=$((__0_HEAD + 1))
            if [[ $__0_FAILED -ne 0 ]]; then fStopJobs; fDie "[$__IN_NAME] compile failed"; fi
        fi
    done
    while [[ $__0_HEAD -lt ${#__0_PIDS[@]} ]]; do
        wait "${__0_PIDS[$__0_HEAD]}" || __0_FAILED=1
        __0_HEAD=$((__0_HEAD + 1))
    done
    if [[ $__0_FAILED -ne 0 ]]; then fDie "[$__IN_NAME] compile failed"; fi

    for __0_OBJ in "${__0_OBJS[@]}"; do
        if [[ "$__0_OBJ" != */FuzzerMain.o ]]; then __0_NOMAIN+=("$__0_OBJ"); fi
    done
    fMakeArchive "$__IN_ARCHIVER" "$__0_DST/lib/libFuzzer.a"       "${__0_OBJS[@]}"
    fMakeArchive "$__IN_ARCHIVER" "$__0_DST/lib/libFuzzerNoMain.a" "${__0_NOMAIN[@]}"
    install -m 0644 "$__A_SRC/$__A_WANT_HDR" "$__0_DST/include/fuzzer/"
    fLogOk "[$__IN_NAME] -> $__0_DST/lib"
}


# --------------------------
# @fBuildApple
# @description Build one Apple target with the Xcode toolchain and SDK
#   resolved through xcrun.
#
# @arg $1 string Target name.
# @arg $2 string SDK name (iphoneos, iphonesimulator, macosx).
# @arg $3 string Target triple incl. deployment version
#   (e.g. arm64-apple-ios14.0-simulator).
#
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 Target built.
# @exitcode 1 SDK missing or build failed (script terminates via fDie).

fBuildApple() {

    local __IN_NAME="$1" __IN_SDK="$2" __IN_TRIPLE="$3"
    local __0_CXX __0_SYSROOT
    fNeed xcrun
    __0_CXX="$(xcrun --sdk "$__IN_SDK" --find clang++)"
    __0_SYSROOT="$(xcrun --sdk "$__IN_SDK" --show-sdk-path)"
    [[ -d "$__0_SYSROOT" ]] || fDie "SDK $__IN_SDK not found (is Xcode installed?)"
    fBuildTarget "$__IN_NAME" "$__0_CXX" apple \
        -target "$__IN_TRIPLE" -isysroot "$__0_SYSROOT" -arch arm64
}


# --------------------------
# @fBuildAndroid
# @description Build one Android target with the NDK's clang++ and llvm-ar.
#
# @arg $1 string Target name.
# @arg $2 string Triple without API level (e.g. aarch64-linux-android).
# @arg $@ string Extra ABI-specific compiler flags (remaining arguments).
#
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 Target built.
# @exitcode 1 NDK unusable or build failed (script terminates via fDie).

fBuildAndroid() {

    local __IN_NAME="$1" __IN_TRIPLE="$2"; shift 2
    fCheckNdk
    fBuildTarget "$__IN_NAME" "$__A_NDK_BIN/clang++" "$__A_NDK_BIN/llvm-ar" \
        --target="${__IN_TRIPLE}${__A_ANDROID_API}" "$@"
}


# --------------------------
# @fBuildAll
# @description Create the output directory and build every selected target.
#
# @noargs
#
# @set __A_OUT_DIR Canonical (symlink-resolved) output directory.
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 All targets built.
# @exitcode 1 A target failed (script terminates via fDie).

fBuildAll() {

    local __0_TARGET
    mkdir -p "$__A_OUT_DIR"
    __A_OUT_DIR="$(cd -P -- "$__A_OUT_DIR" && pwd)"
    for __0_TARGET in "${__A_TARGETS[@]}"; do
        case "$__0_TARGET" in
            ios-arm64)
                fBuildApple "$__0_TARGET" iphoneos "arm64-apple-ios${__A_IOS_MIN}" ;;
            ios-sim-arm64)
                fBuildApple "$__0_TARGET" iphonesimulator "arm64-apple-ios${__A_IOS_MIN}-simulator" ;;
            macos-arm64)
                fBuildApple "$__0_TARGET" macosx "arm64-apple-macos${__A_MACOS_MIN}" ;;
            android-arm64-v8a)
                # PAC + BTI, stack probes
                fBuildAndroid "$__0_TARGET" aarch64-linux-android \
                    -mbranch-protection=standard -fstack-clash-protection ;;
            android-armeabi-v7a)
                # clang has no stack-clash protection for 32-bit ARM, so it is not passed.
                fBuildAndroid "$__0_TARGET" armv7a-linux-androideabi \
                    -mthumb -mfpu=neon -mfloat-abi=softfp ;;
        esac
    done
}


# --------------------------
# @fWriteBuildInfo
# @description Write BUILD_INFO.txt: build provenance (LLVM version, tarball
#   hash, signing key, NDK, deployment targets), the platform -> folder map
#   and the SHA-256 of every file produced in this run.
#
# @noargs
#
# @stderr Final log line.
# @exitcode 0 File written.

fWriteBuildInfo() {

    local __0_INFO="$__A_OUT_DIR/BUILD_INFO.txt" __0_TARGET __0_DIR __0_FILE
    {
        echo "libFuzzer build"
        echo "==============="
        echo "built:            $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "host:             $(uname -sm)"
        echo "llvm version:     $__A_LLVM_VERSION"
        echo "source tarball:   $__A_TARNAME"
        echo "tarball sha256:   $__A_ACTUAL_SHA"
        echo "signed by key:    $__A_SIGNER (OpenPGP signature verified)"
        if [[ -n "$__A_NDK_BIN" ]]; then
            echo "android ndk:      $__A_NDK_REV (API $__A_ANDROID_API)"
        fi
        echo "ios min:          $__A_IOS_MIN"
        echo "macos min:        $__A_MACOS_MIN"
        echo
        echo "Platforms"
        echo "---------"
        for __0_TARGET in "${__A_TARGETS[@]}"; do
            printf '%-22s -> %s\n' "$__0_TARGET" "$(fOutSubdir "$__0_TARGET")"
        done
        echo
        echo "SHA-256 of files"
        echo "----------------"
        echo "(verify: cd <this dir> && grep -E '^[0-9a-f]{64}  ' BUILD_INFO.txt | shasum -a 256 -c)"
        for __0_TARGET in "${__A_TARGETS[@]}"; do
            __0_DIR="$(fOutSubdir "$__0_TARGET")"
            while IFS= read -r -d '' __0_FILE; do
                printf '%s  %s\n' "$(fSha256Of "$__0_FILE")" "${__0_FILE#"$__A_OUT_DIR"/}"
            done < <(find "$__A_OUT_DIR/$__0_DIR" -type f -print0 | sort -z)
        done
    } > "$__0_INFO"
    fLogOk "done. artifacts in $__A_OUT_DIR (see BUILD_INFO.txt)"
}


# ============================================================================
# Main
# ============================================================================

# --------------------------
# @fMain
# @description Entry point: parse arguments, discover toolchains, download and
#   verify the LLVM sources, build all selected targets and write
#   BUILD_INFO.txt.
#
# @arg $@ string Command-line arguments (see --help).
#
# @stdout Help text for -h/--help.
# @stderr Progress log and diagnostics.
# @exitcode 0 Build succeeded.
# @exitcode 1 Any failure.
# @exitcode 2 No SHA-256 pinned yet (hash printed for review).

fMain() {

    fParseArgs "$@"
    fValidateConfig
    fResolveAndroidEnv
    fFindNdk
    fSelectTargets
    fPreflight
    fFindGpg
    fCreateWorkDir
    fFetchSources
    fImportReleaseKeys
    fVerifySignature
    fVerifyChecksum
    fExtractSources
    fSetCompilerFlags
    fBuildAll
    fWriteBuildInfo
}

fMain "$@"
