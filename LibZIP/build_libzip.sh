#!/usr/bin/env bash
#
# build_libzip.sh — build libzip as a STATIC library (libzip.a) for iOS,
# macOS and Android. No shared libraries (.so/.dylib), no frameworks,
# no XCFramework.
#
# Usage:
#   ./build_libzip.sh [targets] --openssl-dir <path> [--clean] [--out <path>]
#                     [--work <path>] [--ndk <path>] [--api <N>]
#   ./build_libzip.sh check-app <path-to-final-app-binary>
#
# Targets (no target given, or "all" = everything the current host can build):
#   ios                  iOS device (arm64)          -> <out>/ios             [macOS host]
#   ios-simulator        iOS simulator (arm64)       -> <out>/ios-simulator   [macOS host]
#                        (alias: iossim)
#   macos                macOS (arm64, Apple Silicon) -> <out>/macos          [macOS host]
#   android              android-arm64-v8a + android-armeabi-v7a
#   android-arm64-v8a    Android arm64-v8a           -> <out>/android/arm64-v8a
#   android-armeabi-v7a  Android armeabi-v7a         -> <out>/android/armeabi-v7a
#
# Options (each value may be given as "--opt <path>" or "--opt=<path>";
# relative paths are taken from the current directory):
#   --openssl-dir <path>
#              prebuilt static OpenSSL (e.g. the output of build_openssl.sh):
#              <path>/ios, <path>/ios-simulator, <path>/macos and
#              <path>/android/<abi>, each with include/openssl/ and
#              lib/libcrypto.a. Required while a setting needs OpenSSL
#              (-DENABLE_OPENSSL=ON in __A_COMMON_ARGS: AES encryption);
#              the build stops if it is missing or wrong.
#   --clean    remove previous build/install directories first
#   --out <path>
#              where the finished libraries go (one subfolder per platform:
#              ios, ios-simulator, macos, android/<abi>); overrides
#              __A_INSTALL_DIR. Default: <work>/install. With a custom
#              output directory, --clean removes only those subfolders.
#              (aliases: -o, --out-dir, --install-dir)
#   --work <path>
#              work directory (download, src, build; and install when no
#              --out is given); overrides __A_OUT_DIR. Default: ./libzip-build
#   --ndk <path>
#              Android NDK. When not given, the
#              NDK is taken from $ANDROID_HOME (see below).
#   --api <N>  Android API level; overrides __A_ANDROID_API (default 24)
#   --hardening <level>
#              off | on | max (default: max), see Hardening below
#   --fuzzing on|offfuzzing build (default: off). on = sanitizers +
#              libFuzzer coverage (-fsanitize=fuzzer-no-link,...),
#              hardening switched off
#   --fuzz-mode MODEwith --fuzzing on: asan (default) =
#              address,undefined; msan = memory,undefined;
#              tsan = thread (own build). Unsupported target/mode
#              pairs stop the build (MSan: not on Android/Apple;
#              TSan: macOS and iOS Simulator only)
#   check-app  check the linker hardening of your FINAL app binary
#              (Android .so: RELRO, BIND_NOW, noexecstack, 16 KB pages;
#               iOS/macOS Mach-O: PIE, no executable stack)
#
# Settings (environment variables, with defaults):
#   __A_LIBZIP_VERSION   1.11.4
#   __A_LIBZIP_SHA256    SHA-256 of libzip-<version>.tar.xz. Pinned for
#                        1.11.4; REQUIRED for any other version.
#   __A_BUILD_TYPE       Release
#   __A_OUT_DIR          ./libzip-build  work directory (the --work option overrides it)
#   __A_INSTALL_DIR      <work>/install  output directory (the --out option overrides it)
#   __A_IOS_MIN          13.0
#   __A_MACOS_MIN        11.0
#   __A_ANDROID_API      24
#   ANDROID_HOME         Android SDK path; when no --ndk is given, the newest
#                        NDK in $ANDROID_HOME/ndk/<version> is used
#   __A_OPENSSL_ALLOWED_SERIES  "3.5 4.0"  OpenSSL release series accepted
#   __A_OPENSSL_CHECK    strict = OpenSSL version/hardening problems stop the
#                        build (default); warn = only print warnings
#   __A_JOBS             number of CPU cores
#
# Source integrity:
#   The libzip .tar.xz is downloaded over HTTPS only (TLS 1.2+) and its
#   SHA-256 is checked before it is used: after download, on every run for a
#   cached tarball, and the extracted tree is re-created if it was not made
#   from a verified tarball. Archive entries are checked for path traversal.
#   There is no way to skip the check.
#
# Hardening (--hardening <level>, default max). Each flag is test-compiled
# for every target architecture first and dropped if that compiler doesn't
# accept it.
#   off: no hardening flags
#   on:  -fstack-protector-strong, -D_FORTIFY_SOURCE=2, -Wformat
#        -Wformat-security, -fPIC
#   max: all flags below, plus: prebuilt OpenSSL checks must be strict
#        (__A_OPENSSL_CHECK=warn is refused) and downloads may only be
#        redirected to HTTPS.
#   All platforms (max):
#     -fstack-protector-strong          stack canaries
#     -D_FORTIFY_SOURCE=3 (or 2)        bounds-checked libc calls (memcpy, ...).
#                                       Level 3 also checks buffers whose size
#                                       is only known at run time (malloc'd).
#                                       It is used only when a probe shows the
#                                       platform's C library really enforces it;
#                                       otherwise the build falls back to 2.
#                                       Only takes effect in optimised builds.
#     -ftrivial-auto-var-init=zero      no uninitialised stack variables
#     -fno-strict-overflow              no UB-based removal of overflow checks
#     -fno-delete-null-pointer-checks   keep NULL checks the optimizer could drop
#     -fvisibility=hidden               smaller exported symbol surface
#     -Wformat -Werror=format-security  reject unsafe printf-style calls
#     -fPIC                             position-independent code (for PIE/ASLR)
#     -fsanitize=bounds -fsanitize-trap=bounds
#                                       array bounds checks that trap (no
#                                       sanitizer runtime needed)
#   Android:
#     -fstack-clash-protection          stack probing (arm64)
#     -mbranch-protection=standard      PAC + BTI return/jump protection (arm64)
#   iOS / macOS (arm64 only):
#     -fstack-clash-protection          where the Apple compiler accepts it
#
# Prebuilt OpenSSL checks (before anything is downloaded or built):
#   - version series is in __A_OPENSSL_ALLOWED_SERIES (supported releases)
#   - libcrypto.a was compiled with stack protection and FORTIFY
#   - libcrypto.a is for the right architecture (and Apple platform)
#   - Android arm64: BTI/PAC notes (warning only)
#
# App-level linker hardening: libzip.a is a static library and cannot set the
# final binary's linker flags. Your Qt/Xcode/Gradle build must keep PIE,
# RELRO, BIND_NOW, noexecstack and (Android) 16 KB page alignment. Each
# install folder gets a LINKING.txt with the exact flags; check the final
# binary with: ./build_libzip.sh check-app <binary>
#
# Output (static library + headers only):
#   <out>/ios/                    lib/libzip.a  include/zip.h zipconf.h
#   <out>/ios-simulator/          (arm64)
#   <out>/macos/                  (arm64)
#   <out>/android/arm64-v8a/      (one subfolder per ABI)
#   <out>/android/armeabi-v7a/
#   plus HARDENING.txt (flags, OpenSSL used) and LINKING.txt in each.
#   CMake package and pkg-config files are removed; anything else in a target
#   folder (shared library, framework, ...) stops the build.
#
# Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors.
# CMake and compiler output goes to configure.log, build.log and install.log
# in each build folder (the last lines are shown on failure).
#   <out> is --out, default <work>/install. Build trees are in <work>/build/.
#
# Dependencies:
#   zlib     the system zlib is used; link your app with -lz
#            (iOS/macOS: libz.tbd; Android: "z").
#   OpenSSL  used for zip encryption (AES) on EVERY platform. You supply a
#            prebuilt STATIC OpenSSL per platform/arch with --openssl-dir
#            <path> (required; there is no default). Each iOS/macOS folder
#            <path>/ios, <path>/ios-simulator, <path>/macos must contain:
#              include/openssl/evp.h
#              lib/libcrypto.a          (libssl.a is optional, not needed)
#            Android: the same, inside one subfolder per ABI, e.g.
#              <path>/android/arm64-v8a/include/openssl/evp.h
#              .../Android/arm64-v8a/lib/libcrypto.a
#            Link your app with the same libcrypto.a as libzip.a.
#
# Naming conventions used in this file:
#   __A_NAME    global variable (UPPERCASE)
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __O_NAME    function-scope (local) variable
#   fCamelCase  function

set -euo pipefail

# ============================================================================
#  Android NDK:
#    1. --ndk <path>, if given (explicit NDK path, overrides everything)
#    2. otherwise through the Android SDK in the system variable ANDROID_HOME:
#       the newest NDK in $ANDROID_HOME/ndk/ (or $ANDROID_HOME/ndk-bundle)
#  The NDK path must not contain spaces (the NDK does not support them).
#  Example:  export ANDROID_HOME="$HOME/Library/Android/sdk"
# ============================================================================
__A_ANDROID_HOME="${ANDROID_HOME:-}"
__A_ANDROID_NDK=""                                        # --ndk (optional)
__A_ANDROID_NDK_SOURCE=""                                # how the NDK was found

# ============================================================================
#  OpenSSL: only from --openssl-dir (no default, no environment variable).
#  The per-platform folders are derived from it in fResolveOpenssl.
# ============================================================================
__A_OPENSSL_ROOT=""
__A_OPENSSL_IOS=""
__A_OPENSSL_IOS_SIM=""
__A_OPENSSL_MACOS=""
__A_OPENSSL_ANDROID=""
__A_NEEDS_OPENSSL=0

# -------------------------
# Settings
__A_LIBZIP_VERSION="${__A_LIBZIP_VERSION:-1.11.4}"
__A_LIBZIP_SHA256="${__A_LIBZIP_SHA256:-}"
__A_BUILD_TYPE="${__A_BUILD_TYPE:-Release}"
__A_OUT_DIR="${__A_OUT_DIR:-$(pwd)/libzip-build}"
__A_IOS_MIN="${__A_IOS_MIN:-13.0}"
__A_MACOS_MIN="${__A_MACOS_MIN:-11.0}"
__A_ANDROID_API="${__A_ANDROID_API:-24}"
__A_ANDROID_ABIS="arm64-v8a armeabi-v7a"    # narrowed only by android-<abi> targets
__A_JOBS="${__A_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
__A_HARDENING_LEVEL="max"                # --hardening off|on|max
__A_FUZZING="off"                # --fuzzing on|off
__A_FUZZ_MODE=""                 # --fuzz-mode asan|msan|tsan (default asan with --fuzzing on)
__A_FUZZ_CFLAGS=""               # fuzzing flags of the current target (fFuzzFlags)
# Supported OpenSSL release series as of 2026-11: 3.5 (LTS, to 2030-04-08)
# and 4.0 (to 2027-05-14). 3.0, 3.3, 3.4 and 3.6 are end-of-life.
__A_OPENSSL_ALLOWED_SERIES="${__A_OPENSSL_ALLOWED_SERIES:-3.5 4.0}"
__A_OPENSSL_CHECK="${__A_OPENSSL_CHECK:-strict}"

# Known-good SHA-256 of the official release tarballs (.tar.xz).
# 1.11.4: matches the hash published by openSUSE (pool/libzip) and the MD5
# published by Debian/Ubuntu for the same file.
if [[ -z "${__A_LIBZIP_SHA256}" ]]; then
	case "${__A_LIBZIP_VERSION}" in
		1.11.4) __A_LIBZIP_SHA256="8a247f57d1e3e6f6d11413b12a6f28a9d388de110adc0ec608d893180ed7097b" ;;
	esac
fi

