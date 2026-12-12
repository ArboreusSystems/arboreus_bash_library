#!/usr/bin/env bash
#
# build-liberlang.sh
#
# Builds the Erlang/OTP runtime (BEAM) as ONE STATIC LIBRARY (liberlang.a) per
# target. The ONLY output is a static archive plus its C headers: no shared
# libraries (.so / .dylib), no frameworks / xcframeworks, no executables.
# Every OTP NIF and driver is compiled in statically (--enable-static-nifs /
# --enable-static-drivers), and the result is checked at the end.
#
# OpenSSL is NOT merged into liberlang.a. OTP is compiled against your
# PREBUILT STATIC libcrypto.a, but the application must link that libcrypto.a
# itself, next to liberlang.a. The build fails if any OpenSSL symbol ends up
# inside liberlang.a.
#
# Targets:
#   ios                   iOS device, arm64            (macOS host + Xcode)
#   ios-simulator         iOS Simulator, arm64         (macOS host + Xcode)
#   macos                 macOS Apple Silicon, arm64   (macOS host + Xcode)
#   android-arm64-v8a     Android arm64-v8a            (Linux/macOS host + NDK)
#   android-armeabi-v7a   Android armeabi-v7a          (Linux/macOS host + NDK)
#   android               both Android ABIs
#   all                   every target this host can build (the default when
#                         no target is given)
#
# Hardening, chosen with --hardening LEVEL (default: max; each flag is probed
# with the target compiler and only kept if the compiler accepts it):
#   off   no hardening flags (only -fPIC; Android keeps 16 KB page alignment)
#   on    -fstack-protector-strong, -D_FORTIFY_SOURCE=2, -Wformat
#         -Wformat-security, -D_LIBCPP_HARDENING_MODE (C++), Android
#         -Wa,--noexecstack and link -z relro -z now -z noexecstack
#   max   everything below, plus a checksum-verified OTP tarball only (a local
#         source directory is refused):
#   -D_FORTIFY_SOURCE=3   if the toolchain AND its libc really implement level 3
#                         (checked by compiling a probe, see fDetectFortifyLevel),
#                         otherwise -D_FORTIFY_SOURCE=2
#   -fstack-protector-strong, -fstack-clash-protection,
#   -ftrivial-auto-var-init=zero, -fno-delete-null-pointer-checks,
#   -fno-strict-overflow, -fPIC, -Wformat -Wformat-security
#   -Werror=format-security, -D_LIBCPP_HARDENING_MODE (C++),
#   -fsanitize=bounds -fsanitize-trap=bounds (array bounds checks that trap)
#   Android arm64: -mbranch-protection=standard (PAC + BTI)
#   Android:       -Wa,--noexecstack; link: -z relro -z now -z noexecstack,
#                  16 KB page alignment
#   JIT is disabled on every target (--disable-jit): the BEAM runs as an
#   interpreter and never needs writable+executable memory, which iOS code
#   signing forbids. The build fails if JIT code ends up in liberlang.a.
#   OTP applications: megaco, odbc, debugger and observer are disabled.
#   ssh, public_key, ssl, inets and snmp stay enabled when OpenSSL is used
#   (the build fails if configure would skip any of them).
#
# Source integrity: the OTP tarball is verified against a SHA-256 pinned in
# this script (or __A_OTP_SHA256) on EVERY run, also when it is cached. There
# is no way to skip verification and no checksum is fetched from the network.
#
# Prebuilt OpenSSL (static, NOT downloaded). Each directory must contain
# include/openssl/ and lib/libcrypto.a (lib64/ is accepted too). Either give a
# root laid out like the install folder:
#   __A_OPENSSL_ROOT/ios
#   __A_OPENSSL_ROOT/ios-simulator
#   __A_OPENSSL_ROOT/macos
#   __A_OPENSSL_ROOT/android/arm64-v8a
#   __A_OPENSSL_ROOT/android/armeabi-v7a
# or set a directory per target (overrides the root):
#   __A_OPENSSL_DIR_IOS, __A_OPENSSL_DIR_IOS_SIMULATOR, __A_OPENSSL_DIR_MACOS,
#   __A_OPENSSL_DIR_ANDROID_ARM64_V8A, __A_OPENSSL_DIR_ANDROID_ARMEABI_V7A
# The architecture (and Apple platform) of each libcrypto.a is checked.
#
# Usage:
#   ./build-liberlang.sh --openssl-dir /opt/openssl-static --out /opt/liberlang ios ios-simulator macos
#   ./build-liberlang.sh --openssl-dir /opt/openssl-static android   # NDK from $ANDROID_HOME
#   ./build-liberlang.sh --openssl-dir /opt/openssl-static --ndk ~/ndk/27.2.12479018 android-arm64-v8a
#   __A_OPENSSL_ROOT=/opt/openssl-static __A_INSTALL_DIR=/opt/liberlang ./build-liberlang.sh all
#
# Options (each "--opt DIR" may also be written "--opt=DIR"; command-line
# options override the environment):
#   --out DIR                       output (install) folder   [./install]
#                                   (alias: --install-dir)
#   --work DIR                      work folder               [./build]
#   --openssl-dir DIR               prebuilt OpenSSL root (layout above)
#   --openssl-dir-ios DIR           prebuilt OpenSSL for ios
#   --openssl-dir-ios-simulator DIR prebuilt OpenSSL for ios-simulator
#   --openssl-dir-macos DIR         prebuilt OpenSSL for macos
#   --openssl-dir-android-arm64-v8a DIR
#   --openssl-dir-android-armeabi-v7a DIR
#   --ndk DIR                       Android NDK directory (default: from $ANDROID_HOME)
#   --ndk-version VER               NDK version under $ANDROID_HOME/ndk/
#   --api N                         minimum Android API level [24]
#   --jobs N                        parallel make jobs (default: CPU count)
#   --hardening LEVEL               off | on | max (default: max), see Hardening above
#   --fuzzing on|off                fuzzing build (default: off). on = sanitizers +
#                                   libFuzzer coverage (-fsanitize=fuzzer-no-link,...),
#                                   hardening switched off
#   --fuzz-mode MODE                with --fuzzing on: asan (default) =
#                                   address,undefined; msan = memory,undefined;
#                                   tsan = thread (own build). Unsupported target/mode
#                                   pairs stop the build (MSan: not on Android/Apple;
#                                   TSan: macOS and iOS Simulator only)
#   --clean                         delete previous install and work tree for the chosen
#                                   targets (forces a full OTP rebuild)
#   --print-flags                   only probe toolchains and print hardening flags
#   --no-crypto                     build without OpenSSL (no crypto, ssl, ssh)
#   -h, --help
#
# Android NDK lookup (first match wins):
#   --ndk, otherwise the system variable ANDROID_HOME:
#   $ANDROID_HOME/ndk/<version> (--ndk-version,
#   otherwise the newest installed version), $ANDROID_HOME/ndk-bundle
#
# Environment (defaults in brackets):
#   __A_INSTALL_DIR [./install]  __A_OPENSSL_ROOT, __A_OPENSSL_DIR_* (see above)
#   __A_OTP_SRC                  local OTP source dir or otp_src_*.tar.gz;
#                                when set, nothing is downloaded at all
#                                (a tarball is verified like a download)
#   __A_OTP_VERSION [28.5.0.10]  OTP release to build
#   __A_OTP_SHA256               SHA-256 of otp_src_<version>.tar.gz; required
#                                for any version other than the pinned 28.5.0.10
#   __A_IOS_MIN_VERSION [13.0]   __A_MACOS_MIN_VERSION [11.0]
#   __A_ANDROID_API [24]
#   __A_WORK_DIR [./build]
#
# Install layout (static library + headers only):
#   install/ios/lib/liberlang.a
#   install/ios-simulator/lib/liberlang.a
#   install/macos/lib/liberlang.a
#   install/android/arm64-v8a/lib/liberlang.a
#   install/android/armeabi-v7a/lib/liberlang.a
#   each with include/ (erl_nif.h, erl_driver.h, erlang_start.h ...) and
#   hardening.txt (flags used, libraries the app must link); anything else in
#   a target folder (shared library, framework, ...) stops the build
#
# Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors;
# configure/make output goes to log files in the work folder (the last lines
# are shown on failure). curl shows its own progress.
#
# Embedding: the library contains everything except main() and OpenSSL. Start
# the VM like OTP's own main() does: call sys_init_signal_stack(), then
# erl_start(argc, argv) (both declared in include/erlang_start.h), normally on
# a dedicated thread, with the usual erl arguments (-root, -bindir, -boot...)
# and the environment variables BINDIR, ROOTDIR, EMU, PROGNAME (see the header
# for an example, and for using the built-in DNS resolver via ERL_INETRC).
# Link the app with liberlang.a AND your prebuilt libcrypto.a.
# The Erlang code (.beam files, boot scripts) is not part of the static
# library; ship it with the app from an OTP release of the same version.
#
# Note: CC, CFLAGS, erl_xcomp_* etc. passed to OTP's configure keep their
# standard names because the OTP build system requires them.
#
# Naming conventions used in this file:
#   __A_NAME    global variable (UPPERCASE)
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __O_NAME    function-scope (local) variable
#   fCamelCase  function

set -Eeuo pipefail

# ==========================================================================
# Configuration
# ==========================================================================
__A_OTP_SRC="${__A_OTP_SRC:-}"
__A_OTP_VERSION="${__A_OTP_VERSION:-28.5.0.10}"
__A_OTP_SHA256="${__A_OTP_SHA256:-}"
# SHA-256 of otp_src_28.5.0.10.tar.gz (from the OTP-28.5.0.10 GitHub release).
# Never fetched at runtime.
__A_OTP_PINNED_VERSION="28.5.0.10"
__A_OTP_PINNED_SHA256="b90f92a1be8a55b0c8ce02080ca76350214513817ee9f83e20a5a4c7f03bfe39"
# Fixed application policy (not overridable from the environment):
# disabled apps, and apps that must be built when OpenSSL is used.
__A_OTP_WITHOUT_APPS="megaco odbc debugger observer"
__A_OTP_REQUIRED_APPS="crypto ssh public_key ssl inets snmp"
# Functions OTP's configure scripts look for with AC_CHECK_FUNCS (erts, make,
# erl_interface, crypto; OTP 28). Used by fAndroidSanitizerOnlyFuncs.
__A_OTP_CHECKED_FUNCS="__brk __sbrk _brk _sbrk brk closefrom dlopen dlvsym dup2
	endprotoent fdatasync finite flockfile fpsetmask fstat gethostbyaddr
	gethostbyaddr_r gethostbyname gethostbyname2 gethostbyname_r gethostname
	gethrtime getifaddrs getipnodebyaddr getipnodebyname getprotoent getrusage
	gettimeofday gmtime_r ieee_handler inet_ntoa isinf isnan localtime_r log2
	madvise mallopt memchr memcpy memmove memrchr memset mlockall mmap mprotect
	mremap nl_langinfo openpty poll posix2time posix_fadvise posix_madvise ppoll
	pread pwrite res_gethostbyname sbrk sctp_bindx sctp_connectx sctp_freeladdrs
	sctp_freepaddrs sctp_getladdrs sctp_getpaddrs sctp_peeloff select sendfile
	setlocale setns setprotoent setsid socket strchr strerror strerror_r
	strerrorname_np strftime strlcat strlcpy strncasecmp strrchr strstr sysconf
	time2posix uname vsyslog writev"
__A_IOS_MIN_VERSION="${__A_IOS_MIN_VERSION:-13.0}"
__A_MACOS_MIN_VERSION="${__A_MACOS_MIN_VERSION:-11.0}"
__A_ANDROID_API="${__A_ANDROID_API:-24}"
__A_ANDROID_NDK_HOME=""        # resolved by fResolveNdkHome
__A_ANDROID_NDK_VERSION=""
__A_ANDROID_NDK_FROM=""

__A_OPENSSL_ROOT="${__A_OPENSSL_ROOT:-}"
__A_OPENSSL_DIR_IOS="${__A_OPENSSL_DIR_IOS:-}"
__A_OPENSSL_DIR_IOS_SIMULATOR="${__A_OPENSSL_DIR_IOS_SIMULATOR:-}"
__A_OPENSSL_DIR_MACOS="${__A_OPENSSL_DIR_MACOS:-}"
__A_OPENSSL_DIR_ANDROID_ARM64_V8A="${__A_OPENSSL_DIR_ANDROID_ARM64_V8A:-}"
__A_OPENSSL_DIR_ANDROID_ARMEABI_V7A="${__A_OPENSSL_DIR_ANDROID_ARMEABI_V7A:-}"

__A_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
__A_WORK_DIR="${__A_WORK_DIR:-$__A_SCRIPT_DIR/build}"
__A_INSTALL_DIR="${__A_INSTALL_DIR:-$__A_SCRIPT_DIR/install}"

