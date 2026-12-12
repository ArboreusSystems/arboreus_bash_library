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
#   * libFuzzer is built as upstream builds it, WITHOUT hardening flags (no
#     stack protector, FORTIFY, PAC/BTI or stack-clash protection), for full
#     fuzzing functionality: -O2 -g, frame pointers kept (stack traces),
#     libFuzzer itself not instrumented (-fno-sanitize=all), -fPIC so it links
#     into Android .so files. Both libFuzzer.a (with main) and
#     libFuzzerNoMain.a (LLVMFuzzerRunDriver) plus FuzzedDataProvider.h are
#     produced and archived deterministically; BUILD_INFO.txt records
#     provenance + SHA-256 of every produced artifact.
#   * Each target folder may hold only lib/*.a and headers (checked).
#
# Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors.
# Compiler output goes to one log per source file in the work directory and
# is shown on failure. curl shows its own progress.
#
# Output layout:
#   <output-dir>/
#     BUILD_INFO.txt
#     android/arm64-v8a/{lib,include}    android/armeabi-v7a/{lib,include}
#     ios/{lib,include}                  ios-simulator/{lib,include}
#     macos/{lib,include}
#   (architecture sub-folders only for Android; Apple targets are arm64)
#   lib/libFuzzer.a (with main)  lib/libFuzzerNoMain.a  include/fuzzer/FuzzedDataProvider.h
#
# Usage:
#   ./build_libfuzzer.sh [options] [platform ...]
#
# Options (each value may be given as "--opt VALUE" or "--opt=VALUE"):
#   --out DIR              output directory (default: ./Build)
#                          (aliases: -o, --output-dir, --output, --out-dir)
#   --work DIR             parent folder of the private temporary work directory
#                          (default: $TMPDIR or /tmp; removed after the build)
#   --ndk DIR              Android NDK (r26+); when not given, the newest NDK in
#                          $ANDROID_HOME/ndk/<version> is used
#   --api N                minimum Android API level (default 24, or ANDROID_API)
#   -p, --platform LIST    platform(s) to build; repeatable and/or comma-
#                          separated. Without any platform, ALL are built.
#   -t, --tarball FILE     use an already-downloaded
#                          llvm-project-<ver>.src.tar.xz (FILE.sig must sit
#                          next to it); still fully verified
#   -k, --keys FILE        OpenPGP key file (ASCII-armored) instead of fetching
#                          keys; signatures are still checked against the
#                          pinned fingerprints
#   --no-shell-probe       never read ANDROID_HOME from your login shell's
#                          startup files (implied when CI is set)
#   -h, --help             help
#
# Platforms (targets):
#   ios                   iOS device arm64         -> <out>/ios          (alias: ios-arm64)
#   ios-simulator         iOS Simulator arm64      -> <out>/ios-simulator
#                                                     (aliases: ios-sim, ios-sim-arm64)
#   macos                 macOS arm64              -> <out>/macos        (alias: macos-arm64)
#   android               android-arm64-v8a + android-armeabi-v7a
#   android-arm64-v8a     Android arm64-v8a        -> <out>/android/arm64-v8a   (alias: arm64-v8a)
#   android-armeabi-v7a   Android armeabi-v7a      -> <out>/android/armeabi-v7a (alias: armeabi-v7a)
#   groups: all, apple (ios + ios-simulator + macos)
#
# Examples:
#   ./build_libfuzzer.sh                                # everything
#   ./build_libfuzzer.sh --out ~/fuzz/libs              # everything, custom dir
#   ./build_libfuzzer.sh -p android -o out              # both Android ABIs
#   ./build_libfuzzer.sh --platform=ios,ios-simulator   # iOS device + simulator
#   ./build_libfuzzer.sh macos android-arm64-v8a        # positional also works
#   ./build_libfuzzer.sh android --ndk ~/ndk/27.2.12479018
#
# Environment (only these variables survive the environment scrub):
#   ANDROID_HOME                         Android SDK; when no --ndk is given, its
#                                        newest ndk/<ver> is used. If ANDROID_HOME
#                                        is not set in the calling shell, it is
#                                        read from "launchctl getenv" (macOS) and
#                                        then from your login shell's startup
#                                        files (~/.zprofile, ~/.zshrc, ...)
#   DEVELOPER_DIR                        Xcode to use (default: xcode-select)
#   LLVM_VERSION, LLVM_SHA256            override the pinned release / hash
#   ANDROID_API                          min Android API level (default 24)
#   IOS_MIN, MACOS_MIN                   deployment targets (default 14.0 / 11.0)
#   JOBS                                 parallel compile jobs
#   GPG                                  absolute path to gpg, if not in a
#                                        standard location
#   CI                                   when set (as on GitHub Actions, GitLab,
#                                        ...), shell startup files are never read;
#                                        pass --ndk or ANDROID_HOME explicitly in CI
#
# With no platform given, ALL platforms are built (on Linux: Android only);
# a missing toolchain is an error, never a silent skip.
# =============================================================================
#
# Naming conventions used in this file:
#   __A_NAME    global variable (UPPERCASE)
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __O_NAME    function-scope (local) variable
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

	local -a __IN_ARGS=("$@")
	local -a __O_KEEP=()
	local __O_VAR
	if [[ -n "${__A_CLEAN_ENV:-}" ]]; then return 0; fi
	for __O_VAR in SHELL GPG ANDROID_HOME \
				   DEVELOPER_DIR LLVM_VERSION LLVM_SHA256 \
				   ANDROID_API IOS_MIN MACOS_MIN JOBS TMPDIR TERM CI; do
		# "set" includes set-but-empty, so LLVM_SHA256= can clear the pinned hash.
		if [[ -n "${!__O_VAR+x}" ]]; then __O_KEEP+=("${__O_VAR}=${!__O_VAR}"); fi
	done
	exec /usr/bin/env -i \
		__A_CLEAN_ENV=1 \
		HOME="${HOME:?HOME is not set}" \
		PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/local/MacGPG2/bin" \
		LC_ALL=C LANG=C \
		"${__O_KEEP[@]}" \
		/bin/bash "$0" ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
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

# Android NDK given with --ndk (empty: taken from ANDROID_HOME).
__A_NDK_ARG=""
# Android SDK variable (may be completed later from launchctl / shell config).
__A_ANDROID_HOME="${ANDROID_HOME:-}"
__A_ANDROID_VARS="ANDROID_HOME"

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
# @fNow
# @description Print the current time as UNIX milliseconds followed by the
#   local time of day: "1797058792123 (01:12:32)". Uses GNU date (%3N) when
#   available, else perl Time::HiRes (macOS), else whole seconds * 1000.
#
# @stdout Timestamp text (no newline).
# @exitcode 0 Always.