__A_TARBALL_NAME="libzip-${__A_LIBZIP_VERSION}.tar.xz"
__A_SRC_URL="https://github.com/nih-at/libzip/releases/download/v${__A_LIBZIP_VERSION}/${__A_TARBALL_NAME}"
__A_INSTALL_DIR="${__A_INSTALL_DIR:-}"   # empty: <out-dir>/install
# __A_DL_DIR, __A_SRC_DIR, __A_BUILD_ROOT and __A_INSTALL_ROOT are derived
# by fSetOutDir / fSetInstallDir (see Helpers), also after --out-dir and
# --install-dir.

__A_HOST_OS="$(uname -s)"

# -------------------------
# Helpers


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
# @fUsage
# @description Print the usage text taken from the header comment of this
#   script, then exit.
#   @noargs
#
# @stdout Usage text.
# @exitcode 0 Always; exits the whole script.

fUsage() {

	sed -n '3,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0
}


# --------------------------
# @fNeed
# @description Check that a required command is available in PATH.
#
# @arg $1 string Command name.
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If the command is found.
# @exitcode 1 If the command is missing (exits the script via fDie).

fNeed() {

	local __IN_COMMAND="$1"
	command -v "${__IN_COMMAND}" >/dev/null 2>&1 || fDie "'${__IN_COMMAND}' not found in PATH"
}


# --------------------------
# @fRunLogged
# @description Run a command with all its output in a log file. On failure,
#   print the last 40 lines of the log and stop.
#
# @arg $1 string Step description used in messages.
# @arg $2 string Log file.
# @arg $@ string Command and its arguments (from $3 on).
#
# @stderr The end of the log and the error, on failure.
# @exitcode 0 If the command succeeded.
# @exitcode 1 If it failed (exits the script via fDie).

fRunLogged() {

	local __IN_WHAT="$1" __IN_LOG="$2"; shift 2
	local -a __IN_CMD=("$@")
	if ! "${__IN_CMD[@]}" > "${__IN_LOG}" 2>&1; then
		fPrint ERROR "$(tail -n 40 "${__IN_LOG}")" >&2
		fDie "${__IN_WHAT} failed. Full log: ${__IN_LOG}"
	fi
}


# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening (default: max); see
#   fHardeningFlags and the header of this script.
#
# @arg $1 string Level: off, on or max.
#
# @stderr Error message for an unknown level.
# @exitcode 0 Valid level.
# @exitcode 1 Unknown level (exits the script via fDie).

fSetHardening() {

	local __IN_LEVEL="$1"
	case "${__IN_LEVEL}" in
		off|on|max) __A_HARDENING_LEVEL="${__IN_LEVEL}" ;;
		*) fDie "--hardening must be off, on or max (got '${__IN_LEVEL}')" ;;
	esac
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
	fLog "fuzzing on: --fuzz-mode ${__A_FUZZ_MODE} (-fsanitize=fuzzer-no-link,$(fFuzzSanitizers)), hardening switched off"
	if [[ "${__A_FUZZ_MODE}" == "msan" ]]; then
		fWarn "msan: every library linked into the fuzzer (libc++, OpenSSL, libFuzzer.a, ...) must be MSan-instrumented too"
	fi
}


# --------------------------
# @fFuzzFlags
# @description Find the fuzzing flags for one target with --fuzzing on:
#   -fsanitize=fuzzer-no-link,<sanitizers> (libFuzzer coverage + sanitizers)
#   plus -g -fno-omit-frame-pointer. Where the sanitizer runtime lacks
#   libFuzzer's __sancov_lowest_stack (Android NDK), the stack-depth part is
#   left out (-fno-sanitize-coverage=stack-depth), otherwise every configure
#   link test fails. Compilers without fuzzer-no-link (Apple Xcode clang) get
#   the coverage instrumentation through
#   -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table.
#   A test program with a call and a comparison (so the coverage hooks are
#   referenced like in configure's tests) is compiled AND linked with the
#   flags first (${__A_OUT_DIR}/flagtest/fuzz.c), so the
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
	local __O_SAN __O_CAND
	local __O_TMP="${__A_OUT_DIR}/flagtest"
	local -a __O_WORDS=()
	__A_FUZZ_CFLAGS=""
	[[ "${__A_FUZZING}" == "on" ]] || return 0
	__O_SAN="$(fFuzzSanitizers)"
	mkdir -p "${__O_TMP}"
	cat > "${__O_TMP}/fuzz.c" <<'EOF'
extern int puts(const char *s);
int main(int argc, char **argv) {
	(void) argc;
	return argv[0][0] == 0x7f ? puts(argv[0]) : 0;
}
EOF
	for __O_CAND in "-fsanitize=fuzzer-no-link,${__O_SAN}" \
			"-fsanitize=fuzzer-no-link,${__O_SAN} -fno-sanitize-coverage=stack-depth" \
			"-fsanitize=${__O_SAN} -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table"; do
		read -r -a __O_WORDS <<< "${__O_CAND}"
		rm -f "${__O_TMP}/fuzz"
		if "${__IN_CC_CMD[@]}" "${__O_WORDS[@]}" -Werror \
				"${__O_TMP}/fuzz.c" -o "${__O_TMP}/fuzz" >/dev/null 2>&1; then
			__A_FUZZ_CFLAGS="${__O_CAND} -g -fno-omit-frame-pointer"
			fLog "[${__IN_LABEL}] fuzzing ${__A_FUZZ_MODE}: ${__A_FUZZ_CFLAGS}"
			return 0
		fi
	done
	fDie "[${__IN_LABEL}] --fuzz-mode ${__A_FUZZ_MODE} (-fsanitize=fuzzer-no-link,${__O_SAN}) is not supported for this target (compiler or sanitizer runtime missing)"
}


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


# --------------------------
# @fAbsDir
# @description Turn a directory path into a clean absolute path: relative
#   paths are taken from the current directory and trailing slashes removed.
#   The directory is not created here.
#
# @arg $1 string Directory path.
# @arg $2 string What the directory is for, used in error messages.
#
# @stdout The absolute path.
# @exitcode 0 If the path is usable.
# @exitcode 1 If the path is empty or "/" (exits the script via fDie).

fAbsDir() {

	local __IN_PURPOSE="$2"
	local __IN_DIR="$1"
	[[ -n "${__IN_DIR}" ]] || fDie "${__IN_PURPOSE} must not be empty"
	[[ "${__IN_DIR}" == /* ]] || __IN_DIR="$(pwd)/${__IN_DIR}"
	while [[ "${__IN_DIR}" == */ && "${__IN_DIR}" != "/" ]]; do
		__IN_DIR="${__IN_DIR%/}"
	done
	[[ "${__IN_DIR}" != "/" ]] || fDie "${__IN_PURPOSE} must not be '/'"
	printf '%s' "${__IN_DIR}"
}


# --------------------------
# @fSetOutDir
# @description Set the build output directory and every path derived from it.
#   The install directory follows it (<out>/install) unless a custom one was
#   set with fSetInstallDir, in either order.
#
# @arg $1 string Output directory path.
#
# @set __A_OUT_DIR string Absolute output directory.
# @set __A_DL_DIR string Download folder (<out>/download).
# @set __A_SRC_DIR string Extracted source folder (<out>/src/libzip-<version>).
# @set __A_BUILD_ROOT string Build trees (<out>/build).
# @set __A_INSTALL_ROOT string Installed results (custom or <out>/install).
# @exitcode 0 If the path is usable.
# @exitcode 1 If the path is empty or "/" (exits the script via fDie).

fSetOutDir() {

	local __IN_DIR="$1"
	local __O_DIR
	__O_DIR="$(fAbsDir "${__IN_DIR}" "output directory")"
	__A_OUT_DIR="${__O_DIR}"
	__A_DL_DIR="${__A_OUT_DIR}/download"
	__A_SRC_DIR="${__A_OUT_DIR}/src/libzip-${__A_LIBZIP_VERSION}"
	__A_BUILD_ROOT="${__A_OUT_DIR}/build"
	__A_INSTALL_ROOT="${__A_INSTALL_DIR:-${__A_OUT_DIR}/install}"
}


# --------------------------
# @fSetInstallDir
# @description Set a custom install directory for the finished libraries.
#   It stays in effect if the output directory is changed afterwards.
#
# @arg $1 string Install directory path.
#
# @set __A_INSTALL_DIR string Absolute custom install directory.
# @set __A_INSTALL_ROOT string Same as __A_INSTALL_DIR.
# @exitcode 0 If the path is usable.
# @exitcode 1 If the path is empty or "/" (exits the script via fDie).

fSetInstallDir() {

	local __IN_DIR="$1"
	local __O_DIR
	__O_DIR="$(fAbsDir "${__IN_DIR}" "install directory")"
	__A_INSTALL_DIR="${__O_DIR}"
	__A_INSTALL_ROOT="${__A_INSTALL_DIR}"
}


# --------------------------
# @fCleanInstall
# @description Remove previous install results. The default install folder
#   (<out>/install) is removed whole; a custom install directory may hold
#   other files, so only the subfolders this script creates are removed.
#   @noargs
#
# @stdout What is being removed.
# @exitcode 0 Always.

fCleanInstall() {

	local __O_ABI
	if [[ -z "${__A_INSTALL_DIR}" ]]; then
		fLog "removing ${__A_INSTALL_ROOT}"
		rm -rf "${__A_INSTALL_ROOT}"
		return 0
	fi
	fLog "removing libzip subfolders in ${__A_INSTALL_ROOT}"
	rm -rf "${__A_INSTALL_ROOT}/ios" "${__A_INSTALL_ROOT}/ios-simulator" \
		   "${__A_INSTALL_ROOT}/macos"
	for __O_ABI in arm64-v8a armeabi-v7a; do
		rm -rf "${__A_INSTALL_ROOT}/android/${__O_ABI}"
	done
	rmdir "${__A_INSTALL_ROOT}/android" 2>/dev/null || true
}

[[ -z "${__A_INSTALL_DIR}" ]] || fSetInstallDir "${__A_INSTALL_DIR}"
fSetOutDir "${__A_OUT_DIR}"


# --------------------------
# @fPolicyFail
# @description Report an OpenSSL policy problem according to __A_OPENSSL_CHECK:
#   stop the script in strict mode, otherwise print a warning.
#
# @arg $@ string Problem description.
#
# @stderr The error or warning.
# @exitcode 0 In warn mode.
# @exitcode 1 In strict mode (exits the script via fDie).

fPolicyFail() {

	local -a __IN_MESSAGE=("$@")
	if [[ "${__A_OPENSSL_CHECK}" == "strict" ]]; then
		fDie "${__IN_MESSAGE[*]:-} (set __A_OPENSSL_CHECK=warn to continue anyway)"
	fi
	fWarn "${__IN_MESSAGE[*]:-}"
}

if command -v ninja >/dev/null 2>&1; then
	__A_GENERATOR="Ninja"
else
	__A_GENERATOR="Unix Makefiles"
fi

# Options shared by every target: static lib only (no shared lib, no
# framework bundle), no tools/tests/docs, no optional compressors.
# Crypto: OpenSSL only. CommonCrypto must be OFF, otherwise libzip would
# prefer it over OpenSSL on Apple platforms.
__A_COMMON_ARGS=(
	-DCMAKE_BUILD_TYPE="${__A_BUILD_TYPE}"
	-DCMAKE_POSITION_INDEPENDENT_CODE=ON
	-DBUILD_SHARED_LIBS=OFF
	-DCMAKE_FRAMEWORK=OFF
	-DCMAKE_MACOSX_BUNDLE=OFF
	-DCMAKE_FIND_FRAMEWORK=NEVER
	-DBUILD_TOOLS=OFF
	-DBUILD_REGRESS=OFF
	-DBUILD_OSSFUZZ=OFF
	-DBUILD_EXAMPLES=OFF
	-DBUILD_DOC=OFF
	-DENABLE_BZIP2=OFF
	-DENABLE_LZMA=OFF
	-DENABLE_ZSTD=OFF
	-DENABLE_OPENSSL=ON
	-DENABLE_COMMONCRYPTO=OFF
	-DENABLE_GNUTLS=OFF
	-DENABLE_MBEDTLS=OFF
	-DENABLE_WINDOWS_CRYPTO=OFF
)