__A_WITH_CRYPTO=1
__A_HARDENING_LEVEL="max"
__A_FUZZING="off"
__A_FUZZ_MODE=""
__A_FUZZ_CFLAGS=""
__A_CLEAN=0
__A_PRINT_FLAGS_ONLY=0
__A_JOBS=""

__A_ALL_TARGETS="ios ios-simulator macos android-arm64-v8a android-armeabi-v7a"

__A_ERL_TOP=""
__A_BUILD_TRIPLE=""

# State of the target currently being built (set by fSetupToolchain & co.)
__A_CUR_NAME="";
__A_CUR_SUBDIR="";
__A_CUR_KIND="";
__A_CUR_HOST="";
__A_CUR_ARCH=""
__A_CUR_CC="";
__A_CUR_CXX="";
__A_CUR_AR="";
__A_CUR_RANLIB="";
__A_CUR_NM="";
__A_CUR_READELF=""
__A_CUR_SYSROOT="";
__A_CUR_APPLE_PLATFORM="";
__A_CUR_PROBE_DIR="";
__A_CUR_PLATFORM_CFLAGS=""
__A_CUR_CFLAGS="";
__A_CUR_CXXFLAGS="";
__A_CUR_LDFLAGS="";
__A_CUR_HARDEN="";
__A_CUR_FORTIFY_LEVEL=""
__A_CUR_OPENSSL_SRC="";
__A_CUR_OPENSSL_STAGE="";
__A_CUR_OPENSSL_VERSION=""
__A_CUR_OTP_TARGET=""
__A_CUR_FUZZ_CACHE=()
__A_CUR_CC_ARR=()


# ==========================================================================
# Helpers
# ==========================================================================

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
# @fOnErr
# @description ERR trap handler: report the command that failed.
#
# @arg $1 int Exit status of the failed command.
# @arg $2 int Line number.
# @arg $3 string The failed command.
#
# @stderr Description of the failure.
# @exitcode 0 Always (set -e then terminates the script).

fOnErr() {

	local __IN_STATUS="$1"
	local __IN_LINE="$2"
	local __IN_COMMAND="$3"
	fPrint ERROR "command failed (exit ${__IN_STATUS}) at line ${__IN_LINE}: ${__IN_COMMAND}" >&2
}
trap 'fOnErr $? $LINENO "$BASH_COMMAND"' ERR


# --------------------------
# @fNeedCmd
# @description Make sure a required tool is installed.
#
# @arg $1 string Command name.
#
# @stderr Error message if the tool is missing.
# @exitcode 0 If the tool is available.
# @exitcode 1 If the tool is missing (script terminates).

fNeedCmd() {

	local __IN_COMMAND="$1"
	command -v "${__IN_COMMAND}" >/dev/null 2>&1 || fDie "required tool not found: ${__IN_COMMAND}"
}


# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening (default: max). See fComputeHardening for
#   the flags of each level. max also refuses a local OTP source directory, which cannot be
#   checksum-verified.
#
# @arg $1 string Level: off, on or max.
#
# @stderr Error message for an unknown level.
# @exitcode 0 Valid level.
# @exitcode 1 Unknown level (script terminates).

fSetHardening() {

	local __IN_LEVEL="$1"
	case "$__IN_LEVEL" in
		off|on|max) __A_HARDENING_LEVEL="$__IN_LEVEL" ;;
		*) fDie "--hardening must be off, on or max (got '$__IN_LEVEL')" ;;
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
#   plus -g -fno-omit-frame-pointer. Where the sanitizer runtime lacks
#   libFuzzer's __sancov_lowest_stack (Android NDK), the stack-depth part is
#   left out (-fno-sanitize-coverage=stack-depth), otherwise every configure
#   link test fails. Compilers without fuzzer-no-link (Apple Xcode clang) get
#   the coverage instrumentation through
#   -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table.
#   A test program with a call and a comparison (so the coverage hooks are
#   referenced like in configure's tests) is compiled AND linked with the
#   flags first (${__A_WORK_DIR}/flagtest/fuzz.c, like fFlagSupported), so the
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
	local __O_TMP="${__A_WORK_DIR}/flagtest"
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
	fDie "[${__IN_LABEL}] --fuzz-mode ${__A_FUZZ_MODE}" \
		"(-fsanitize=fuzzer-no-link,${__O_SAN}) is not supported for this target" \
		"(compiler or sanitizer runtime missing)"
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
# @fHostOs
# @description Name of the build machine's operating system.
#   @noargs
#
# @stdout Output of uname -s (e.g. Linux, Darwin).
# @exitcode 0 Always.

fHostOs() {

	uname -s
}


# --------------------------
# @fCpuCount
# @description Number of CPUs of the build machine (default for --jobs).
#   @noargs
#
# @stdout CPU count (4 if it cannot be determined).
# @exitcode 0 Always.

fCpuCount() {

	if command -v nproc >/dev/null 2>&1; then nproc
	elif command -v sysctl >/dev/null 2>&1; then sysctl -n hw.ncpu
	else echo 4; fi
}


# --------------------------
# @fAbsPath
# @description Convert a path (file or directory, existing or not) to an absolute path. Relative
#   paths
#   are resolved against the current directory; if the parent directory does not exist either, the
#   path is returned unchanged.
#
# @arg $1 string Path (may be relative, may be empty).
#
# @stdout Absolute path; nothing for an empty argument.
# @exitcode 0 Always.

fAbsPath() {

	local __IN_PATH="$1"
	[ -n "${__IN_PATH}" ] || return 0
	if [ -d "${__IN_PATH}" ]; then
		(cd "${__IN_PATH}" && pwd)
	elif [ -d "$(dirname "${__IN_PATH}")" ]; then
		printf '%s/%s\n' "$(cd "$(dirname "${__IN_PATH}")" && pwd)" "$(basename "${__IN_PATH}")"
	else
		printf '%s\n' "${__IN_PATH}"
	fi
}


# --------------------------
# @fSha256Of
# @description Compute the SHA-256 checksum of a file.
#
# @arg $1 string File path.
#
# @stdout Hex SHA-256 digest.
# @exitcode 0 On success.

fSha256Of() {

	local __IN_FILE="$1"
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "${__IN_FILE}" | awk '{print $1}'
	else shasum -a 256 "${__IN_FILE}" | awk '{print $1}'; fi
}


# --------------------------
# @fDownload
# @description Download a file over HTTPS (TLS 1.2+, HTTPS-only redirects) unless it is already
#   cached.
#   A cached file is NOT trusted: the caller must always run fVerifyDownload afterwards.
#
# @arg $1 string URL.
# @arg $2 string Destination file.
#
# @stderr Progress message.
# @exitcode 0 On success or if the file is cached.
# @exitcode 1 If the download fails (script terminates).

fDownload() {

	local __IN_URL="$1" __IN_DEST="$2"
	if [ -s "$__IN_DEST" ]; then
		fLog "Using cached $(basename "$__IN_DEST") (will be verified)"
		return 0
	fi
	fLog "Downloading $__IN_URL"
	rm -f "$__IN_DEST.part"
	curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
		-o "$__IN_DEST.part" "$__IN_URL"
	mv "$__IN_DEST.part" "$__IN_DEST"
}


# --------------------------
# @fVerifyDownload
# @description Verify a file's SHA-256 against a pinned value. Runs on every build, also for cached
#   files. There is no bypass and no checksum is fetched from the network.
#
# @arg $1 string File path.
# @arg $2 string Expected SHA-256 (64 hex characters).
#
# @stderr Verification result.
# @exitcode 0 If the checksum matches.
# @exitcode 1 If the checksum is missing, malformed or does not match (file removed, script
#   terminates).

fVerifyDownload() {

	local __IN_FILE="$1" __IN_EXPECTED="$2" __O_ACTUAL
	case "$__IN_EXPECTED" in
		[0-9a-f]*) ;;
		*) fDie "no valid SHA-256 pinned for $(basename "$__IN_FILE")" ;;
	esac
	[ "${#__IN_EXPECTED}" -eq 64 ] && [ -z "$(printf '%s' "$__IN_EXPECTED" | tr -d '0-9a-f')" ] \
		|| fDie "malformed SHA-256 for $(basename "$__IN_FILE"): $__IN_EXPECTED"
	__O_ACTUAL="$(fSha256Of "$__IN_FILE")"
	if [ "$__O_ACTUAL" != "$__IN_EXPECTED" ]; then
		rm -f "$__IN_FILE"
		fDie "SHA-256 mismatch for $(basename "$__IN_FILE"): expected $__IN_EXPECTED, got $__O_ACTUAL (file removed)"
	fi
	fOk "sha256 verified: $(basename "$__IN_FILE")"
}


# ==========================================================================
# Toolchains
# ==========================================================================

# --------------------------
# @fNdkFromAndroidHome
# @description Find an NDK inside the Android SDK given by $ANDROID_HOME: the version from
#   --ndk-version, otherwise the newest version in $ANDROID_HOME/ndk/, otherwise
#   the legacy $ANDROID_HOME/ndk-bundle.
#   @noargs
#
# @stdout NDK directory, empty if none was found.
# @stderr Error message if the requested NDK version is not installed.
# @exitcode 0 If the lookup finished (found or not).
# @exitcode 1 If the --ndk-version NDK is not installed (script terminates).

fNdkFromAndroidHome() {

	local __O_SDK="${ANDROID_HOME:-}" __O_VER __O_BEST=""
	[ -n "$__O_SDK" ] && [ -d "$__O_SDK" ] || return 0
	if [ -n "$__A_ANDROID_NDK_VERSION" ]; then
		[ -d "$__O_SDK/ndk/$__A_ANDROID_NDK_VERSION" ] \
			|| fDie "NDK $__A_ANDROID_NDK_VERSION is not installed in $__O_SDK/ndk"
		echo "$__O_SDK/ndk/$__A_ANDROID_NDK_VERSION"
		return 0
	fi
	if [ -d "$__O_SDK/ndk" ]; then
		# newest version that contains an LLVM toolchain (numeric sort, portable)
		__O_BEST="$(for __O_VER in "$__O_SDK"/ndk/*; do
						if [ -d "$__O_VER/toolchains/llvm" ]; then basename "$__O_VER"; fi
					done | grep -E '^[0-9]+(\.[0-9]+)*$' \
						 | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -n1 || true)"
	fi
	if [ -n "$__O_BEST" ]; then
		echo "$__O_SDK/ndk/$__O_BEST"
	elif [ -d "$__O_SDK/ndk-bundle/toolchains/llvm" ]; then
		echo "$__O_SDK/ndk-bundle"
	fi
}


# --------------------------
# @fResolveNdkHome
# @description Determine the Android NDK directory: --ndk when given,
#   otherwise the NDK inside the SDK of the system variable $ANDROID_HOME (see fNdkFromAndroidHome).
#   @noargs
#
# @set __A_ANDROID_NDK_HOME __A_ANDROID_NDK_FROM
# @exitcode 0 Always (__A_ANDROID_NDK_HOME stays empty if no NDK was found).
# @exitcode 1 If a requested NDK version is not installed (script terminates).

fResolveNdkHome() {

	if [ -n "$__A_ANDROID_NDK_HOME" ]; then
		__A_ANDROID_NDK_FROM="--ndk / __A_ANDROID_NDK_HOME"
	else
		__A_ANDROID_NDK_HOME="$(fNdkFromAndroidHome)" || exit 1
		if [ -n "$__A_ANDROID_NDK_HOME" ]; then __A_ANDROID_NDK_FROM="ANDROID_HOME"; fi
	fi
	__A_ANDROID_NDK_HOME="$(fAbsPath "$__A_ANDROID_NDK_HOME")"
}


# --------------------------
# @fNdkToolchainDir
# @description Locate the LLVM toolchain inside the Android NDK.
#   @noargs
#
# @stdout Path of <NDK>/toolchains/llvm/prebuilt/<host-tag>.
# @stderr Error message if the NDK is missing or invalid.
# @exitcode 0 If the toolchain was found.
# @exitcode 1 If the NDK is not set or invalid (script terminates).

fNdkToolchainDir() {

	local __O_TAG __O_DIR
	[ -n "$__A_ANDROID_NDK_HOME" ] \
		|| fDie "Android NDK not found: pass --ndk DIR, or set ANDROID_HOME with an NDK installed in \$ANDROID_HOME/ndk/"
	[ -d "$__A_ANDROID_NDK_HOME" ] || fDie "NDK directory does not exist: $__A_ANDROID_NDK_HOME"
	case "$(fHostOs)" in
		Linux)  __O_TAG=linux-x86_64 ;;
		Darwin) __O_TAG=darwin-x86_64 ;;   # the NDK ships universal binaries under this name
		*) fDie "unsupported host for the Android NDK: $(fHostOs)" ;;
	esac
	__O_DIR="$__A_ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$__O_TAG"
	[ -d "$__O_DIR" ] || fDie "NDK LLVM toolchain not found at $__O_DIR (NDK r23+ required, r26+ recommended)"
	echo "$__O_DIR"
}


