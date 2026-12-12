#!/usr/bin/env bash
#
# build_erl_interface.sh
#
# Cross-compiles Erlang/OTP's erl_interface C library (libei.a, libei_st.a)
# for Android, iOS and macOS. Every download is checked against a SHA-256 hash
# before it is used.
#
# Usage:
#   ./build_erl_interface.sh [options] [targets...]
#
# Targets (no target given, or "all" = every target; Apple targets are
# skipped on non-macOS hosts):
#   ios                   iOS device arm64            -> <out>/ios          (alias: ios-arm64)
#   ios-simulator         iOS Simulator arm64         -> <out>/ios-simulator
#                                                        (aliases: iossim, iossim-arm64)
#   macos                 macOS arm64                 -> <out>/macos        (alias: macos-arm64)
#   android               android-arm64-v8a + android-armeabi-v7a
#   android-arm64-v8a     Android arm64-v8a           -> <out>/android/arm64-v8a
#   android-armeabi-v7a   Android armeabi-v7a         -> <out>/android/armeabi-v7a
#
# Options (each value may be given as "--opt VALUE" or "--opt=VALUE"):
#   --out DIR              where the finished libraries go     (default ./ei-dist)
#                          (aliases: -o, --build-dir)
#   --work DIR             downloads and temporary build trees (default ./.ei-build)
#                          (alias: --work-dir)
#   --ndk DIR              Android NDK; when not given, the newest NDK in
#                          $ANDROID_HOME/ndk/<version> is used
#   --api LEVEL            minimum Android API level           (default 30)
#                          (alias: --android-api)
#   --otp-version VER      OTP release to build, e.g. 29.2     (default: latest)
#   --hardening LEVEL      off | on | max                      (default: max)
#                          on:  -fstack-protector-strong -D_FORTIFY_SOURCE=2
#                          max: on plus every further flag the compiler
#                          accepts (-fstack-clash-protection,
#                          -ftrivial-auto-var-init=zero, -Wformat-security,
#                          PAC/BTI on arm64, _FORTIFY_SOURCE=3, bounds-check
#                          traps) and a cross-checked or pinned OTP hash
#   --fuzzing on|off      fuzzing build (default: off). on = sanitizers +
#                         libFuzzer coverage (-fsanitize=fuzzer-no-link,...),
#                         hardening switched off
#   --fuzz-mode MODE      with --fuzzing on: asan (default) =
#                         address,undefined; msan = memory,undefined;
#                         tsan = thread (own build). Unsupported target/mode
#                         pairs stop the build (MSan: not on Android/Apple;
#                         TSan: macOS and iOS Simulator only)
#   --fetch-only           only download and check the sources
#   -h, --help             show this help
#
# Apple targets need macOS with Xcode. Android targets work on Linux or macOS.
#
# Settings (environment variables; command-line options win):
#   __A_OTP_VERSION      same as --otp-version                 (default: latest)
#   __A_OTP_SHA256       pin the expected SHA-256 of otp_src_<ver>.tar.gz
#   __A_OTP_TRUST_PUBLISHED_SHA256=1
#                        accept the release's SHA256.txt alone when GitHub's
#                        own file digest cannot be fetched (see below)
#   __A_ANDROID_API      same as --api                         (default 30)
#   __A_IOS_MIN          minimum iOS version                   (default 13.0)
#   __A_MACOS_MIN        minimum macOS version                 (default 11.0)
#   __A_OUT_DIR          same as --out
#   __A_WORK_DIR         same as --work
#   __A_JOBS             parallel make jobs                    (default: CPU count)
#   __A_KEEP_BUILD=1     keep the per-target build trees
#
# OTP version and hash: with no version given, the latest OTP release on
# GitHub is used. The tarball's expected SHA-256 comes from, in order:
#   1. __A_OTP_SHA256, if set;
#   2. the hashes built into this script (fKnownOtpSha256);
#   3. the release's SHA256.txt, which must match the SHA-256 that GitHub's
#      API reports for the file. If the API can't be reached, the build stops
#      unless __A_OTP_TRUST_PUBLISHED_SHA256=1.
#
# Android SDK/NDK: never downloaded. The NDK is the --ndk directory, or, when
# --ndk is not given, it is taken from the system variable ANDROID_HOME (the
# Android SDK folder): $ANDROID_HOME/ndk/<ver> (installed with Android
# Studio's SDK Manager or sdkmanager "ndk;<ver>"). NDK r23 or newer is needed.
#
# Build directory layout (per-architecture folders exist only for Android;
# Apple platforms are arm64 only). Every architecture folder holds its own
# include/ (ei.h, ei_connect.h, eicode.h) and lib/ (libei.a, libei_st.a):
#   <out>/android/arm64-v8a/{include,lib}/
#   <out>/android/armeabi-v7a/{include,lib}/
#   <out>/ios/{include,lib}/                (device, arm64)
#   <out>/ios-simulator/{include,lib}/      (simulator, arm64)
#   <out>/macos/{include,lib}/              (arm64)
#   <out>/SHA256SUMS                        (hashes of everything built)
# Only static libraries (.a) and headers are produced; no shared libraries,
# executables or frameworks. Apple per-architecture libraries stay in
# <work>/stage, build logs in <work>/logs/<target>.log.
#
# Naming conventions used in this file:
#   __A_NAME    global variable (UPPERCASE)
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __O_NAME    function-scope (local) variable
#   fCamelCase  function
# Exceptions: ERL_TOP, erl_xcomp_*, CC, CFLAGS, ... are read by OTP's build
# system and keep their standard names.

set -euo pipefail
umask 022


# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

# --------------------------
# @fKnownOtpSha256
# @description Return the SHA-256 of otp_src_<version>.tar.gz for releases whose
#   hash has been checked and is built into this script. Add a line to pin
#   another version.
#
# @arg $1 string OTP version (e.g. 29.2).
#
# @stdout Hex SHA-256, or an empty line for an unknown version.
# @exitcode 0 Always.

fKnownOtpSha256() {

	local __IN_VERSION="$1"
	case "${__IN_VERSION}" in
		29.2)      echo "b5d2a40c3503c0f2e930e69eb349b50cdf6a52dbcbc56c7efc8c0942dd27d0b1" ;;
		28.5.0.10) echo "b90f92a1be8a55b0c8ce02080ca76350214513817ee9f83e20a5a4c7f03bfe39" ;;
		28.1)      echo "c7c6fe06a3bf0031187d4cb10d30e11de119b38bdba7cd277898f75d53bdb218" ;;
		*)         echo "" ;;
	esac
}

__A_OTP_VERSION="${__A_OTP_VERSION:-}"      # empty = latest release
__A_OTP_SHA256="${__A_OTP_SHA256:-}"
__A_OTP_TRUST_PUBLISHED_SHA256="${__A_OTP_TRUST_PUBLISHED_SHA256:-0}"
__A_OTP_REPO="erlang/otp"
__A_OTP_TARBALL=""                          # set once the version is known
__A_OTP_BASE_URL=""                         # set once the version is known

__A_ANDROID_API="${__A_ANDROID_API:-30}"
__A_IOS_MIN="${__A_IOS_MIN:-13.0}"
__A_MACOS_MIN="${__A_MACOS_MIN:-11.0}"
__A_NDK_DIR=""                              # --ndk; otherwise set by fSetupNdk from ANDROID_HOME

__A_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
__A_WORK_DIR="${__A_WORK_DIR:-$__A_SCRIPT_DIR/.ei-build}"
__A_OUT_DIR="${__A_OUT_DIR:-$__A_SCRIPT_DIR/ei-dist}"
__A_KEEP_BUILD="${__A_KEEP_BUILD:-0}"
__A_HARDENING_LEVEL="max"                   # --hardening off|on|max
__A_FUZZING="off"                # --fuzzing on|off
__A_FUZZ_MODE=""                 # --fuzz-mode asan|msan|tsan (default asan with --fuzzing on)
__A_FUZZ_CFLAGS=""               # fuzzing flags of the current target (fFuzzFlags)
# Set in fMain after the options are parsed.
__A_DL_DIR=""
__A_BUILD_DIR=""
__A_STAGE_DIR=""