# -------------------------
# Toolchains


# --------------------------
# @fVersionGreater
# @description Compare two dotted version strings numerically, e.g.
#   27.2.12479018 vs 26.3.11579264. Non-numeric parts (like -rc1) count as 0.
#
# @arg $1 string First version.
# @arg $2 string Second version.
#
# @exitcode 0 If the first version is greater than the second.
# @exitcode 1 Otherwise.

fVersionGreater() {

	local __IN_VERSION_A="$1"
	local __IN_VERSION_B="$2"
	local __O_A="${__IN_VERSION_A}." __O_B="${__IN_VERSION_B}." __O_X __O_Y
	while [[ -n "${__O_A}" || -n "${__O_B}" ]]; do
		__O_X="${__O_A%%.*}"; __O_A="${__O_A#*.}"
		__O_Y="${__O_B%%.*}"; __O_B="${__O_B#*.}"
		__O_X="${__O_X%%[!0-9]*}"; __O_Y="${__O_Y%%[!0-9]*}"
		__O_X="$((10#${__O_X:-0}))"; __O_Y="$((10#${__O_Y:-0}))"
		[[ ${__O_X} -gt ${__O_Y} ]] && return 0
		[[ ${__O_X} -lt ${__O_Y} ]] && return 1
	done
	return 1
}


# --------------------------
# @fNdkRevision
# @description Read an NDK's version from its source.properties
#   (Pkg.Revision), falling back to the folder name.
#
# @arg $1 string Path to the NDK folder.
#
# @stdout The version, e.g. 27.2.12479018 or 28.0.12433566-beta1.
# @exitcode 0 Always.

fNdkRevision() {

	local __IN_NDK_DIR="$1"
	local __O_REV=""
	if [[ -f "${__IN_NDK_DIR}/source.properties" ]]; then
		__O_REV="$(sed -n 's/^Pkg\.Revision[[:space:]]*=[[:space:]]*//p' "${__IN_NDK_DIR}/source.properties" \
				   | tr -d '\r' | head -n 1)"
	fi
	printf '%s' "${__O_REV:-${__IN_NDK_DIR}##*/}}"
}


# --------------------------
# @fNewestNdk
# @description Find the newest valid NDK (one that has the CMake toolchain
#   file) inside an SDK's ndk/ folder. Stable releases are preferred; a beta
#   or release candidate is picked only when no stable NDK is installed.
#
# @arg $1 string Path to the SDK's ndk/ folder.
#
# @stdout Path to the chosen NDK, or nothing if none is installed.
# @exitcode 0 Always.

fNewestNdk() {

	local __IN_NDK_ROOT="$1"
	local __O_DIR __O_V
	local __O_STABLE="" __O_STABLE_V="" __O_PRE="" __O_PRE_V=""
	for __O_DIR in "${__IN_NDK_ROOT}"/*; do
		[[ -f "${__O_DIR}/build/cmake/android.toolchain.cmake" ]] || continue
		__O_V="$(fNdkRevision "${__O_DIR}")"
		if [[ "${__O_V}${__O_DIR##*/}" =~ [A-Za-z] ]]; then
			if [[ -z "${__O_PRE}" ]] || fVersionGreater "${__O_V}" "${__O_PRE_V}"; then
				__O_PRE="${__O_DIR}"; __O_PRE_V="${__O_V}"
			fi
		elif [[ -z "${__O_STABLE}" ]] || fVersionGreater "${__O_V}" "${__O_STABLE_V}"; then
			__O_STABLE="${__O_DIR}"; __O_STABLE_V="${__O_V}"
		fi
	done
	printf '%s' "${__O_STABLE:-${__O_PRE}}"
}


# --------------------------
# @fResolveNdk
# @description Work out the NDK path when __A_ANDROID_NDK is not set: use
#   the system variable ANDROID_HOME and pick the newest installed NDK.
#   @noargs
#
# @set __A_ANDROID_NDK string Resolved NDK path (unchanged if already set).
# @set __A_ANDROID_NDK_SOURCE string How the NDK was found, for the log.
# @exitcode 0 If an NDK path was determined.
# @exitcode 1 If ANDROID_HOME is not set or no NDK was found (__A_ANDROID_NDK stays empty).

fResolveNdk() {

	local __O_SDK __O_FOUND
	if [[ -n "${__A_ANDROID_NDK}" ]]; then
		[[ -n "${__A_ANDROID_NDK_SOURCE}" ]] || __A_ANDROID_NDK_SOURCE="--ndk / __A_ANDROID_NDK"
		return 0
	fi

	if [[ -z "${__A_ANDROID_HOME}" ]]; then
		__A_ANDROID_NDK_SOURCE="no --ndk given and ANDROID_HOME is not set"
		return 1
	fi
	__O_SDK="${__A_ANDROID_HOME%/}"
	__A_ANDROID_NDK_SOURCE="ANDROID_HOME"

	__O_FOUND="$(fNewestNdk "${__O_SDK}/ndk")"
	if [[ -n "${__O_FOUND}" ]]; then
		__A_ANDROID_NDK="${__O_FOUND}"
		__A_ANDROID_NDK_SOURCE+=", newest installed: $(fNdkRevision "${__O_FOUND}")"
		return 0
	fi
	if [[ -f "${__O_SDK}/ndk-bundle/build/cmake/android.toolchain.cmake" ]]; then
		__A_ANDROID_NDK="${__O_SDK}/ndk-bundle"
		__A_ANDROID_NDK_SOURCE+=", ndk-bundle"
		return 0
	fi

	__A_ANDROID_NDK_SOURCE="no NDK found in '${__O_SDK}/ndk'"
	return 1
}


# --------------------------
# @fCheckNdk
# @description Resolve the NDK (see fResolveNdk) and check that it exists and
#   its path has no whitespace.
#   @noargs
#
# @set __A_ANDROID_NDK string Resolved NDK path.
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If the NDK toolchain file exists and the path is safe.
# @exitcode 1 If no NDK is found, it is incomplete, or its path contains whitespace (exits the
#   script via fDie).

fCheckNdk() {

	fResolveNdk || fDie "Android NDK: ${__A_ANDROID_NDK_SOURCE}. Install an NDK with the Android SDK Manager, set ANDROID_HOME to your SDK, or pass --ndk <path>."
	[[ ! "${__A_ANDROID_NDK}" =~ [[:space:]] ]] \
		|| fDie "Android NDK path '${__A_ANDROID_NDK}' contains spaces. Move the SDK/NDK to a path without spaces."
	[[ -f "${__A_ANDROID_NDK}/build/cmake/android.toolchain.cmake" ]] \
		|| fDie "Android NDK not found at '${__A_ANDROID_NDK}' (${__A_ANDROID_NDK_SOURCE}). Check --ndk or ANDROID_HOME."
}


# --------------------------
# @fNdkTool
# @description Find a tool in the NDK's prebuilt LLVM toolchain. The host
#   folder is darwin-x86_64 even on Apple Silicon, so it is matched by glob.
#
# @arg $1 string Tool name, e.g. clang, llvm-nm or llvm-readelf.
#
# @stdout Full path to the tool.
# @exitcode 0 If the tool is found.
# @exitcode 1 If the tool is missing (exits the script via fDie).