# --------------------------
# @fSetupToolchain
# @description Select compiler, binutils, sysroot and OpenSSL location for one target.
#
# @arg $1 string Target name (ios, ios-simulator, macos, android-arm64-v8a, android-armeabi-v7a).
#
# @set __A_CUR_NAME __A_CUR_SUBDIR __A_CUR_KIND __A_CUR_HOST __A_CUR_ARCH __A_CUR_CC __A_CUR_CXX
#   __A_CUR_CC_ARR __A_CUR_AR __A_CUR_RANLIB __A_CUR_NM __A_CUR_READELF __A_CUR_SYSROOT
#   __A_CUR_APPLE_PLATFORM __A_CUR_PLATFORM_CFLAGS __A_CUR_OPENSSL_SRC
# @stderr Error message if the target cannot be built on this host.
# @exitcode 0 If the toolchain is usable.
# @exitcode 1 If the target is unknown or its toolchain is missing (script terminates).

fSetupToolchain() {

	local __IN_TARGET="$1"
	local __O_SDK __O_VER_FLAG __O_TC
	__A_CUR_NAME="${__IN_TARGET}"
	__A_CUR_PLATFORM_CFLAGS=""
	case "$__A_CUR_NAME" in
		ios|ios-simulator|macos)
			[ "$(fHostOs)" = Darwin ] || fDie "$__A_CUR_NAME can only be built on macOS with Xcode"
			fNeedCmd xcrun
			if [ "$__A_CUR_NAME" = ios ]; then
				__O_SDK=iphoneos; __A_CUR_HOST=aarch64-apple-ios
				__O_VER_FLAG="-mios-version-min=$__A_IOS_MIN_VERSION"
				__A_CUR_APPLE_PLATFORM=2          # LC_BUILD_VERSION platform: iOS
				# OTP's own iOS config (xcomp/erl-xcomp-arm64-ios.conf) defines __IOS__.
				# OTP 28 uses it to skip <net/if_arp.h> (not in the iOS SDK), to stub
				# system() and to refuse spawning external programs.
				__A_CUR_PLATFORM_CFLAGS="-D__IOS__=1"
				__A_CUR_OPENSSL_SRC="$__A_OPENSSL_DIR_IOS"
			elif [ "$__A_CUR_NAME" = ios-simulator ]; then
				# Same OTP host as the device (iOS), simulator SDK and platform.
				__O_SDK=iphonesimulator; __A_CUR_HOST=aarch64-apple-ios
				__O_VER_FLAG="-mios-simulator-version-min=$__A_IOS_MIN_VERSION"
				__A_CUR_APPLE_PLATFORM=7          # LC_BUILD_VERSION platform: iOS simulator
				__A_CUR_PLATFORM_CFLAGS="-D__IOS__=1"
				__A_CUR_OPENSSL_SRC="$__A_OPENSSL_DIR_IOS_SIMULATOR"
			else
				__O_SDK=macosx; __A_CUR_HOST=aarch64-apple-darwin
				__O_VER_FLAG="-mmacosx-version-min=$__A_MACOS_MIN_VERSION"
				__A_CUR_APPLE_PLATFORM=1          # LC_BUILD_VERSION platform: macOS
				__A_CUR_OPENSSL_SRC="$__A_OPENSSL_DIR_MACOS"
			fi
			__A_CUR_SUBDIR="$__A_CUR_NAME"
			__A_CUR_KIND=apple; __A_CUR_ARCH=arm64
			__A_CUR_SYSROOT="$(xcrun --sdk "$__O_SDK" --show-sdk-path)"
			__A_CUR_CC="$(xcrun --sdk "$__O_SDK" -f clang) -arch arm64 -isysroot $__A_CUR_SYSROOT $__O_VER_FLAG"
			__A_CUR_CXX="$(xcrun --sdk "$__O_SDK" -f clang++) -arch arm64 -isysroot $__A_CUR_SYSROOT $__O_VER_FLAG"
			__A_CUR_AR="$(xcrun --sdk "$__O_SDK" -f ar)"
			__A_CUR_RANLIB="$(xcrun --sdk "$__O_SDK" -f ranlib)"
			__A_CUR_NM="$(xcrun --sdk "$__O_SDK" -f nm)"
			__A_CUR_READELF=""
			;;
		android-arm64-v8a|android-armeabi-v7a)
			__O_TC="$(fNdkToolchainDir)" || exit 1
			__A_CUR_KIND=android; __A_CUR_APPLE_PLATFORM=""
			if [ "$__A_CUR_NAME" = android-arm64-v8a ]; then
				__A_CUR_SUBDIR=android/arm64-v8a
				__A_CUR_HOST=aarch64-linux-android; __A_CUR_ARCH=arm64
				__A_CUR_CC="$__O_TC/bin/aarch64-linux-android${__A_ANDROID_API}-clang"
				__A_CUR_CXX="$__O_TC/bin/aarch64-linux-android${__A_ANDROID_API}-clang++"
				__A_CUR_OPENSSL_SRC="$__A_OPENSSL_DIR_ANDROID_ARM64_V8A"
			else
				__A_CUR_SUBDIR=android/armeabi-v7a
				__A_CUR_HOST=arm-linux-androideabi; __A_CUR_ARCH=armv7
				__A_CUR_CC="$__O_TC/bin/armv7a-linux-androideabi${__A_ANDROID_API}-clang"
				__A_CUR_CXX="$__O_TC/bin/armv7a-linux-androideabi${__A_ANDROID_API}-clang++"
				__A_CUR_OPENSSL_SRC="$__A_OPENSSL_DIR_ANDROID_ARMEABI_V7A"
			fi
			[ -x "$__A_CUR_CC" ] || fDie "compiler not found: $__A_CUR_CC" \
				"(is __A_ANDROID_API=$__A_ANDROID_API supported by this NDK?)"
			__A_CUR_SYSROOT="$__O_TC/sysroot"
			__A_CUR_AR="$__O_TC/bin/llvm-ar"
			__A_CUR_RANLIB="$__O_TC/bin/llvm-ranlib"
			__A_CUR_NM="$__O_TC/bin/llvm-nm"
			__A_CUR_READELF="$__O_TC/bin/llvm-readelf"
			;;
		*) fDie "unknown target: $__A_CUR_NAME (valid: $__A_ALL_TARGETS android all)" ;;
	esac
	if [ -z "$__A_CUR_OPENSSL_SRC" ] && [ -n "$__A_OPENSSL_ROOT" ]; then
		__A_CUR_OPENSSL_SRC="$__A_OPENSSL_ROOT/$__A_CUR_SUBDIR"
	fi
	# shellcheck disable=SC2206  # intentional word splitting of "compiler + flags"
	__A_CUR_CC_ARR=($__A_CUR_CC)
}


# ==========================================================================
# Compiler probing and hardening flags
# ==========================================================================

# --------------------------
# @fCcAccepts
# @description Check whether the target compiler accepts flags (compile only, warnings are errors).
#
# @arg $@ string Compiler flags to test.
#
# @exitcode 0 If the flags are accepted.
# @exitcode 1 If the flags are rejected.

fCcAccepts() {

	local -a __IN_FLAGS=("$@")
	printf 'int main(void){return 0;}\n' > "$__A_CUR_PROBE_DIR/p.c"
	"${__A_CUR_CC_ARR[@]}" -Werror ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} \
		-c "$__A_CUR_PROBE_DIR/p.c" -o "$__A_CUR_PROBE_DIR/p.o" >/dev/null 2>&1
}


# --------------------------
# @fLdAccepts
# @description Check whether the target compiler/linker accepts flags (compile + link).
#
# @arg $@ string Compiler/linker flags to test.
#
# @exitcode 0 If the flags are accepted.
# @exitcode 1 If the flags are rejected.

fLdAccepts() {

	local -a __IN_FLAGS=("$@")
	printf 'int main(void){return 0;}\n' > "$__A_CUR_PROBE_DIR/p.c"
	"${__A_CUR_CC_ARR[@]}" -Werror ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} \
		"$__A_CUR_PROBE_DIR/p.c" -o "$__A_CUR_PROBE_DIR/p.out" >/dev/null 2>&1
}


# --------------------------
# @fDetectFortifyLevel
# @description Choose the _FORTIFY_SOURCE level for the --hardening level and add it to CFLAGS:
#   off = none, on = 2, max = 3 (fallback 2).
#   Level 3 needs compiler support (__builtin_dynamic_object_size) AND a libc
#   whose fortify headers use it; many libcs silently treat 3 as 2. The probe
#   copies a string into a malloc'd buffer whose size is only known at runtime:
#   only real level 3 can size it and emits __strcpy_chk. Level 2 is verified
#   with a fixed-size buffer the same way.
#   @noargs
#
# @set __A_CUR_FORTIFY_LEVEL __A_CUR_CFLAGS __A_CUR_HARDEN
# @stderr Selected fortify level and fallback warnings.
# @exitcode 0 If level 3 or 2 is effective.
# @exitcode 1 If even level 2 is not effective (script terminates).

fDetectFortifyLevel() {

	local __O_ASM="$__A_CUR_PROBE_DIR/fortify.s"
	if [ "$__A_HARDENING_LEVEL" = off ]; then
		__A_CUR_FORTIFY_LEVEL="none"
		return 0
	fi
	cat > "$__A_CUR_PROBE_DIR/fortify3.c" <<'EOF'
#include <stdlib.h>
#include <string.h>
#if defined(__has_builtin)
#  if !__has_builtin(__builtin_dynamic_object_size)
#    error "compiler lacks __builtin_dynamic_object_size"
#  endif
#endif
char *fortify_probe(const char *s, size_t n) {
    char *b = (char *)malloc(n);
    if (b) strcpy(b, s);
    return b;
}
EOF
	cat > "$__A_CUR_PROBE_DIR/fortify2.c" <<'EOF'
#include <string.h>
char fortify_buf[16];
void fortify_probe(const char *s) { strcpy(fortify_buf, s); }
EOF
	if [ "$__A_HARDENING_LEVEL" = max ] \
	   && "${__A_CUR_CC_ARR[@]}" -O2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3 -Werror \
			-S "$__A_CUR_PROBE_DIR/fortify3.c" -o "$__O_ASM" >"$__A_CUR_PROBE_DIR/fortify3.log" 2>&1 \
	   && grep -q '__strcpy_chk' "$__O_ASM"; then
		__A_CUR_FORTIFY_LEVEL=3
	else
		[ "$__A_HARDENING_LEVEL" != max ] \
			|| fWarn "$__A_CUR_NAME: _FORTIFY_SOURCE=3 not effective with this compiler/libc -> falling back to 2"
		if "${__A_CUR_CC_ARR[@]}" -O2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2 -Werror \
				-S "$__A_CUR_PROBE_DIR/fortify2.c" -o "$__O_ASM" >"$__A_CUR_PROBE_DIR/fortify2.log" 2>&1 \
		   && grep -q '__strcpy_chk' "$__O_ASM"; then
			__A_CUR_FORTIFY_LEVEL=2
		else
			fDie "$__A_CUR_NAME: even _FORTIFY_SOURCE=2 is not effective with this toolchain" \
				"(see $__A_CUR_PROBE_DIR/fortify2.log)"
		fi
	fi
	__A_CUR_CFLAGS="$__A_CUR_CFLAGS -D_FORTIFY_SOURCE=$__A_CUR_FORTIFY_LEVEL"
	__A_CUR_HARDEN="$__A_CUR_HARDEN -D_FORTIFY_SOURCE=$__A_CUR_FORTIFY_LEVEL"
	fOk "$__A_CUR_NAME: _FORTIFY_SOURCE=$__A_CUR_FORTIFY_LEVEL"
}


# --------------------------
# @fComputeHardening
# @description Probe the hardening flags of the --hardening level with the target toolchain and
#   build the final compiler/linker flags (including platform defines such as -D__IOS__ for iOS).
#   off: -fPIC only. on: -fstack-protector-strong, -Wformat -Wformat-security,
#   _FORTIFY_SOURCE=2, libc++ hardening; Android -Wa,--noexecstack and -z relro/now/noexecstack.
#   max: on plus -fstack-clash-protection, -ftrivial-auto-var-init=zero,
#   -fno-delete-null-pointer-checks, -fno-strict-overflow, -Werror=format-security,
#   -fsanitize=bounds -fsanitize-trap=bounds, _FORTIFY_SOURCE=3 and on Android arm64
#   -mbranch-protection=standard. Flags the compiler rejects are skipped with a warning.
#   @noargs
#
# @set __A_CUR_PROBE_DIR __A_CUR_HARDEN __A_CUR_CFLAGS __A_CUR_CXXFLAGS __A_CUR_LDFLAGS
#   __A_CUR_FORTIFY_LEVEL
# @stderr Rejected flags and the selected fortify level.
# @exitcode 0 On success.
# @exitcode 1 If the compiler does not run or fortification is not effective (script terminates).