__A_HOST_OS="$(uname -s)"
if [ -z "${__A_JOBS:-}" ]; then
	__A_JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
fi

__A_ALL_ANDROID="android-arm64-v8a android-armeabi-v7a"
__A_ALL_IOS="ios ios-simulator"
__A_ALL_MACOS="macos"


# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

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


# --------------------------
# @fNeed
# @description Make sure a required host tool is installed.
#
# @arg $1 string Command name.
#
# @stderr Error message if the command is missing.
# @exitcode 0 If the command exists.
# @exitcode 1 If it is missing (script terminates).

fNeed() {

	local __IN_COMMAND="$1"
	command -v "${__IN_COMMAND}" >/dev/null 2>&1 || fDie "required tool not found: ${__IN_COMMAND}"
}


# --------------------------
# @fFileHash
# @description Compute the SHA-256 or SHA-1 of a file with the first tool
#   available: <algo>sum, shasum or openssl.
#
# @arg $1 string Hash algorithm: sha256 or sha1.
# @arg $2 string File path.
#
# @stdout Hex digest.
# @exitcode 0 On success.
# @exitcode 1 If no hashing tool is installed (script terminates).

fFileHash() {

	local __IN_ALGO="$1" __IN_FILE="$2"
	local __O_BITS="${__IN_ALGO#sha}"
	if command -v "${__IN_ALGO}sum" >/dev/null 2>&1; then
		"${__IN_ALGO}sum" "$__IN_FILE" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a "$__O_BITS" "$__IN_FILE" | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst "-$__IN_ALGO" "$__IN_FILE" | awk '{print $NF}'
	else
		fDie "no ${__IN_ALGO} tool found (fNeed ${__IN_ALGO}sum, shasum or openssl)"
	fi
}


# --------------------------
# @fLower
# @description Convert a string to lower case.
#
# @arg $1 string Input text.
#
# @stdout The text in lower case (no trailing newline).
# @exitcode 0 Always.

fLower() {

	local __IN_TEXT="$1"
	printf '%s' "${__IN_TEXT}" | tr '[:upper:]' '[:lower:]'
}


# --------------------------
# @fVerifyHash
# @description Check a file against an expected hash. The expected value must
#   be well-formed hex for the algorithm; letter case is ignored.
#
# @arg $1 string Hash algorithm: sha256 or sha1.
# @arg $2 string File path.
# @arg $3 string Expected hex digest.
#
# @stdout "OK" line on success (fOk).
# @stderr Expected/actual digests on mismatch.
# @exitcode 0 If the file matches.
# @exitcode 1 If it does not match (the caller decides what to do), or the expected value is
#   malformed / the algorithm unsupported (script terminates).

fVerifyHash() {

	local __IN_ALGO="$1" __IN_FILE="$2" __IN_EXPECTED="$3"
	local __O_EXPECTED __O_ACTUAL
	__O_EXPECTED="$(fLower "${__IN_EXPECTED}")"
	case "$__IN_ALGO" in
	sha256)
		[[ "$__O_EXPECTED" =~ ^[0-9a-f]{64}$ ]] \
			|| fDie "malformed SHA-256 for $(basename "$__IN_FILE"): '${__IN_EXPECTED}'"
		;;
	sha1)
		[[ "$__O_EXPECTED" =~ ^[0-9a-f]{40}$ ]] \
			|| fDie "malformed SHA-1 for $(basename "$__IN_FILE"): '${__IN_EXPECTED}'"
		;;
	*)
		fDie "unsupported hash algorithm: $__IN_ALGO"
		;;
	esac
	__O_ACTUAL="$(fLower "$(fFileHash "$__IN_ALGO" "$__IN_FILE")")"
	if [ "$__O_ACTUAL" != "$__O_EXPECTED" ]; then
		fPrint ERROR "$__IN_ALGO mismatch for $__IN_FILE
  expected: $__O_EXPECTED
  actual:   $__O_ACTUAL" >&2
		return 1
	fi
	fOk "$__IN_ALGO OK: $(basename "$__IN_FILE")"
}


# --------------------------
# @fHttpsGet
# @description Download a URL to a file over HTTPS only (redirects included),
#   TLS 1.2 or newer, with retries.
#
# @arg $1 string URL (must start with https://).
# @arg $2 string Destination file.
#
# @stderr curl errors.
# @exitcode 0 On success.
# @exitcode 1 If the URL is not HTTPS (script terminates).
# @exitcode * curl's exit code if the download failed.

fHttpsGet() {

	local __IN_URL="$1" __IN_DEST="$2"
	case "$__IN_URL" in https://*) ;; *) fDie "refusing non-HTTPS URL: $__IN_URL" ;; esac
	curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
		 --fail --location --silent --show-error \
		 --retry 4 --retry-delay 3 --connect-timeout 30 \
		 --output "$__IN_DEST" "$__IN_URL"
}


# --------------------------
# @fFetchVerified
# @description Download a file and verify its hash. The download goes to a
#   .part file and is moved into place only after the hash matches. A cached
#   copy is checked again on every run and downloaded again on mismatch.
#
# @arg $1 string URL.
# @arg $2 string Destination file.
# @arg $3 string Hash algorithm: sha256 or sha1.
# @arg $4 string Expected hex digest.
#
# @stderr Progress and hash check messages.
# @exitcode 0 If the file is present and verified.
# @exitcode 1 If the download or the hash check failed (script terminates).

fFetchVerified() {

	local __IN_URL="$1" __IN_DEST="$2" __IN_ALGO="$3" __IN_EXPECTED="$4"
	mkdir -p "$(dirname "$__IN_DEST")"
	if [ -f "$__IN_DEST" ]; then
		if fVerifyHash "$__IN_ALGO" "$__IN_DEST" "$__IN_EXPECTED"; then
			return 0
		fi
		fWarn "cached $(basename "$__IN_DEST") does not match, downloading again"
		rm -f "$__IN_DEST"
	fi
	fLog "downloading $__IN_URL"
	rm -f "$__IN_DEST.part"
	fHttpsGet "$__IN_URL" "$__IN_DEST.part"
	if ! fVerifyHash "$__IN_ALGO" "$__IN_DEST.part" "$__IN_EXPECTED"; then
		rm -f "$__IN_DEST.part"
		fDie "hash check failed for $__IN_URL; file deleted"
	fi
	mv "$__IN_DEST.part" "$__IN_DEST"
}


# --------------------------
# @fCheckMemberPaths
# @description Read archive member names from stdin and reject names that are
#   absolute, contain "..", or are outside the expected top-level directory.
#
# @arg $1 string Expected top-level directory prefix, with trailing "/".
#
# @stderr Error message with the first unsafe names.
# @exitcode 0 If every member path is safe.
# @exitcode 1 If an unsafe path was found (script terminates).

fCheckMemberPaths() {

	local __IN_PREFIX="$1" __O_BAD
	__O_BAD="$(awk -v __A_P="$__IN_PREFIX" '
        /^\// || /(^|\/)\.\.(\/|$)/ { print; next }
        index($0, __A_P) != 1 && $0 != substr(__A_P, 1, length(__A_P) - 1) { print }
    ')" || true
	[ -z "$__O_BAD" ] || fDie "archive has unsafe member paths:
$(printf '%s\n' "$__O_BAD" | head -5)"
}


# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening:
#   off = no hardening flags; on = -fstack-protector-strong -D_FORTIFY_SOURCE=2;
#   max = on plus every further flag the compiler accepts (stack clash
#   protection, zero-initialised locals, format checks, PAC/BTI on arm64,
#   _FORTIFY_SOURCE=3, bounds-check traps) and a cross-checked or pinned OTP
#   hash (SHA256.txt alone is refused). Default: max.
#
# @arg $1 string Level: off, on or max.
#
# @stderr Error message for an unknown level.
# @exitcode 0 Valid level.
# @exitcode 1 Unknown level (script terminates via fDie).