fNdkTool() {

	local __IN_TOOL="$1"
	local __O_MATCHES=( "${__A_ANDROID_NDK}"/toolchains/llvm/prebuilt/*/bin/"${__IN_TOOL}" )
	[[ -x "${__O_MATCHES[0]}" ]] \
		|| fDie "'${__IN_TOOL}' not found in ${__A_ANDROID_NDK}/toolchains/llvm/prebuilt/*/bin"
	printf '%s' "${__O_MATCHES[0]}"
}


# --------------------------
# @fSetAppleCc
# @description Set the compiler command used by the hardening probes to Apple
#   clang for an SDK. Stored as an array so paths with spaces stay intact.
#
# @arg $1 string SDK name: iphoneos, iphonesimulator or macosx.
#
# @set __A_CC_CMD array clang path, -isysroot and the SDK path.
# @exitcode 0 If xcrun finds the SDK.
# @exitcode 1 If xcrun fails.

fSetAppleCc() {

	local __IN_SDK="$1"
	local __O_CLANG __O_SDK
	__O_CLANG="$(xcrun --sdk "${__IN_SDK}" -f clang)"
	__O_SDK="$(xcrun --sdk "${__IN_SDK}" --show-sdk-path)"
	__A_CC_CMD=( "${__O_CLANG}" -isysroot "${__O_SDK}" )
}

# -------------------------
# OpenSSL


# --------------------------
# @fCheckOpenssl
# @description Check that a folder holds OpenSSL headers and a static libcrypto.a.
#
# @arg $1 string Path to the OpenSSL folder (include/ and lib/ inside).
# @arg $2 string Label used in error messages (platform name).
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If include/openssl/evp.h and lib/libcrypto.a exist.
# @exitcode 1 If either is missing (exits the script via fDie).

fCheckOpenssl() {

	local __IN_DIR="$1" __IN_LABEL="$2"
	[[ -f "${__IN_DIR}/include/openssl/evp.h" ]] \
		|| fDie "${__IN_LABEL}: OpenSSL headers not found in '${__IN_DIR}/include/openssl'. Check --openssl-dir."
	[[ -f "${__IN_DIR}/lib/libcrypto.a" ]] \
		|| fDie "${__IN_LABEL}: static '${__IN_DIR}/lib/libcrypto.a' not found. Check --openssl-dir."
}


# --------------------------
# @fOpensslVersion
# @description Read the OpenSSL version from include/openssl/opensslv.h.
#   Only OpenSSL 3.0+ defines OPENSSL_VERSION_MAJOR/MINOR/PATCH.
#
# @arg $1 string Path to the OpenSSL folder.
#
# @stdout Version as MAJOR.MINOR.PATCH, or nothing for OpenSSL older than 3.0.
# @exitcode 0 Always.

fOpensslVersion() {

	local __IN_OPENSSL_DIR="$1"
	local __O_H="${__IN_OPENSSL_DIR}/include/openssl/opensslv.h" __O_PART __O_V="" __O_N
	[[ -f "${__O_H}" ]] || return 0
	for __O_PART in MAJOR MINOR PATCH; do
		__O_N="$(sed -n "s/^#[[:space:]]*define[[:space:]][[:space:]]*OPENSSL_VERSION_${__O_PART}[[:space:]][[:space:]]*\([0-9][0-9]*\).*/\1/p" "${__O_H}" | head -n 1)"
		[[ -n "${__O_N}" ]] || return 0
		__O_V+="${__O_V:+.}${__O_N}"
	done
	printf '%s' "${__O_V}"
}


# --------------------------
# @fCheckOpensslVersion
# @description Check that the OpenSSL version belongs to a supported release
#   series listed in __A_OPENSSL_ALLOWED_SERIES.
#
# @arg $1 string Path to the OpenSSL folder.
# @arg $2 string Label used in messages (platform name).
#
# @stdout The version found.
# @exitcode 0 If the series is allowed (or in warn mode).
# @exitcode 1 If the version is unknown or not allowed, in strict mode.

fCheckOpensslVersion() {

	local __IN_DIR="$1" __IN_LABEL="$2" __O_V __O_SERIES __O_S
	__O_V="$(fOpensslVersion "${__IN_DIR}")"
	if [[ -z "${__O_V}" ]]; then
		fPolicyFail "${__IN_LABEL}: OpenSSL in '${__IN_DIR}' is older than 3.0 or its version is unreadable; use a supported release (${__A_OPENSSL_ALLOWED_SERIES})"
		return 0
	fi
	fLog "OpenSSL ${__IN_LABEL}: ${__O_V}"
	__O_SERIES="${__O_V%.*}"
	for __O_S in ${__A_OPENSSL_ALLOWED_SERIES}; do
		[[ "${__O_SERIES}" == "${__O_S}" ]] && return 0
	done
	fPolicyFail "${__IN_LABEL}: OpenSSL ${__O_V} is not in a supported series (${__A_OPENSSL_ALLOWED_SERIES}); rebuild OpenSSL from a supported release"
}


# --------------------------
# @fCheckOpensslHardening
# @description Check that libcrypto.a was compiled with stack protection and
#   FORTIFY, by looking for __stack_chk_fail and *_chk references.
#
# @arg $1 string Path to libcrypto.a.
# @arg $2 string Label used in messages (platform name).
# @arg $@ string nm command (from $3 on).
#
# @stdout Number of references found.
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If both are present (or in warn mode, or with --fuzzing on: warning only).
# @exitcode 1 If either is missing, in strict mode.

fCheckOpensslHardening() {

	local __IN_LIB="$1" __IN_LABEL="$2"; shift 2
	local -a __IN_ARGS=("$@")
	local __O_SYMS __O_STACK __O_FORT
	__O_SYMS="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} "${__IN_LIB}" 2>/dev/null || true)"
	__O_STACK="$(printf '%s\n' "${__O_SYMS}" | grep -c '__stack_chk_fail' || true)"
	__O_FORT="$(printf '%s\n' "${__O_SYMS}" | grep -v 'stack_chk' \
				| grep -cE '__[a-z0-9_]+_chk([^a-z0-9_]|$)' || true)"
	fLog "OpenSSL ${__IN_LABEL}: ${__O_STACK} stack-protector refs, ${__O_FORT} FORTIFY refs"
	# A fuzzing build is linked against a fuzzing (unhardened) OpenSSL.
	if [[ "${__A_FUZZING}" == "on" ]]; then
		[[ "${__O_STACK}" -gt 0 && "${__O_FORT}" -gt 0 ]] \
			|| fWarn "${__IN_LABEL}: ${__IN_LIB} is not hardened (expected with --fuzzing on)"
		return 0
	fi
	[[ "${__O_STACK}" -gt 0 ]] \
		|| fPolicyFail "${__IN_LABEL}: ${__IN_LIB} was not built with stack protection (-fstack-protector-strong)"
	[[ "${__O_FORT}" -gt 0 ]] \
		|| fPolicyFail "${__IN_LABEL}: ${__IN_LIB} was not built with FORTIFY (-D_FORTIFY_SOURCE=2/3 and -O2)"
}


# --------------------------
# @fCheckElfArch
# @description Check that every object in an ELF static library targets the
#   expected machine.
#
# @arg $1 string Path to the static library.
# @arg $2 string Label used in messages.
# @arg $3 string Expected machine as printed by readelf (AArch64 or ARM).
# @arg $@ string readelf command (from $4 on).
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If all objects match.
# @exitcode 1 If any object is for another machine (exits the script via fDie).

fCheckElfArch() {

	local __IN_LIB="$1" __IN_LABEL="$2" __IN_WANT="$3"; shift 3
	local -a __IN_ARGS=("$@")
	local __O_FOUND
	__O_FOUND="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} -h "${__IN_LIB}" 2>/dev/null \
		| sed -n 's/^[[:space:]]*Machine:[[:space:]]*//p' | sort -u | tr '\n' ',' )"
	__O_FOUND="${__O_FOUND%,}"
	[[ "${__O_FOUND}" == "${__IN_WANT}" ]] \
		|| fDie "${__IN_LABEL}: ${__IN_LIB} is for '${__O_FOUND:-unknown}', expected '${__IN_WANT}'"
}


# --------------------------
# @fCheckBranchProtection
# @description Report how many objects of an arm64 ELF library carry the
#   BTI/PAC property. The linker drops BTI for the whole binary if any object
#   lacks it. Warning only, as most prebuilt OpenSSL builds omit it.
#
# @arg $1 string Path to the static library.
# @arg $2 string Label used in messages.
# @arg $@ string readelf command (from $3 on).
#
# @stdout The number of objects with BTI/PAC.
# @exitcode 0 Always.

fCheckBranchProtection() {

	local __IN_LIB="$1" __IN_LABEL="$2"; shift 2
	local -a __IN_ARGS=("$@")
	local __O_NOTES __O_TOTAL __O_BTI
	__O_NOTES="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} --notes "${__IN_LIB}" 2>/dev/null || true)"
	__O_TOTAL="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} -h "${__IN_LIB}" 2>/dev/null | grep -c 'Machine:' || true)"
	__O_BTI="$(printf '%s\n' "${__O_NOTES}" | grep -ciE 'aarch64 feature:.*BTI' || true)"
	fLog "OpenSSL ${__IN_LABEL}: ${__O_BTI} of ${__O_TOTAL} objects with BTI/PAC"
	[[ "${__O_BTI}" -ge "${__O_TOTAL}" && "${__O_TOTAL}" -gt 0 ]] \
		|| fWarn "${__IN_LABEL}: not all of libcrypto.a has BTI/PAC; build OpenSSL with -mbranch-protection=standard to keep BTI in your app"
}


# --------------------------
# @fCheckAppleArch
# @description Check the architectures and Apple platform of a Mach-O static
#   library, so device, simulator and macOS libraries are not mixed up.
#
# @arg $1 string Path to the static library.
# @arg $2 string Label used in messages.
# @arg $3 string Expected platform: ios, iossim or macos.
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If arm64 is present and the platform matches.
# @exitcode 1 If arm64 is missing or the platform differs (exits via fDie).

fCheckAppleArch() {

	local __IN_LIB="$1" __IN_LABEL="$2" __IN_WANT="$3" __O_ARCHS __O_PLAT __O_RE
	__O_ARCHS="$(xcrun lipo -archs "${__IN_LIB}" 2>/dev/null || true)"
	[[ " ${__O_ARCHS} " == *" arm64 "* ]] \
		|| fDie "${__IN_LABEL}: ${__IN_LIB} has no arm64 slice (found: '${__O_ARCHS:-none}')"
	[[ "${__O_ARCHS}" == "arm64" ]] \
		|| fWarn "${__IN_LABEL}: ${__IN_LIB} also contains '${__O_ARCHS}'; only arm64 is used"

	case "${__IN_WANT}" in
		ios)    __O_RE='^(2|IOS)$' ;;
		iossim) __O_RE='^(7|IOSSIMULATOR)$' ;;
		macos)  __O_RE='^(1|MACOS)$' ;;
	esac
	__O_PLAT="$(xcrun otool -l -arch arm64 "${__IN_LIB}" 2>/dev/null \
		| awk '/LC_BUILD_VERSION/{f=1} f && $1=="platform"{print $2; f=0}' | sort -u)"
	if [[ -z "${__O_PLAT}" ]]; then
		fWarn "${__IN_LABEL}: could not read the Apple platform of ${__IN_LIB}"
	elif printf '%s\n' "${__O_PLAT}" | grep -qvE "${__O_RE}"; then
		# At least one object is built for a different Apple platform.
		fDie "${__IN_LABEL}: ${__IN_LIB} is built for platform '$(printf '%s' "${__O_PLAT}" | tr '\n' ' ')', not ${__IN_WANT}"
	fi
}


# --------------------------
# @fVerifyOpensslApple
# @description Verify one Apple OpenSSL folder: files, version, architecture,
#   platform and hardening.
#
# @arg $1 string Path to the OpenSSL folder.
# @arg $2 string Label used in messages.
# @arg $3 string Expected platform: ios, iossim or macos.
#
# @stdout Version and hardening summary.
# @exitcode 0 If the checks pass (or only warnings).
# @exitcode 1 If a check fails.

fVerifyOpensslApple() {

	local __IN_PLATFORM="$3"
	local __IN_DIR="$1" __IN_LABEL="$2"
	fCheckOpenssl "${__IN_DIR}" "${__IN_LABEL}"
	fCheckOpensslVersion "${__IN_DIR}" "${__IN_LABEL}"
	fCheckAppleArch "${__IN_DIR}/lib/libcrypto.a" "${__IN_LABEL}" "${__IN_PLATFORM}"
	fCheckOpensslHardening "${__IN_DIR}/lib/libcrypto.a" "${__IN_LABEL}" xcrun nm -arch arm64
}


# --------------------------
# @fVerifyOpensslAndroid
# @description Verify one Android OpenSSL folder: files, version, machine,
#   hardening and (arm64) BTI/PAC.
#
# @arg $1 string Android ABI (arm64-v8a or armeabi-v7a).
#
# @stdout Version and hardening summary.
# @exitcode 0 If the checks pass (or only warnings).
# @exitcode 1 If a check fails.

fVerifyOpensslAndroid() {

	local __IN_ABI="$1" __O_DIR __O_NM __O_READELF __O_MACHINE
	local __O_LABEL="android/${__IN_ABI}"
	__O_DIR="$(fAndroidOpensslDir "${__IN_ABI}")"
	__O_NM="$(fNdkTool llvm-nm)"
	__O_READELF="$(fNdkTool llvm-readelf)"
	case "${__IN_ABI}" in
		arm64-v8a)   __O_MACHINE="AArch64" ;;
		armeabi-v7a) __O_MACHINE="ARM" ;;
		*)           fDie "unsupported Android ABI '${__IN_ABI}' (only arm64-v8a and armeabi-v7a)" ;;
	esac

	fCheckOpenssl "${__O_DIR}" "${__O_LABEL}"
	fCheckOpensslVersion "${__O_DIR}" "${__O_LABEL}"
	fCheckElfArch "${__O_DIR}/lib/libcrypto.a" "${__O_LABEL}" "${__O_MACHINE}" "${__O_READELF}"
	fCheckOpensslHardening "${__O_DIR}/lib/libcrypto.a" "${__O_LABEL}" "${__O_NM}"
	if [[ "${__IN_ABI}" == "arm64-v8a" ]]; then
		fCheckBranchProtection "${__O_DIR}/lib/libcrypto.a" "${__O_LABEL}" "${__O_READELF}"
	fi
}


# --------------------------
# @fSetOpensslArgs
# @description Build the CMake arguments that point find_package(OpenSSL) at a
#   folder. The paths are given explicitly because the iOS and Android
#   toolchains restrict CMake's search to the SDK/NDK sysroot.
#
# @arg $1 string Path to the OpenSSL folder.
#
# @set __A_OPENSSL_ARGS array CMake arguments for that OpenSSL folder.
# @exitcode 0 Always.

fSetOpensslArgs() {

	local __IN_DIR="$1"
	if (( ! __A_NEEDS_OPENSSL )); then
		__A_OPENSSL_ARGS=()
		return 0
	fi
	__A_OPENSSL_ARGS=(
		-DOPENSSL_ROOT_DIR="${__IN_DIR}"
		-DOPENSSL_USE_STATIC_LIBS=TRUE
		-DOPENSSL_INCLUDE_DIR="${__IN_DIR}/include"
		-DOPENSSL_CRYPTO_LIBRARY="${__IN_DIR}/lib/libcrypto.a"
	)
	if [[ -f "${__IN_DIR}/lib/libssl.a" ]]; then
		__A_OPENSSL_ARGS+=(-DOPENSSL_SSL_LIBRARY="${__IN_DIR}/lib/libssl.a")
	fi
}


# --------------------------
# @fAndroidOpensslDir
# @description Resolve the OpenSSL folder for one Android ABI:
#   <__A_OPENSSL_ANDROID>/<abi>. A trailing slash is ignored.
#
# @arg $1 string Android ABI (arm64-v8a or armeabi-v7a).
#
# @stdout Path to the OpenSSL folder for that ABI.
# @exitcode 0 Always.

fAndroidOpensslDir() {

	local __IN_ABI="$1"
	printf '%s/%s' "${__A_OPENSSL_ANDROID%/}" "${__IN_ABI}"
}