fComputeHardening() {

	local __O_FLAG __O_REJECTED=""
	local __O_CANDS=(-fPIC)
	case "$__A_HARDENING_LEVEL" in
		on)
			__O_CANDS+=(-fstack-protector-strong -Wformat -Wformat-security) ;;
		max)
			__O_CANDS+=(
				-fstack-protector-strong
				-fstack-clash-protection
				-ftrivial-auto-var-init=zero
				-fno-delete-null-pointer-checks
				-fno-strict-overflow
				-Wformat -Wformat-security -Werror=format-security
			) ;;
	esac
	__A_CUR_PROBE_DIR="$__A_WORK_DIR/$__A_CUR_SUBDIR/probe"; mkdir -p "$__A_CUR_PROBE_DIR"
	"${__A_CUR_CC_ARR[@]}" --version >/dev/null 2>&1 || fDie "$__A_CUR_NAME: compiler does not run: $__A_CUR_CC"

	if [ "$__A_CUR_KIND" = android ] && [ "$__A_HARDENING_LEVEL" != off ]; then
		__O_CANDS+=("-Wa,--noexecstack")
		# PAC/BTI for Android arm64. Apple arm64 uses the arm64e ABI for pointer
		# authentication instead, so this is not applied there.
		if [ "$__A_CUR_ARCH" = arm64 ] && [ "$__A_HARDENING_LEVEL" = max ]; then
			__O_CANDS+=(-mbranch-protection=standard)
		fi
	fi

	__A_CUR_HARDEN=""
	for __O_FLAG in "${__O_CANDS[@]}"; do
		if fCcAccepts "$__O_FLAG"; then __A_CUR_HARDEN="$__A_CUR_HARDEN $__O_FLAG"
		else __O_REJECTED="$__O_REJECTED $__O_FLAG"; fi
	done
	# Array bounds checks that trap instead of needing a sanitizer runtime.
	if [ "$__A_HARDENING_LEVEL" = max ]; then
		if fCcAccepts -fsanitize=bounds -fsanitize-trap=bounds; then
			__A_CUR_HARDEN="$__A_CUR_HARDEN -fsanitize=bounds -fsanitize-trap=bounds"
		else
			__O_REJECTED="$__O_REJECTED -fsanitize=bounds -fsanitize-trap=bounds"
		fi
	fi
	__A_CUR_HARDEN="${__A_CUR_HARDEN# }"
	if [ -n "$__O_REJECTED" ]; then fWarn "$__A_CUR_NAME: compiler rejected:$__O_REJECTED"; fi
	if [ "$__A_HARDENING_LEVEL" = off ]; then fWarn "$__A_CUR_NAME: hardening off: no hardening flags"; fi

	__A_CUR_CFLAGS="-O2 -U_FORTIFY_SOURCE $__A_CUR_HARDEN${__A_CUR_PLATFORM_CFLAGS:+ $__A_CUR_PLATFORM_CFLAGS}"
	fDetectFortifyLevel
	__A_CUR_CXXFLAGS="$__A_CUR_CFLAGS"
	if [ "$__A_HARDENING_LEVEL" != off ]; then
		__A_CUR_CXXFLAGS="$__A_CUR_CXXFLAGS -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST"
	fi

	__A_CUR_LDFLAGS=""
	if [ "$__A_CUR_KIND" = android ]; then
		# shellcheck disable=SC2054  # -Wl,-z,... is one linker argument
		__O_CANDS=(-Wl,-z,max-page-size=16384)
		if [ "$__A_HARDENING_LEVEL" != off ]; then
			# shellcheck disable=SC2054  # -Wl,-z,... is one linker argument
			__O_CANDS=(-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,-z,max-page-size=16384)
		fi
		for __O_FLAG in "${__O_CANDS[@]}"; do
			if fLdAccepts "$__O_FLAG"; then __A_CUR_LDFLAGS="$__A_CUR_LDFLAGS $__O_FLAG"
			else fWarn "$__A_CUR_NAME: linker rejected $__O_FLAG"; fi
		done
		__A_CUR_LDFLAGS="${__A_CUR_LDFLAGS# }"
	fi

	# --fuzzing on: sanitizers + libFuzzer coverage; the sanitizer runtime is
	# also needed when OTP links its build-time executables.
	fFuzzFlags "$__A_CUR_NAME" "${__A_CUR_CC_ARR[@]}"
	if [ -n "$__A_FUZZ_CFLAGS" ]; then
		__A_CUR_CFLAGS="$__A_CUR_CFLAGS $__A_FUZZ_CFLAGS"
		__A_CUR_CXXFLAGS="$__A_CUR_CXXFLAGS $__A_FUZZ_CFLAGS"
		__A_CUR_LDFLAGS="${__A_CUR_LDFLAGS:+$__A_CUR_LDFLAGS }${__A_FUZZ_CFLAGS%% *}"
	fi
}


# --------------------------
# @fAndroidSanitizerOnlyFuncs
# @description Android with --fuzzing on: the sanitizer runtime that is linked
#   into configure's test programs exports functions bionic does not have at
#   the target API level (e.g. mallopt before API 26). configure would then
#   detect them and the build would call functions the bionic headers do not
#   declare. Every function in __A_OTP_CHECKED_FUNCS is linked twice: plainly
#   against bionic and with the fuzzing flags. A function that links only with
#   the fuzzing flags is reported to configure as missing (ac_cv_func_<name>=no),
#   as in a build without fuzzing.
#   @noargs
#
# @set __A_CUR_FUZZ_CACHE The ac_cv_func_<name>=no assignments (empty otherwise).
# @stdout The functions reported as missing (fLog).
# @exitcode 0 Always.

fAndroidSanitizerOnlyFuncs() {

	local __O_FUNC __O_LIST=""
	local __O_SRC="$__A_CUR_PROBE_DIR/func.c" __O_EXE="$__A_CUR_PROBE_DIR/func"
	local -a __O_FUZZ=()
	__A_CUR_FUZZ_CACHE=()
	[ "$__A_CUR_KIND" = android ] && [ -n "$__A_FUZZ_CFLAGS" ] || return 0
	read -r -a __O_FUZZ <<< "$__A_FUZZ_CFLAGS"
	for __O_FUNC in $__A_OTP_CHECKED_FUNCS; do
		# the same kind of test program as autoconf's AC_CHECK_FUNCS
		printf 'char %s(void);\nint main(void) { return %s(); }\n' "$__O_FUNC" "$__O_FUNC" > "$__O_SRC"
		if ! "${__A_CUR_CC_ARR[@]}" "$__O_SRC" -o "$__O_EXE" -lm -ldl >/dev/null 2>&1 \
		   && "${__A_CUR_CC_ARR[@]}" "${__O_FUZZ[@]}" "$__O_SRC" -o "$__O_EXE" -lm -ldl >/dev/null 2>&1; then
			__A_CUR_FUZZ_CACHE+=("ac_cv_func_$__O_FUNC=no")
			__O_LIST="$__O_LIST $__O_FUNC"
		fi
	done
	[ -z "$__O_LIST" ] \
		|| fLog "$__A_CUR_NAME: only in the sanitizer runtime, not in bionic for" \
		"API $__A_ANDROID_API (configure told 'no'):$__O_LIST"
}


# --------------------------
# @fPrintFlags
# @description Print the toolchain and hardening flags of the current target.
#   @noargs
#
# @stdout Target name, hardening level, compiler, fortify level, CFLAGS, CXXFLAGS, LDFLAGS,
#   OpenSSL dir (fLog lines).
# @exitcode 0 Always.

fPrintFlags() {

	fLog "[$__A_CUR_NAME] host=$__A_CUR_HOST install=$__A_CUR_SUBDIR"
	fLog "[$__A_CUR_NAME] HARDENING = $__A_HARDENING_LEVEL"
	fLog "[$__A_CUR_NAME] CC        = $__A_CUR_CC"
	fLog "[$__A_CUR_NAME] FORTIFY   = $__A_CUR_FORTIFY_LEVEL"
	fLog "[$__A_CUR_NAME] CFLAGS    = $__A_CUR_CFLAGS"
	fLog "[$__A_CUR_NAME] CXXFLAGS  = $__A_CUR_CXXFLAGS"
	fLog "[$__A_CUR_NAME] LDFLAGS   = ${__A_CUR_LDFLAGS:-(none)}"
	fLog "[$__A_CUR_NAME] OPENSSL   = ${__A_CUR_OPENSSL_SRC:-(not set)}"
}

# ==========================================================================
# Prebuilt static OpenSSL
# ==========================================================================


# --------------------------
# @fOpensslLibDir
# @description Find the library directory (lib or lib64) of a prebuilt OpenSSL that contains
#   libcrypto.a.
#
# @arg $1 string OpenSSL prefix directory.
#
# @stdout Library directory path.
# @exitcode 0 If libcrypto.a was found.
# @exitcode 1 If libcrypto.a was not found.

fOpensslLibDir() {

	local __IN_PREFIX="$1"
	local __O_D
	for __O_D in "${__IN_PREFIX}/lib" "${__IN_PREFIX}/lib64"; do
		if [ -f "$__O_D/libcrypto.a" ]; then echo "$__O_D"; return 0; fi
	done
	return 1
}


# --------------------------
# @fMachoPlatforms
# @description Extract the Apple platform IDs from `otool -l` output (LC_BUILD_VERSION "platform N"
#   or "platform NAME", and the older LC_VERSION_MIN_* load commands).
#
# @arg $1 string File containing `otool -l` output.
#
# @stdout Unique platform IDs, one per line (1=macOS, 2=iOS, 6=Mac Catalyst, 7=iOS simulator).
# @exitcode 0 Always.

fMachoPlatforms() {

	local __IN_OTOOL_FILE="$1"
	awk '$1 == "platform" {
             p = $2
             if (p == "MACOS") p = 1; else if (p == "IOS") p = 2
             else if (p == "MACCATALYST") p = 6; else if (p == "IOSSIMULATOR") p = 7
             print p
         }
         $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX"   { print 1 }
         $1 == "cmd" && $2 == "LC_VERSION_MIN_IPHONEOS" { print 2 }' "${__IN_OTOOL_FILE}" | sort -u
}


# --------------------------
# @fAppleLibPlatforms
# @description Determine the Apple platforms of the arm64 objects in a static library. Fat libraries
#   are
#   thinned to arm64 first. If otool cannot read the whole archive, every member is extracted and
#   read
#   separately. No pipeline is cut short, so this is safe under `set -o pipefail`.
#
# @arg $1 string Path of the static library.
# @arg $2 string Scratch directory (recreated).
#
# @stdout Unique platform IDs, one per line; empty if none could be determined.
# @exitcode 0 Always.