fSetHardening() {

	local __IN_LEVEL="$1"
	case "$__IN_LEVEL" in
		off|on|max) __A_HARDENING_LEVEL="$__IN_LEVEL" ;;
		*) fDie "--hardening must be off, on or max (got '$__IN_LEVEL')" ;;
	esac
}


# --------------------------
# @fFlagSupported
# @description Test whether the target compiler accepts a group of flags by
#   compiling a tiny program with warnings turned into errors.
#
# @arg $1 string Compiler command (may contain target and sysroot options).
# @arg $@ string Flags to test together (from $2 on).
#
# @exitcode 0 Supported.
# @exitcode 1 Not supported.

fFlagSupported() {

	local __IN_CC="$1"
	shift
	local -a __IN_FLAGS=("$@")
	# shellcheck disable=SC2086  # the compiler command is a word list on purpose
	printf 'int main(void) { char b[8]; b[0] = 0; return b[0]; }\n' \
		| $__IN_CC ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} -O2 -Werror -x c -c -o /dev/null - >/dev/null 2>&1
}


# --------------------------
# @fHardeningCflags
# @description Print the hardening CFLAGS for the current --hardening level and
#   target compiler. Every flag beyond "on" is test-compiled first; flags the
#   compiler rejects are skipped with a warning.
#
# @arg $1 string Compiler command of the target.
# @arg $2 string Target label used in messages.
# @arg $3 string Architecture: arm64 or arm.
#
# @stdout The flags (one line).
# @stderr Info/warnings about added and skipped flags.
# @exitcode 0 Always.

fHardeningCflags() {

	local __IN_CC="$1" __IN_LABEL="$2" __IN_ARCH="$3"
	local __O_FLAGS="" __O_GROUP __O_SKIPPED="" __O_FORTIFY=2
	local __O_LIST="-fstack-clash-protection -ftrivial-auto-var-init=zero -Wformat@-Wformat-security"
	if [ "$__A_HARDENING_LEVEL" = off ]; then
		fWarn "[$__IN_LABEL] hardening off: no hardening flags"
		printf '\n'
		return 0
	fi
	if [ "$__A_HARDENING_LEVEL" = max ]; then
		[ "$__IN_ARCH" != arm64 ] || __O_LIST="$__O_LIST -mbranch-protection=standard"
		__O_LIST="$__O_LIST -fsanitize=bounds@-fsanitize-trap=bounds"
		if fFlagSupported "$__IN_CC" -D_FORTIFY_SOURCE=3 \
				&& printf 'int main(void) { char b[8]; return (int) __builtin_dynamic_object_size(b, 0); }\n' \
				| $__IN_CC -O2 -Werror -x c -c -o /dev/null - >/dev/null 2>&1; then
			__O_FORTIFY=3
		fi
	fi
	__O_FLAGS="-fstack-protector-strong -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=$__O_FORTIFY"
	if [ "$__A_HARDENING_LEVEL" = max ]; then
		for __O_GROUP in $__O_LIST; do
			# shellcheck disable=SC2086  # "@" joins flags that are tested together
			if fFlagSupported "$__IN_CC" ${__O_GROUP//@/ }; then
				__O_FLAGS="$__O_FLAGS ${__O_GROUP//@/ }"
			else
				__O_SKIPPED="$__O_SKIPPED ${__O_GROUP//@/ }"
			fi
		done
	fi
	fLog "[$__IN_LABEL] hardening $__A_HARDENING_LEVEL: $__O_FLAGS" >&2
	[ -z "$__O_SKIPPED" ] || fWarn "[$__IN_LABEL] not supported by this compiler, skipped:$__O_SKIPPED"
	printf '%s\n' "$__O_FLAGS"
}


# --------------------------
# @fSetFuzzing
# @description Set the fuzzing switch from --fuzzing (default: off).
#
# @arg $1 string on or off.
#
# @stderr Error message for any other value.
# @exitcode 0 Valid value.
# @exitcode 1 Invalid value (script terminates via fDie).

fSetFuzzing() {

	local __IN_VALUE="$1"
	case "${__IN_VALUE}" in
		on|off) __A_FUZZING="${__IN_VALUE}" ;;
		*) fDie "--fuzzing must be on or off (got '${__IN_VALUE}')" ;;
	esac
}


# --------------------------
# @fSetFuzzMode
# @description Set the sanitizer mode of a fuzzing build from --fuzz-mode:
#   asan = -fsanitize=address,undefined, msan = -fsanitize=memory,undefined,
#   tsan = -fsanitize=thread (ThreadSanitizer conflicts with ASan and MSan,
#   so it is always a separate build).
#
# @arg $1 string asan, msan or tsan.
#
# @stderr Error message for any other value.
# @exitcode 0 Valid value.
# @exitcode 1 Invalid value (script terminates via fDie).

fSetFuzzMode() {

	local __IN_MODE="$1"
	case "${__IN_MODE}" in
		asan|msan|tsan) __A_FUZZ_MODE="${__IN_MODE}" ;;
		*) fDie "--fuzz-mode must be asan, msan or tsan (got '${__IN_MODE}')" ;;
	esac
}


# --------------------------
# @fFuzzSanitizers
# @description Print the sanitizer list of the current --fuzz-mode.
#   @noargs
#
# @stdout address,undefined | memory,undefined | thread
# @exitcode 0 Always.

fFuzzSanitizers() {

	case "${__A_FUZZ_MODE}" in
		asan) printf 'address,undefined' ;;
		msan) printf 'memory,undefined' ;;
		tsan) printf 'thread' ;;
	esac
}


# --------------------------
# @fResolveFuzzing
# @description Check the fuzzing options after parsing. --fuzz-mode needs
#   --fuzzing on; with --fuzzing on the mode defaults to asan and hardening is
#   switched off completely (fuzzing builds use sanitizers instead).
#   @noargs
#
# @stdout The fuzzing mode (fLog).
# @stderr Errors and the MSan note.
# @exitcode 0 Valid options.
# @exitcode 1 --fuzz-mode without --fuzzing on (script terminates via fDie).

fResolveFuzzing() {

	if [[ "${__A_FUZZING}" != "on" ]]; then
		[[ -z "${__A_FUZZ_MODE}" ]] || fDie "--fuzz-mode needs --fuzzing on"
		return 0
	fi
	[[ -n "${__A_FUZZ_MODE}" ]] || __A_FUZZ_MODE="asan"
	fSetHardening off
	fLog "fuzzing on: --fuzz-mode ${__A_FUZZ_MODE}" \
		"(-fsanitize=fuzzer-no-link,$(fFuzzSanitizers)), hardening switched off"
	if [[ "${__A_FUZZ_MODE}" == "msan" ]]; then
		fWarn "msan: every library linked into the fuzzer" \
			"(libc++, OpenSSL, libFuzzer.a, ...) must be MSan-instrumented too"
	fi
}


# --------------------------
# @fFuzzFlags
# @description Find the fuzzing flags for one target with --fuzzing on:
#   -fsanitize=fuzzer-no-link,<sanitizers> (libFuzzer coverage + sanitizers)
#   plus -g -fno-omit-frame-pointer. Compilers without fuzzer-no-link (Apple
#   Xcode clang) get the same coverage instrumentation through
#   -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table.
#   A test program is compiled AND linked with the flags first, so the
#   sanitizer runtime must exist for the target; a mode the target toolchain
#   does not support stops the build (MSan: not on Android/Apple; TSan: macOS
#   and iOS Simulator only).
#
# @arg $1 string Target label used in messages.
# @arg $@ string Compiler command with its target options (from $2 on).
#
# @set __A_FUZZ_CFLAGS The flags (empty with --fuzzing off).
# @stdout The selected flags (fLog).
# @stderr Error when the target toolchain does not support the mode.
# @exitcode 0 Flags found, or --fuzzing off.
# @exitcode 1 Mode not supported for this target (script terminates via fDie).