fNow() {

	local __O_T
	local __O_RE='^[0-9]{13} [0-9]{2}:[0-9]{2}:[0-9]{2}$'
	__O_T="$(date '+%s%3N %H:%M:%S' 2>/dev/null || true)"
	if [[ "${__O_T}" =~ ${__O_RE} ]]; then
		printf '%s (%s)' "${__O_T% *}" "${__O_T#* }"
		return 0
	fi
	__O_T="$(perl -MTime::HiRes=time -MPOSIX=strftime \
		-e '$t = time; printf "%d %s", $t * 1000, strftime("%H:%M:%S", localtime($t))' 2>/dev/null || true)"
	if [[ "${__O_T}" =~ ${__O_RE} ]]; then
		printf '%s (%s)' "${__O_T% *}" "${__O_T#* }"
		return 0
	fi
	__O_T="$(date '+%s %H:%M:%S')"
	printf '%s000 (%s)' "${__O_T% *}" "${__O_T#* }"
}


# --------------------------
# @fPrint
# @description Print a log line without colors:
#   "<UNIX ms> (<HH:MM:SS>) [STATUS] message". A message with several lines
#   gives one such line per message line.
#
# @arg $1 string Status: OK, INFO, WARN or ERROR (padded to 5 characters).
# @arg $@ string Message text (from $2 on).
#
# @stdout The formatted log line(s).
# @exitcode 0 Always.

fPrint() {

	local __IN_STATUS="$1"
	shift
	local -a __IN_MESSAGE=("$@")
	local IFS=' '
	local __O_NOW __O_LINE
	__O_NOW="$(fNow)"
	while IFS= read -r __O_LINE; do
		printf '%s [%-5s] %s\n' "${__O_NOW}" "${__IN_STATUS}" "${__O_LINE}"
	done <<< "${__IN_MESSAGE[*]:-}"
}


# --------------------------
# @fLog
# @description Print an informational progress message ([INFO ]).
#
# @arg $@ string Message text.
#
# @stdout The formatted log line.
# @exitcode 0 Always.

fLog() {

	local -a __IN_MESSAGE=("$@")
	fPrint INFO ${__IN_MESSAGE[@]+"${__IN_MESSAGE[@]}"}
}


# --------------------------
# @fOk
# @description Print a success message ([OK   ]).
#
# @arg $@ string Message text.
#
# @stdout The formatted log line.
# @exitcode 0 Always.

fOk() {

	local -a __IN_MESSAGE=("$@")
	fPrint OK ${__IN_MESSAGE[@]+"${__IN_MESSAGE[@]}"}
}


# --------------------------
# @fWarn
# @description Print a warning ([WARN ]).
#
# @arg $@ string Message text.
#
# @stderr The formatted log line.
# @exitcode 0 Always.

fWarn() {

	local -a __IN_MESSAGE=("$@")
	fPrint WARN ${__IN_MESSAGE[@]+"${__IN_MESSAGE[@]}"} >&2
}


# --------------------------
# @fDie
# @description Print an error ([ERROR]) and terminate the script.
#
# @arg $@ string Message text.
#
# @stderr The formatted log line.
# @exitcode 1 Always (the script exits).

fDie() {

	local -a __IN_MESSAGE=("$@")
	fPrint ERROR ${__IN_MESSAGE[@]+"${__IN_MESSAGE[@]}"} >&2
	exit 1
}


trap 'fDie "failed at line ${LINENO}: ${BASH_COMMAND}"' ERR


# --------------------------
# @fVerifyStaticOnly
# @description Check that a target's output holds ONLY static libraries and
#   headers: every file must be lib/*.a (a real "!<arch>" archive) or a
#   header under include/ (.h, .hpp, .hh, .inc, .def). Shared libraries
#   (.so, .dylib), frameworks, .la/.pc/CMake files or anything else stop the
#   build. At least one static library must exist. Documentation files the
#   script writes itself may be allowed by name (plain text only).
#
# @arg $1 string Output folder of the target (holds lib/ and include/).
# @arg $2 string Target label used in messages.
# @arg $3 string Optional: space-separated paths, relative to $1, of the
#   script's own text files allowed next to lib/ and include/.
#
# @stdout Summary line (fOk).
# @stderr The offending files (fDie).
# @exitcode 0 Static libraries and headers only.
# @exitcode 1 Anything else found, or no static library (script terminates via fDie).