# -------------------------
# Build


# --------------------------
# @fVerifyStatic
# @description Check that an install folder holds a real static libzip.a and no
#   shared library or framework output.
#
# @arg $1 string Build name, used in error messages.
# @arg $2 string Path to the install folder.
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If lib/libzip.a is a static archive and nothing shared exists.
# @exitcode 1 If libzip.a is missing or not an archive, or a .so/.dylib/.tbd/ framework is found
#   (exits the script via fDie).

fVerifyStatic() {

	local __IN_NAME="$1" __IN_IDIR="$2" __O_BAD
	local __O_LIB="${__IN_IDIR}/lib/libzip.a"

	[[ -f "${__O_LIB}" ]] || fDie "${__IN_NAME}: libzip.a was not produced"
	[[ "$(head -c 7 "${__O_LIB}")" == '!<arch>' ]] \
		|| fDie "${__IN_NAME}: ${__O_LIB} is not a static archive"

	__O_BAD="$(find "${__IN_IDIR}" \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' \
								   -o -name '*.tbd' -o -name '*.framework' \
								   -o -name '*.xcframework' \) -print)"
	[[ -z "${__O_BAD}" ]] || fDie "${__IN_NAME}: unexpected shared library/framework output:
${__O_BAD}"
}


# --------------------------
# @fWriteLinkingNotes
# @description Write LINKING.txt into an install folder with the linker
#   hardening the final app must keep, since a static library cannot set it.
#
# @arg $1 string Build name; android/* selects the Android text.
# @arg $2 string Path to the install folder.
#
# @exitcode 0 Always.