fFuzzFlags() {

	local __IN_LABEL="$1"
	shift
	local -a __IN_CC_CMD=("$@")
	local __O_SAN __O_CAND __O_EXE
	local -a __O_WORDS=()
	__A_FUZZ_CFLAGS=""
	[[ "${__A_FUZZING}" == "on" ]] || return 0
	__O_SAN="$(fFuzzSanitizers)"
	__O_EXE="$(mktemp "${TMPDIR:-/tmp}/fuzzprobe.XXXXXX")"
	for __O_CAND in "-fsanitize=fuzzer-no-link,${__O_SAN}" \
			"-fsanitize=${__O_SAN} -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table"; do
		read -r -a __O_WORDS <<< "${__O_CAND}"
		if printf 'int main(void) { return 0; }\n' \
				| "${__IN_CC_CMD[@]}" "${__O_WORDS[@]}" -Werror -x c -o "${__O_EXE}" - >/dev/null 2>&1; then
			rm -f "${__O_EXE}"
			__A_FUZZ_CFLAGS="${__O_CAND} -g -fno-omit-frame-pointer"
			fLog "[${__IN_LABEL}] fuzzing ${__A_FUZZ_MODE}: ${__A_FUZZ_CFLAGS}"
			return 0
		fi
	done
	rm -f "${__O_EXE}"
	fDie "[${__IN_LABEL}] --fuzz-mode ${__A_FUZZ_MODE}" \
		"(-fsanitize=fuzzer-no-link,${__O_SAN}) is not supported for this target" \
		"(compiler or sanitizer runtime missing)"
}


# --------------------------
# @fIsStaticArchive
# @description Check that a file is a static library: a "!<arch>" archive,
#   or a universal (fat) Mach-O file - as made by "lipo -create" for the Apple
#   targets, also with a single architecture - whose every architecture slice
#   is such an archive. The magic bytes are read as hex text with od, so no
#   null byte ends up in a command substitution.
#
# @arg $1 string File to check.
#
# @exitcode 0 Static library (plain or universal).
# @exitcode 1 Anything else (also a universal file holding a dylib, or no lipo).

fIsStaticArchive() {

	local __IN_FILE="$1"
	local __O_AR_MAGIC="213c617263683e0a"    # "!<arch>\n"
	local __O_SLICE="${__A_WORK_DIR}/static-check-slice.a"
	local __O_MAGIC __O_ARCH __O_ARCHS
	__O_MAGIC="$(LC_ALL=C od -An -tx1 -N8 "${__IN_FILE}" | tr -d ' \n')"
	case "${__O_MAGIC}" in
		"${__O_AR_MAGIC}")
			return 0 ;;
		cafebabe*|cafebabf*)
			command -v xcrun >/dev/null 2>&1 || return 1
			__O_ARCHS="$(xcrun lipo -archs "${__IN_FILE}" 2>/dev/null)" || return 1
			[[ -n "${__O_ARCHS}" ]] || return 1
			for __O_ARCH in ${__O_ARCHS}; do
				xcrun lipo -thin "${__O_ARCH}" "${__IN_FILE}" -output "${__O_SLICE}" 2>/dev/null || return 1
				__O_MAGIC="$(LC_ALL=C od -An -tx1 -N8 "${__O_SLICE}" | tr -d ' \n')"
				rm -f "${__O_SLICE}"
				[[ "${__O_MAGIC}" == "${__O_AR_MAGIC}" ]] || return 1
			done
			return 0 ;;
	esac
	return 1
}


# --------------------------
# @fVerifyStaticOnly
# @description Check that a target's output holds ONLY static libraries and
#   headers: every file must be lib/*.a (a real "!<arch>" archive, or a
#   universal Mach-O file of such archives, see fIsStaticArchive) or a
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
				if [[ -L "${__O_FILE}" ]] || ! fIsStaticArchive "${__O_FILE}"; then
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


# --------------------------------------------------------------------------
# Sources
# --------------------------------------------------------------------------

# --------------------------
# @fGithubApi
# @description Query the GitHub REST API for the OTP repository
#   (GET https://api.github.com/repos/<repo>/<path>).
#
# @arg $1 string API path below the repository, e.g. releases/latest.
#
# @stdout JSON response.
# @exitcode 0 On success.
# @exitcode * curl's exit code if the request failed.

fGithubApi() {

	local __IN_API_PATH="$1"
	curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
		 --fail --location --silent --show-error \
		 --retry 2 --connect-timeout 30 \
		 -H 'Accept: application/vnd.github+json' \
		 "https://api.github.com/repos/$__A_OTP_REPO/${__IN_API_PATH}"
}


# --------------------------
# @fValidOtpVersion
# @description Check that a string looks like an OTP version: 28.1, 27.3.4.3,
#   29.0-rc1 and the like.
#
# @arg $1 string Version string.
#
# @exitcode 0 If the version is valid.
# @exitcode 1 If it is not.

fValidOtpVersion() {

	local __IN_VERSION="$1"
	[[ "${__IN_VERSION}" =~ ^[0-9]+(\.[0-9]+){0,4}(-rc[0-9]+)?$ ]]
}


# --------------------------
# @fResolveOtpVersion
# @description Use --otp-version / __A_OTP_VERSION when given, otherwise ask
#   GitHub for the latest OTP release; then derive the tarball name and URL.
#   Sets __A_OTP_VERSION, __A_OTP_TARBALL and __A_OTP_BASE_URL.
#
# @stderr Progress messages.
# @exitcode 0 On success.
# @exitcode 1 If the latest release cannot be found or the version is invalid (script terminates).

fResolveOtpVersion() {

	local __O_URL __O_TAG=""
	if [ -z "$__A_OTP_VERSION" ]; then
		fLog "looking up the latest OTP release"
		# github.com/<repo>/releases/latest redirects to .../releases/tag/OTP-x.y.z
		__O_URL="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
						-fsSL -o /dev/null -w '%{url_effective}' \
						"https://github.com/$__A_OTP_REPO/releases/latest" 2>/dev/null)" || __O_URL=""
		case "$__O_URL" in */tag/OTP-*) __O_TAG="${__O_URL##*/tag/}" ;; esac
		if [ -z "$__O_TAG" ]; then
			# Backup: the GitHub API.
			__O_TAG="$(fGithubApi releases/latest 2>/dev/null \
				| sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -1)" || __O_TAG=""
		fi
		[ -n "$__O_TAG" ] || fDie "could not find the latest OTP release on GitHub; use --otp-version"
		__A_OTP_VERSION="${__O_TAG#OTP-}"
		fLog "latest OTP release: $__A_OTP_VERSION"
	fi
	fValidOtpVersion "$__A_OTP_VERSION" || fDie "invalid OTP version: '$__A_OTP_VERSION' (expected e.g. 28.1)"
	__A_OTP_TARBALL="otp_src_${__A_OTP_VERSION}.tar.gz"
	__A_OTP_BASE_URL="https://github.com/$__A_OTP_REPO/releases/download/OTP-${__A_OTP_VERSION}"
}


# --------------------------
# @fGithubAssetDigest
# @description Return the SHA-256 that GitHub reports for the OTP tarball
#   asset (computed by GitHub when the file was uploaded).
#
# @stdout Hex SHA-256, or nothing if unavailable.
# @exitcode 0 Always.

fGithubAssetDigest() {

	fGithubApi "releases/tags/OTP-$__A_OTP_VERSION" 2>/dev/null | awk -v __A_F="$__A_OTP_TARBALL" '
        /"name":/   { __A_N = ($0 ~ "\"name\": *\"" __A_F "\"") }
        /"digest":/ && __A_N {
            if (match($0, /sha256:[0-9a-fA-F]+/)) { print substr($0, RSTART + 7, RLENGTH - 7); exit }
        }' || true
}