fAppleLibPlatforms() {

	local __IN_LIB="$1" __IN_DIR="$2" __O_INFO __O_O
	local __O_THIN="${__IN_DIR}/thin.a" __O_TXT="${__IN_DIR}/otool.txt"
	rm -rf "$__IN_DIR"; mkdir -p "$__IN_DIR/objs"
	__O_INFO="$(xcrun lipo -info "$__IN_LIB" 2>/dev/null || true)"
	# "Non-fat file: ..." also contains "fat file", so match the fat wording exactly.
	case "$__O_INFO" in
		"Architectures in the fat file"*)
			xcrun lipo "$__IN_LIB" -thin arm64 -output "$__O_THIN" 2>/dev/null || true ;;
	esac
	[ -s "$__O_THIN" ] || cp "$__IN_LIB" "$__O_THIN"
	if ! xcrun otool -l "$__O_THIN" > "$__O_TXT" 2> "$__IN_DIR/otool.err" \
	   || [ -z "$(fMachoPlatforms "$__O_TXT")" ]; then
		: > "$__O_TXT"
		(cd "$__IN_DIR/objs" && xcrun ar -x "$__O_THIN") 2>/dev/null || true
		for __O_O in "$__IN_DIR"/objs/*.o; do
			[ -f "$__O_O" ] || continue
			xcrun otool -l "$__O_O" >> "$__O_TXT" 2>/dev/null || true
		done
	fi
	fMachoPlatforms "$__O_TXT"
}


# --------------------------
# @fCheckOpensslArch
# @description Verify that a prebuilt libcrypto.a matches the current target's architecture (and, on
#   Apple, that every arm64 object is built for the target platform: iOS device, iOS simulator or
#   macOS).
#
# @arg $1 string Path of libcrypto.a.
#
# @stderr Error message on mismatch, warning if the Apple platform cannot be determined.
# @exitcode 0 If the library matches.
# @exitcode 1 If it does not match (script terminates).

fCheckOpensslArch() {

	local __IN_LIB="$1" __O_ARCHS __O_PLAT __O_MACHINES __O_WANT
	local __O_DIR="$__A_WORK_DIR/$__A_CUR_SUBDIR/openssl-check"
	if [ "$__A_CUR_KIND" = apple ]; then
		__O_ARCHS="$(xcrun lipo -archs "$__IN_LIB" 2>/dev/null || true)"
		case " $__O_ARCHS " in
			*" arm64 "*) ;;
			*) fDie "$__A_CUR_NAME: $__IN_LIB has architectures '$__O_ARCHS', arm64 required" ;;
		esac
		__O_PLAT="$(fAppleLibPlatforms "$__IN_LIB" "$__O_DIR" | tr '\n' ' ')"
		__O_PLAT="${__O_PLAT% }"
		if [ -z "$__O_PLAT" ]; then
			fWarn "$__A_CUR_NAME: could not determine the Apple platform of $__IN_LIB" \
				"(see $__O_DIR/otool.err)"
		elif [ "$__O_PLAT" != "$__A_CUR_APPLE_PLATFORM" ]; then
			fDie "$__A_CUR_NAME: $__IN_LIB contains objects for Apple platform(s)" \
				"'$__O_PLAT', expected only $__A_CUR_APPLE_PLATFORM" \
				"(1=macOS, 2=iOS, 6=Mac Catalyst, 7=iOS simulator)"
		fi
	else
		mkdir -p "$__O_DIR"
		if [ "$__A_CUR_ARCH" = arm64 ]; then
			__O_WANT=AArch64
		else
			__O_WANT=ARM
		fi
		"$__A_CUR_READELF" -h "$__IN_LIB" > "$__O_DIR/readelf.txt" 2>/dev/null || true
		__O_MACHINES="$(
			awk -F: '/Machine:/ {gsub(/^[ \t]+/, "", $2); print $2}' "$__O_DIR/readelf.txt" \
				| sort -u
		)"
		[ -n "$__O_MACHINES" ] || fDie "$__A_CUR_NAME: cannot read ELF headers of $__IN_LIB"
		[ "$__O_MACHINES" = "$__O_WANT" ] \
			|| fDie "$__A_CUR_NAME: $__IN_LIB is built for" \
			"'$(echo "$__O_MACHINES" | tr '\n' ' ')', expected $__O_WANT"
	fi
}


# --------------------------
# @fPrepareOpenssl
# @description Validate the prebuilt static OpenSSL of the current target and stage only its
#   headers and .a files, so OTP's configure can never pick up a shared libcrypto.
#   @noargs
#
# @set __A_CUR_OPENSSL_STAGE __A_CUR_OPENSSL_VERSION
# @stderr OpenSSL version and location, warning if libcrypto.a lacks stack protection.
# @exitcode 0 If the prebuilt OpenSSL is usable.
# @exitcode 1 If it is missing, incomplete or for the wrong architecture (script terminates).

fPrepareOpenssl() {

	local __O_SRC="$__A_CUR_OPENSSL_SRC"
	local __O_LIBDIR
	local __O_SSP
	local __O_HDR

	[ -n "$__O_SRC" ] || fDie "$__A_CUR_NAME: no prebuilt OpenSSL given" \
		"(set __A_OPENSSL_ROOT or the per-target __A_OPENSSL_DIR_*)," \
		"or use --no-crypto"
	[ -d "$__O_SRC" ] || fDie "$__A_CUR_NAME: OpenSSL directory does not exist: $__O_SRC"
	__O_HDR="$__O_SRC/include/openssl/opensslv.h"
	[ -f "$__O_HDR" ] || fDie "$__A_CUR_NAME: $__O_HDR not found"
	__O_LIBDIR="$(fOpensslLibDir "$__O_SRC")" \
		|| fDie "$__A_CUR_NAME: libcrypto.a not found in $__O_SRC/lib or lib64"

	fCheckOpensslArch "$__O_LIBDIR/libcrypto.a"

	__A_CUR_OPENSSL_VERSION="$(
		awk '/define[ \t]+OPENSSL_VERSION_TEXT/ {
			sub(/.*OPENSSL_VERSION_TEXT[ \t]+/, "")
			gsub(/"/, "")
			print
			exit
		}' "$__O_HDR"
	)"
	if [ -z "$__A_CUR_OPENSSL_VERSION" ]; then
		__A_CUR_OPENSSL_VERSION="$(
			awk '/define[ \t]+OPENSSL_FULL_VERSION_STR/ {
				gsub(/"/, "", $3)
				print $3
				exit
			}' "$__O_HDR"
		)"
	fi

	__A_CUR_OPENSSL_STAGE="$__A_WORK_DIR/$__A_CUR_SUBDIR/openssl"
	rm -rf "$__A_CUR_OPENSSL_STAGE"; mkdir -p "$__A_CUR_OPENSSL_STAGE/lib"
	cp -R "$__O_SRC/include" "$__A_CUR_OPENSSL_STAGE/include"
	cp "$__O_LIBDIR/libcrypto.a" "$__A_CUR_OPENSSL_STAGE/lib/"
	if [ -f "$__O_LIBDIR/libssl.a" ]; then
		cp "$__O_LIBDIR/libssl.a" "$__A_CUR_OPENSSL_STAGE/lib/";
	fi

	# The prebuilt library was not compiled by this script: report what it has.
	__O_SSP="$(\
			"$__A_CUR_NM"\
			"$__A_CUR_OPENSSL_STAGE/lib/libcrypto.a" 2>/dev/null | grep -Ec ' U _{0,3}__stack_chk_(fail|guard)$' || true)"
	if [ "$__O_SSP" -eq 0 ]; then
		fWarn "$__A_CUR_NAME: prebuilt libcrypto.a has no stack-protector references (not built with -fstack-protector*)"
	fi
	fOk "$__A_CUR_NAME: using prebuilt OpenSSL ${__A_CUR_OPENSSL_VERSION:-?} from $__O_SRC"
}


# ==========================================================================
# OTP
# ==========================================================================

# --------------------------
# @fExpectedOtpSha256
# @description SHA-256 the OTP tarball must have: __A_OTP_SHA256 if set, otherwise the value pinned
#   in this script for __A_OTP_PINNED_VERSION.
#   @noargs
#
# @stdout Expected SHA-256.
# @stderr Error message if no checksum is pinned for the requested version.
# @exitcode 0 If a checksum is available.
# @exitcode 1 If no checksum is pinned for __A_OTP_VERSION (script terminates).

fExpectedOtpSha256() {

	if [ -n "$__A_OTP_SHA256" ]; then
		echo "$__A_OTP_SHA256"
	elif [ "$__A_OTP_VERSION" = "$__A_OTP_PINNED_VERSION" ]; then
		echo "$__A_OTP_PINNED_SHA256"
	else
		fDie "no SHA-256 pinned for OTP $__A_OTP_VERSION: set __A_OTP_SHA256 (verify it out of band)"
	fi
}


# --------------------------
# @fFetchSources
# @description Provide a verified OTP source tree. A tarball (downloaded, cached or given by
#   __A_OTP_SRC)
#   is checked against the pinned SHA-256 on every run, and an extracted tree is reused only if it
#   was
#   extracted from a tarball with that same checksum. A source directory given by __A_OTP_SRC cannot
#   be
#   verified: it is refused with --hardening max and used as is (with a warning) otherwise.
#   @noargs
#
# @set __A_ERL_TOP
# @stderr Progress and verification messages.
# @exitcode 0 If the source tree is ready.
# @exitcode 1 If the source is invalid, the download fails or the checksum does not match (script
#   terminates).

fFetchSources() {

	local __O_TGZ
	local __O_BASE
	local __O_SHA
	local __O_STAMP

	if [ -n "$__A_OTP_SRC" ] && [ -d "$__A_OTP_SRC" ]; then
		[ -f "$__A_OTP_SRC/otp_build" ] \
			|| fDie "__A_OTP_SRC is not an OTP source tree: $__A_OTP_SRC"
		__A_ERL_TOP="$(cd "$__A_OTP_SRC" && pwd)"
		[ "$__A_HARDENING_LEVEL" != max ] \
			|| fDie "--hardening max: a local OTP source directory cannot be" \
			"checksum-verified ($__A_ERL_TOP); give the otp_src tarball or" \
			"use --hardening on"
		fWarn "using local OTP source tree $__A_ERL_TOP:" \
			"a directory cannot be checksum-verified"
		return 0
	fi

	__O_SHA="$(fExpectedOtpSha256)" || exit 1
	if [ -n "$__A_OTP_SRC" ]; then
		[ -f "$__A_OTP_SRC" ] || fDie "__A_OTP_SRC does not exist: $__A_OTP_SRC"
		__O_TGZ="$__A_OTP_SRC"
	else
		fNeedCmd curl
		mkdir -p "$__A_WORK_DIR/downloads"
		__O_TGZ="$__A_WORK_DIR/downloads/otp_src_${__A_OTP_VERSION}.tar.gz"
		__O_BASE="https://github.com/erlang/otp/releases/download/OTP-${__A_OTP_VERSION}"
		fDownload "$__O_BASE/otp_src_${__A_OTP_VERSION}.tar.gz" "$__O_TGZ"
	fi
	fVerifyDownload "$__O_TGZ" "$__O_SHA"

	__A_ERL_TOP="$__A_WORK_DIR/otp_src_${__O_SHA}"
	__O_STAMP="$__A_ERL_TOP/.liberlang-source-sha256"
	if [ ! -f "$__A_ERL_TOP/otp_build" ] \
		|| [ "$(cat "$__O_STAMP" 2>/dev/null || true)" != "$__O_SHA" ]; then
		fLog "Extracting $(basename "$__O_TGZ")"
		rm -rf "$__A_ERL_TOP"
		mkdir -p "$__A_ERL_TOP"
		tar -xzf "$__O_TGZ" -C "$__A_ERL_TOP" --strip-components=1
		printf '%s\n' "$__O_SHA" > "$__O_STAMP"
	fi
}


# --------------------------
# @fAutoconfScript
# @description Locate an autoconf helper script inside the OTP source tree.
#
# @arg $1 string Script name (config.guess or config.sub).
#
# @stdout Path of the script.
# @exitcode 0 If found.
# @exitcode 1 If not found (script terminates).

fAutoconfScript() {

	local __IN_SCRIPT="$1"
	local __O_D
	for __O_D in "$__A_ERL_TOP/make/autoconf" "$__A_ERL_TOP/erts/autoconf"; do
		if [ -x "$__O_D/${__IN_SCRIPT}" ]; then echo "$__O_D/${__IN_SCRIPT}"; return 0; fi
	done
	fDie "${__IN_SCRIPT} not found in OTP source tree"
}


# --------------------------
# @fBuildBootstrap
# @description Build the OTP bootstrap system (Erlang compiler for the build machine) required for
#   cross compiling. Nothing from it is installed.
#   @noargs
#
# @stderr Progress messages; tail of the log on failure.
# @exitcode 0 If built (or already built).
# @exitcode 1 If configure or make fails (script terminates).

fBuildBootstrap() {

	if [ -f "$__A_ERL_TOP/.liberlang-bootstrap-done" ]; then fOk "bootstrap already built"; return 0; fi
	fLog "Building OTP bootstrap system for the build machine"
	( cd "$__A_ERL_TOP"
	  ./configure --enable-bootstrap-only --without-termcap --without-ssl --without-javac \
		  > "$__A_WORK_DIR/bootstrap-configure.log" 2>&1 \
		  || { fPrint ERROR "$(tail -n 40 "$__A_WORK_DIR/bootstrap-configure.log")" >&2
			   fDie "bootstrap configure failed, full log: $__A_WORK_DIR/bootstrap-configure.log"; }
	  make -j "$__A_JOBS" > "$__A_WORK_DIR/bootstrap-make.log" 2>&1 \
		  || { fPrint ERROR "$(tail -n 60 "$__A_WORK_DIR/bootstrap-make.log")" >&2
			   fDie "bootstrap make failed, full log: $__A_WORK_DIR/bootstrap-make.log"; }
	)
	touch "$__A_ERL_TOP/.liberlang-bootstrap-done"
	fOk "bootstrap built"
}


# --------------------------
# @fCleanOtpTarget
# @description Remove all build output of the current target from the OTP tree (every directory
#   named
#   after the OTP TARGET triple: objects, generated sources, dependency files, static libraries,
#   target
#   Makefiles). Other targets and the bootstrap system are not touched; configure recreates what it
#   needs.
#   @noargs
#
# @stderr Progress message.
# @exitcode 0 On success.

fCleanOtpTarget() {

	[ -n "$__A_CUR_OTP_TARGET" ] || fDie "$__A_CUR_NAME: OTP TARGET unknown, refusing to clean"
	fLog "$__A_CUR_NAME: configuration changed or last build failed: removing previous $__A_CUR_OTP_TARGET build output"
	find "$__A_ERL_TOP" -type d -name "$__A_CUR_OTP_TARGET" -prune -exec rm -rf {} +
}


# --------------------------
# @fOtpAppSkipped
# @description Check whether OTP's configure marked an application as not to be built
#   (lib/<app>/SKIP from configure checks, or lib/SKIP-APPLICATIONS from --without-<app>).
#
# @arg $1 string Application name.
#
# @exitcode 0 If the application is skipped.
# @exitcode 1 If the application will be built.

fOtpAppSkipped() {

	local __IN_APP="$1"
	[ -f "$__A_ERL_TOP/lib/${__IN_APP}/SKIP" ] && return 0
	[ -f "$__A_ERL_TOP/lib/SKIP-APPLICATIONS" ] && grep -qx "${__IN_APP}" "$__A_ERL_TOP/lib/SKIP-APPLICATIONS"
}


# --------------------------
# @fCheckOtpApps
# @description Enforce the application policy after configure: megaco, odbc, debugger and observer
#   must be disabled; when OpenSSL is used, crypto, ssh, public_key, ssl, inets and snmp must be
#   built.
#   @noargs
#
# @stderr Error message naming the offending application and the reason given by configure.
# @exitcode 0 If the policy is met.
# @exitcode 1 If it is not (script terminates).

fCheckOtpApps() {

	local __O_APP __O_WHY
	for __O_APP in $__A_OTP_WITHOUT_APPS; do
		fOtpAppSkipped "$__O_APP" || fDie "$__A_CUR_NAME: OTP application $__O_APP is not disabled"
	done
	if [ "$__A_WITH_CRYPTO" = 1 ]; then
		for __O_APP in $__A_OTP_REQUIRED_APPS; do
			if fOtpAppSkipped "$__O_APP"; then
				__O_WHY="$(cat "$__A_ERL_TOP/lib/$__O_APP/SKIP" 2>/dev/null || echo "--without-$__O_APP")"
				fDie "$__A_CUR_NAME: OTP application $__O_APP would not be built: $__O_WHY"
			fi
		done
	fi
	local __O_CRYPTO_NOTE=""
	if [ "$__A_WITH_CRYPTO" = 1 ]; then
		__O_CRYPTO_NOTE="; enabled: $__A_OTP_REQUIRED_APPS"
	fi
	fOk "$__A_CUR_NAME: OTP apps disabled:" \
		"$__A_OTP_WITHOUT_APPS$__O_CRYPTO_NOTE"

}


# --------------------------
# @fBuildOtp
# @description Configure and cross compile OTP for the current target (armeabi-v7a:
#   --disable-year2038,
#   because 32-bit Android has a fixed 32-bit time_t) with static NIFs/drivers (the
#   static crypto NIF's libcrypto.a is passed as LIBS so OTP's build-time beam executable links; on
#   iOS
#   loadable drivers/NIFs are linked as bundles against beam.smp, as OTP does on macOS), no JIT
#   (interpreter only: no writable+executable memory, required by iOS code signing) and the
#   hardening
#   flags. megaco, odbc, debugger and observer are disabled; with OpenSSL, ssh, public_key, ssl,
#   inets
#   and snmp are kept enabled (checked by fCheckOtpApps).
#   @noargs
#
# @set __A_CUR_OTP_TARGET
# @stdout Progress messages and configure notes (INFO).
# @stderr Configure WARNING lines (WARN); tail of the log on failure. If the configuration
#   (compiler, flags, configure arguments) differs from the last successful build of this target, or
#   that build failed, the target's previous build output is removed first.
# @exitcode 0 If OTP was built.
# @exitcode 1 If configure or make fails, the prebuilt OpenSSL is rejected, or the application
#   policy is not met (script terminates).

fBuildOtp() {

	local __O_TDIR="$__A_WORK_DIR/$__A_CUR_SUBDIR" __O_APP __O_FP_FILE __O_OTP_LIBS="" __O_NOTES __O_LINE
	local __O_OTP_ARGS=(
		--build="$__A_BUILD_TRIPLE" --host="$__A_CUR_HOST"
		--enable-static-nifs --enable-static-drivers
		--disable-jit
		--enable-builtin-zlib
		--without-termcap --without-javac
	)
	# Variable names below are dictated by OTP's configure.
	local __O_XCOMP=(
		erl_xcomp_sysroot="$__A_CUR_SYSROOT" erl_xcomp_bigendian=no
		erl_xcomp_double_middle_endian=no erl_xcomp_getaddrinfo=yes
		erl_xcomp_posix_memalign=yes erl_xcomp_reliable_fpe=no
	)
	for __O_APP in $__A_OTP_WITHOUT_APPS; do
		__O_OTP_ARGS+=("--without-$__O_APP")
	done
	# 32-bit Android (bionic, LP32) has a 32-bit time_t that cannot be widened:
	# there is no 64-bit time_t / _TIME_BITS=64 option, so autoconf's year-2038
	# check cannot succeed. Explicitly accept the platform's 32-bit time_t for
	# this target only (all 64-bit targets keep the check).
	if [ "$__A_CUR_NAME" = android-armeabi-v7a ]; then
		__O_OTP_ARGS+=(--disable-year2038)
	fi
	if [ "$__A_WITH_CRYPTO" = 1 ]; then
		__O_OTP_ARGS+=(--with-ssl="$__A_CUR_OPENSSL_STAGE" --disable-dynamic-ssl-lib)
		# With --enable-static-nifs OTP does not link the NIFs' external
		# dependencies itself (see `configure --help`: "for the crypto nifs you
		# want to pass LIBS=-lcrypto"). This is only for OTP's own build-time
		# beam executable; liberlang.a still does NOT contain OpenSSL. The full
		# path makes sure the static libcrypto.a is used, never a shared one.
		__O_OTP_LIBS="$__A_CUR_OPENSSL_STAGE/lib/libcrypto.a"
	else
		__O_OTP_ARGS+=(--without-ssl --without-crypto --without-ssh --without-public_key)
	fi

	__A_CUR_OTP_TARGET="$("$(fAutoconfScript config.sub)" "$__A_CUR_HOST")" || exit 1

	# OTP's configure picks the link mode for dynamically loadable drivers/NIFs
	# (runtime_tools' dyntrace, trace_*_drv, ...) from the host OS. "ios" is not
	# "darwin*", so it falls back to GNU/ELF "-shared", which Apple's linker
	# rejects because these modules use VM symbols. Use what OTP does on macOS:
	# Mach-O bundles whose VM symbols are resolved against the beam.smp built
	# just before (-bundle_loader). They are build intermediates only and are
	# never installed. Configure takes these from the environment only when all
	# DED_LD* variables are given. DED_LDFLAGS_CONFTEST is used by configure
	# tests only and must produce a plain executable (it must not be empty,
	# configure would replace it with DED_LDFLAGS). DED_LIBS is empty so
	# libcrypto.a is not added to every module. Both also get LDFLAGS: with
	# --fuzzing on the modules are compiled with sanitizers, so their link
	# needs the sanitizer runtime (-fsanitize=... in __A_CUR_LDFLAGS).
	if [ "$__A_CUR_NAME" = ios ] || [ "$__A_CUR_NAME" = ios-simulator ]; then
		local __O_DED_LDFLAGS="-bundle -bundle_loader"
		__O_DED_LDFLAGS+=" $__A_ERL_TOP/bin/$__A_CUR_OTP_TARGET/beam.smp"
		__O_DED_LDFLAGS+="${__A_CUR_LDFLAGS:+ $__A_CUR_LDFLAGS}"

		__O_XCOMP+=(
			DED_LD="$__A_CUR_CC"
			DED_LDFLAGS="$__O_DED_LDFLAGS"
			DED_LDFLAGS_CONFTEST="-Wl,-dead_strip${__A_CUR_LDFLAGS:+ $__A_CUR_LDFLAGS}"
			DED_LD_FLAG_RUNTIME_LIBRARY_PATH=""
			DED_LIBS=""
		)
	fi

	# Android + --fuzzing on: functions that only the sanitizer runtime provides
	# must not be detected by configure.
	fAndroidSanitizerOnlyFuncs
	__O_XCOMP+=(${__A_CUR_FUZZ_CACHE[@]+"${__A_CUR_FUZZ_CACHE[@]}"})

	# OTP's make reuses objects and dependency files regardless of flag changes,
	# so a changed configuration must start from a clean target build.
	__O_FP_FILE="$__O_TDIR/otp-config.fingerprint"
	printf '%s\n' "$(basename "$__A_ERL_TOP")" "$__A_CUR_CC" "$__A_CUR_CXX" "$__A_CUR_CFLAGS" \
		"$__A_CUR_CXXFLAGS" "$__A_CUR_LDFLAGS" "LIBS=$__O_OTP_LIBS" "${__O_OTP_ARGS[@]}" "${__O_XCOMP[@]}" > "$__O_FP_FILE.new"
	if ! cmp -s "$__O_FP_FILE.new" "$__O_FP_FILE"; then
		fCleanOtpTarget
	fi
	rm -f "$__O_FP_FILE"

	fLog "$__A_CUR_NAME: configuring OTP (host=$__A_CUR_HOST)"
	( cd "$__A_ERL_TOP"
	  env CC="$__A_CUR_CC" CXX="$__A_CUR_CXX" AR="$__A_CUR_AR" RANLIB="$__A_CUR_RANLIB" \
		  CFLAGS="$__A_CUR_CFLAGS" CXXFLAGS="$__A_CUR_CXXFLAGS" LDFLAGS="$__A_CUR_LDFLAGS" LIBS="$__O_OTP_LIBS" \
		  "${__O_XCOMP[@]}" \
		  ./configure "${__O_OTP_ARGS[@]}" > "$__O_TDIR/otp-configure.log" 2>&1 \
		  || { fPrint ERROR "$(tail -n 60 "$__O_TDIR/otp-configure.log")" >&2
			   fDie "$__A_CUR_NAME: OTP configure failed, full log: $__O_TDIR/otp-configure.log"; }
	)
	# configure notes: "WARNING" lines as WARN, the rest (summary) as INFO
	__O_NOTES="$(grep -iE 'not be (built|installed)|will not|disabled' "$__O_TDIR/otp-configure.log" || true)"
	while IFS= read -r __O_LINE; do
		case "$__O_LINE" in
			'') ;;
			*WARNING*) fWarn "$__A_CUR_NAME: $__O_LINE" ;;
			*)         fLog "$__A_CUR_NAME: $__O_LINE" ;;
		esac
	done <<< "$__O_NOTES"
	if [ "$__A_WITH_CRYPTO" = 1 ] && grep -qiE 'crypto.*(will not|not be)' "$__O_TDIR/otp-configure.log"; then
		fDie "$__A_CUR_NAME: OTP configure rejected the prebuilt OpenSSL, see $__O_TDIR/otp-configure.log"
	fi
	fCheckOtpApps

	fLog "$__A_CUR_NAME: building OTP (TARGET=$__A_CUR_OTP_TARGET, log: $__O_TDIR/otp-make.log)"
	( cd "$__A_ERL_TOP"
	  make -j "$__A_JOBS" > "$__O_TDIR/otp-make.log" 2>&1 \
		  || { fPrint ERROR "$(tail -n 80 "$__O_TDIR/otp-make.log")" >&2
			   fDie "$__A_CUR_NAME: OTP make failed, full log: $__O_TDIR/otp-make.log"; }
	)
	[ -d "$__A_ERL_TOP/erts/emulator/obj/$__A_CUR_OTP_TARGET" ] \
		|| fDie "$__A_CUR_NAME: expected object dir erts/emulator/obj/$__A_CUR_OTP_TARGET not found"
	# Recorded only after a successful build: a failed build is cleaned next time.
	mv "$__O_FP_FILE.new" "$__O_FP_FILE"
	fOk "$__A_CUR_NAME: OTP built"
}


# ==========================================================================
# Packaging and verification
# ==========================================================================

# --------------------------
# @fDefinesMain
# @description Check whether an object file defines main() (such objects are left out of
#   liberlang.a).
#
# @arg $1 string Object file path.
#
# @exitcode 0 If the object defines main.
# @exitcode 1 If it does not.

fDefinesMain() {

	local __IN_OBJECT="$1"
	"$__A_CUR_NM" -g "${__IN_OBJECT}" 2>/dev/null \
		| awk '$(NF-1)=="T" && ($NF=="main" || $NF=="_main") {f=1} END {exit !f}'
}


# --------------------------
# @fEmulatorLibs
# @description System libraries OTP's configure chose for the emulator (what the app must link),
#   without
#   the libcrypto.a path passed as LIBS (that one is listed separately).
#   @noargs
#
# @stdout LIBS value from erts/emulator/<target>/Makefile, or a hint if not found.
# @exitcode 0 Always.

fEmulatorLibs() {

	local __O_MK="$__A_ERL_TOP/erts/emulator/$__A_CUR_OTP_TARGET/Makefile" __O_LIBS="" __O_RAW __O_L
	local -a __O_WORDS=()
	if [ -f "$__O_MK" ]; then
		__O_RAW="$(awk -F= '/^LIBS[ \t]*=/ {sub(/^[ \t]+/, "", $2); print $2; exit}' "$__O_MK")"
		# libcrypto.a is listed separately; keep only the system libraries here.
		read -r -a __O_WORDS <<< "$__O_RAW" || true
		for __O_L in ${__O_WORDS[@]+"${__O_WORDS[@]}"}; do
			case "$__O_L" in
				*/libcrypto.a) ;;
				*) __O_LIBS="${__O_LIBS:+$__O_LIBS }$__O_L" ;;
			esac
		done
	fi
	echo "${__O_LIBS:-see LIBS in erts/emulator/$__A_CUR_OTP_TARGET/Makefile}"
}