fVerifyStaticOnly() {

	local __IN_PREFIX="$1" __IN_LABEL="$2" __IN_ALLOWED="${3:-}"
	local __O_FILE __O_REL __O_BAD="" __O_LIBS=0 __O_HDRS=0
	[[ -d "${__IN_PREFIX}" ]] || fDie "[${__IN_LABEL}] output folder missing: ${__IN_PREFIX}"
	while IFS= read -r __O_FILE; do
		__O_REL="${__O_FILE#"${__IN_PREFIX}"/}"
		case " ${__IN_ALLOWED} " in
			*" ${__O_REL} "*)
				if [[ ! -L "${__O_FILE}" ]] && LC_ALL=C grep -Iq . "${__O_FILE}"; then
					continue
				fi
				;;
		esac
		case "${__O_REL}" in
			lib/*/*)
				__O_BAD="${__O_BAD} ${__O_REL}" ;;
			lib/*.a)
				if [[ -L "${__O_FILE}" || "$(head -c 7 "${__O_FILE}")" != '!<arch>' ]]; then
					__O_BAD="${__O_BAD} ${__O_REL}(not-a-static-archive)"
				else
					__O_LIBS=$(( __O_LIBS + 1 ))
				fi
				;;
			include/*.h|include/*.hpp|include/*.hh|include/*.inc|include/*.def)
				__O_HDRS=$(( __O_HDRS + 1 )) ;;
			*)
				__O_BAD="${__O_BAD} ${__O_REL}" ;;
		esac
	done < <(find "${__IN_PREFIX}" \( -type f -o -type l \) | LC_ALL=C sort)
	while IFS= read -r __O_FILE; do
		__O_BAD="${__O_BAD} ${__O_FILE#"${__IN_PREFIX}"/}/"
	done < <(find "${__IN_PREFIX}" -type d \( -name '*.framework' -o -name '*.xcframework' \) | LC_ALL=C sort)
	[[ -z "${__O_BAD}" ]] \
		|| fDie "[${__IN_LABEL}] output must hold only static libraries and headers, found:${__O_BAD}"
	(( __O_LIBS > 0 )) || fDie "[${__IN_LABEL}] no static library (lib/*.a) in ${__IN_PREFIX}"
	fOk "[${__IN_LABEL}] static only: static libraries ${__O_LIBS}, headers ${__O_HDRS}"
}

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

	local -a __IN_ITEMS=("$@")
	local IFS=' '; printf '%s' "${__IN_ITEMS[*]:-}";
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
	local -a __IN_ARGS=("$@")
	local __O_ITEM
	for __O_ITEM in ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}; do
		if [[ "$__O_ITEM" == "$__IN_VALUE" ]]; then return 0; fi
	done
	return 1
}


# --------------------------
# @fOutSubdir
# @description Map a target name to its output sub-directory. Only Android
#   has an architecture sub-folder (android-arm64-v8a -> android/arm64-v8a);
#   Apple targets are arm64 only (ios-arm64 -> ios).
#
# @arg $1 string Target name (one of __A_ALL_TARGETS).
#
# @stdout Relative output directory.
# @exitcode 0 Known target.
# @exitcode 1 Unknown target (script terminates via fDie).

fOutSubdir() {

	local __IN_TARGET="$1"
	case "$__IN_TARGET" in
		ios-arm64)           echo "ios" ;;
		ios-sim-arm64)       echo "ios-simulator" ;;
		macos-arm64)         echo "macos" ;;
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
	local __O_HINT=""
	if command -v "$__IN_TOOL" >/dev/null 2>&1; then return 0; fi
	if [[ "$__A_HOST_OS" == Darwin ]]; then
		case "$__IN_TOOL" in gpg) __O_HINT=" (install: brew install gnupg)" ;; esac
	else
		case "$__IN_TOOL" in gpg) __O_HINT=" (install: apt-get install gnupg / dnf install gnupg2)" ;; esac
	fi
	fDie "required tool not found: $__IN_TOOL$__O_HINT"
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
#   @noargs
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
# @exitcode 1 On error (script terminates via fDie).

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
# @arg $1 string Platform (ios-arm64, ...) or group (all, apple, ios, ios-sim, macos, android,
#   arm64-v8a, armeabi-v7a).
#
# @set __A_REQ_PLATFORMS Requested platforms (appended).
# @stderr Log lines and errors (fLog* / fDie).
# @exitcode 0 Platform accepted.
# @exitcode 1 Unknown platform (script terminates via fDie).

fAddPlatform() {

	local __IN_PLATFORM="$1"
	case "$__IN_PLATFORM" in
	all)                          __A_REQ_PLATFORMS+=("${__A_ALL_TARGETS[@]}") ;;
	apple)                        __A_REQ_PLATFORMS+=(ios-arm64 ios-sim-arm64 macos-arm64) ;;
	ios)                          __A_REQ_PLATFORMS+=(ios-arm64) ;;
	ios-sim|ios-simulator|iossim) __A_REQ_PLATFORMS+=(ios-sim-arm64) ;;
	macos|osx)                    __A_REQ_PLATFORMS+=(macos-arm64) ;;
	android)                      __A_REQ_PLATFORMS+=(android-arm64-v8a android-armeabi-v7a) ;;
	arm64-v8a)                    __A_REQ_PLATFORMS+=(android-arm64-v8a) ;;
	armeabi-v7a)                  __A_REQ_PLATFORMS+=(android-armeabi-v7a) ;;
	*)
		fInList "$__IN_PLATFORM" "${__A_ALL_TARGETS[@]}" \
			|| fDie "unknown platform '$__IN_PLATFORM' (valid: ios ios-simulator macos android" \
				"android-arm64-v8a android-armeabi-v7a all apple)"
			__A_REQ_PLATFORMS+=("$__IN_PLATFORM")
		;;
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
	local __O_ITEMS __O_ITEM
	__O_ITEMS="$(printf '%s' "$__IN_LIST" | tr ', ' '\n\n')"
	for __O_ITEM in $__O_ITEMS; do fAddPlatform "$__O_ITEM"; done
}


# --------------------------
# @fParseArgs
# @description Parse command-line options and positional platforms.
#
# @arg $@ string Command-line arguments (see --help).
#
# @set __A_OUT_DIR Output directory (with ~ expanded).
# @set __A_NDK_ARG Android NDK given with --ndk (with ~ expanded).
# @set __A_TMP_ROOT Parent of the temporary work directory (--work).
# @set __A_ANDROID_API Minimum Android API level (--api).
# @set __A_TARBALL_IN Pre-downloaded tarball path (optional).
# @set __A_KEYFILE_IN OpenPGP key file path (optional).
# @set __A_REQ_PLATFORMS Requested platforms.
# @set __A_SHELL_PROBE 0 with --no-shell-probe.
# @stdout Help text for -h/--help.
# @exitcode 0 Arguments valid.
# @exitcode 1 Invalid arguments (script terminates via fDie).

fParseArgs() {

	local -a __IN_ARGS=("$@")
	local __O_ARG __O_VALUE __O_I=0 __O_ONLY_PLATFORMS=0
	while (( __O_I < ${#__IN_ARGS[@]} )); do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		if (( __O_ONLY_PLATFORMS )); then
			fAddPlatformList "$__O_ARG"
			__O_I=$(( __O_I + 1 ))
			continue
		fi
		case "$__O_ARG" in
			--*=*)
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%%=*}"
				;;
			-o|--out|--output-dir|--output|--out-dir|--work|--ndk|--api|-p|--platform|--platforms|-t|--tarball|-k|--keys)
				(( __O_I + 1 < ${#__IN_ARGS[@]} )) || fDie "option $__O_ARG needs a value"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "$__O_ARG" in
			-o|--out|--output-dir|--output|--out-dir) __A_OUT_DIR="$__O_VALUE" ;;
			--ndk)                                    __A_NDK_ARG="$__O_VALUE" ;;
			--work)                                   __A_TMP_ROOT="$__O_VALUE" ;;
			--api)                                    __A_ANDROID_API="$__O_VALUE" ;;
			-p|--platform|--platforms)                fAddPlatformList "$__O_VALUE" ;;
			-t|--tarball)                             __A_TARBALL_IN="$__O_VALUE" ;;
			-k|--keys)                                __A_KEYFILE_IN="$__O_VALUE" ;;
			--no-shell-probe)                         __A_SHELL_PROBE=0 ;;
			-h|--help)                                fUsage 0 ;;
			--)                                       __O_ONLY_PLATFORMS=1 ;;
			-*)                                       fDie "unknown option: ${__IN_ARGS[__O_I]} (see --help)" ;;
			*)                                        fAddPlatformList "$__O_ARG" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done
	[[ -n "$__A_OUT_DIR" ]] || fDie "output directory must not be empty"
	# "--out=~/x" is not tilde-expanded by the shell; do it here.
	case "$__A_OUT_DIR" in
		"~")   __A_OUT_DIR="$HOME" ;;
		"~/"*) __A_OUT_DIR="$HOME/${__A_OUT_DIR#\~/}" ;;
	esac
	case "$__A_NDK_ARG" in
		"~")   __A_NDK_ARG="$HOME" ;;
		"~/"*) __A_NDK_ARG="$HOME/${__A_NDK_ARG#\~/}" ;;
	esac
	case "$__A_TMP_ROOT" in
		"~")   __A_TMP_ROOT="$HOME" ;;
		"~/"*) __A_TMP_ROOT="$HOME/${__A_TMP_ROOT#\~/}" ;;
	esac
	[[ -n "$__A_TMP_ROOT" ]] || fDie "work directory must not be empty"
	mkdir -p -- "$__A_TMP_ROOT" || fDie "cannot create work directory: $__A_TMP_ROOT"
}


# --------------------------
# @fValidateConfig
# @description Refuse to run as root and validate the configuration values
#   (version, API level, deployment targets, pinned hash format).
#   @noargs
#
# @stderr Log lines and errors (fLog* / fDie).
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
	local __O_GLOBAL="__A_${__IN_NAME}"
	if [[ -z "${!__O_GLOBAL:-}" ]] && fIsValidDir "$__IN_VALUE"; then
		printf -v "$__O_GLOBAL" '%s' "$__IN_VALUE"
		fLog "$__IN_NAME=$__IN_VALUE (from $__IN_SOURCE)"
	fi
	return 0
}


# --------------------------
# @fAnyAndroidVarSet
# @description Check whether the Android SDK variable (ANDROID_HOME) is set.
#   @noargs
#
# @exitcode 0 At least one is set.
# @exitcode 1 None is set.

fAnyAndroidVarSet() {

	local __O_NAME __O_GLOBAL
	for __O_NAME in $(printf '%s' "$__A_ANDROID_VARS" | tr ' ' '\n'); do
		__O_GLOBAL="__A_${__O_NAME}"
		if [[ -n "${!__O_GLOBAL:-}" ]]; then return 0; fi
	done
	return 1
}


# --------------------------
# @fNeedsAndroid
# @description Check whether the requested platforms include Android (no
#   explicit platform means all platforms, which includes Android).
#   @noargs
#
# @exitcode 0 Android is needed.
# @exitcode 1 Android is not needed.

fNeedsAndroid() {

	local __O_TARGET
	if [[ ${#__A_REQ_PLATFORMS[@]} -eq 0 ]]; then return 0; fi
	for __O_TARGET in "${__A_REQ_PLATFORMS[@]}"; do
		case "$__O_TARGET" in android-*) return 0 ;; esac
	done
	return 1
}


# --------------------------
# @fProbeLoginShell
# @description Read ANDROID_HOME from the user's login shell
#   configuration (~/.zprofile, ~/.zshrc, ~/.bash_profile, ...). Only a shell
#   listed in /etc/shells is used; it runs with an empty environment, no stdin
#   and a 15 s time limit. Only tagged printf output is parsed; nothing is
#   evaluated by this script.
#   @noargs
#
# @set __A_ANDROID_HOME When found in the shell configuration.
# @stderr Log lines for accepted values.
# @exitcode 0 Always (missing values are not an error here).

fProbeLoginShell() {

	local __O_OUT __O_CMD __O_PID __O_WATCHDOG __O_LINE __O_KV __O_NAME __O_VALUE
	if [[ "$__A_USER_SHELL" != /* || ! -x "$__A_USER_SHELL" ]]; then return 0; fi
	if ! grep -Fxq -- "$__A_USER_SHELL" /etc/shells 2>/dev/null; then return 0; fi

	__O_OUT="$(mktemp "$__A_TMP_ROOT/lfenv.XXXXXXXX")"
	# Runs inside the user's shell, not here.
	__O_CMD='for __O_V in '"$__A_ANDROID_VARS"'; do '
	__O_CMD+='eval "__O_X=\${$__O_V:-}"; '
	__O_CMD+='printf "\n__LFENV__%s=%s\n" "$__O_V" "$__O_X"; '
	__O_CMD+='done'
	/usr/bin/env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" TERM=dumb \
		PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
		"$__A_USER_SHELL" -l -i -c "$__O_CMD" </dev/null >"$__O_OUT" 2>/dev/null &
	__O_PID=$!
	( sleep 15; kill "$__O_PID" 2>/dev/null ) >/dev/null 2>&1 &
	__O_WATCHDOG=$!
	wait "$__O_PID" 2>/dev/null || true
	pkill -P "$__O_WATCHDOG" 2>/dev/null || true   # its sleep
	kill "$__O_WATCHDOG" 2>/dev/null || true
	wait "$__O_WATCHDOG" 2>/dev/null || true

	while IFS= read -r __O_LINE; do
		case "$__O_LINE" in
			__LFENV__*=*)
				__O_KV="${__O_LINE#__LFENV__}"
				__O_NAME="${__O_KV%%=*}"
				__O_VALUE="${__O_KV#*=}"
				case " $__A_ANDROID_VARS " in
					*" $__O_NAME "*) fSetAndroidVar "$__O_NAME" "$__O_VALUE" "$__A_USER_SHELL config" ;;
				esac ;;
		esac
	done < "$__O_OUT"
	rm -f -- "$__O_OUT"
	return 0
}


# --------------------------
# @fResolveAndroidEnv
# @description When Android is needed, no --ndk was given and ANDROID_HOME is
#   not set in the calling shell, read it from launchctl (macOS) and then from
#   the user's login shell configuration. The latter runs the user's dotfiles, so
#   it is skipped with --no-shell-probe and whenever CI is set.
#   @noargs
#
# @set __A_ANDROID_HOME When found.
# @stderr Log lines for accepted values.
# @exitcode 0 Always.

fResolveAndroidEnv() {

	local __O_NAME
	if ! fNeedsAndroid || [[ -n "$__A_NDK_ARG" ]] || fAnyAndroidVarSet; then return 0; fi
	# 1) macOS launchd user environment (launchctl setenv ANDROID_HOME ...)
	if [[ "$__A_HOST_OS" == Darwin ]] && command -v launchctl >/dev/null 2>&1; then
		for __O_NAME in $(printf '%s' "$__A_ANDROID_VARS" | tr ' ' '\n'); do
			fSetAndroidVar "$__O_NAME" "$(launchctl getenv "$__O_NAME" 2>/dev/null || true)" "launchctl"
		done
	fi
	# 2) the user's login shell configuration (never in CI / when disabled)
	if ! fAnyAndroidVarSet; then
		if [[ $__A_SHELL_PROBE -eq 1 ]]; then
			fProbeLoginShell
		else
			fLog "not reading shell startup files (CI or --no-shell-probe); pass --ndk or set ANDROID_HOME"
		fi
	fi
	return 0
}


# --------------------------
# @fFindNdk
# @description Locate the Android NDK: the --ndk directory when given,
#   otherwise the newest $ANDROID_HOME/ndk/<version>.
#   @noargs
#
# @set __A_NDK NDK root directory, or empty when none was found.
# @exitcode 0 Always (a missing NDK is reported by fPreflight).

fFindNdk() {

	local __O_CAND
	__A_NDK="$__A_NDK_ARG"
	if [[ -z "$__A_NDK" && -n "$__A_ANDROID_HOME" && -d "$__A_ANDROID_HOME/ndk" ]]; then
		__O_CAND="$(find "$__A_ANDROID_HOME/ndk" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' -print \
					| awk -F/ '{print $NF "\t" $0}' \
					| sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 | cut -f2)"
		if [[ -n "$__O_CAND" && -f "$__O_CAND/source.properties" ]]; then
			__A_NDK="$__O_CAND"
		fi
	fi
	return 0
}


# --------------------------
# @fCheckNdk
# @description Validate the NDK once: it must exist, be r${__A_MIN_NDK_MAJOR}
#   or newer and contain clang++ and llvm-ar for this host.
#   @noargs
#
# @set __A_NDK Canonical (symlink-resolved) NDK path.
# @set __A_NDK_BIN NDK toolchain bin directory.
# @set __A_NDK_REV NDK revision string.
# @set __A_NDK_CHECKED 1 after the first successful check.
# @stderr Log line naming the NDK in use.
# @exitcode 0 NDK usable.
# @exitcode 1 NDK missing/unsupported (script terminates via fDie).

fCheckNdk() {

	local __O_MAJOR __O_TAG
	if [[ $__A_NDK_CHECKED -eq 1 ]]; then return 0; fi
	[[ -n "$__A_NDK" && -d "$__A_NDK" ]] || fDie "Android NDK not found. Install one (Android Studio > Settings >
  Languages & Frameworks > Android SDK > SDK Tools > NDK (Side by side)) and
  set ANDROID_HOME to the SDK, or pass --ndk /path/to/ndk"
	__A_NDK="$(cd -P -- "$__A_NDK" && pwd)"
	__A_NDK_REV="$(awk -F' *= *' '$1=="Pkg.Revision"{print $2}' "$__A_NDK/source.properties" 2>/dev/null || true)"
	__O_MAJOR="${__A_NDK_REV%%.*}"
	[[ "$__O_MAJOR" =~ ^[0-9]+$ && "$__O_MAJOR" -ge $__A_MIN_NDK_MAJOR ]] \
		|| fDie "NDK r$__A_MIN_NDK_MAJOR+ required (found '${__A_NDK_REV:-unknown}')"
	case "$__A_HOST_OS" in
		Linux)  __O_TAG=linux-x86_64 ;;
		Darwin) __O_TAG=darwin-x86_64 ;;   # universal binary, also on Apple Silicon
		*) fDie "unsupported host for NDK: $__A_HOST_OS" ;;
	esac
	__A_NDK_BIN="$__A_NDK/toolchains/llvm/prebuilt/$__O_TAG/bin"
	[[ -x "$__A_NDK_BIN/clang++" && -x "$__A_NDK_BIN/llvm-ar" ]] \
		|| fDie "NDK toolchain missing in $__A_NDK_BIN"
	fLog "using Android NDK $__A_NDK_REV at $__A_NDK"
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
#   @noargs
#
# @set __A_TARGETS Targets to build.
# @stderr Log lines with the platforms and output directory.
# @exitcode 0 Selection valid.
# @exitcode 1 Apple target on a non-macOS host (script terminates via fDie).

fSelectTargets() {

	local __O_TARGET
	__A_TARGETS=()
	if [[ ${#__A_REQ_PLATFORMS[@]} -eq 0 ]]; then
		if [[ "$__A_HOST_OS" == Darwin ]]; then
			__A_TARGETS=("${__A_ALL_TARGETS[@]}")
		else
			__A_TARGETS=(android-arm64-v8a android-armeabi-v7a)
			fWarn "not on macOS: building the Android platforms only"
		fi
	else
		for __O_TARGET in "${__A_ALL_TARGETS[@]}"; do
			if fInList "$__O_TARGET" "${__A_REQ_PLATFORMS[@]}"; then __A_TARGETS+=("$__O_TARGET"); fi
		done
	fi
	fLog "platforms: $(fJoin "${__A_TARGETS[@]}")"
	fLog "output dir: $__A_OUT_DIR"
	for __O_TARGET in "${__A_TARGETS[@]}"; do
		if [[ "$__O_TARGET" == ios-* || "$__O_TARGET" == macos-* ]]; then
			[[ "$__A_HOST_OS" == Darwin ]] || fDie "$__O_TARGET can only be built on macOS"
		fi
	done
}


# --------------------------
# @fPreflight
# @description Check required tools and every selected toolchain before the
#   large download, so that a missing NDK or SDK fails immediately.
#   @noargs
#
# @stderr Log lines and errors (fLog* / fDie).
# @exitcode 0 Everything required is present.
# @exitcode 1 Something is missing (script terminates via fDie).

fPreflight() {

	local __O_TARGET
	fNeed curl; fNeed tar; fNeed awk; fNeed find
	for __O_TARGET in "${__A_TARGETS[@]}"; do
		case "$__O_TARGET" in
			android-*)
				[[ -n "$__A_NDK" && -d "$__A_NDK" ]] \
					|| fDie "Android NDK not found (needed for $__O_TARGET). Install one" \
								"(Android Studio > Settings > Languages & Frameworks >" \
								"Android SDK > SDK Tools > NDK (Side by side)) and set" \
								"ANDROID_HOME, or pass --ndk /path/to/ndk." \
								"To skip Android, name the platforms explicitly."
				;;
		ios-sim-*)
				xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1 \
					|| fDie "iOS Simulator SDK not found (needed for $__O_TARGET); install Xcode's iOS platform" ;;
			ios-*)
				xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 \
					|| fDie "iOS SDK not found (needed for $__O_TARGET); install Xcode's iOS platform" ;;
			macos-*)
				xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 \
					|| fDie "macOS SDK not found (needed for $__O_TARGET); install Xcode" ;;
		esac
	done
}


# --------------------------
# @fFindGpg
# @description Resolve the gpg binary: $GPG (must be an absolute path to an
#   executable), else gpg or gpg2 from the fixed PATH.
#   @noargs
#
# @set __A_GPG_BIN Absolute path of gpg.
# @stderr Log lines and errors (fLog* / fDie).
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
#   @noargs
#
# @exitcode 0 Always.

fStopJobs() {

	local __O_JOB
	for __O_JOB in $(jobs -p); do kill "$__O_JOB" 2>/dev/null || true; done
	wait 2>/dev/null || true
	return 0
}


# --------------------------
# @fCleanupGpg
# @description Stop the gpg-agent/dirmngr of the temporary GnuPG home created
#   by fImportReleaseKeys and delete it. Only that directory is ever touched,
#   never a GnuPG home the script did not create.
#   @noargs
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
#   @noargs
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
#   @noargs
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
#   @noargs
#
# @set __A_TARNAME Tarball file name.
# @set __A_TARBALL Path of the tarball in the work directory.
# @set __A_SIGFILE Path of its .sig file.
# @stderr Progress log line.
# @exitcode 0 Both files present.
# @exitcode 1 Download failed or local files missing (fDie / errexit).

fFetchSources() {

	local __O_BASE_URL
	__A_TARNAME="llvm-project-${__A_LLVM_VERSION}.src.tar.xz"
	__A_TARBALL="$__A_WORK/$__A_TARNAME"
	__A_SIGFILE="$__A_TARBALL.sig"
	__O_BASE_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${__A_LLVM_VERSION}"

	if [[ -n "$__A_TARBALL_IN" ]]; then
		[[ -f "$__A_TARBALL_IN" && -f "$__A_TARBALL_IN.sig" ]] \
			|| fDie "need both $__A_TARBALL_IN and $__A_TARBALL_IN.sig"
		cp -- "$__A_TARBALL_IN" "$__A_TARBALL"
		cp -- "$__A_TARBALL_IN.sig" "$__A_SIGFILE"
	else
		fLog "downloading $__A_TARNAME (+ signature)"
		fFetch "$__O_BASE_URL/$__A_TARNAME"     "$__A_TARBALL"
		fFetch "$__O_BASE_URL/$__A_TARNAME.sig" "$__A_SIGFILE"
	fi
}


# --------------------------
# @fGnupgBaseDir
# @description Choose the parent directory for the temporary GnuPG home.
#   gpg-agent/dirmngr/keyboxd put UNIX sockets inside GNUPGHOME, and macOS
#   limits socket paths to 104 bytes (Linux: 108). $TMPDIR is preferred; /tmp
#   is used only if the longest socket path under $TMPDIR would not fit.
#   Either way the directory is created with mktemp -d (atomic, mode 0700).
#   @noargs
#
# @stdout Base directory without trailing slash.
# @exitcode 0 Always.

fGnupgBaseDir() {

	local __O_BASE="${__A_TMP_ROOT%/}"
	# base + "/lfgpg.XXXXXXXX" (15) + "/S.gpg-agent.browser" (20), plus margin
	if [[ "$__O_BASE" == /* && -d "$__O_BASE" && $(( ${#__O_BASE} + 15 + 20 )) -le 100 ]]; then
		printf '%s' "$__O_BASE"
	else
		printf '/tmp'
	fi
}


# --------------------------
# @fHavePinnedKey
# @description Check whether at least one pinned release key is present in
#   the isolated keyring.
#   @noargs
#
# @exitcode 0 A pinned key is present.
# @exitcode 1 No pinned key is present.

fHavePinnedKey() {

	local __O_FPR
	for __O_FPR in "${__A_LLVM_RELEASE_KEY_FPRS[@]}"; do
		if "$__A_GPG_BIN" --batch --list-keys "$__O_FPR" >/dev/null 2>&1; then return 0; fi
	done
	return 1
}


# --------------------------
# @fImportReleaseKeys
# @description Create an isolated GnuPG home and load the LLVM release keys
#   from --keys, else from releases.llvm.org over HTTPS, else from keyservers.
#   Where the keys come from does not affect trust: only signatures by the
#   pinned fingerprints are accepted by fVerifySignature.
#   @noargs
#
# @set __A_GNUPG_TMP Temporary GnuPG home (removed by fCleanupGpg).
# @set GNUPGHOME Same path, exported for gpg.
# @stderr Progress log; gpg messages if no pinned key could be loaded.
# @exitcode 0 A pinned key is available.
# @exitcode 1 No pinned key could be loaded (script terminates via fDie).

fImportReleaseKeys() {

	local __O_KEYLOG __O_KS __O_FPR
	__A_GNUPG_TMP="$(mktemp -d "$(fGnupgBaseDir)/lfgpg.XXXXXXXX")"
	chmod 700 "$__A_GNUPG_TMP"
	GNUPGHOME="$__A_GNUPG_TMP"
	export GNUPGHOME
	printf 'no-auto-key-retrieve\n' > "$GNUPGHOME/gpg.conf"
	__O_KEYLOG="$__A_WORK/gpg-keys.log"
	: > "$__O_KEYLOG"

	if [[ -n "$__A_KEYFILE_IN" ]]; then
		"$__A_GPG_BIN" --batch --import "$__A_KEYFILE_IN" >>"$__O_KEYLOG" 2>&1 || true
	else
		fLog "fetching LLVM release keys"
		if fFetch "https://releases.llvm.org/release-keys.asc" "$__A_WORK/release-keys.asc" 2>>"$__O_KEYLOG"; then
			"$__A_GPG_BIN" --batch --import "$__A_WORK/release-keys.asc" >>"$__O_KEYLOG" 2>&1 || true
		fi
		if ! fHavePinnedKey; then
			for __O_KS in "${__A_KEYSERVERS[@]}"; do
				for __O_FPR in "${__A_LLVM_RELEASE_KEY_FPRS[@]}"; do
					"$__A_GPG_BIN" --batch --keyserver "$__O_KS" --recv-keys "$__O_FPR" >>"$__O_KEYLOG" 2>&1 || true
				done
				if fHavePinnedKey; then break; fi
			done
		fi
	fi
	if ! fHavePinnedKey; then
		fPrint ERROR "$(cat "$__O_KEYLOG")" >&2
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
#   @noargs
#
# @set __A_SIGNER Primary fingerprint of the signing key.
# @stderr Progress log; gpg output on failure. Trust is anchored on the PRIMARY key fingerprint
#   (VALIDSIG field 12), so a release manager switching to a new signing subkey of the same primary
#   key needs no change; a brand-new primary key must be added to __A_LLVM_RELEASE_KEY_FPRS after
#   verifying it (the script fails closed and explains how).
# @exitcode 0 Signature valid and made by a pinned key.
# @exitcode 1 Verification failed (script terminates via fDie).

fVerifySignature() {

	local __O_STATUS="$__A_WORK/gpg.status" __O_LOG="$__A_WORK/gpg.log"
	local __O_RC=0 __O_KEYID
	fLog "verifying OpenPGP signature"
	"$__A_GPG_BIN" --batch --no-tty --status-fd 3 --verify "$__A_SIGFILE" "$__A_TARBALL" \
		3>"$__O_STATUS" 2>"$__O_LOG" || __O_RC=$?

	# Signed by a key we do not have: most likely a new release-manager key.
	__O_KEYID="$(awk '$2=="NO_PUBKEY"{print $3; exit}' "$__O_STATUS")"
	if [[ -n "$__O_KEYID" ]]; then
		fPrint ERROR "$(cat "$__O_LOG")" >&2
		fDie "tarball is signed by key $__O_KEYID, which is not among the pinned LLVM release keys.
  If LLVM has a new release manager / key: confirm the key is listed in
  https://releases.llvm.org/release-keys.asc (gpg --show-keys release-keys.asc),
  add its PRIMARY fingerprint to __A_LLVM_RELEASE_KEY_FPRS, and run again with
  -k release-keys.asc."
	fi
	if [[ $__O_RC -ne 0 ]] || grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|EXPKEYSIG|REVKEYSIG)' "$__O_STATUS"; then
		fPrint ERROR "$(cat "$__O_LOG")" >&2
		fDie "signature verification FAILED (tampered download, or expired/revoked key)"
	fi

	# VALIDSIG <sig-fpr> ... field 12 = primary key fingerprint
	__A_SIGNER="$(awk '$2=="VALIDSIG"{print $12}' "$__O_STATUS")"
	[[ -n "$__A_SIGNER" && "$(grep -c '^\[GNUPG:\] VALIDSIG' "$__O_STATUS")" -eq 1 ]] \
		|| fDie "expected exactly one valid signature"
	fInList "$__A_SIGNER" "${__A_LLVM_RELEASE_KEY_FPRS[@]}" \
		|| fDie "tarball signed by UNPINNED primary key $__A_SIGNER.
  Verify it independently (e.g. in https://releases.llvm.org/release-keys.asc)
  and add it to __A_LLVM_RELEASE_KEY_FPRS if it is a genuine LLVM release key."
	fOk "good signature from pinned key $__A_SIGNER"
}


# --------------------------
# @fVerifyChecksum
# @description Compare the tarball's SHA-256 with the pinned value. With no
#   pinned value, print the computed hash and stop (exit 2) so it can be
#   reviewed and pinned; the script never builds from an unpinned source.
#   @noargs
#
# @set __A_ACTUAL_SHA Computed SHA-256 of the tarball.
# @stderr Result log; the hash to pin when none is pinned.
# @exitcode 0 Hash matches.
# @exitcode 1 Hash mismatch (script terminates via fDie).
# @exitcode 2 No hash pinned (script exits).

fVerifyChecksum() {

	__A_ACTUAL_SHA="$(fSha256Of "$__A_TARBALL")"
	if [[ -z "$__A_LLVM_SHA256" ]]; then
		fWarn "no SHA-256 pinned for $__A_TARNAME."
		fWarn "signature is valid; computed SHA-256 is:"
		fWarn "LLVM_SHA256=\"$__A_ACTUAL_SHA\""
		fWarn "verify this value independently, pin it in the script (or env), and re-run."
		exit 2
	fi
	[[ "$__A_ACTUAL_SHA" == "$__A_LLVM_SHA256" ]] \
		|| fDie "SHA-256 mismatch: expected $__A_LLVM_SHA256, got $__A_ACTUAL_SHA"
	fOk "SHA-256 matches pinned value"
}


# --------------------------
# @fExtractSources
# @description Safely extract only compiler-rt/lib/fuzzer and
#   FuzzedDataProvider.h: reject absolute paths and ".." anywhere in the
#   archive, links and special files in the extracted subtree, don't restore
#   owners, and re-check file types after extraction.
#   @noargs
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

	local __O_TOP __O_FILE
	__O_TOP="llvm-project-${__A_LLVM_VERSION}.src"
	__A_WANT_FUZZER="$__O_TOP/compiler-rt/lib/fuzzer"
	__A_WANT_HDR="$__O_TOP/compiler-rt/include/fuzzer/FuzzedDataProvider.h"

	fLog "inspecting archive members"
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
	while IFS= read -r -d '' __O_FILE; do __A_SOURCES+=("$__O_FILE"); done \
		< <(find "$__A_FUZZ_SRC" -maxdepth 1 -type f -name 'Fuzzer*.cpp' -print0 | sort -z)
	[[ ${#__A_SOURCES[@]} -gt 10 ]] || fDie "libFuzzer sources not found"
}

# ============================================================================
# Build
# ============================================================================


# --------------------------
# @fSetCompilerFlags
# @description Define the compiler flags shared by all targets (no hardening
#   flags: libFuzzer is built for full fuzzing functionality) and make builds
#   reproducible.
#   @noargs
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
		-fno-sanitize=all                # libFuzzer itself must not be instrumented
		-Wall
		"-ffile-prefix-map=$__A_SRC=."   # don't leak build paths into debug info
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
	local -a __IN_ARGS=("$@")
	rm -f -- "$__IN_OUT"
	case "$__IN_ARCHIVER" in
		apple)
			xcrun libtool -static -D -no_warning_for_no_symbols -o "$__IN_OUT" ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
			;;
		*)
			"$__IN_ARCHIVER" rcsD "$__IN_OUT" ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
			;;
	esac
}


# --------------------------
# @fBuildTarget
# @description Compile all libFuzzer sources for one target in parallel
#   (bash 3.2-safe job queue), then create libFuzzer.a (with main) and
#   libFuzzerNoMain.a (without main, for LLVMFuzzerRunDriver) and copy
#   FuzzedDataProvider.h. The destination is emptied first and must hold only
#   static libraries and headers afterwards. Compiler output goes to
#   <object>.log; the log of a failed file is shown.
#
# @arg $1 string Target name.
# @arg $2 string Absolute path of the C++ compiler.
# @arg $3 string Archiver for fMakeArchive ("apple" or path to llvm-ar).
# @arg $@ string Target-specific compiler flags (remaining arguments).
#
# @stdout Progress log.
# @stderr Compiler diagnostics of a failed file.
# @exitcode 0 Target built.
# @exitcode 1 Compile or archive failure, or anything but static libraries and headers in the
#   output (script terminates via fDie).

fBuildTarget() {

	local __IN_NAME="$1" __IN_CXX="$2" __IN_ARCHIVER="$3"; shift 3
	local -a __IN_FLAGS=("$@")
	local __O_OBJ_DIR="$__A_WORK/obj/$__IN_NAME" __O_DST
	local -a __O_PIDS=() __O_OBJS=() __O_NOMAIN=()
	local __O_HEAD=0 __O_FAILED=0 __O_JOBS __O_SRC_FILE __O_OBJ __O_FAILED_LOG=""

	__O_DST="$__A_OUT_DIR/$(fOutSubdir "$__IN_NAME")"
	rm -rf -- "$__O_DST"
	mkdir -p "$__O_OBJ_DIR" "$__O_DST/lib" "$__O_DST/include/fuzzer"
	[[ -x "$__IN_CXX" ]] || fDie "compiler not executable: $__IN_CXX"

	fLog "[$__IN_NAME] compiling ${#__A_SOURCES[@]} files with $("$__IN_CXX" --version | head -n1)"
	__O_JOBS="$(fNumJobs)"
	for __O_SRC_FILE in "${__A_SOURCES[@]}"; do
		__O_OBJ="$__O_OBJ_DIR/$(basename "${__O_SRC_FILE%.cpp}").o"
		__O_OBJS+=("$__O_OBJ")
		"$__IN_CXX" "${__A_COMMON_FLAGS[@]}" ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} -c "$__O_SRC_FILE" -o "$__O_OBJ" \
			> "$__O_OBJ.log" 2>&1 &
		__O_PIDS+=($!)
		if [[ $(( ${#__O_PIDS[@]} - __O_HEAD )) -ge $__O_JOBS ]]; then
			wait "${__O_PIDS[$__O_HEAD]}" || { __O_FAILED=1; __O_FAILED_LOG="${__O_OBJS[$__O_HEAD]}.log"; }
			__O_HEAD=$((__O_HEAD + 1))
			if [[ $__O_FAILED -ne 0 ]]; then
				fStopJobs
				fPrint ERROR "$(cat "$__O_FAILED_LOG")" >&2
				fDie "[$__IN_NAME] compile failed"
			fi
		fi
	done
	while [[ $__O_HEAD -lt ${#__O_PIDS[@]} ]]; do
		if ! wait "${__O_PIDS[$__O_HEAD]}"; then
			__O_FAILED=1
			[[ -n "$__O_FAILED_LOG" ]] || __O_FAILED_LOG="${__O_OBJS[$__O_HEAD]}.log"
		fi
		__O_HEAD=$((__O_HEAD + 1))
	done
	if [[ $__O_FAILED -ne 0 ]]; then
		fPrint ERROR "$(cat "$__O_FAILED_LOG")" >&2
		fDie "[$__IN_NAME] compile failed"
	fi

	for __O_OBJ in "${__O_OBJS[@]}"; do
		if [[ "$__O_OBJ" != */FuzzerMain.o ]]; then __O_NOMAIN+=("$__O_OBJ"); fi
	done
	fMakeArchive "$__IN_ARCHIVER" "$__O_DST/lib/libFuzzer.a"       "${__O_OBJS[@]}"
	fMakeArchive "$__IN_ARCHIVER" "$__O_DST/lib/libFuzzerNoMain.a" "${__O_NOMAIN[@]}"
	install -m 0644 "$__A_SRC/$__A_WANT_HDR" "$__O_DST/include/fuzzer/"
	fOk "[$__IN_NAME] -> $__O_DST/lib"
	fVerifyStaticOnly "$__O_DST" "$__IN_NAME"
}