# --------------------------
# @fResolveOtpHash
# @description Determine the expected SHA-256 of the OTP tarball and store it
#   in __A_OTP_SHA256: __A_OTP_SHA256 when set, otherwise the hash built into
#   this script (fKnownOtpSha256), otherwise the release's SHA256.txt
#   cross-checked against GitHub's asset digest (or accepted alone with
#   __A_OTP_TRUST_PUBLISHED_SHA256=1).
#
# @stderr Progress messages; the hash to pin for future runs.
# @exitcode 0 If an expected hash was determined.
# @exitcode 1 If no trustworthy hash is available (script terminates).

fResolveOtpHash() {

	local __O_SUMS __O_PUB __O_GH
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
	__O_SUMS="$__A_DL_DIR/SHA256-OTP-$__A_OTP_VERSION.txt"
	fHttpsGet "$__A_OTP_BASE_URL/SHA256.txt" "$__O_SUMS.part" \
		|| fDie "could not download $__A_OTP_BASE_URL/SHA256.txt"
	mv "$__O_SUMS.part" "$__O_SUMS"
	__O_PUB="$(awk -v __A_F="$__A_OTP_TARBALL" '$2 == __A_F || $2 == "*"__A_F {print $1}' "$__O_SUMS" | head -1)"
	[ -n "$__O_PUB" ] || fDie "$__A_OTP_TARBALL is not listed in SHA256.txt"
	__O_PUB="$(fLower "$__O_PUB")"

	__O_GH="$(fLower "$(fGithubAssetDigest)")"
	if [ -n "$__O_GH" ]; then
		[ "$__O_GH" = "$__O_PUB" ] || fDie "checksum sources disagree for $__A_OTP_TARBALL:
  SHA256.txt:     $__O_PUB
  GitHub digest:  $__O_GH"
		fLog "SHA256.txt matches GitHub's digest: $__O_PUB"
	elif [ "$__A_OTP_TRUST_PUBLISHED_SHA256" = "1" ] && [ "$__A_HARDENING_LEVEL" = max ]; then
		fDie "--hardening max: SHA256.txt alone is not accepted (GitHub's digest is unavailable).
Pin the hash with __A_OTP_SHA256=$__O_PUB after checking it, or use --hardening on."
	elif [ "$__A_OTP_TRUST_PUBLISHED_SHA256" = "1" ]; then
		fWarn "GitHub's digest is unavailable; trusting SHA256.txt alone (__A_OTP_TRUST_PUBLISHED_SHA256=1)"
	else
		fDie "could not get GitHub's digest to cross-check SHA256.txt (API unreachable or rate-limited).
Pin the hash with __A_OTP_SHA256=$__O_PUB after checking it,
or set __A_OTP_TRUST_PUBLISHED_SHA256=1 to accept SHA256.txt alone."
	fi
	__A_OTP_SHA256="$__O_PUB"
	fLog "to pin this version: --otp-version $__A_OTP_VERSION with __A_OTP_SHA256=$__A_OTP_SHA256"
}


# --------------------------
# @fFetchOtp
# @description Resolve the OTP version and its hash, download (or reuse) the
#   verified source tarball and check that every archive member path is safe.
#
# @stderr Progress messages.
# @exitcode 0 If the sources are present and verified.
# @exitcode 1 On any download, hash or archive problem (script terminates).

fFetchOtp() {

	fResolveOtpVersion
	fResolveOtpHash
	fFetchVerified "$__A_OTP_BASE_URL/$__A_OTP_TARBALL" "$__A_DL_DIR/$__A_OTP_TARBALL" sha256 "$__A_OTP_SHA256"
	fLog "checking archive member paths"
	tar -tzf "$__A_DL_DIR/$__A_OTP_TARBALL" | fCheckMemberPaths "otp_src_${__A_OTP_VERSION}/"
}


# --------------------------
# @fExtractOtp
# @description Unpack a fresh source tree (make/ and lib/erl_interface only)
#   for one target. Each target gets its own tree because configure writes
#   into the shared make/ directory.
#
# @arg $1 string Directory to unpack into (emptied first).
#
# @exitcode 0 On success.
# @exitcode * tar's exit code on failure.

fExtractOtp() {

	local __IN_DIR="$1"
	rm -rf "$__IN_DIR"
	mkdir -p "$__IN_DIR"
	tar -xzf "$__A_DL_DIR/$__A_OTP_TARBALL" -C "$__IN_DIR" --no-same-owner \
		"otp_src_${__A_OTP_VERSION}/make" \
		"otp_src_${__A_OTP_VERSION}/lib/erl_interface"
}


# --------------------------
# @fSetupNdk
# @description Locate the Android NDK and set __A_NDK_DIR: the --ndk directory
#   when given, otherwise the NDK inside the SDK named by the system variable
#   ANDROID_HOME (the newest version in $ANDROID_HOME/ndk, else the legacy
#   $ANDROID_HOME/ndk-bundle). Nothing is downloaded.
#
# @stderr The NDK used, or an error message.
# @exitcode 0 If an NDK r23+ was found.
# @exitcode 1 If no usable NDK was found (script terminates).