fWriteLinkingNotes() {

	local __IN_NAME="$1" __IN_DIR="$2"
	local __O_FILE="${__IN_DIR}/LINKING.txt"
	if [[ "${__IN_NAME}" == android/* ]]; then
		cat > "${__O_FILE}" <<'EOF'
Link libzip.a into your app's shared library (.so) together with libcrypto.a
and zlib, in this order:  libzip.a  libcrypto.a  -lz

Final .so linker hardening (a static library cannot set these):
  -Wl,-z,relro -Wl,-z,now          RELRO + BIND_NOW (read-only GOT)
  -Wl,-z,noexecstack               non-executable stack
  -Wl,-z,max-page-size=16384       16 KB page alignment (required by
                                   Google Play for apps targeting
                                   Android 15+ / API 35+)
  -Wl,--build-id=sha1              (optional) stable build IDs

CMake / Qt:
  target_link_options(app PRIVATE
      -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,-z,max-page-size=16384)
  NDK r27: also pass -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON
  NDK r28+: 16 KB alignment is the default.

Gradle (externalNativeBuild.cmake.arguments):
  "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON"

Check the final binary:
  ./build_libzip.sh check-app path/to/libyourapp.so
EOF
	else
		cat > "${__O_FILE}" <<'EOF'
Link libzip.a into your app together with libcrypto.a and zlib:
  libzip.a  libcrypto.a  -lz   (Xcode: add libz.tbd)

Final binary linker hardening (a static library cannot set these):
  - PIE: on by default in Xcode and Qt; do not pass -Wl,-no_pie
  - no executable stack: do not pass -Wl,-allow_stack_execute
  - keep "Strip Linked Product" and dead-code stripping (-Wl,-dead_strip)
    for release builds

Check the final binary (the executable inside the .app bundle):
  ./build_libzip.sh check-app path/to/YourApp.app/YourApp
EOF
	fi
}


# --------------------------
# @fInstallSubdir
# @description Map a build name to its install subfolder. The iOS device
#   build is installed as "ios" (without -arm64); all others keep their name.
#
# @arg $1 string Build name (ios-arm64, ios-simulator, macos, android/<abi>).
#
# @stdout The install subfolder name.
# @exitcode 0 Always.

fInstallSubdir() {

	local __IN_BUILD_NAME="$1"
	case "${__IN_BUILD_NAME}" in
		ios-arm64) printf 'ios' ;;
		*)         printf '%s' "${__IN_BUILD_NAME}" ;;
	esac
}


# --------------------------
# @fBuildOne
# @description Configure, build and install libzip for one platform/arch, then
#   verify OpenSSL was used and the output is static only. CMake package and
#   pkg-config files are removed. Writes HARDENING.txt (flags, OpenSSL used)
#   and LINKING.txt.
#
# @arg $1 string Build name, also the build subfolder name (ios-arm64, ios-simulator, macos, or
#   android/<abi>); the install subfolder comes from fInstallSubdir.
# @arg $2 string C compiler flags (hardening flags).
# @arg $3 string Path to the OpenSSL folder for this platform.
# @arg $@ string Extra CMake arguments (from $4 on).
#
# @stdout Progress messages (CMake and compiler output go to configure.log, build.log and
#   install.log in the build folder; the last lines are shown on failure).
# @stderr Errors.
# @exitcode 0 If the build succeeded.
# @exitcode 1 If OpenSSL is missing or not picked up, the build fails, or the output holds
#   anything but static libraries, headers, HARDENING.txt and LINKING.txt.

fBuildOne() {

	local __IN_NAME="$1" __IN_CFLAGS="$2" __IN_SSL_DIR="$3"; shift 3
	local -a __IN_ARGS=("$@")
	local __O_BDIR="${__A_BUILD_ROOT}/${__IN_NAME}"
	local __O_IDIR
	__O_IDIR="${__A_INSTALL_ROOT}/$(fInstallSubdir "${__IN_NAME}")"

	fCheckOpenssl "${__IN_SSL_DIR}" "${__IN_NAME}"
	fSetOpensslArgs "${__IN_SSL_DIR}"

	fLog "Building libzip ${__A_LIBZIP_VERSION} for ${__IN_NAME}"
	fLog "C flags: ${__IN_CFLAGS:-(none)}"
	fLog "OpenSSL: ${__IN_SSL_DIR}"
	rm -rf "${__O_BDIR}" "${__O_IDIR}"
	mkdir -p "${__O_BDIR}"

	fRunLogged "${__IN_NAME}: CMake configure" "${__O_BDIR}/configure.log" \
		cmake -S "${__A_SRC_DIR}" -B "${__O_BDIR}" -G "${__A_GENERATOR}" \
		"${__A_COMMON_ARGS[@]}" \
		"${__A_OPENSSL_ARGS[@]}" \
		-DCMAKE_INSTALL_PREFIX="${__O_IDIR}" \
		-DCMAKE_C_FLAGS="${__IN_CFLAGS}" \
		${__IN_ARGS[@]+"${__IN_ARGS[@]}"}

	# libzip only warns (and builds without encryption) if OpenSSL isn't
	# usable, so make that a hard error.
	if (( __A_NEEDS_OPENSSL )); then
		grep -q '^#define HAVE_OPENSSL' "${__O_BDIR}/config.h" 2>/dev/null \
			|| fDie "${__IN_NAME}: libzip did not pick up OpenSSL from '${__IN_SSL_DIR}' (see ${__O_BDIR}/configure.log)"
	fi

	fRunLogged "${__IN_NAME}: build" "${__O_BDIR}/build.log" \
		cmake --build "${__O_BDIR}" --config "${__A_BUILD_TYPE}" --parallel "${__A_JOBS}"
	fRunLogged "${__IN_NAME}: install" "${__O_BDIR}/install.log" \
		cmake --install "${__O_BDIR}" --config "${__A_BUILD_TYPE}"
	# CMake package and pkg-config files are not part of the static-only output.
	rm -rf "${__O_IDIR:?}/lib/cmake" "${__O_IDIR:?}/lib/pkgconfig" "${__O_IDIR:?}/share" "${__O_IDIR:?}/bin"

	fVerifyStatic "${__IN_NAME}" "${__O_IDIR}"

	# Record the flags and inputs used, for audits.
	printf 'libzip %s (%s)\nsource sha256: %s\nhardening level: %s\nfuzzing: %s\nC flags: %s\nOpenSSL: %s (%s)\n' \
		"${__A_LIBZIP_VERSION}" "${__A_BUILD_TYPE}" "${__A_LIBZIP_SHA256}" "${__A_HARDENING_LEVEL}" \
		"${__A_FUZZING}${__A_FUZZ_MODE:+ (${__A_FUZZ_MODE})}" \
		"${__IN_CFLAGS}" "$(fOpensslVersion "${__IN_SSL_DIR}")" "${__IN_SSL_DIR}" \
		> "${__O_IDIR}/HARDENING.txt"
	fWriteLinkingNotes "${__IN_NAME}" "${__O_IDIR}"
	fVerifyStaticOnly "${__O_IDIR}" "${__IN_NAME}" "HARDENING.txt LINKING.txt"
}

# -------------------------
# Hardening
# Candidate flags; each entry is tried as one unit.
# --hardening on:
__A_HARDEN_ON=(
	"-fstack-protector-strong"
	"@FORTIFY@"     # always -D_FORTIFY_SOURCE=2 with --hardening on
	"-Wformat -Wformat-security"
	"-fPIC"
)
# --hardening max (with __A_HARDEN_ANDROID / __A_HARDEN_APPLE):
__A_HARDEN_COMMON=(
	"-fstack-protector-strong"
	"@FORTIFY@"     # replaced by -D_FORTIFY_SOURCE=3 or =2, see fFortifyLevel
	"-ftrivial-auto-var-init=zero"
	"-fno-strict-overflow"
	"-fno-delete-null-pointer-checks"
	"-fvisibility=hidden"
	"-Wformat -Wformat-security -Werror=format-security"
	"-fPIC"
	"-fsanitize=bounds -fsanitize-trap=bounds"
)
__A_HARDEN_ANDROID=(
	"-fstack-clash-protection"
	"-mbranch-protection=standard"
)
__A_HARDEN_APPLE=(
	"-fstack-clash-protection"
)


# --------------------------
# @fFortifyLevel
# @description Find the highest _FORTIFY_SOURCE level the C library really
#   enforces, using the compiler in __A_CC_CMD. Compilers accept
#   -D_FORTIFY_SOURCE=3 everywhere, but only C libraries that support level 3
#   turn it into checks. The probe copies into a malloc'd buffer of run-time
#   size: only level 3 can see that size, so only level 3 makes the compiler
#   call __memcpy_chk instead of memcpy.
#
# @arg $1 string Space-separated target triples; all must support level 3.
#
# @stdout 3 if level 3 is enforced for every triple, otherwise 2.
# @exitcode 0 Always.

fFortifyLevel() {

	local __IN_TRIPLES="$1" __O_TRIPLE __O_ASM
	local __O_PROBE='#include <stdlib.h>
#include <string.h>
void *fProbe(size_t n, size_t m, const void *s)
{ char *p = malloc(n); if (p) memcpy(p, s, m); return p; }'

	for __O_TRIPLE in ${__IN_TRIPLES}; do
		__O_ASM="$(printf '%s\n' "${__O_PROBE}" \
			| "${__A_CC_CMD[@]}" -target "${__O_TRIPLE}" -O2 \
				-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3 -x c -S - -o - 2>/dev/null)" \
			|| { printf '2'; return 0; }
		[[ "${__O_ASM}" == *__memcpy_chk* ]] || { printf '2'; return 0; }
	done
	printf '3'
}


# --------------------------
# @fHardeningFlags
# @description Select the hardening flags the compiler in __A_CC_CMD accepts.
#   Each candidate is test-compiled with -Werror for every triple, so a
#   multi-arch build only gets flags valid on all its architectures.
#   --hardening off: no flags. on: __A_HARDEN_ON is used instead of the
#   given candidates and @FORTIFY@ is level 2. max: the given candidates,
#   @FORTIFY@ is the level found by fFortifyLevel (3 or 2).
#
# @arg $1 string Space-separated target triples.
# @arg $@ string Candidate flags for max (from $2 on); each entry is tested as one unit.
#
# @stdout Accepted flags, space-separated; empty with --hardening off.
# @stderr Warning for every candidate the compiler rejects.
# @exitcode 0 Always.

fHardeningFlags() {

	[[ "${__A_HARDENING_LEVEL}" != "off" ]] || return 0
	local __IN_TRIPLES="$1"; shift
	local -a __IN_ARGS=("$@")
	local __O_OUT="" __O_FLAG __O_TRIPLE __O_OK
	local -a __O_FLAG_WORDS
	[[ "${__A_HARDENING_LEVEL}" != "on" ]] || __IN_ARGS=("${__A_HARDEN_ON[@]}")
	for __O_FLAG in ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}; do
		if [[ "${__O_FLAG}" == "@FORTIFY@" && "${__A_HARDENING_LEVEL}" == "on" ]]; then
			__O_FLAG="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2"
		elif [[ "${__O_FLAG}" == "@FORTIFY@" ]]; then
			__O_FLAG="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=$(fFortifyLevel "${__IN_TRIPLES}")"
		fi
		read -r -a __O_FLAG_WORDS <<< "${__O_FLAG}"
		__O_OK=1
		for __O_TRIPLE in ${__IN_TRIPLES}; do
			if ! printf 'int f(void){return 0;}\n' \
				| "${__A_CC_CMD[@]}" -target "${__O_TRIPLE}" -O2 -Werror \
					"${__O_FLAG_WORDS[@]}" -x c -c - -o /dev/null >/dev/null 2>&1; then
				__O_OK=0; break
			fi
		done
		if [[ ${__O_OK} -eq 1 ]]; then
			__O_OUT+="${__O_FLAG} "
		else
			fWarn "compiler does not accept '${__O_FLAG}' for ${__IN_TRIPLES}, skipped"
		fi
	done
	printf '%s' "${__O_OUT% }"
}

# -------------------------
# Download


# --------------------------
# @fSha256
# @description Compute the SHA-256 of a file with whichever tool exists.
#
# @arg $1 string Path to the file.
#
# @stdout The lowercase hex SHA-256.
# @exitcode 0 If a hash tool is available.
# @exitcode 1 If no SHA-256 tool is found (exits the script via fDie).

fSha256() {

	local __IN_FILE="$1"
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "${__IN_FILE}" | awk '{print $1}'
	elif command -v sha256sum >/dev/null 2>&1; then
		sha256sum "${__IN_FILE}" | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 -r "${__IN_FILE}" | awk '{print $1}'
	else
		fDie "no SHA-256 tool found (shasum, sha256sum or openssl)"
	fi
}


# --------------------------
# @fVerifySha256
# @description Check a file against the pinned SHA-256 in __A_LIBZIP_SHA256.
#   A mismatching file is deleted so it is never used.
#
# @arg $1 string Path to the file.
#
# @stdout Confirmation line (fOk).
# @stderr Errors (fDie).
# @exitcode 0 If the hash matches.
# @exitcode 1 If it differs; the file is deleted (exits the script via fDie).

fVerifySha256() {

	local __IN_FILE="$1" __O_ACTUAL
	__O_ACTUAL="$(fSha256 "${__IN_FILE}")"
	if [[ "${__O_ACTUAL}" != "${__A_LIBZIP_SHA256}" ]]; then
		rm -f "${__IN_FILE}"
		fDie "SHA-256 mismatch for ${__A_TARBALL_NAME}: expected ${__A_LIBZIP_SHA256}, got ${__O_ACTUAL}. The file was deleted."
	fi
	fOk "SHA-256 OK: ${__O_ACTUAL}"
}


# --------------------------
# @fCheckArchivePaths
# @description Check that every archive entry stays inside the expected
#   top-level folder (no absolute paths, no ".." components).
#
# @arg $1 string Path to the .tar.xz archive.
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If all entries are safe.
# @exitcode 1 If an entry escapes the folder (exits the script via fDie).

fCheckArchivePaths() {

	local __IN_ARCHIVE="$1"
	local __O_PREFIX="libzip-${__A_LIBZIP_VERSION}/" __O_BAD
	__O_BAD="$(tar -tJf "${__IN_ARCHIVE}" | awk -v p="${__O_PREFIX}" \
		'index($0, p) != 1 || $0 ~ /(^|\/)\.\.(\/|$)/ { print; exit }')"
	[[ -z "${__O_BAD}" ]] || fDie "unsafe path in ${__A_TARBALL_NAME}: '${__O_BAD}'"
}


# --------------------------
# @fFetchSource
# @description Download, verify and unpack the libzip source. The tarball is
#   fetched over HTTPS only (with --hardening max also every redirect) and its
#   SHA-256 is checked after download and on
#   every run. The source tree is reused only if it was extracted from a
#   tarball with the same verified hash.
#   @noargs
#
# @stdout Download, verification and extraction progress.
# @exitcode 0 If the verified source is ready.
# @exitcode 1 If no checksum is known, the download fails, the checksum does not match or the
#   archive is unsafe or malformed.

fFetchSource() {

	[[ "${__A_LIBZIP_SHA256}" =~ ^[0-9a-f]{64}$ ]] \
		|| fDie "no SHA-256 known for libzip ${__A_LIBZIP_VERSION}; set __A_LIBZIP_SHA256 to the hash of ${__A_TARBALL_NAME} from a trusted source"

	local __O_TARBALL="${__A_DL_DIR}/${__A_TARBALL_NAME}"
	local __O_MARKER="${__A_SRC_DIR}/.verified-sha256"
	local __O_TMP
	local -a __O_REDIR=()

	fNeed curl
	fNeed tar
	mkdir -p "${__A_DL_DIR}" "$(dirname "${__A_SRC_DIR}")"

	if [[ ! -f "${__O_TARBALL}" ]]; then
		fLog "Downloading ${__A_SRC_URL}"
		rm -f "${__O_TARBALL}.part"
		__O_REDIR=()
		[[ "${__A_HARDENING_LEVEL}" != "max" ]] || __O_REDIR=(--proto-redir '=https')
		curl --proto '=https' ${__O_REDIR[@]+"${__O_REDIR[@]}"} --tlsv1.2 -fL --retry 3 \
			-o "${__O_TARBALL}.part" "${__A_SRC_URL}"
		fVerifySha256 "${__O_TARBALL}.part"
		mv "${__O_TARBALL}.part" "${__O_TARBALL}"
	else
		fLog "Verifying cached ${__A_TARBALL_NAME}"
		fVerifySha256 "${__O_TARBALL}"
	fi

	# Reuse the source tree only if it came from this verified tarball.
	if [[ -f "${__A_SRC_DIR}/CMakeLists.txt" && -f "${__O_MARKER}" \
		  && "$(cat "${__O_MARKER}")" == "${__A_LIBZIP_SHA256}" ]]; then
		return 0
	fi

	fLog "Extracting"
	fCheckArchivePaths "${__O_TARBALL}"
	rm -rf "${__A_SRC_DIR}"
	__O_TMP="$(mktemp -d "${__A_OUT_DIR}/src/.extract.XXXXXX")"
	tar -xJf "${__O_TARBALL}" -C "${__O_TMP}" \
		|| { rm -rf "${__O_TMP}"; fDie "could not extract ${__A_TARBALL_NAME} (tar needs xz support)"; }
	[[ -f "${__O_TMP}/libzip-${__A_LIBZIP_VERSION}/CMakeLists.txt" ]] \
		|| { rm -rf "${__O_TMP}"; fDie "unexpected archive layout"; }
	mv "${__O_TMP}/libzip-${__A_LIBZIP_VERSION}" "${__A_SRC_DIR}"
	rm -rf "${__O_TMP}"
	printf '%s\n' "${__A_LIBZIP_SHA256}" > "${__O_MARKER}"
}

# -------------------------
# iOS


# --------------------------
# @fBuildIos
# @description Build libzip for iOS device (arm64) into <out>/ios.
#   @noargs
#
# @stdout Build progress and CMake output.
# @exitcode 0 If the build succeeded.
# @exitcode 1 If the host is not macOS or the build fails.

fBuildIos() {

	[[ "${__A_HOST_OS}" == "Darwin" ]] || fDie "iOS builds need a macOS host"
	fNeed xcrun

	local __O_DEV_SDK __O_DEV_FLAGS
	__O_DEV_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
	fSetAppleCc iphoneos
	__O_DEV_FLAGS="$(fHardeningFlags "arm64-apple-ios${__A_IOS_MIN}" \
		"${__A_HARDEN_COMMON[@]}" "${__A_HARDEN_APPLE[@]}")"
	fFuzzFlags "ios-arm64" "${__A_CC_CMD[@]}" -target "arm64-apple-ios${__A_IOS_MIN}"
	__O_DEV_FLAGS="${__O_DEV_FLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"

	# zlib is passed explicitly: find_package(ZLIB) is unreliable when
	# cross-compiling for iOS.
	fBuildOne ios-arm64 "${__O_DEV_FLAGS}" "${__A_OPENSSL_IOS}" \
		-DCMAKE_SYSTEM_NAME=iOS \
		-DCMAKE_OSX_SYSROOT="${__O_DEV_SDK}" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_IOS_MIN}" \
		-DZLIB_INCLUDE_DIR="${__O_DEV_SDK}/usr/include" \
		-DZLIB_LIBRARY="${__O_DEV_SDK}/usr/lib/libz.tbd"
}


# --------------------------
# @fBuildIosSimulator
# @description Build libzip for the iOS simulator (arm64) into <out>/ios-simulator.
#   @noargs
#
# @stdout Build progress and CMake output.
# @exitcode 0 If the build succeeded.
# @exitcode 1 If the host is not macOS or the build fails.

fBuildIosSimulator() {

	[[ "${__A_HOST_OS}" == "Darwin" ]] || fDie "iOS simulator builds need a macOS host"
	fNeed xcrun

	local __O_SIM_SDK __O_SIM_FLAGS
	__O_SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
	fSetAppleCc iphonesimulator
	__O_SIM_FLAGS="$(fHardeningFlags "arm64-apple-ios${__A_IOS_MIN}-simulator" \
		"${__A_HARDEN_COMMON[@]}" "${__A_HARDEN_APPLE[@]}")"
	fFuzzFlags "ios-simulator" "${__A_CC_CMD[@]}" -target "arm64-apple-ios${__A_IOS_MIN}-simulator"
	__O_SIM_FLAGS="${__O_SIM_FLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"

	# zlib is passed explicitly: find_package(ZLIB) is unreliable when
	# cross-compiling for iOS.
	fBuildOne ios-simulator "${__O_SIM_FLAGS}" "${__A_OPENSSL_IOS_SIM}" \
		-DCMAKE_SYSTEM_NAME=iOS \
		-DCMAKE_OSX_SYSROOT="${__O_SIM_SDK}" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_IOS_MIN}" \
		-DZLIB_INCLUDE_DIR="${__O_SIM_SDK}/usr/include" \
		-DZLIB_LIBRARY="${__O_SIM_SDK}/usr/lib/libz.tbd"
}

# -------------------------
# macOS


# --------------------------
# @fBuildMacos
# @description Build libzip for macOS (arm64, Apple Silicon).
#   @noargs
#
# @stdout Build progress and CMake output.
# @exitcode 0 If the build succeeded.
# @exitcode 1 If the host is not macOS or the build fails.

fBuildMacos() {

	[[ "${__A_HOST_OS}" == "Darwin" ]] || fDie "macOS builds need a macOS host"
	fNeed xcrun

	local __O_SDK __O_FLAGS
	__O_SDK="$(xcrun --sdk macosx --show-sdk-path)"
	fSetAppleCc macosx
	__O_FLAGS="$(fHardeningFlags "arm64-apple-macos${__A_MACOS_MIN}" \
		"${__A_HARDEN_COMMON[@]}" "${__A_HARDEN_APPLE[@]}")"
	fFuzzFlags "macos" "${__A_CC_CMD[@]}" -target "arm64-apple-macos${__A_MACOS_MIN}"
	__O_FLAGS="${__O_FLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"

	fBuildOne macos "${__O_FLAGS}" "${__A_OPENSSL_MACOS}" \
		-DCMAKE_OSX_SYSROOT="${__O_SDK}" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_MACOS_MIN}" \
		-DZLIB_INCLUDE_DIR="${__O_SDK}/usr/include" \
		-DZLIB_LIBRARY="${__O_SDK}/usr/lib/libz.tbd"
}

# -------------------------
# Android


# --------------------------
# @fBuildAndroid
# @description Build libzip for every Android ABI in __A_ANDROID_ABIS
#   (arm64-v8a, armeabi-v7a; set from the android-* targets) with the NDK
#   found by fCheckNdk.
#   @noargs
#
# @stdout Build progress and CMake output.
# @exitcode 0 If all ABIs built successfully.
# @exitcode 1 If the NDK or its clang is missing, an ABI is unsupported, or a build fails.

fBuildAndroid() {

	fCheckNdk
	local __O_TOOLCHAIN="${__A_ANDROID_NDK}/build/cmake/android.toolchain.cmake"
	fLog "Using NDK ${__A_ANDROID_NDK} (${__A_ANDROID_NDK_SOURCE})"

	local __O_NDK_CC
	__O_NDK_CC="$(fNdkTool clang)"
	__A_CC_CMD=( "${__O_NDK_CC}" )

	local __O_ABI __O_TRIPLE __O_FLAGS
	for __O_ABI in ${__A_ANDROID_ABIS}; do
		case "${__O_ABI}" in
			arm64-v8a)   __O_TRIPLE="aarch64-linux-android${__A_ANDROID_API}" ;;
			armeabi-v7a) __O_TRIPLE="armv7a-linux-androideabi${__A_ANDROID_API}" ;;
			*)           fDie "unsupported Android ABI '${__O_ABI}' (only arm64-v8a and armeabi-v7a)" ;;
		esac
		__O_FLAGS="$(fHardeningFlags "${__O_TRIPLE}" \
			"${__A_HARDEN_COMMON[@]}" "${__A_HARDEN_ANDROID[@]}")"
		fFuzzFlags "android/${__O_ABI}" "${__A_CC_CMD[@]}" -target "${__O_TRIPLE}"
		__O_FLAGS="${__O_FLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"

		fBuildOne "android/${__O_ABI}" "${__O_FLAGS}" \
			"$(fAndroidOpensslDir "${__O_ABI}")" \
			-DCMAKE_TOOLCHAIN_FILE="${__O_TOOLCHAIN}" \
			-DANDROID_ABI="${__O_ABI}" \
			-DANDROID_PLATFORM="android-${__A_ANDROID_API}"
	done
}

# -------------------------
# App check


# --------------------------
# @fAppResult
# @description Print one check result line and remember failures:
#   PASS as OK, FAIL as ERROR (stderr), WARN as WARN (stderr).
#
# @arg $1 string PASS, FAIL or WARN.
# @arg $2 string Description of the check.
#
# @set __A_APP_FAILED number Set to 1 when the result is FAIL.
# @stdout The result line for PASS.
# @stderr The result line for FAIL and WARN.
# @exitcode 0 Always.

fAppResult() {

	local __IN_RESULT="$1"
	local __IN_CHECK="$2"
	case "${__IN_RESULT}" in
		FAIL) __A_APP_FAILED=1; fPrint ERROR "${__IN_CHECK}" >&2 ;;
		WARN) fWarn "${__IN_CHECK}" ;;
		*)    fOk "${__IN_CHECK}" ;;
	esac
}


# --------------------------
# @fCheckAppElf
# @description Check the linker hardening of a final Android/ELF app binary:
#   PIE/shared, RELRO, BIND_NOW, non-executable stack, 16 KB page alignment
#   and (arm64) BTI/PAC.
#
# @arg $1 string Path to the ELF binary (.so or executable).
# @arg $@ string readelf command (from $2 on).
#
# @stdout One PASS/FAIL/WARN line per check.
# @set __A_APP_FAILED number Set to 1 if any check failed.
# @exitcode 0 Always; failures are reported through __A_APP_FAILED.

fCheckAppElf() {

	local __IN_BIN="$1"; shift
	local -a __IN_ARGS=("$@")
	local __O_HDR __O_PH __O_DYN __O_STACK __O_MINALIGN __O_ALIGN

	__O_HDR="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} -hW "${__IN_BIN}")"
	__O_PH="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} -lW "${__IN_BIN}")"
	__O_DYN="$(${__IN_ARGS[@]+"${__IN_ARGS[@]}"} -dW "${__IN_BIN}" 2>/dev/null || true)"

	if printf '%s\n' "${__O_HDR}" | grep -qE 'Type:[[:space:]]+DYN'; then
		fAppResult PASS "position independent (PIE / shared object)"
	else
		fAppResult FAIL "not position independent: link with -fPIE -pie or -shared"
	fi

	if printf '%s\n' "${__O_PH}" | grep -qE '^[[:space:]]*GNU_RELRO'; then
		fAppResult PASS "RELRO (-Wl,-z,relro)"
	else
		fAppResult FAIL "no RELRO: add -Wl,-z,relro"
	fi

	if printf '%s\n' "${__O_DYN}" | grep -qE '\(FLAGS\).*BIND_NOW|\(FLAGS_1\).*[[:space:]]NOW([[:space:]]|$)'; then
		fAppResult PASS "BIND_NOW (-Wl,-z,now)"
	else
		fAppResult FAIL "no BIND_NOW: add -Wl,-z,now"
	fi

	__O_STACK="$(printf '%s\n' "${__O_PH}" | awk '$1=="GNU_STACK"{f=""; for(i=7;i<NF;i++) f=f $i; print f}')"
	if [[ -z "${__O_STACK}" ]]; then
		fAppResult FAIL "no GNU_STACK header: add -Wl,-z,noexecstack"
	elif [[ "${__O_STACK}" == *E* ]]; then
		fAppResult FAIL "executable stack (${__O_STACK}): add -Wl,-z,noexecstack"
	else
		fAppResult PASS "non-executable stack (-Wl,-z,noexecstack)"
	fi

	# Smallest alignment of all LOAD segments (hex converted by bash, which
	# works with every awk).
	__O_MINALIGN=""
	for __O_ALIGN in $(printf '%s\n' "${__O_PH}" | awk '$1=="LOAD"{print $NF}'); do
		__O_ALIGN="$((__O_ALIGN))"
		if [[ -z "${__O_MINALIGN}" || "${__O_ALIGN}" -lt "${__O_MINALIGN}" ]]; then
			__O_MINALIGN="${__O_ALIGN}"
		fi
	done
	if [[ -n "${__O_MINALIGN}" && "${__O_MINALIGN}" -ge 16384 ]]; then
		fAppResult PASS "16 KB page alignment (LOAD align ${__O_MINALIGN})"
	else
		fAppResult FAIL "LOAD segments aligned to ${__O_MINALIGN:-?} bytes, need 16384: add -Wl,-z,max-page-size=16384"
	fi

	if printf '%s\n' "${__O_HDR}" | grep -qE 'Machine:[[:space:]]+AArch64'; then
		if ${__IN_ARGS[@]+"${__IN_ARGS[@]}"} --notes "${__IN_BIN}" 2>/dev/null | grep -qiE 'aarch64 feature:.*BTI'; then
			fAppResult PASS "BTI/PAC branch protection"
		else
			fAppResult WARN "no BTI/PAC: every object (incl. OpenSSL) needs -mbranch-protection=standard"
		fi
	fi
}


# --------------------------
# @fCheckAppMacho
# @description Check the linker hardening of a final iOS/macOS Mach-O app
#   binary: PIE for executables and no executable stack.
#
# @arg $1 string Path to the Mach-O binary (executable or dylib).
#
# @stdout One PASS/FAIL line per check.
# @set __A_APP_FAILED number Set to 1 if any check failed.
# @exitcode 0 Always; failures are reported through __A_APP_FAILED.

fCheckAppMacho() {

	local __IN_BIN="$1" __O_HV
	fNeed xcrun
	__O_HV="$(xcrun otool -hv -arch arm64 "${__IN_BIN}" 2>/dev/null || xcrun otool -hv "${__IN_BIN}")"

	if printf '%s\n' "${__O_HV}" | grep -q 'EXECUTE'; then
		if printf '%s\n' "${__O_HV}" | grep -qw 'PIE'; then
			fAppResult PASS "PIE executable"
		else
			fAppResult FAIL "executable is not PIE: remove -Wl,-no_pie"
		fi
	else
		fAppResult PASS "dynamic library / bundle (always position independent)"
	fi

	if printf '%s\n' "${__O_HV}" | grep -q 'ALLOW_STACK_EXECUTION'; then
		fAppResult FAIL "executable stack allowed: remove -Wl,-allow_stack_execute"
	else
		fAppResult PASS "non-executable stack"
	fi
}


# --------------------------
# @fCheckApp
# @description Check the linker hardening of a final app binary. ELF files
#   (Android) are read with the NDK's llvm-readelf when available, otherwise
#   readelf/llvm-readelf from PATH; Mach-O files need Xcode's otool.
#
# @arg $1 string Path to the final app binary.
#
# @stdout One PASS/FAIL/WARN line per check.
# @exitcode 0 If no check failed.
# @exitcode 1 If the file is missing or unknown, or any check failed.

fCheckApp() {

	local __IN_BIN="${1:-}" __O_MAGIC __O_READELF=""
	[[ -n "${__IN_BIN}" && -f "${__IN_BIN}" ]] || fDie "check-app: file '${__IN_BIN}' not found"
	__A_APP_FAILED=0
	__O_MAGIC="$(head -c 4 "${__IN_BIN}" | od -An -tx1 | tr -d ' \n')"

	fLog "Checking linker hardening of ${__IN_BIN}"
	case "${__O_MAGIC}" in
		7f454c46)
			if fResolveNdk && [[ ! "${__A_ANDROID_NDK}" =~ [[:space:]] ]] \
				&& [[ -d "${__A_ANDROID_NDK}/toolchains/llvm/prebuilt" ]]; then
				__O_READELF="$(fNdkTool llvm-readelf)"
			elif command -v llvm-readelf >/dev/null 2>&1; then
				__O_READELF="llvm-readelf"
			elif command -v readelf >/dev/null 2>&1; then
				__O_READELF="readelf"
			else
				fDie "check-app: no readelf found (set ANDROID_HOME or install binutils)"
			fi
			fCheckAppElf "${__IN_BIN}" "${__O_READELF}"
			;;
		cffaedfe|cafebabe|bebafeca)
			fCheckAppMacho "${__IN_BIN}"
			;;
		*)
			fDie "check-app: '${__IN_BIN}' is not an ELF or Mach-O binary"
			;;
	esac

	[[ ${__A_APP_FAILED} -eq 0 ]] || fDie "check-app: linker hardening is incomplete (see ERROR lines above)"
	fOk "All linker hardening checks passed"
}

# -------------------------
# Main


# --------------------------
# @fResolveOpenssl
# @description Decide whether the build needs OpenSSL (a setting in __A_COMMON_ARGS
#   enables it: -DENABLE_OPENSSL=ON) and, if so, take it from --openssl-dir and check
#   the OpenSSL library itself for every selected target: <dir>/<platform>/lib/libcrypto.a
#   must be a static archive and <dir>/<platform>/include/openssl/ must hold opensslv.h
#   and evp.h. Derives __A_OPENSSL_IOS, __A_OPENSSL_IOS_SIM, __A_OPENSSL_MACOS and
#   __A_OPENSSL_ANDROID from the folder.
#
# @arg $@ string OpenSSL sub-folders of the selected targets: ios, ios-simulator, macos,
#   android/<abi>.
#
# @set __A_NEEDS_OPENSSL __A_OPENSSL_ROOT __A_OPENSSL_IOS __A_OPENSSL_IOS_SIM __A_OPENSSL_MACOS
#   __A_OPENSSL_ANDROID
# @stdout The OpenSSL library checked for each target.
# @stderr Error message naming the missing or invalid file.
# @exitcode 0 If OpenSSL is not needed, or every selected target has a valid OpenSSL.
# @exitcode 1 If OpenSSL is needed and --openssl-dir is not set or a target's OpenSSL
#   library or headers are missing or invalid (exits the script via fDie).

fResolveOpenssl() {

	local -a __IN_SUBDIRS=("$@")
	local __O_SUB __O_DIR __O_LIB __O_H

	__A_NEEDS_OPENSSL=0
	case " ${__A_COMMON_ARGS[*]} " in
		*" -DENABLE_OPENSSL=ON "*) __A_NEEDS_OPENSSL=1 ;;
	esac
	(( __A_NEEDS_OPENSSL )) || return 0

	[[ -n "${__A_OPENSSL_ROOT}" ]] \
		|| fDie "OpenSSL is required (-DENABLE_OPENSSL=ON: AES encryption) but --openssl-dir is not set. Pass --openssl-dir <path> (e.g. the output of build_openssl.sh)."
	__A_OPENSSL_ROOT="$(fAbsDir "${__A_OPENSSL_ROOT}" "--openssl-dir")"
	__A_OPENSSL_IOS="${__A_OPENSSL_ROOT}/ios"
	__A_OPENSSL_IOS_SIM="${__A_OPENSSL_ROOT}/ios-simulator"
	__A_OPENSSL_MACOS="${__A_OPENSSL_ROOT}/macos"
	__A_OPENSSL_ANDROID="${__A_OPENSSL_ROOT}/android"

	for __O_SUB in ${__IN_SUBDIRS[@]+"${__IN_SUBDIRS[@]}"}; do
		__O_DIR="${__A_OPENSSL_ROOT}/${__O_SUB}"
		__O_LIB="${__O_DIR}/lib/libcrypto.a"
		[[ -f "${__O_LIB}" ]] \
			|| fDie "--openssl-dir: OpenSSL library for ${__O_SUB} not found: ${__O_LIB}"
		[[ "$(head -c 7 "${__O_LIB}")" == '!<arch>' ]] \
			|| fDie "--openssl-dir: ${__O_LIB} is not a static library (.a archive)"
		for __O_H in opensslv.h evp.h; do
			[[ -f "${__O_DIR}/include/openssl/${__O_H}" ]] \
				|| fDie "--openssl-dir: OpenSSL header for ${__O_SUB} not found: ${__O_DIR}/include/openssl/${__O_H}"
		done
		fOk "OpenSSL ${__O_SUB}: ${__O_LIB}"
	done
}


# --------------------------
# @fMain
# @description Script entry point: parse arguments, verify NDK and OpenSSL
#   (paths, version, architecture, hardening), fetch and verify the source and
#   build the selected targets. With check-app, only checks a final binary.
#
# @arg $@ string Targets and options (see the header of this script), or check-app <binary>.
#
# @stdout Build progress and the list of produced static libraries.
# @stderr Warnings and errors.
# @exitcode 0 If all selected targets built successfully.
# @exitcode 1 If an argument is invalid, a tool or path is missing, a check fails, or a build fails.

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_DO_IOS=0 __O_DO_IOSSIM=0 __O_DO_MACOS=0 __O_DO_ARM64=0 __O_DO_ARMV7=0
	local __O_CLEAN=0 __O_ARG __O_VALUE __O_ABI __O_I=0 __O_ALL=0
	local -a __O_SSL_SUBDIRS=()

	if [[ "${__IN_ARGS[0]:-}" == "check-app" ]]; then
		fCheckApp "${__IN_ARGS[1]:-}"
		return 0
	fi

	while (( __O_I < ${#__IN_ARGS[@]} )); do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		case "${__O_ARG}" in
			--*=*)
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%%=*}"
				case "${__O_ARG}" in
					--out|--out-dir|--install-dir|--work|--ndk|--api|--openssl-dir|--hardening|--fuzzing|--fuzz-mode)
						[[ -n "${__O_VALUE}" ]] || fDie "${__O_ARG} needs a value" ;;
				esac
				;;
			-o|--out|--out-dir|--install-dir|--work|--ndk|--api|--openssl-dir|--hardening|--fuzzing|--fuzz-mode)
				(( __O_I + 1 < ${#__IN_ARGS[@]} )) && [[ -n "${__IN_ARGS[__O_I + 1]}" && "${__IN_ARGS[__O_I + 1]}" != -* ]] \
					|| fDie "${__O_ARG} needs a value"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "${__O_ARG}" in
			ios)                  __O_DO_IOS=1 ;;
			ios-simulator|iossim) __O_DO_IOSSIM=1 ;;
			macos)                __O_DO_MACOS=1 ;;
			android)              __O_DO_ARM64=1; __O_DO_ARMV7=1 ;;
			android-arm64-v8a)    __O_DO_ARM64=1 ;;
			android-armeabi-v7a)  __O_DO_ARMV7=1 ;;
			all)                  __O_ALL=1 ;;
			--clean)              __O_CLEAN=1 ;;
			-o|--out|--out-dir|--install-dir)
								  fSetInstallDir "${__O_VALUE}" ;;
			--work)               fSetOutDir "${__O_VALUE}" ;;
			--openssl-dir)        __A_OPENSSL_ROOT="${__O_VALUE}" ;;
			--hardening)          fSetHardening "${__O_VALUE}" ;;
			--fuzzing)            fSetFuzzing "${__O_VALUE}" ;;
			--fuzz-mode)          fSetFuzzMode "${__O_VALUE}" ;;
			--ndk)                [[ -n "${__O_VALUE}" ]] || fDie "--ndk needs a value"
								  __A_ANDROID_NDK="$(fAbsDir "${__O_VALUE}" "NDK directory")"
								  __A_ANDROID_NDK_SOURCE="--ndk" ;;
			--api)                [[ "${__O_VALUE}" =~ ^[0-9]+$ ]] && (( __O_VALUE >= 21 )) \
									  || fDie "--api needs a number >= 21 (got '${__O_VALUE}')"
								  __A_ANDROID_API="${__O_VALUE}" ;;
			-h|--help)            fUsage ;;
			*)                    fDie "unknown argument '${__IN_ARGS[__O_I]}' (try --help)" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done

	fResolveFuzzing

	# Apple targets named explicitly need a macOS host, also together with "all".
	if [[ "${__A_HOST_OS}" != "Darwin" ]] && (( __O_DO_IOS + __O_DO_IOSSIM + __O_DO_MACOS )); then
		fDie "ios, ios-simulator and macos can only be built on a macOS host"
	fi
	# No target given (or "all"): build everything this host can build.
	if (( __O_ALL || __O_DO_IOS + __O_DO_IOSSIM + __O_DO_MACOS + __O_DO_ARM64 + __O_DO_ARMV7 == 0 )); then
		__O_DO_ARM64=1; __O_DO_ARMV7=1
		if [[ "${__A_HOST_OS}" == "Darwin" ]]; then __O_DO_IOS=1; __O_DO_IOSSIM=1; __O_DO_MACOS=1
		else fWarn "not on macOS: skipping iOS, iOS simulator and macOS"; fi
	fi
	if (( __O_DO_ARM64 + __O_DO_ARMV7 )); then
		__A_ANDROID_ABIS=""
		(( __O_DO_ARM64 )) && __A_ANDROID_ABIS="arm64-v8a"
		(( __O_DO_ARMV7 )) && __A_ANDROID_ABIS="${__A_ANDROID_ABIS:+${__A_ANDROID_ABIS} }armeabi-v7a"
	fi
	fLog "Work directory: ${__A_OUT_DIR}"
	fLog "Output directory: ${__A_INSTALL_ROOT}"
	fLog "Hardening: ${__A_HARDENING_LEVEL}"
	[[ "${__A_HARDENING_LEVEL}" != "off" ]] || fWarn "hardening off: no hardening flags"
	fNeed cmake
	case "${__A_OPENSSL_CHECK}" in
		strict|warn) ;;
		*) fDie "__A_OPENSSL_CHECK must be 'strict' or 'warn'" ;;
	esac
	[[ "${__A_HARDENING_LEVEL}" != "max" || "${__A_OPENSSL_CHECK}" == "strict" ]] \
		|| fDie "--hardening max requires strict OpenSSL checks (__A_OPENSSL_CHECK=warn given); use --hardening on to relax them"

	# OpenSSL only when a setting needs it; then --openssl-dir must hold a valid
	# OpenSSL library for every selected target.
	__O_SSL_SUBDIRS=()
	(( __O_DO_IOS ))    && __O_SSL_SUBDIRS+=(ios)
	(( __O_DO_IOSSIM )) && __O_SSL_SUBDIRS+=(ios-simulator)
	(( __O_DO_MACOS ))  && __O_SSL_SUBDIRS+=(macos)
	for __O_ABI in ${__A_ANDROID_ABIS}; do
		(( __O_DO_ARM64 + __O_DO_ARMV7 )) && __O_SSL_SUBDIRS+=("android/${__O_ABI}")
	done
	fResolveOpenssl ${__O_SSL_SUBDIRS[@]+"${__O_SSL_SUBDIRS[@]}"}

	# Verify the NDK and every OpenSSL before downloading anything.
	(( __A_NEEDS_OPENSSL )) && fLog "Verifying prebuilt OpenSSL"
	if [[ ${__O_DO_IOS} -eq 1 ]] && (( __A_NEEDS_OPENSSL )); then
		fNeed xcrun
		fVerifyOpensslApple "${__A_OPENSSL_IOS}"     "ios-arm64"     ios
	fi
	if [[ ${__O_DO_IOSSIM} -eq 1 ]] && (( __A_NEEDS_OPENSSL )); then
		fNeed xcrun
		fVerifyOpensslApple "${__A_OPENSSL_IOS_SIM}" "ios-simulator" iossim
	fi
	if [[ ${__O_DO_MACOS} -eq 1 ]] && (( __A_NEEDS_OPENSSL )); then
		fNeed xcrun
		fVerifyOpensslApple "${__A_OPENSSL_MACOS}" "macos" macos
	fi
	if (( __O_DO_ARM64 + __O_DO_ARMV7 )); then
		fCheckNdk
		fLog "NDK: ${__A_ANDROID_NDK} (${__A_ANDROID_NDK_SOURCE})"
		if (( __A_NEEDS_OPENSSL )); then
			for __O_ABI in ${__A_ANDROID_ABIS}; do
				fVerifyOpensslAndroid "${__O_ABI}"
			done
		fi
	fi

	if [[ ${__O_CLEAN} -eq 1 ]]; then
		fLog "Cleaning previous results"
		fLog "removing ${__A_BUILD_ROOT}"
		rm -rf "${__A_BUILD_ROOT}"
		fCleanInstall
	fi

	# Remove an XCFramework left over from older versions of this script
	# (only in the default install folder, never in a custom one).
	if [[ -z "${__A_INSTALL_DIR}" ]]; then
		rm -rf "${__A_INSTALL_ROOT}/libzip.xcframework"
	fi

	fFetchSource

	if (( __O_DO_IOS ));    then fBuildIos; fi
	if (( __O_DO_IOSSIM )); then fBuildIosSimulator; fi
	if (( __O_DO_MACOS ));  then fBuildMacos; fi
	if (( __O_DO_ARM64 + __O_DO_ARMV7 )); then fBuildAndroid; fi

	fOk "Done. Static libraries in ${__A_INSTALL_ROOT}:"
	fOk "$(find "${__A_INSTALL_ROOT}" -path '*/lib/libzip.a' | sed "s|^${__A_INSTALL_ROOT}/||" | LC_ALL=C sort)"
	fLog "Link your app with the flags in each LINKING.txt, then run: $0 check-app <your-app-binary>"
}

fMain "$@"