# --------------------------
# @fPackageTarget
# @description Merge the emulator objects, OTP's internal archives and the static NIFs/drivers into
#   one
#   liberlang.a and install it with the C headers. OpenSSL (libcrypto.a) is deliberately NOT merged:
#   the application links it separately. Nothing else is installed.
#   @noargs
#
# @stderr Inputs of the archive and progress messages.
# @exitcode 0 If the static library was created.
# @exitcode 1 If inputs are missing or archiving fails (script terminates).

fPackageTarget() {

	local __O_TDIR="$__A_WORK_DIR/$__A_CUR_SUBDIR" __O_DEST="$__A_INSTALL_DIR/$__A_CUR_SUBDIR"
	local __O_T="$__A_CUR_OTP_TARGET"
	local __O_OPT="$__A_ERL_TOP/erts/emulator/obj/$__A_CUR_OTP_TARGET/opt"
	local __O_OBJDIR="$__O_OPT/emu"
	local __O_OBJS_LIST="$__O_TDIR/objs.txt" __O_LIBS_LIST="$__O_TDIR/libs.txt"
	local __O_OUT="$__O_DEST/lib/liberlang.a" __O_O __O_H
	local -a __O_LIBTOOL_INPUTS=()
	[ -d "$__O_OBJDIR" ] || __O_OBJDIR="$__O_OPT"

	fLog "$__A_CUR_NAME: packaging liberlang.a"
	rm -rf "$__O_DEST"; mkdir -p "$__O_DEST/lib" "$__O_DEST/include"

	# 1. emulator objects, without the ones defining main() (beam's erl_main.o,
	#    erl_child_setup, ...): the embedding app calls erl_start() instead.
	: > "$__O_OBJS_LIST"
	for __O_O in "$__O_OBJDIR"/*.o; do
		[ -f "$__O_O" ] || continue
		if fDefinesMain "$__O_O"; then
			fLog "$__A_CUR_NAME: skipping $(basename "$__O_O") (defines main)"
		else
			echo "$__O_O" >> "$__O_OBJS_LIST"
		fi
	done
	[ -s "$__O_OBJS_LIST" ] || fDie "$__A_CUR_NAME: no emulator objects found in $__O_OBJDIR"

	# 2. static archives only: emulator support libs and static NIFs/drivers.
	#    OpenSSL is NOT added: the application links libcrypto.a itself.
	{
		find "$__A_ERL_TOP/erts/emulator" -path "*/obj/$__O_T/opt/*" -name '*.a' \
			 -not -path "*/opt/jit/*" -not -path "*/opt/emu/*"
		find "$__O_OPT/emu" -maxdepth 1 -name '*.a' 2>/dev/null
		for __O_O in liberts_internal_r.a libethread.a; do
			if [ -f "$__A_ERL_TOP/erts/lib/internal/$__O_T/$__O_O" ]; then
				echo "$__A_ERL_TOP/erts/lib/internal/$__O_T/$__O_O"
			fi
		done
		find "$__A_ERL_TOP/lib" -path "*/priv/lib/$__O_T/*" -name '*.a'
	} | sort -u | grep -Ev '/lib(crypto|ssl)\.a$' > "$__O_LIBS_LIST" || true
	[ -s "$__O_LIBS_LIST" ] || fDie "$__A_CUR_NAME: no OTP static archives found"
	fLog "$(sed "s|^$__A_ERL_TOP/||; s|^$__O_TDIR/||; s/^/$__A_CUR_NAME: + /" "$__O_LIBS_LIST")"

	if [ "$__A_CUR_KIND" = apple ]; then
		# One path per line; read into an array so paths are never word-split.
		while IFS= read -r __O_O; do __O_LIBTOOL_INPUTS+=("$__O_O"); done < "$__O_OBJS_LIST"
		while IFS= read -r __O_O; do __O_LIBTOOL_INPUTS+=("$__O_O"); done < "$__O_LIBS_LIST"
		xcrun libtool -static -no_warning_for_no_symbols -o "$__O_OUT" \
			"${__O_LIBTOOL_INPUTS[@]}" 2> "$__O_TDIR/libtool.log" \
			|| { fPrint ERROR "$(cat "$__O_TDIR/libtool.log")" >&2; fDie "$__A_CUR_NAME: libtool failed"; }
	else
		{ echo "create $__O_OUT"
		  while read -r __O_O; do echo "addlib $__O_O"; done < "$__O_LIBS_LIST"
		  while read -r __O_O; do echo "addmod $__O_O"; done < "$__O_OBJS_LIST"
		  echo "save"; echo "end"; } | "$__A_CUR_AR" -M
		"$__A_CUR_RANLIB" "$__O_OUT"
	fi

	# C headers for NIFs and for starting the VM
	for __O_H in erl_nif.h erl_nif_api_funcs.h erl_drv_nif.h erl_driver.h; do
		cp "$__A_ERL_TOP/erts/emulator/beam/$__O_H" "$__O_DEST/include/"
	done
	cp "$__A_ERL_TOP/erts/include/$__O_T/erl_int_sizes_config.h" "$__O_DEST/include/" 2>/dev/null \
		|| fWarn "$__A_CUR_NAME: erl_int_sizes_config.h not found"
	cat > "$__O_DEST/include/erlang_start.h" <<'EOF'
#ifndef ERLANG_START_H
#define ERLANG_START_H
#ifdef __cplusplus
extern "C" {
#endif
/* Start the Erlang VM contained in liberlang.a the way OTP's own main() does
 * (erts/emulator/sys/unix/erl_main.c), normally on a dedicated thread:
 *     sys_init_signal_stack();   before the VM can spawn any thread
 *     erl_start(argc, argv);     does not return while the VM runs
 *
 * Before erl_start, set the environment the `erl` launcher normally sets:
 *     setenv("BINDIR",   "<root>/bin", 1);
 *     setenv("ROOTDIR",  "<root>", 1);
 *     setenv("EMU",      "beam", 1);
 *     setenv("PROGNAME", "erl", 1);
 * and pass e.g. argv = { "beam", "--", "-root", "<root>", "-bindir", "<root>/bin",
 *                        "-boot", "<root>/releases/<ver>/start", "-noshell", ... }
 * where <root> holds the OTP release files (lib/<app>/ebin, boot scripts).
 *
 * Apps cannot start helper programs (iOS forbids it), so use the VM's built-in
 * DNS resolver instead of OTP's external inet_gethost program: point
 * ERL_INETRC to a file containing   {lookup, [file, dns]}.
 *
 * The application must also link the prebuilt libcrypto.a (OpenSSL is not
 * part of liberlang.a). */
void sys_init_signal_stack(void);
void erl_start(int argc, char **argv);
#ifdef __cplusplus
}
#endif
#endif
EOF

	local __O_OTP_INFO
	local __O_SSL_INFO
	local __O_ENABLED_APPS
	local __O_TIME_LINE=""
	local __O_SSL_LIB_LINE=""

	if [ -n "$__A_OTP_SRC" ] && [ -d "$__A_OTP_SRC" ]; then
		__O_OTP_INFO="local tree $__A_ERL_TOP (unverified)"
	else
		__O_OTP_INFO="$__A_OTP_VERSION (sha256 $(fExpectedOtpSha256))"
	fi

	if [ "$__A_WITH_CRYPTO" = 1 ]; then
		__O_SSL_INFO="NOT included in liberlang.a; compiled against prebuilt static"
		__O_SSL_INFO+=" ${__A_CUR_OPENSSL_VERSION:-?} from $__A_CUR_OPENSSL_SRC"
		__O_SSL_INFO+=" (hardening of that build is NOT controlled by this script)"
		__O_ENABLED_APPS="$__A_OTP_REQUIRED_APPS (and all others)"
		__O_SSL_LIB_LINE="$__A_CUR_OPENSSL_SRC/lib*/libcrypto.a"
		__O_SSL_LIB_LINE+="  (prebuilt OpenSSL, same build OTP was compiled against)"
	else
		__O_SSL_INFO="not used"
		__O_ENABLED_APPS="all others (crypto, ssh, public_key, ssl disabled by --no-crypto)"
	fi

	if [ "$__A_CUR_NAME" = android-armeabi-v7a ]; then
		__O_TIME_LINE="time_t            : 32-bit (platform ABI, --disable-year2038):"
		__O_TIME_LINE+=" times after 2038-01-19 overflow"
	fi

	cat > "$__O_DEST/hardening.txt" <<EOF