fSetupNdk() {

	local __O_NDK_ROOT __O_NEWEST
	if [ -n "$__A_NDK_DIR" ]; then
		[ -d "$__A_NDK_DIR" ] || fDie "NDK directory (--ndk) does not exist: $__A_NDK_DIR"
	else
		[ -n "${ANDROID_HOME:-}" ] \
			|| fDie "no --ndk given and ANDROID_HOME is not set. Point it at your Android SDK folder, e.g.
  export ANDROID_HOME=\$HOME/Library/Android/sdk   (macOS)
  export ANDROID_HOME=\$HOME/Android/Sdk           (Linux)"
		[ -d "$ANDROID_HOME" ] || fDie "ANDROID_HOME does not exist: $ANDROID_HOME"

		__O_NDK_ROOT="$ANDROID_HOME/ndk"
		# Newest installed version (numeric sort on each dotted field).
		__O_NEWEST="$(ls "$__O_NDK_ROOT" 2>/dev/null \
			| grep -E '^[0-9]+(\.[0-9]+)*$' \
			| sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1)" || true
		if [ -n "$__O_NEWEST" ]; then
			__A_NDK_DIR="$__O_NDK_ROOT/$__O_NEWEST"
		elif [ -d "$ANDROID_HOME/ndk-bundle" ]; then
			__A_NDK_DIR="$ANDROID_HOME/ndk-bundle"   # old single-NDK layout
		else
			fDie "no NDK found in $__O_NDK_ROOT. Install one with Android Studio's SDK Manager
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


# --------------------------
# @fBuildOne
# @description Configure and build erl_interface for one target (only the
#   static libraries libei.a / libei_st.a, not erl_call or the tests) and copy
#   the libraries and headers to the destination folder. The build log is kept
#   in <work>/logs/<name>.log.
#
# @arg $1 string Target name (used for messages, build and log folders).
# @arg $2 string Destination folder (gets lib/ and include/; emptied first).
# @arg $3 string Autoconf host triple.
# @arg $4 string C compiler command, including target and sysroot flags.
# @arg $5 string CFLAGS.
# @arg $6 string Archiver (ar).
# @arg $7 string ranlib.
# @arg $8 string Sysroot.
# @arg $9 string Extra configure options, space-separated (optional).
#
# @stderr Progress messages; the log tail when a step fails.
# @exitcode 0 On success.
# @exitcode 1 If configure or make fails, or no static library was built (script terminates).

fBuildOne() {

	local __IN_NAME="$1" __IN_DEST="$2" __IN_HOST="$3" __IN_CC="$4" __IN_CFLAGS="$5"
	local __IN_AR="$6" __IN_RANLIB="$7" __IN_SYSROOT="$8" __IN_EXTRA_CONF="${9:-}"
	local __O_WDIR="$__A_BUILD_DIR/$__IN_NAME"
	local __O_TOP="$__O_WDIR/otp_src_${__A_OTP_VERSION}"
	local __O_LOGF="$__O_WDIR/build.log"
	local __O_BUILD_TRIPLE __O_TARGET_DIR="" __O_D __O_OBJDIR __O_LIB __O_FOUND=0

	fLog "[$__IN_NAME] unpacking sources"
	fExtractOtp "$__O_WDIR"
	: > "$__O_LOGF"

	# erl_interface's makefiles include make/output.mk, which the top-level
	# configure normally generates. Only one placeholder needs filling, so it
	# is written here and the full OTP configure (all of ERTS) is skipped.
	sed -e 's/@DEFAULT_VERBOSITY@/0/' "$__O_TOP/make/output.mk.in" > "$__O_TOP/make/output.mk"

	__O_BUILD_TRIPLE="$(sh "$__O_TOP/make/autoconf/config.guess")"

	# ERL_TOP and erl_xcomp_* are names OTP's build system reads; they cannot
	# carry the __A_ prefix. They are set only for the configure/make commands.
	fLog "[$__IN_NAME] configure (--host=$__IN_HOST)"
	(
		cd "$__O_TOP/lib/erl_interface"
		# shellcheck disable=SC2086  # extra options are space-separated on purpose
		ERL_TOP="$__O_TOP" \
		erl_xcomp_sysroot="$__IN_SYSROOT" erl_xcomp_isysroot="$__IN_SYSROOT" \
		./configure \
			--build="$__O_BUILD_TRIPLE" \
			--host="$__IN_HOST" \
			--disable-ei-dynamic-lib \
			${__IN_EXTRA_CONF} \
			CC="$__IN_CC" \
			CFLAGS="$__IN_CFLAGS" \
			LD="$__IN_CC" \
			AR="$__IN_AR" \
			RANLIB="$__IN_RANLIB"
	) >>"$__O_LOGF" 2>&1 || {
		fPrint ERROR "$(tail -40 "$__O_LOGF")" >&2;
		fDie "[$__IN_NAME] configure failed, full log: $__O_LOGF";
	}

	# configure writes src/<canonical host>/Makefile; use the directory it made.
	for __O_D in "$__O_TOP/lib/erl_interface/src"/*/; do
		if [ -f "$__O_D/Makefile" ] && [ -f "$__O_D/eidefs.mk" ]; then
			__O_TARGET_DIR="$(basename "$__O_D")"
		fi
	done
	[ -n "$__O_TARGET_DIR" ] || fDie "[$__IN_NAME] configure did not create src/<host>/Makefile"

	# Build only the static libraries, not erl_call or the test programs.
	# ($(OBJ_TARGETS) is a make variable defined by OTP's Makefile.)
	cat > "$__O_WDIR/ei_libs.mk" <<'EOF'
.PHONY: ei_libs
ei_libs: $(OBJ_TARGETS)
	@echo "built: $(OBJ_TARGETS)"
EOF

	fLog "[$__IN_NAME] make (TARGET=$__O_TARGET_DIR)"
	(
		cd "$__O_TOP/lib/erl_interface/src"
		ERL_TOP="$__O_TOP" make -j"$__A_JOBS" \
			-f "$__O_TARGET_DIR/Makefile" -f "$__O_WDIR/ei_libs.mk" \
			ERL_TOP="$__O_TOP" TARGET="$__O_TARGET_DIR" TYPE=opt V=1 \
			ei_libs
	) >>"$__O_LOGF" 2>&1 || {\
		fPrint ERROR "$(tail -40 "$__O_LOGF")" >&2;
		fDie "[$__IN_NAME] make failed, full log: $__O_LOGF";
	}

	__O_OBJDIR="$__O_TOP/lib/erl_interface/obj/$__O_TARGET_DIR"
	rm -rf "$__IN_DEST"
	mkdir -p "$__IN_DEST/lib" "$__IN_DEST/include"
	for __O_LIB in libei.a libei_st.a; do
		if [ -f "$__O_OBJDIR/$__O_LIB" ]; then
			# Static archives start with the "!<arch>" magic.
			[ "$(head -c 7 "$__O_OBJDIR/$__O_LIB")" = '!<arch>' ] \
				|| fDie "[$__IN_NAME] $__O_LIB is not a static archive"
			cp "$__O_OBJDIR/$__O_LIB" "$__IN_DEST/lib/"
			__O_FOUND=1
		fi
	done
	[ "$__O_FOUND" = 1 ] || fDie "[$__IN_NAME] no static libraries found in $__O_OBJDIR"
	cp "$__O_TOP/lib/erl_interface/include/"*.h "$__IN_DEST/include/"

	# Logs stay in the work dir so the build dir holds only libraries + headers.
	mkdir -p "$__A_WORK_DIR/logs"
	cp "$__O_LOGF" "$__A_WORK_DIR/logs/$__IN_NAME.log"

	fOk "[$__IN_NAME] done -> $__IN_DEST"
	[ "$__A_KEEP_BUILD" = 1 ] || rm -rf "$__O_WDIR"
}

# --------------------------------------------------------------------------
# Toolchains
# --------------------------------------------------------------------------


# --------------------------
# @fBuildAndroid
# @description Build one Android ABI with the NDK's clang into
#   <out>/android/<abi>.
#
# @arg $1 string Android ABI: arm64-v8a or armeabi-v7a.
#
# @stderr Progress messages.
# @exitcode 0 On success.
# @exitcode 1 If the NDK or its compiler for the API level is missing, the ABI is unknown, or the
#   build fails (script terminates).

fBuildAndroid() {

	local __IN_ABI="$1"
	local __O_PREBUILT __O_TAG __O_BIN __O_SYSROOT
	local __O_HOST __O_CC __O_CFLAGS __O_EXTRA="" __O_ARCH
	fSetupNdk
	__O_PREBUILT="$(ls -d "$__A_NDK_DIR"/toolchains/llvm/prebuilt/*/ 2>/dev/null | head -1)"
	[ -n "$__O_PREBUILT" ] || fDie "no LLVM toolchain under $__A_NDK_DIR/toolchains/llvm/prebuilt"
	__O_PREBUILT="${__O_PREBUILT%/}"
	__O_TAG="$(basename "$__O_PREBUILT")"
	__O_BIN="$__O_PREBUILT/bin"
	__O_SYSROOT="$__O_PREBUILT/sysroot"

	case "$__IN_ABI" in
		arm64-v8a)
			__O_HOST=aarch64-linux-android
			__O_CC="$__O_BIN/aarch64-linux-android${__A_ANDROID_API}-clang"
			__O_CFLAGS="-O2 -fPIC"
			;;
		armeabi-v7a)
			__O_HOST=arm-linux-androideabi
			__O_CC="$__O_BIN/armv7a-linux-androideabi${__A_ANDROID_API}-clang"
			__O_CFLAGS="-O2 -fPIC -march=armv7-a -mthumb"
			# 32-bit Android only has a 32-bit time_t (bionic has no 64-bit
			# time_t option), so newer autoconf's year-2038 check must be
			# turned off or configure stops.
			__O_EXTRA="--disable-year2038"
			;;
		*) fDie "unknown Android ABI: $__IN_ABI" ;;
	esac
	[ -x "$__O_CC" ] \
		|| fDie "compiler not found: $__O_CC (does this NDK on $__O_TAG support API $__A_ANDROID_API?)"

	fLog "[android-$__IN_ABI] minimum API level $__A_ANDROID_API"
	case "$__IN_ABI" in arm64-v8a) __O_ARCH=arm64 ;; *) __O_ARCH=arm ;; esac
	__O_CFLAGS="$__O_CFLAGS $(fHardeningCflags "$__O_CC" "android-$__IN_ABI" "$__O_ARCH")"
	# shellcheck disable=SC2086  # the compiler command is a word list on purpose
	fFuzzFlags "android-$__IN_ABI" $__O_CC
	__O_CFLAGS="$__O_CFLAGS $__A_FUZZ_CFLAGS"
	fBuildOne "android-$__IN_ABI" "$__A_OUT_DIR/android/$__IN_ABI" "$__O_HOST" "$__O_CC" "$__O_CFLAGS" \
		"$__O_BIN/llvm-ar" "$__O_BIN/llvm-ranlib" "$__O_SYSROOT" "$__O_EXTRA"
}