# --------------------------
# @fBuildApple
# @description Build one Apple target with the Xcode toolchain and SDK
#   resolved through xcrun.
#
# @arg $1 string Target name.
# @arg $2 string SDK name (iphoneos, iphonesimulator, macosx).
# @arg $3 string Target triple incl. deployment version (e.g. arm64-apple-ios14.0-simulator).
#
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 Target built.
# @exitcode 1 SDK missing or build failed (script terminates via fDie).

fBuildApple() {

	local __IN_NAME="$1" __IN_SDK="$2" __IN_TRIPLE="$3"
	local __O_CXX __O_SYSROOT
	fNeed xcrun
	__O_CXX="$(xcrun --sdk "$__IN_SDK" --find clang++)"
	__O_SYSROOT="$(xcrun --sdk "$__IN_SDK" --show-sdk-path)"
	[[ -d "$__O_SYSROOT" ]] || fDie "SDK $__IN_SDK not found (is Xcode installed?)"
	fBuildTarget "$__IN_NAME" "$__O_CXX" apple \
		-target "$__IN_TRIPLE" -isysroot "$__O_SYSROOT" -arch arm64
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
	local -a __IN_ARGS=("$@")
	fCheckNdk
	fBuildTarget "$__IN_NAME" "$__A_NDK_BIN/clang++" "$__A_NDK_BIN/llvm-ar" \
		--target="${__IN_TRIPLE}${__A_ANDROID_API}" ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
}