target            : $__A_CUR_NAME ($__A_CUR_HOST, OTP TARGET=$__O_T)
OTP               : $__O_OTP_INFO
OpenSSL           : $__O_SSL_INFO
hardening level   : $__A_HARDENING_LEVEL
fuzzing           : $__A_FUZZING${__A_FUZZ_MODE:+ ($__A_FUZZ_MODE)}
_FORTIFY_SOURCE   : $__A_CUR_FORTIFY_LEVEL
CC                : $__A_CUR_CC
CFLAGS            : $__A_CUR_CFLAGS
CXXFLAGS          : $__A_CUR_CXXFLAGS
LDFLAGS (OTP)     : ${__A_CUR_LDFLAGS:-none}
JIT               : disabled (interpreter only, no writable+executable memory)
${__O_TIME_LINE:+${__O_TIME_LINE}
	}Disabled OTP apps : $__A_OTP_WITHOUT_APPS
Enabled OTP apps  : $__O_ENABLED_APPS

Libraries the application must link besides liberlang.a:
${__O_SSL_LIB_LINE:+  ${__O_SSL_LIB_LINE}
	}  $(fEmulatorLibs)  (system libraries chosen by OTP's configure)
EOF

	if [ "$__A_CUR_KIND" = android ]; then
		printf '%s %s\n' \
			"Recommended application link flags: -Wl,-z,relro -Wl,-z,now" \
			"-Wl,-z,noexecstack -Wl,-z,max-page-size=16384 -pie" >> "$__O_DEST/hardening.txt"
	fi
}


# --------------------------
# @fVerifyTarget
# @description Verify the installed output: a real static archive that defines erl_start, has no
#   main,
#   contains no OpenSSL and no JIT code, and the target's install folder holds only static
#   libraries, headers and hardening.txt (fVerifyStaticOnly); report hardening symbols.
#   @noargs
#
# @stdout Verification summary (fOk).
# @stderr Warnings and errors.
# @exitcode 0 If all checks pass.
# @exitcode 1 If any check fails (script terminates).

fVerifyTarget() {

	local __O_DEST="$__A_INSTALL_DIR/$__A_CUR_SUBDIR"
	local __O_LIB="$__O_DEST/lib/liberlang.a"
	local __O_SYMS="$__A_WORK_DIR/$__A_CUR_SUBDIR/liberlang.nm"
	local __O_BAD __O_CHK __O_SSP __O_TYPE
	fLog "$__A_CUR_NAME: verifying"
	[ -s "$__O_LIB" ] || fDie "$__A_CUR_NAME: $__O_LIB missing"
	__O_TYPE="$(file -b "$__O_LIB" 2>/dev/null || true)"
	case "$__O_TYPE" in
		*[Aa]r\ archive*) ;;
		*) fDie "$__A_CUR_NAME: $__O_LIB is not a static archive ($__O_TYPE)" ;;
	esac
	"$__A_CUR_NM" "$__O_LIB" > "$__O_SYMS" 2>/dev/null || true
	grep -Eq ' T _?erl_start$' "$__O_SYMS" || fDie "$__A_CUR_NAME: erl_start is not defined in liberlang.a"
	! grep -Eq ' T _?main$' "$__O_SYMS" || fDie "$__A_CUR_NAME: liberlang.a defines main()"
	# OpenSSL must not be merged in: it may only be referenced (U), never defined.
	if grep -Eq ' [TDRB] _?(OPENSSL_init_crypto|OpenSSL_version|EVP_DigestInit_ex|CRYPTO_malloc)$' "$__O_SYMS"; then
		fDie "$__A_CUR_NAME: liberlang.a contains OpenSSL code; it must be linked separately"
	fi
	# No JIT: no asmjit / BeamAsm code may be present. (etp_beamasm exists in
	# every build: it is a debugger constant that is 0 without JIT.)
	if grep -Eq ' [TDRB] .*(asmjit|beamasm_init|BeamModuleAssembler|BeamGlobalAssembler)' "$__O_SYMS"; then
		fDie "$__A_CUR_NAME: liberlang.a contains JIT code (expected interpreter-only build)"
	fi
	__O_BAD="$(find "$__O_DEST" \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' \
								   -o -name '*.framework' -o -name '*.xcframework' \) | awk 'NR <= 5')"
	[ -z "$__O_BAD" ] || fDie "$__A_CUR_NAME: shared libraries / frameworks found in output: $__O_BAD"

	__O_CHK="$(grep -Ec ' U _{0,3}[a-z0-9_]+_chk$' "$__O_SYMS" || true)"
	__O_SSP="$(grep -Ec ' U _{0,3}__stack_chk_(fail|guard)$' "$__O_SYMS" || true)"
	if [ "$__A_HARDENING_LEVEL" != off ]; then
		[ "$__O_SSP" -gt 0 ] || fWarn "$__A_CUR_NAME: no stack-protector references found"
		[ "$__O_CHK" -gt 0 ] || fWarn "$__A_CUR_NAME: no fortified (*_chk) calls found"
	fi
	local __O_SIZE
	__O_SIZE="$(du -h "$__O_LIB" | awk '{print $1}')"
	fOk "$__A_CUR_NAME: ${__O_SIZE} static archive, fortify=$__A_CUR_FORTIFY_LEVEL," \
		"${__O_CHK} fortified-call refs, ${__O_SSP} stack-protector refs"
	printf '\n%s %s %s\n' \
		"verification: static archive, erl_start defined, no main, no OpenSSL," \
		"no JIT, no shared libs/frameworks," \
		"${__O_CHK} *_chk refs, ${__O_SSP} stack_chk refs" >> "$__O_DEST/hardening.txt"
	fVerifyStaticOnly "$__O_DEST" "$__A_CUR_NAME" "hardening.txt"
}