# --------------------------
# @fRequireXcode
# @description Make sure Apple targets are built on macOS with Xcode's xcrun.
#
# @stderr Error message if not.
# @exitcode 0 If macOS and xcrun are available.
# @exitcode 1 Otherwise (script terminates).

fRequireXcode() {

	[ "$__A_HOST_OS" = Darwin ] || fDie "Apple targets need macOS with Xcode"
	fNeed xcrun
}


# --------------------------
# @fBuildApple
# @description Build one Apple platform/architecture with the Xcode toolchain.
#   The per-architecture result goes to <work>/stage/<platform>/<arch>;
#   fPackageApple then merges it into <out>/<platform> (no arch subfolder).
#
# @arg $1 string Target name (ios, ios-simulator, macos).
# @arg $2 string Output platform folder (ios, ios-simulator, macos).
# @arg $3 string Autoconf host triple.
# @arg $4 string Xcode SDK name (iphoneos, iphonesimulator, macosx).
# @arg $5 string Architecture (arm64).
# @arg $6 string clang -target triple including the deployment version.
#
# @stderr Progress messages.
# @exitcode 0 On success.
# @exitcode 1 If Xcode is missing or the build fails (script terminates).

fBuildApple() {

	local __IN_NAME="$1" __IN_PLATFORM="$2" __IN_HOST="$3" __IN_SDK="$4" __IN_ARCH="$5" __IN_CTARGET="$6"
	local __O_SDKROOT __O_CLANG __O_AR __O_RANLIB __O_CC __O_HARD
	fRequireXcode
	__O_SDKROOT="$(xcrun --sdk "$__IN_SDK" --show-sdk-path)"
	__O_CLANG="$(xcrun --sdk "$__IN_SDK" -f clang)"
	__O_AR="$(xcrun --sdk "$__IN_SDK" -f ar)"
	__O_RANLIB="$(xcrun --sdk "$__IN_SDK" -f ranlib)"
	# Target and sysroot go into CC so configure's preprocessor checks
	# ($CC -E) see the right SDK headers too.
	__O_CC="$__O_CLANG -arch $__IN_ARCH -target $__IN_CTARGET -isysroot $__O_SDKROOT"
	__O_HARD="$(fHardeningCflags "$__O_CC" "$__IN_NAME" "$__IN_ARCH")"
	# shellcheck disable=SC2086  # the compiler command is a word list on purpose
	fFuzzFlags "$__IN_NAME" $__O_CC
	__O_HARD="$__O_HARD $__A_FUZZ_CFLAGS"
	fBuildOne "$__IN_NAME" "$__A_STAGE_DIR/$__IN_PLATFORM/$__IN_ARCH" "$__IN_HOST" \
		"$__O_CC" \
		"-O2 -fPIC -fno-common $__O_HARD" \
		"$__O_AR" "$__O_RANLIB" "$__O_SDKROOT"
}


# --------------------------
# @fBuildTarget
# @description Build one target by name, dispatching to fBuildAndroid or
#   fBuildApple with the right toolchain settings.
#
# @arg $1 string Target: ios, ios-simulator, macos, android-arm64-v8a or android-armeabi-v7a.
#
# @stderr Progress messages.
# @exitcode 0 On success.
# @exitcode 1 If the target is unknown or its build fails (script terminates).

fBuildTarget() {

	local __IN_TARGET="$1"
	case "${__IN_TARGET}" in
		android-arm64-v8a)
			fBuildAndroid arm64-v8a
			;;
		android-armeabi-v7a)
			fBuildAndroid armeabi-v7a
			;;
		ios)
			fBuildApple "${__IN_TARGET}" ios \
				aarch64-apple-ios iphoneos arm64 \
				"arm64-apple-ios${__A_IOS_MIN}"
			;;
		ios-simulator)
			fBuildApple "${__IN_TARGET}" ios-simulator \
				aarch64-apple-iossimulator iphonesimulator arm64 \
				"arm64-apple-ios${__A_IOS_MIN}-simulator"
			;;
		macos)
			fBuildApple "${__IN_TARGET}" macos \
				aarch64-apple-darwin macosx arm64 \
				"arm64-apple-macos${__A_MACOS_MIN}"
			;;
		*)
			fDie "unknown target: ${__IN_TARGET}"
			;;
	esac
}

# --------------------------------------------------------------------------
# Apple packaging: universal libraries (no XCFramework)
# --------------------------------------------------------------------------


# --------------------------
# @fMergePlatform
# @description Combine <work>/stage/<platform>/<arch>/lib/*.a into one library
#   per name in <out>/<platform>/lib/ (lipo) and copy the headers to
#   <out>/<platform>/include/. Does nothing if the platform was not built.
#
# @arg $1 string Platform folder: ios, ios-simulator or macos.
#
# @stderr The architectures of the merged library.
# @exitcode 0 On success or if there is nothing to merge.
# @exitcode 1 If no headers were found (script terminates).