# --------------------------
# @fBuildAll
# @description Create the output directory and build every selected target.
#   @noargs
#
# @set __A_OUT_DIR Canonical (symlink-resolved) output directory.
# @stderr Progress log; compiler diagnostics.
# @exitcode 0 All targets built.
# @exitcode 1 A target failed (script terminates via fDie).

fBuildAll() {

	local __O_TARGET
	mkdir -p "$__A_OUT_DIR"
	__A_OUT_DIR="$(cd -P -- "$__A_OUT_DIR" && pwd)"
	for __O_TARGET in "${__A_TARGETS[@]}"; do
		case "$__O_TARGET" in
			ios-arm64)
				fBuildApple "$__O_TARGET" iphoneos "arm64-apple-ios${__A_IOS_MIN}"
				;;
			ios-sim-arm64)
				fBuildApple "$__O_TARGET" iphonesimulator "arm64-apple-ios${__A_IOS_MIN}-simulator"
				;;
			macos-arm64)
				fBuildApple "$__O_TARGET" macosx "arm64-apple-macos${__A_MACOS_MIN}"
				;;
			android-arm64-v8a)
				fBuildAndroid "$__O_TARGET" aarch64-linux-android
				;;
			android-armeabi-v7a)
				fBuildAndroid "$__O_TARGET" armv7a-linux-androideabi \
					-mthumb -mfpu=neon -mfloat-abi=softfp
				;;
		esac
	done
}