# ==========================================================================
# Main
# ==========================================================================


# --------------------------
# @fUsage
# @description Print the help text (the header comment of this script).
#   @noargs
#
# @stdout Help text.
# @exitcode 0 Always.

fUsage() {

	awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"
}


# --------------------------
# @fHostCanBuild
# @description Check whether a target can be built on this host (used by "all").
#
# @arg $1 string Target name.
#
# @exitcode 0 If the target can be built here.
# @exitcode 1 If not (Apple target on a non-macOS host, or no Android NDK set).

fHostCanBuild() {

	local __IN_TARGET="$1"
	case "${__IN_TARGET}" in
		ios|ios-simulator|macos) [ "$(fHostOs)" = Darwin ] ;;
		android-*) [ -n "$__A_ANDROID_NDK_HOME" ] ;;
		*) return 1 ;;
	esac
}


# --------------------------
# @fSetOption
# @description Store the value of a command-line option that takes an argument.
#
# @arg $1 string Option name (e.g. --out).
# @arg $2 string Option value.
#
# @set __A_INSTALL_DIR __A_WORK_DIR __A_OPENSSL_ROOT __A_OPENSSL_DIR_IOS
#   __A_OPENSSL_DIR_IOS_SIMULATOR __A_OPENSSL_DIR_MACOS __A_OPENSSL_DIR_ANDROID_ARM64_V8A
#   __A_OPENSSL_DIR_ANDROID_ARMEABI_V7A __A_ANDROID_NDK_HOME __A_ANDROID_NDK_VERSION __A_ANDROID_API
#   __A_JOBS __A_HARDENING_LEVEL
# @stderr Error message if the value is empty.
# @exitcode 0 If the option was stored.
# @exitcode 1 If the value is empty or the option is unknown (script terminates).

fSetOption() {

	local __IN_OPTION="$1"
	local __IN_VALUE="$2"
	[ -n "${__IN_VALUE}" ] || fDie "option ${__IN_OPTION} needs a value"
	case "${__IN_OPTION}" in
		--out|--install-dir)               __A_INSTALL_DIR="${__IN_VALUE}" ;;
		--work)                            __A_WORK_DIR="${__IN_VALUE}" ;;
		--openssl-dir)                     __A_OPENSSL_ROOT="${__IN_VALUE}" ;;
		--openssl-dir-ios)                 __A_OPENSSL_DIR_IOS="${__IN_VALUE}" ;;
		--openssl-dir-ios-simulator)       __A_OPENSSL_DIR_IOS_SIMULATOR="${__IN_VALUE}" ;;
		--openssl-dir-macos)               __A_OPENSSL_DIR_MACOS="${__IN_VALUE}" ;;
		--openssl-dir-android-arm64-v8a)   __A_OPENSSL_DIR_ANDROID_ARM64_V8A="${__IN_VALUE}" ;;
		--openssl-dir-android-armeabi-v7a) __A_OPENSSL_DIR_ANDROID_ARMEABI_V7A="${__IN_VALUE}" ;;
		--ndk)                             __A_ANDROID_NDK_HOME="${__IN_VALUE}" ;;
		--ndk-version)                     __A_ANDROID_NDK_VERSION="${__IN_VALUE}" ;;
		--api|--android-api)               __A_ANDROID_API="${__IN_VALUE}" ;;
		--jobs|-j)                         __A_JOBS="${__IN_VALUE}" ;;
		--hardening)                       fSetHardening "${__IN_VALUE}" ;;
		--fuzzing)                         fSetFuzzing "${__IN_VALUE}" ;;
		--fuzz-mode)                       fSetFuzzMode "${__IN_VALUE}" ;;
		*) fDie "unknown option: ${__IN_OPTION} (see --help)" ;;
	esac
}


# --------------------------
# @fMain
# @description Parse arguments (no target means "all"), validate all toolchains and prebuilt OpenSSL
#   libraries, then build,
#   package and verify liberlang.a for every requested target.
#
# @arg $@ string Options and target names (see --help).
#
# @set __A_JOBS __A_CLEAN __A_PRINT_FLAGS_ONLY __A_WITH_CRYPTO __A_BUILD_TRIPLE __A_INSTALL_DIR
#   __A_OPENSSL_ROOT __A_OPENSSL_DIR_* __A_HARDENING_LEVEL
# @stdout Progress and the list of produced libraries.
# @stderr Warnings and errors.
# @exitcode 0 If every target was built and verified.
# @exitcode 1 On any error (script terminates).

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_TARGETS="" __O_TGT __O_ONE __O_TGT_LIST="" __O_ARG __O_I=0
	while [ "$__O_I" -lt "${#__IN_ARGS[@]}" ]; do
		__O_ARG="${__IN_ARGS[__O_I]}"
		case "$__O_ARG" in
			--out|--install-dir|--work|--openssl-dir|--openssl-dir-ios|--openssl-dir-ios-simulator|\
			--openssl-dir-macos|--openssl-dir-android-arm64-v8a|--openssl-dir-android-armeabi-v7a|\
			--ndk|--ndk-version|--api|--android-api|--jobs|-j|--hardening|--fuzzing|--fuzz-mode)
				[ $(( __O_I + 1 )) -lt "${#__IN_ARGS[@]}" ] || fDie "option $__O_ARG needs a value"
				__O_I=$(( __O_I + 1 ))
				fSetOption "$__O_ARG" "${__IN_ARGS[__O_I]}" ;;
			--*=*) fSetOption "${__O_ARG%%=*}" "${__O_ARG#*=}" ;;
			--clean) __A_CLEAN=1 ;;
			--print-flags) __A_PRINT_FLAGS_ONLY=1 ;;
			--no-crypto) __A_WITH_CRYPTO=0 ;;
			-h|--help) fUsage; exit 0 ;;
			all|android|ios|macos|android-arm64-v8a|android-armeabi-v7a)
				__O_TGT_LIST="$__O_TGT_LIST $__O_ARG" ;;
			ios-simulator|iossim)
				__O_TGT_LIST="$__O_TGT_LIST ios-simulator" ;;
			*) fDie "unknown argument: $__O_ARG (see --help)" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done
	fResolveFuzzing
	if [ -z "$__O_TGT_LIST" ]; then
		fLog "no target given: building all targets this host can build"
		__O_TGT_LIST="all"
	fi
	case "$__A_ANDROID_API" in ''|*[!0-9]*) fDie "--api needs a number, got '$__A_ANDROID_API'" ;; esac
	[ "$__A_ANDROID_API" -ge 21 ] || fDie "Android API level must be 21 or higher, got $__A_ANDROID_API"
	[ -n "$__A_JOBS" ] || __A_JOBS="$(fCpuCount)"
	case "$__A_JOBS" in ''|*[!0-9]*) fDie "--jobs needs a number, got '$__A_JOBS'" ;; esac

	# Targets are expanded after all options are read, so "all" sees --ndk.
	fResolveNdkHome
	for __O_TGT in $__O_TGT_LIST; do
		case "$__O_TGT" in
			all)
				for __O_ONE in $__A_ALL_TARGETS; do
					if fHostCanBuild "$__O_ONE"; then __O_TARGETS="$__O_TARGETS $__O_ONE"
					else fWarn "skipping $__O_ONE (not buildable on this host / no NDK)"; fi
				done ;;
			android) __O_TARGETS="$__O_TARGETS android-arm64-v8a android-armeabi-v7a" ;;
			*) __O_TARGETS="$__O_TARGETS $__O_TGT" ;;
		esac
	done
	[ -n "$__O_TARGETS" ] || fDie "none of the requested targets can be built on this host"

	# Paths given on the command line may be relative to the current directory.
	mkdir -p "$__A_WORK_DIR" "$__A_INSTALL_DIR"
	__A_WORK_DIR="$(fAbsPath "$__A_WORK_DIR")"
	__A_INSTALL_DIR="$(fAbsPath "$__A_INSTALL_DIR")"
	__A_OPENSSL_ROOT="$(fAbsPath "$__A_OPENSSL_ROOT")"
	__A_OPENSSL_DIR_IOS="$(fAbsPath "$__A_OPENSSL_DIR_IOS")"
	__A_OPENSSL_DIR_IOS_SIMULATOR="$(fAbsPath "$__A_OPENSSL_DIR_IOS_SIMULATOR")"
	__A_OPENSSL_DIR_MACOS="$(fAbsPath "$__A_OPENSSL_DIR_MACOS")"
	__A_OPENSSL_DIR_ANDROID_ARM64_V8A="$(fAbsPath "$__A_OPENSSL_DIR_ANDROID_ARM64_V8A")"
	__A_OPENSSL_DIR_ANDROID_ARMEABI_V7A="$(fAbsPath "$__A_OPENSSL_DIR_ANDROID_ARMEABI_V7A")"
	case "$__A_WORK_DIR$__A_INSTALL_DIR" in
		*" "*) fDie "work and install directories must not contain spaces (OTP build limitation)" ;;
	esac
	fLog "install dir: $__A_INSTALL_DIR"
	fLog "hardening: $__A_HARDENING_LEVEL"
	case "$__O_TARGETS" in
		*android*)
			if [ -n "$__A_ANDROID_NDK_HOME" ]; then
				fLog "Android NDK: $__A_ANDROID_NDK_HOME (from $__A_ANDROID_NDK_FROM)"
			fi ;;
	esac

	if [ "$__A_PRINT_FLAGS_ONLY" = 1 ]; then
		for __O_TGT in $__O_TARGETS; do fSetupToolchain "$__O_TGT"; fComputeHardening; fPrintFlags; done
		exit 0
	fi

	fNeedCmd tar; fNeedCmd make; fNeedCmd perl; fNeedCmd file
	# Fail fast: every toolchain and every prebuilt OpenSSL must be valid
	# before the long OTP build starts.
	for __O_TGT in $__O_TARGETS; do
		fSetupToolchain "$__O_TGT"
		if [ "$__A_CLEAN" = 1 ]; then
			# Removing the target work tree also removes its OTP config
			# fingerprint, so fBuildOtp wipes the OTP target build output
			# (fCleanOtpTarget) and recompiles from scratch.
			rm -rf "${__A_INSTALL_DIR:?}/$__A_CUR_SUBDIR" "${__A_WORK_DIR:?}/$__A_CUR_SUBDIR"
		fi
		mkdir -p "$__A_WORK_DIR/$__A_CUR_SUBDIR"
		if [ "$__A_WITH_CRYPTO" = 1 ]; then fPrepareOpenssl; fi
	done

	fFetchSources
	__A_BUILD_TRIPLE="$("$(fAutoconfScript config.guess)")" || exit 1
	fLog "build machine: $__A_BUILD_TRIPLE, jobs: $__A_JOBS"
	fBuildBootstrap

	for __O_TGT in $__O_TARGETS; do
		fLog "=== $__O_TGT ==="
		fSetupToolchain "$__O_TGT"
		fComputeHardening
		fPrintFlags
		if [ "$__A_WITH_CRYPTO" = 1 ]; then fPrepareOpenssl; fi
		fBuildOtp
		fPackageTarget
		fVerifyTarget
	done

	fOk "done. Static libraries:"
	for __O_TGT in $__O_TARGETS; do
		fSetupToolchain "$__O_TGT"
		fOk "$__A_INSTALL_DIR/$__A_CUR_SUBDIR/lib/liberlang.a"
	done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	fMain "$@"
fi