fMergePlatform() {

	local __IN_PLATFORM="$1"
	local __O_SRC="$__A_STAGE_DIR/${__IN_PLATFORM}" __O_DST="$__A_OUT_DIR/${__IN_PLATFORM}" __O_LIB __O_HDRS=""
	local -a __O_INPUTS
	local __O_IN
	[ -d "$__O_SRC" ] || return 0
	rm -rf "$__O_DST"
	mkdir -p "$__O_DST/lib" "$__O_DST/include"
	for __O_LIB in libei.a libei_st.a; do
		__O_INPUTS=()
		for __O_IN in "$__O_SRC"/*/lib/"$__O_LIB"; do
			[ -f "$__O_IN" ] && __O_INPUTS+=("$__O_IN")
		done
		[ "${#__O_INPUTS[@]}" -gt 0 ] || continue
		xcrun lipo -create "${__O_INPUTS[@]}" -output "$__O_DST/lib/$__O_LIB"
	done
	for __O_IN in "$__O_SRC"/*/include; do
		[ -d "$__O_IN" ] && { __O_HDRS="$__O_IN"; break; }
	done
	[ -n "$__O_HDRS" ] || fDie "[$__IN_PLATFORM] no headers found in $__O_SRC"
	cp "$__O_HDRS"/*.h "$__O_DST/include/"
	fLog "[$__IN_PLATFORM] $(xcrun lipo -archs "$__O_DST/lib/libei.a" 2>/dev/null || echo '?') -> $__O_DST"
}


# --------------------------
# @fPackageApple
# @description Merge the staged Apple architectures of every Apple platform
#   into the output directory (macOS hosts only).
#
# @stderr Progress messages.
# @exitcode 0 On success or when there is nothing to do.
# @exitcode 1 If merging fails (script terminates).

fPackageApple() {

	local __O_P
	[ "$__A_HOST_OS" = Darwin ] || return 0
	[ -d "$__A_STAGE_DIR" ] || return 0
	fLog "merging Apple architectures"
	for __O_P in ios ios-simulator macos; do
		fMergePlatform "$__O_P"
	done
}


# --------------------------
# @fWriteChecksums
# @description Write <out>/SHA256SUMS with the SHA-256 of every library and
#   header in the output directory.
#
# @stderr Progress message.
# @exitcode 0 On success.

fWriteChecksums() {

	local __O_F
	fLog "writing $__A_OUT_DIR/SHA256SUMS"
	(
		cd "$__A_OUT_DIR"
		find . -type f \( -name '*.a' -o -name '*.h' \) ! -path './SHA256SUMS' | LC_ALL=C sort |
		while IFS= read -r __O_F; do
			printf '%s  %s\n' "$(fFileHash sha256 "$__O_F")" "${__O_F#./}"
		done > SHA256SUMS
	)
}


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

# --------------------------
# @fUsage
# @description Print the help text (the header comment of this script).
#
# @stdout Help text.
# @exitcode 0 Always.

fUsage() {

	awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}


# --------------------------
# @fAbsPath
# @description Create a directory if needed and return its absolute path.
#
# @arg $1 string Directory path (relative or absolute).
#
# @stdout Absolute path.
# @exitcode 0 On success.
# @exitcode 1 If the directory cannot be created (script terminates).

fAbsPath() {

	local __IN_PATH="$1"
	mkdir -p "${__IN_PATH}" || fDie "cannot create directory: ${__IN_PATH}"
	(cd "${__IN_PATH}" && pwd)
}


# --------------------------
# @fMain
# @description Parse options and targets (no target means every target), check
#   the host and the Android NDK, download and verify the OTP sources, build
#   every requested target, merge the Apple libraries, check that each target
#   holds only static libraries and headers, and write SHA256SUMS.
#
# @arg $@ string Options and targets (see the header / --help).
#
# @stderr Progress messages.
# @exitcode 0 On success (also after --fetch-only and --help).
# @exitcode 1 On any error (script terminates).

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_FETCH_ONLY=0 __O_TARGETS="" __O_ARG __O_VALUE __O_I=0
	local __O_CHECK __O_T __O_KEPT="" __O_SKIPPED="" __O_TGT __O_UNIQUE=""

	while [ "$__O_I" -lt "${#__IN_ARGS[@]}" ]; do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		case "$__O_ARG" in
			--*=*)
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%%=*}"
				[ -n "$__O_VALUE" ] || fDie "$__O_ARG needs a value"
				;;
			-o|--out|--build-dir|--work|--work-dir|--ndk|--api|--android-api|--otp-version|--hardening|--fuzzing|--fuzz-mode)
				[ $(( __O_I + 1 )) -lt "${#__IN_ARGS[@]}" ] && [ -n "${__IN_ARGS[__O_I + 1]}" ] \
					|| fDie "$__O_ARG needs a value"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "$__O_ARG" in
			-o|--out|--build-dir) __A_OUT_DIR="$__O_VALUE" ;;
			--work|--work-dir)    __A_WORK_DIR="$__O_VALUE" ;;
			--ndk)                __A_NDK_DIR="$__O_VALUE" ;;
			--api|--android-api)  __A_ANDROID_API="$__O_VALUE" ;;
			--otp-version)        __A_OTP_VERSION="$__O_VALUE" ;;
			--hardening)          fSetHardening "$__O_VALUE" ;;
			--fuzzing)            fSetFuzzing "$__O_VALUE" ;;
			--fuzz-mode)          fSetFuzzMode "$__O_VALUE" ;;
			--fetch-only)         __O_FETCH_ONLY=1 ;;
			-h|--help)            fUsage; exit 0 ;;
			all)     __O_TARGETS="$__O_TARGETS $__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS" ;;
			android) __O_TARGETS="$__O_TARGETS $__A_ALL_ANDROID" ;;
			ios|ios-arm64)                         __O_TARGETS="$__O_TARGETS ios" ;;
			ios-simulator|iossim|iossim-arm64)     __O_TARGETS="$__O_TARGETS ios-simulator" ;;
			macos|macos-arm64)                     __O_TARGETS="$__O_TARGETS macos" ;;
			-*)      fDie "unknown option: $__O_ARG (see --help)" ;;
			*)       __O_TARGETS="$__O_TARGETS $__O_ARG" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done

	[ -n "$__A_OUT_DIR" ]  || fDie "output directory must not be empty"
	[ -n "$__A_WORK_DIR" ] || fDie "work directory must not be empty"
	fResolveFuzzing

	# The NDK has no compilers below API 21 (and 64-bit ABIs need 21+).
	[[ "$__A_ANDROID_API" =~ ^[0-9]+$ ]] \
		|| fDie "Android API level must be a number, got '$__A_ANDROID_API'"
	[ "$__A_ANDROID_API" -ge 21 ] \
		|| fDie "Android API level must be 21 or higher, got $__A_ANDROID_API"

	# No platform given: build every platform.
	[ -n "$__O_TARGETS" ] || __O_TARGETS="$__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS"

	# Reject unknown target names on every host; drop duplicates (e.g. "android
	# android-arm64-v8a" or "ios all") so no target is built twice.
	for __O_CHECK in $__O_TARGETS; do
		case " $__A_ALL_ANDROID $__A_ALL_IOS $__A_ALL_MACOS " in
			*" $__O_CHECK "*) ;;
			*) fDie "unknown target: $__O_CHECK
valid targets: $__A_ALL_IOS $__A_ALL_MACOS android $__A_ALL_ANDROID all" ;;
		esac
		case " $__O_UNIQUE " in
			*" $__O_CHECK "*) ;;
			*) __O_UNIQUE="${__O_UNIQUE:+$__O_UNIQUE }$__O_CHECK" ;;
		esac
	done
	__O_TARGETS="$__O_UNIQUE"

	# Apple targets can only be built on macOS; skip them elsewhere.
	if [ "$__A_HOST_OS" != Darwin ]; then
		for __O_T in $__O_TARGETS; do
			case "$__O_T" in
				android-*) __O_KEPT="$__O_KEPT $__O_T" ;;
				*)         __O_SKIPPED="$__O_SKIPPED $__O_T" ;;
			esac
		done
		[ -z "$__O_SKIPPED" ] || fWarn "not on macOS (no Xcode), skipping:$__O_SKIPPED"
		__O_TARGETS="$__O_KEPT"
		[ -n "$__O_TARGETS" ] || [ "$__O_FETCH_ONLY" = 1 ] || fDie "nothing to build on $__A_HOST_OS"
	fi

	fNeed curl; fNeed tar; fNeed make; fNeed awk; fNeed sed

	# Check the Android NDK before downloading anything.
	case "$__O_TARGETS" in
		*android-*) [ "$__O_FETCH_ONLY" = 1 ] || fSetupNdk ;;
	esac

	__A_WORK_DIR="$(fAbsPath "$__A_WORK_DIR")"
	__A_DL_DIR="$__A_WORK_DIR/downloads"
	__A_BUILD_DIR="$__A_WORK_DIR/build"
	__A_STAGE_DIR="$__A_WORK_DIR/stage"
	mkdir -p "$__A_DL_DIR" "$__A_BUILD_DIR"

	fFetchOtp
	if [ "$__O_FETCH_ONLY" = 1 ]; then
		fLog "sources downloaded and checked; stopping (--fetch-only)"
		exit 0
	fi

	__A_OUT_DIR="$(fAbsPath "$__A_OUT_DIR")"
	fLog "build directory: $__A_OUT_DIR"
	# Headers now live in each architecture folder; drop the old shared copy.
	rm -rf "$__A_OUT_DIR/include"
	rm -rf "$__A_STAGE_DIR"
	for __O_TGT in $__O_TARGETS; do
		fBuildTarget "$__O_TGT"
	done

	fPackageApple
	for __O_TGT in $__O_TARGETS; do
		case "$__O_TGT" in
			android-*) fVerifyStaticOnly "$__A_OUT_DIR/android/${__O_TGT#android-}" "$__O_TGT" ;;
			*)         fVerifyStaticOnly "$__A_OUT_DIR/$__O_TGT" "$__O_TGT" ;;
		esac
	done
	fWriteChecksums
	fOk "finished. Output: $__A_OUT_DIR"
}

fMain "$@"