# --------------------------
# @fWriteBuildInfo
# @description Write BUILD_INFO.txt: build provenance (LLVM version, tarball
#   hash, signing key, NDK, deployment targets), the platform -> folder map
#   and the SHA-256 of every file produced in this run.
#   @noargs
#
# @stderr Final log line.
# @exitcode 0 File written.

fWriteBuildInfo() {

	local __O_INFO="$__A_OUT_DIR/BUILD_INFO.txt" __O_TARGET __O_DIR __O_FILE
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
		for __O_TARGET in "${__A_TARGETS[@]}"; do
			printf '%-22s -> %s\n' "$__O_TARGET" "$(fOutSubdir "$__O_TARGET")"
		done
		echo
		echo "SHA-256 of files"
		echo "----------------"
		echo "(verify: cd <this dir> && grep -E '^[0-9a-f]{64}  ' BUILD_INFO.txt | shasum -a 256 -c)"
		for __O_TARGET in "${__A_TARGETS[@]}"; do
			__O_DIR="$(fOutSubdir "$__O_TARGET")"
			while IFS= read -r -d '' __O_FILE; do
				printf '%s  %s\n' "$(fSha256Of "$__O_FILE")" "${__O_FILE#"$__A_OUT_DIR"/}"
			done < <(find "$__A_OUT_DIR/$__O_DIR" -type f -print0 | sort -z)
		done
	} > "$__O_INFO"
	fOk "done. artifacts in $__A_OUT_DIR (see BUILD_INFO.txt)"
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

	local -a __IN_ARGS=("$@")
	fParseArgs ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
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
