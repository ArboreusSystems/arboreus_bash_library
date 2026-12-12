#!/usr/bin/env bash
# =============================================================================
#  build_libssh.sh
#
#  Builds libssh as a STATIC library (libssh.a) with the OpenSSL crypto
#  backend against a PREBUILT STATIC OpenSSL (libssl.a / libcrypto.a).
#  Shared libraries are never built, searched for or accepted.
#  Targets:
#     iOS            : arm64
#     iOS Simulator  : arm64
#     macOS          : arm64
#     Android        : arm64-v8a, armeabi-v7a
#
#  Usage:
#     ./build_libssh.sh --openssl-dir <dir> [--out <dir>] [targets...]
#
#  Targets (no target given, or "all" = every target this host can build;
#  on non-macOS hosts only the Android targets):
#     ios                   iOS device arm64       -> <out>/ios
#     ios-simulator         iOS Simulator arm64    -> <out>/ios-simulator  (alias: iossim)
#     macos                 macOS arm64            -> <out>/macos
#     android               android-arm64-v8a + android-armeabi-v7a
#     android-arm64-v8a     Android arm64-v8a      -> <out>/android/arm64-v8a
#     android-armeabi-v7a   Android armeabi-v7a    -> <out>/android/armeabi-v7a
#
#  Options (each value may be given as "--opt <value>" or "--opt=<value>"):
#     -o, --openssl-dir <dir>   root of the prebuilt static OpenSSL (required)
#     --out <dir>               output (install) root (default: ./install)
#                               (aliases: -i, --install-dir)
#     --work <dir>              work directory (default: ./_build)
#     --ndk <dir>               Android NDK; when not given, the newest NDK in
#                               $ANDROID_HOME/ndk/<version> is used
#     --api <N>                 Android API level (default 24)
#     --hardening <level>       off | on | max (default: max)
#                               on : -fstack-protector-strong, -Wformat
#                                    -Wformat-security, _FORTIFY_SOURCE=2
#                               max: on plus every further flag the compiler
#                                    accepts: -fstack-clash-protection,
#                                    -ftrivial-auto-var-init=zero,
#                                    -fno-strict-overflow,
#                                    -fno-delete-null-pointer-checks,
#                                    -Werror=format-security, bounds-check
#                                    traps, PAC/BTI on arm64,
#                                    _FORTIFY_SOURCE=3 (fallback 2)
#                               off: no hardening flags (-fPIC -fno-common)
#     --fuzzing on|off          fuzzing build (default: off). on = sanitizers +
#                               libFuzzer coverage (-fsanitize=fuzzer-no-link,...),
#                               hardening switched off
#     --fuzz-mode MODE          with --fuzzing on: asan (default) =
#                               address,undefined; msan = memory,undefined;
#                               tsan = thread (own build). Unsupported target/mode
#                               pairs stop the build (MSan: not on Android/Apple;
#                               TSan: macOS and iOS Simulator only)
#     -h, --help                show this help
#
#  Expected prebuilt OpenSSL layout (same as the install layout):
#     <openssl-dir>/ios/{include,lib}
#     <openssl-dir>/ios-simulator/{include,lib}
#     <openssl-dir>/macos/{include,lib}
#     <openssl-dir>/android/arm64-v8a/{include,lib}
#     <openssl-dir>/android/armeabi-v7a/{include,lib}
#  lib/ must contain the static archives libssl.a and libcrypto.a.
#
#  Install layout (only Android has per-arch subfolders):
#     <out>/ios/{include,lib/libssh.a}
#     <out>/ios-simulator/{include,lib/libssh.a}
#     <out>/macos/{include,lib/libssh.a}
#     <out>/android/arm64-v8a/{include,lib/libssh.a}
#     <out>/android/armeabi-v7a/{include,lib/libssh.a}
#
#  Only static libraries and headers are installed: CMake package and
#  pkg-config files are removed, and anything else in a target folder
#  (shared library, framework, ...) stops the build.
#
#  Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors.
#  CMake and compiler output goes to configure.log / build.log / install.log
#  in the work folder (the last lines are shown on failure).
#
#  Linking: the final application must link libssh.a, libssl.a and
#  libcrypto.a (in that order); on Android also -ldl. Recommended hardening
#  LDFLAGS for the final link are printed at the end of each target build.
#
#  Requirements:
#     all     : bash, curl, tar, cmake (+ ninja or make)
#     android : --ndk <dir>, or ANDROID_HOME pointing to the Android SDK with
#               an NDK installed
#     ios/mac : macOS host with Xcode + command line tools
#
#  Environment overrides (command line options take precedence):
#     __A_OPENSSL_DIR, __A_INSTALL_DIR, __A_LIBSSH_VERSION, __A_LIBSSH_SHA256,
#     __A_ANDROID_API, __A_IOS_MIN, __A_MACOS_MIN,
#     __A_BUILD_TYPE, __A_WORK_DIR, __A_JOBS,
#     __A_WITH_SERVER, __A_WITH_SFTP, __A_WITH_EXEC
#
#  Source integrity: the libssh tarball is ALWAYS verified against a pinned
#  SHA-256. A custom __A_LIBSSH_VERSION requires a matching __A_LIBSSH_SHA256.
#
#  Attack surface: libssh is built client-only by default (no SSH server,
#  no SFTP, no command execution from config/ProxyCommand, no pcap/debug).
#  Set __A_WITH_SERVER / __A_WITH_SFTP / __A_WITH_EXEC to ON only if needed.
#
#  Naming conventions used in this file:
#     __A_NAME    global variable (UPPERCASE)
#     __IN_NAME   function parameter (copied from $1, $2, ...)
#     __O_NAME    function-scope (local) variable
#     fCamelCase  function
# =============================================================================
set -Eeuo pipefail
umask 022


# ----------------------------------------------------------------------------
#  Configuration
# ----------------------------------------------------------------------------

# Pinned release: SHA-256 of https://www.libssh.org/files/0.12/libssh-0.12.2.tar.xz
__A_LIBSSH_PINNED_VERSION="0.12.2"
__A_LIBSSH_PINNED_SHA256="49560f677d96e3706a904ac2de1116e25f3680937d51e5c92198fcba4a1c1e9f"

: "${__A_LIBSSH_VERSION:=${__A_LIBSSH_PINNED_VERSION}}"
: "${__A_LIBSSH_SHA256:=}"
if [[ -z "${__A_LIBSSH_SHA256}" && "${__A_LIBSSH_VERSION}" == "${__A_LIBSSH_PINNED_VERSION}" ]]; then
	__A_LIBSSH_SHA256="${__A_LIBSSH_PINNED_SHA256}"
fi

# Optional libssh features (ON/OFF). Client-only build by default.
: "${__A_WITH_SERVER:=OFF}"         # SSH server (ssh_bind, server-side parsers)
: "${__A_WITH_SFTP:=OFF}"           # SFTP client (and SFTP server if __A_WITH_SERVER=ON)
: "${__A_WITH_EXEC:=OFF}"           # ProxyCommand / Match exec / ProxyJump via exec

: "${__A_ANDROID_API:=24}"
: "${__A_IOS_MIN:=13.0}"
: "${__A_MACOS_MIN:=11.0}"
: "${__A_BUILD_TYPE:=Release}"

__A_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${__A_WORK_DIR:=${__A_ROOT_DIR}/_build}"
: "${__A_INSTALL_DIR:=${__A_ROOT_DIR}/install}"
: "${__A_OPENSSL_DIR:=}"
: "${__A_JOBS:=}"

__A_DL_DIR="${__A_WORK_DIR}/downloads"
__A_SRC_DIR="${__A_WORK_DIR}/src"
__A_LIBSSH_SRC="${__A_SRC_DIR}/libssh-${__A_LIBSSH_VERSION}"
__A_LIBSSH_URL="https://www.libssh.org/files/${__A_LIBSSH_VERSION%.*}/libssh-${__A_LIBSSH_VERSION}.tar.xz"

__A_HOST_OS="$(uname -s)"
__A_ALL_TARGETS=(ios ios-simulator macos android-arm64-v8a android-armeabi-v7a)
__A_TARGETS=()
__A_GENERATOR=""
__A_NDK_DIR=""                   # --ndk; otherwise found under $ANDROID_HOME
__A_HARDENING_LEVEL="max"        # --hardening off|on|max
__A_FUZZING="off"                # --fuzzing on|off
__A_FUZZ_MODE=""                 # --fuzz-mode asan|msan|tsan (default asan with --fuzzing on)
__A_FUZZ_CFLAGS=""               # fuzzing flags of the current target (fFuzzFlags)
__A_NDK_TOOLCHAIN=""

# Per-target state (reset for every target).
__A_CC_PROBE=()                # compiler command used for flag probing
__A_CUR_CFLAGS=""              # hardening CFLAGS for the current target
__A_CUR_FORTIFY_LEVEL=""       # selected _FORTIFY_SOURCE level
__A_OSSL_ROOT=""               # prebuilt OpenSSL root for the current target
__A_OSSL_SSL_LIB=""            # <root>/lib/libssl.a
__A_OSSL_CRYPTO_LIB=""         # <root>/lib/libcrypto.a

# Compiler flags per --hardening level. Each entry is probed against the
# target compiler and dropped when unsupported (a multi-word entry is probed
# as one unit). _FORTIFY_SOURCE is handled separately by fDetectFortifyLevel
# (off: none, on: 2, max: 3 -> 2).
# -fPIC is kept on every level so the static archives can be linked into
# Android JNI .so files and position-independent executables.
__A_BASE_CFLAGS=(
	"-fPIC"
	"-fno-common"
)
__A_HARDEN_CFLAGS_ON=(
	"-fstack-protector-strong"
	"-Wformat"
	"-Wformat-security"
)
__A_HARDEN_CFLAGS=(
	"-fstack-protector-strong"
	"-fstack-clash-protection"
	"-fno-strict-overflow"
	"-fno-delete-null-pointer-checks"
	"-ftrivial-auto-var-init=zero"
	"-Wformat"
	"-Wformat-security"
	"-Werror=format-security"
	"-fsanitize=bounds -fsanitize-trap=bounds"
)
# Portability shims: "header|macro|replacement". When <header> does not
# define <macro> for the target, -D<macro>=<replacement> is added.
# S_IWRITE: legacy BSD/glibc alias of S_IWUSR, used by libssh misc.c but
# missing from Android bionic.
__A_COMPAT_MACROS=(
	"sys/stat.h|S_IWRITE|S_IWUSR"
)
# Extra flags for AArch64 targets with --hardening max (PAC/BTI).
__A_HARDEN_CFLAGS_ARM64=(
	"-mbranch-protection=standard"
)

# A static archive has no link step, so linker hardening applies to the
# final application. These are printed as recommendations per target.
# ELF (Android): 16 KB page alignment is required on Android 15+ for arm64.
__A_FINAL_LDFLAGS_ANDROID="-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,--build-id=sha1"
__A_FINAL_LDFLAGS_ANDROID_ARM64="-Wl,-z,max-page-size=16384"
# Mach-O: PIE, NX and ASLR are on by default with the Apple toolchain.
__A_FINAL_LDFLAGS_APPLE="-Wl,-dead_strip"


# ----------------------------------------------------------------------------
#  Helpers
# ----------------------------------------------------------------------------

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
# @fOnError
# @description ERR trap handler: report the failed command and its line, then terminate.
#   @noargs
#
# @stderr Failed command, line number and exit code.
# @exitcode * Exit code of the failed command (script terminates).

fOnError() {

	local __O_RC=$?
	fPrint ERROR "command failed (rc=${__O_RC}) at line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2
	exit "${__O_RC}"
}
trap fOnError ERR


# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening (default: max); see fHardeningCflags.
#
# @arg $1 string Level: off, on or max.
#
# @stderr Error message for an unknown level.
# @exitcode 0 Valid level.
# @exitcode 1 Unknown level (script terminates).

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
# @fUsage
# @description Print usage help extracted from the script header.
#   @noargs
#
# @stdout Usage text.
# @exitcode 0 Always.

fUsage() {

	sed -n '3,/^#  Environment overrides/{s/^# \{0,2\}//;p}' "${BASH_SOURCE[0]}"
}


# --------------------------
# @fAbsPath
# @description Convert a path to an absolute path (without resolving symlinks) and strip a trailing
#   slash.
#
# @arg $1 string Path, absolute or relative to the current directory.
#
# @stdout Absolute path.
# @exitcode 0 Always.

fAbsPath() {

	local __IN_PATH="$1"
	[[ "${__IN_PATH}" == /* ]] || __IN_PATH="${PWD}/${__IN_PATH}"
	printf '%s' "${__IN_PATH%/}"
}


# --------------------------
# @fDetectJobs
# @description Detect the number of parallel build jobs unless already set.
#   @noargs
#
# @set __A_JOBS
# @exitcode 0 Always.

fDetectJobs() {

	if [[ -z "${__A_JOBS}" ]]; then
		__A_JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
	fi
}


# --------------------------
# @fRequireTool
# @description Ensure that every listed command is available in PATH.
#
# @arg $@ string Command names.
#
# @stderr Error for the first missing command.
# @exitcode 0 If all commands are found.
# @exitcode 1 If a command is missing (script terminates).

fRequireTool() {

	local -a __IN_TOOLS=("$@")
	local __O_TOOL
	for __O_TOOL in ${__IN_TOOLS[@]+"${__IN_TOOLS[@]}"}; do
		command -v "${__O_TOOL}" >/dev/null 2>&1 || fDie "required tool not found: ${__O_TOOL}"
	done
}


# --------------------------
# @fDetectGenerator
# @description Select the CMake generator: Ninja if available, otherwise Unix Makefiles.
#   @noargs
#
# @set __A_GENERATOR
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 If a generator is found.
# @exitcode 1 If neither ninja nor make is available (script terminates).

fDetectGenerator() {

	if command -v ninja >/dev/null 2>&1; then
		__A_GENERATOR="Ninja"
	elif command -v make >/dev/null 2>&1; then
		__A_GENERATOR="Unix Makefiles"
	else
		fDie "neither ninja nor make found"
	fi
}


# --------------------------
# @fSha256
# @description Compute the SHA-256 checksum of a file (sha256sum or shasum).
#
# @arg $1 string File path.
#
# @stdout Lowercase hex digest.
# @exitcode 0 On success.
# @exitcode 1 If the file cannot be read.

fSha256() {

	local __IN_FILE="$1"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "${__IN_FILE}" | awk '{print $1}'
	else
		shasum -a 256 "${__IN_FILE}" | awk '{print $1}'
	fi
}


# --------------------------
# @fIsStaticArchive
# @description Check that a file is a static library archive (ar format, "!<arch>" magic).
#
# @arg $1 string File path.
#
# @exitcode 0 If the file is an ar archive.
# @exitcode 1 If the file is missing or not an ar archive (e.g. shared library or linker script).

fIsStaticArchive() {

	local __IN_FILE="$1" __O_MAGIC
	[[ -f "${__IN_FILE}" ]] || return 1
	__O_MAGIC="$(head -c 8 "${__IN_FILE}" 2>/dev/null || true)"
	[[ "${__O_MAGIC}" == '!<arch>' ]]
}


# --------------------------
# @fDownload
# @description Download a file over HTTPS (TLS 1.2+) if not cached and verify its SHA-256;
#   unverified files are never used.
#
# @arg $1 string Source URL.
# @arg $2 string Destination file path.
# @arg $3 string Expected SHA-256 (64 hex chars, mandatory).
#
# @stdout Progress messages.
# @stderr Error on missing checksum or mismatch.
# @exitcode 0 If the file is present and verified.
# @exitcode 1 On missing checksum, download failure or checksum mismatch (script terminates).

fDownload() {

	local __IN_URL="$1" __IN_DEST="$2" __IN_SHA="$3" __O_ACTUAL
	[[ "${__IN_SHA}" =~ ^[0-9a-f]{64}$ ]] \
		|| fDie "no valid SHA-256 pinned for $(basename "${__IN_DEST}") (refusing unverified source)"

	if [[ -f "${__IN_DEST}" ]]; then
		# Re-verify cached archives every run.
		__O_ACTUAL="$(fSha256 "${__IN_DEST}")"
		if [[ "${__O_ACTUAL}" != "${__IN_SHA}" ]]; then
			fWarn "cached $(basename "${__IN_DEST}") does not match pinned checksum, re-downloading"
			rm -f "${__IN_DEST}"
		fi
	fi

	if [[ ! -f "${__IN_DEST}" ]]; then
		fLog "Downloading ${__IN_URL}"
		rm -f "${__IN_DEST}.part"
		curl --fail --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
			 --silent --show-error -o "${__IN_DEST}.part" "${__IN_URL}"
		__O_ACTUAL="$(fSha256 "${__IN_DEST}.part")"
		if [[ "${__O_ACTUAL}" != "${__IN_SHA}" ]]; then
			rm -f "${__IN_DEST}.part"
			fDie "checksum mismatch for $(basename "${__IN_DEST}"): expected ${__IN_SHA}, got ${__O_ACTUAL}"
		fi
		mv "${__IN_DEST}.part" "${__IN_DEST}"
	fi
	fOk "Checksum OK: $(basename "${__IN_DEST}") (sha256=${__IN_SHA})"
}


# --------------------------
# @fPrepareSources
# @description Download the libssh release tarball and extract a fresh source tree.
#   @noargs
#
# @stdout Progress messages.
# @exitcode 0 On success.
# @exitcode 1 On download, checksum or extraction failure (script terminates).

fPrepareSources() {

	local __O_SSH_TAR="${__A_DL_DIR}/libssh-${__A_LIBSSH_VERSION}.tar.xz"
	mkdir -p "${__A_DL_DIR}" "${__A_SRC_DIR}"

	fDownload "${__A_LIBSSH_URL}" "${__O_SSH_TAR}" "${__A_LIBSSH_SHA256}"

	rm -rf "${__A_LIBSSH_SRC}"
	tar -xf "${__O_SSH_TAR}" -C "${__A_SRC_DIR}"
	[[ -d "${__A_LIBSSH_SRC}" ]] || fDie "unexpected archive layout: ${__O_SSH_TAR}"
}


# ----------------------------------------------------------------------------
#  Compiler hardening
# ----------------------------------------------------------------------------

# --------------------------
# @fFilterFlags
# @description Probe each flag with the target compiler (-Werror) and append the supported ones to
#   CFLAGS.
#
# @arg $@ string Compiler flags; a multi-word entry is probed as one unit.
#
# @set __A_CUR_CFLAGS
# @stderr Warning for every unsupported flag.
# @exitcode 0 Always.

fFilterFlags() {

	local -a __IN_FLAGS=("$@")
	local __O_PROBE_DIR="${__A_WORK_DIR}/probe"
	local __O_PROBE="${__O_PROBE_DIR}/probe.c"
	local __O_FLAG
	mkdir -p "${__O_PROBE_DIR}"
	printf '#include <string.h>\nint main(void){char b[8];memset(b,0,sizeof b);return b[0];}\n' > "${__O_PROBE}"

	for __O_FLAG in ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"}; do
		# shellcheck disable=SC2086  # intentional splitting for multi-word entries
		if "${__A_CC_PROBE[@]}" -O2 -Werror ${__O_FLAG} \
			   -c "${__O_PROBE}" -o "${__O_PROBE}.o" >/dev/null 2>&1; then
			__A_CUR_CFLAGS="${__A_CUR_CFLAGS:+${__A_CUR_CFLAGS} }${__O_FLAG}"
		else
			fWarn "compiler does not support '${__O_FLAG}', skipping"
		fi
	done
}


# --------------------------
# @fDetectFortifyLevel
# @description Choose the _FORTIFY_SOURCE level for the --hardening level and add it to CFLAGS:
#   off = none, on = 2, max = 3 (fallback 2).
#   @noargs
#
# @set __A_CUR_FORTIFY_LEVEL __A_CUR_CFLAGS
# @stdout Selected fortify level.
# @stderr Fallback warnings.
# @exitcode 0 If level 3 or 2 is effective, or --hardening off.
# @exitcode 1 If even level 2 is not effective (script terminates).

fDetectFortifyLevel() {

	local __O_PROBE_DIR="${__A_WORK_DIR}/probe"
	local __O_PROBE="${__O_PROBE_DIR}/fortify.c"
	local __O_LEVEL __O_LEVELS="3 2"
	__A_CUR_FORTIFY_LEVEL=""
	case "${__A_HARDENING_LEVEL}" in
		off) return 0 ;;
		on)  __O_LEVELS="2" ;;
	esac
	mkdir -p "${__O_PROBE_DIR}"
	# Level 3 needs __builtin_dynamic_object_size; libc headers that do not
	# support the requested level emit a warning, which -Werror turns into
	# a failure.
	cat > "${__O_PROBE}" <<'EOF'
#include <string.h>
#include <stdio.h>
#if __A_FORTIFY_LEVEL >= 3
#  if !defined(__has_builtin)
#    error "__has_builtin not available"
#  elif !__has_builtin(__builtin_dynamic_object_size)
#    error "__builtin_dynamic_object_size not available"
#  endif
#endif
int main(int argc, char **argv) {
    char b[16];
    (void)argc;
    strncpy(b, argv[0], sizeof(b) - 1);
    b[sizeof(b) - 1] = '\0';
    printf("%s", b);
    return (int)strlen(b);
}
EOF
	for __O_LEVEL in ${__O_LEVELS}; do
		if "${__A_CC_PROBE[@]}" -O2 -Werror "-D__A_FORTIFY_LEVEL=${__O_LEVEL}" \
			   -U_FORTIFY_SOURCE "-D_FORTIFY_SOURCE=${__O_LEVEL}" \
			   -c "${__O_PROBE}" -o "${__O_PROBE}.o" >/dev/null 2>&1; then
			__A_CUR_FORTIFY_LEVEL="${__O_LEVEL}"
			break
		fi
		fWarn "_FORTIFY_SOURCE=${__O_LEVEL} is not effective for this target"
	done

	[[ -n "${__A_CUR_FORTIFY_LEVEL}" ]] \
		|| fDie "_FORTIFY_SOURCE=2 is not effective for this target"

	__A_CUR_CFLAGS="${__A_CUR_CFLAGS:+${__A_CUR_CFLAGS} }-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=${__A_CUR_FORTIFY_LEVEL}"
	fLog "Selected _FORTIFY_SOURCE=${__A_CUR_FORTIFY_LEVEL}"
}


# --------------------------
# @fHardeningCflags
# @description Build the CFLAGS of the --hardening level for the compiler in __A_CC_PROBE:
#   off = __A_BASE_CFLAGS only; on = __A_HARDEN_CFLAGS_ON and _FORTIFY_SOURCE=2;
#   max = __A_HARDEN_CFLAGS (bounds-check traps included), branch protection on
#   AArch64 and _FORTIFY_SOURCE=3 (fallback 2).
#
# @arg $1 int 1 for AArch64 targets (adds branch protection with max), 0 otherwise.
#
# @set __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Hardening level and selected fortify level.
# @stderr Unsupported-flag warnings.
# @exitcode 0 On success.
# @exitcode 1 If no effective _FORTIFY_SOURCE level exists (script terminates).

fHardeningCflags() {

	local __IN_IS_ARM64="$1"
	__A_CUR_CFLAGS=""
	fFilterFlags "${__A_BASE_CFLAGS[@]}"
	case "${__A_HARDENING_LEVEL}" in
		off)
			fWarn "hardening off: no hardening flags" ;;
		on)
			fLog "hardening on"
			fFilterFlags "${__A_HARDEN_CFLAGS_ON[@]}" ;;
		max)
			fLog "hardening max"
			if [[ "${__IN_IS_ARM64}" == "1" ]]; then
				fFilterFlags "${__A_HARDEN_CFLAGS[@]}" "${__A_HARDEN_CFLAGS_ARM64[@]}"
			else
				fFilterFlags "${__A_HARDEN_CFLAGS[@]}"
			fi ;;
	esac
	fDetectFortifyLevel
}


# --------------------------
# @fAddCompatDefines
# @description Probe the target C library for each macro in __A_COMPAT_MACROS and define missing
#   ones as their portable equivalent.
#   @noargs
#
# @set __A_CUR_CFLAGS
# @stdout Notice for every compatibility define added.
# @exitcode 0 If every missing macro could be mapped.
# @exitcode 1 If a replacement macro is missing too (script terminates).

fAddCompatDefines() {

	local __O_PROBE_DIR="${__A_WORK_DIR}/probe"
	local __O_PROBE="${__O_PROBE_DIR}/compat.c"
	local __O_ENTRY __O_HEADER __O_MACRO __O_REPLACEMENT
	mkdir -p "${__O_PROBE_DIR}"

	for __O_ENTRY in "${__A_COMPAT_MACROS[@]}"; do
		IFS='|' read -r __O_HEADER __O_MACRO __O_REPLACEMENT <<< "${__O_ENTRY}"
		printf '#include <%s>\n#ifndef %s\n#error "%s missing"\n#endif\nint main(void){return 0;}\n' \
			"${__O_HEADER}" "${__O_MACRO}" "${__O_MACRO}" > "${__O_PROBE}"
		# shellcheck disable=SC2086  # CFLAGS is a flag list
		if "${__A_CC_PROBE[@]}" ${__A_CUR_CFLAGS} -Werror \
			   -c "${__O_PROBE}" -o "${__O_PROBE}.o" >/dev/null 2>&1; then
			continue
		fi
		printf '#include <%s>\n#ifndef %s\n#error "%s missing"\n#endif\nint main(void){return 0;}\n' \
			"${__O_HEADER}" "${__O_REPLACEMENT}" "${__O_REPLACEMENT}" > "${__O_PROBE}"
		# shellcheck disable=SC2086
		"${__A_CC_PROBE[@]}" ${__A_CUR_CFLAGS} -Werror \
			-c "${__O_PROBE}" -o "${__O_PROBE}.o" >/dev/null 2>&1 \
			|| fDie "neither ${__O_MACRO} nor ${__O_REPLACEMENT} is defined in <${__O_HEADER}> for this target"
		__A_CUR_CFLAGS="${__A_CUR_CFLAGS} -D${__O_MACRO}=${__O_REPLACEMENT}"
		fLog "Compat: <${__O_HEADER}> lacks ${__O_MACRO}, adding -D${__O_MACRO}=${__O_REPLACEMENT}"
	done
}


# ----------------------------------------------------------------------------
#  Prebuilt static OpenSSL
# ----------------------------------------------------------------------------

# --------------------------
# @fFindStaticLib
# @description Find the static archive lib<name>.a in a directory; shared libraries are never
#   accepted.
#
# @arg $1 string Library directory.
# @arg $2 string Library name without "lib" prefix and extension (e.g. ssl).
#
# @stdout Full path to lib<name>.a.
# @exitcode 0 If lib<name>.a exists and is a valid ar archive.
# @exitcode 1 If lib<name>.a is missing or not a static archive.

fFindStaticLib() {

	local __IN_DIR="$1" __IN_NAME="$2"
	local __O_LIB="${__IN_DIR}/lib${__IN_NAME}.a"
	fIsStaticArchive "${__O_LIB}" || return 1
	printf '%s' "${__O_LIB}"
}


# --------------------------
# @fResolveOpenSSL
# @description Locate and validate the prebuilt static OpenSSL for one target inside
#   __A_OPENSSL_DIR.
#
# @arg $1 string Target sub-path: ios, ios-simulator, macos, android/arm64-v8a or
#   android/armeabi-v7a.
#
# @set __A_OSSL_ROOT __A_OSSL_SSL_LIB __A_OSSL_CRYPTO_LIB
# @stdout Detected OpenSSL version.
# @exitcode 0 If headers and static archives are found.
# @exitcode 1 If the folder, ssl.h, libssl.a or libcrypto.a is missing or invalid (script
#   terminates).

fResolveOpenSSL() {

	local __IN_SUB="$1" __O_VER __O_HDR
	__A_OSSL_ROOT="${__A_OPENSSL_DIR}/${__IN_SUB}"
	__O_HDR="${__A_OSSL_ROOT}/include/openssl/opensslv.h"

	[[ -d "${__A_OSSL_ROOT}" ]] \
		|| fDie "prebuilt OpenSSL for '${__IN_SUB}' not found: ${__A_OSSL_ROOT}"
	[[ -f "${__A_OSSL_ROOT}/include/openssl/ssl.h" ]] \
		|| fDie "missing ${__A_OSSL_ROOT}/include/openssl/ssl.h"
	__A_OSSL_SSL_LIB="$(fFindStaticLib "${__A_OSSL_ROOT}/lib" ssl)" \
		|| fDie "static libssl.a not found or invalid in ${__A_OSSL_ROOT}/lib"
	__A_OSSL_CRYPTO_LIB="$(fFindStaticLib "${__A_OSSL_ROOT}/lib" crypto)" \
		|| fDie "static libcrypto.a not found or invalid in ${__A_OSSL_ROOT}/lib"

	__O_VER="$(grep -hE '^#[[:space:]]*define[[:space:]]+OPENSSL_VERSION_(TEXT|STR)[[:space:]]' \
				   "${__O_HDR}" 2>/dev/null | sed -E 's/.*"(.*)".*/\1/' | head -n 1 || true)"
	fLog "OpenSSL (${__IN_SUB}): ${__O_VER:-unknown version}, static"
}


# --------------------------
# @fValidateOpenSSL
# @description Check that a prebuilt static OpenSSL exists for every requested target before
#   building.
#
# @arg $@ string Targets: ios, ios-simulator, macos, android-arm64-v8a, android-armeabi-v7a.
#
# @stdout Detected OpenSSL versions.
# @exitcode 0 If every target has a valid prebuilt static OpenSSL.
# @exitcode 1 If the folder is unset/missing or a target is incomplete (script terminates).

fValidateOpenSSL() {

	local -a __IN_ARGS=("$@")
	local __O_TARGET
	[[ -n "${__A_OPENSSL_DIR}" ]] \
		|| fDie "prebuilt OpenSSL folder not set (use --openssl-dir <dir> or __A_OPENSSL_DIR)"
	[[ -d "${__A_OPENSSL_DIR}" ]] \
		|| fDie "OpenSSL folder does not exist: ${__A_OPENSSL_DIR}"
	for __O_TARGET in ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}; do
		case "${__O_TARGET}" in
			android-*) fResolveOpenSSL "android/${__O_TARGET#android-}" ;;
			*)         fResolveOpenSSL "${__O_TARGET}" ;;
		esac
	done
}


# ----------------------------------------------------------------------------
#  libssh builder
# ----------------------------------------------------------------------------

# --------------------------
# @fBuildLibssh
# @description Configure, build and install static libssh with CMake against the OpenSSL resolved by
#   fResolveOpenSSL.
#
# @arg $1 string Build directory (recreated).
# @arg $2 string Install prefix (recreated).
# @arg $3 string Hardening CFLAGS.
# @arg $@ string Extra platform-specific CMake arguments.
#
# @stdout Progress messages (CMake and compiler output go to configure.log, build.log and
#   install.log in the build directory; the last lines are shown on failure).
# @stderr Errors.
# @exitcode 0 On success.
# @exitcode 1 On configure, build or install failure, or if the install holds anything but
#   static libraries and headers (script terminates).

fBuildLibssh() {

	local __IN_BUILD="$1" __IN_PREFIX="$2" __IN_CFLAGS="$3"
	shift 3
	local -a __IN_ARGS=("$@")

	fLog "libssh ${__A_LIBSSH_VERSION} (static) -> ${__IN_PREFIX}"
	rm -rf "${__IN_BUILD}" "${__IN_PREFIX}"
	mkdir -p "${__IN_BUILD}"
	if ! cmake -S "${__A_LIBSSH_SRC}" -B "${__IN_BUILD}" -G "${__A_GENERATOR}" \
		-DCMAKE_BUILD_TYPE="${__A_BUILD_TYPE}" \
		-DCMAKE_INSTALL_PREFIX="${__IN_PREFIX}" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_INSTALL_INCLUDEDIR=include \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
		-DCMAKE_C_FLAGS="${__IN_CFLAGS}" \
		-DCMAKE_FIND_ROOT_PATH="${__A_OSSL_ROOT}" \
		-DCMAKE_PREFIX_PATH="${__A_OSSL_ROOT}" \
		-DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
		-DBUILD_SHARED_LIBS=OFF \
		-DBUILD_STATIC_LIB=OFF \
		-DOPENSSL_ROOT_DIR="${__A_OSSL_ROOT}" \
		-DOPENSSL_USE_STATIC_LIBS=TRUE \
		-DOPENSSL_INCLUDE_DIR="${__A_OSSL_ROOT}/include" \
		-DOPENSSL_CRYPTO_LIBRARY="${__A_OSSL_CRYPTO_LIB}" \
		-DOPENSSL_SSL_LIBRARY="${__A_OSSL_SSL_LIB}" \
		-DWITH_GCRYPT=OFF \
		-DWITH_MBEDTLS=OFF \
		-DWITH_GSSAPI=OFF \
		-DWITH_ZLIB=OFF \
		-DWITH_SERVER="${__A_WITH_SERVER}" \
		-DWITH_SFTP="${__A_WITH_SFTP}" \
		-DWITH_EXEC="${__A_WITH_EXEC}" \
		-DWITH_PCAP=OFF \
		-DWITH_DEBUG_CALLTRACE=OFF \
		-DWITH_DEBUG_CRYPTO=OFF \
		-DWITH_DEBUG_PACKET=OFF \
		-DWITH_INSECURE_NONE=OFF \
		-DWITH_BLOWFISH_CIPHER=OFF \
		-DWITH_PKCS11_URI=OFF \
		-DWITH_FIDO2=OFF \
		-DFUZZ_TESTING=OFF \
		-DWITH_EXAMPLES=OFF \
		-DWITH_BENCHMARKS=OFF \
		-DWITH_SYMBOL_VERSIONING=OFF \
		-DUNIT_TESTING=OFF \
		-DCLIENT_TESTING=OFF \
		-DSERVER_TESTING=OFF \
		${__IN_ARGS[@]+"${__IN_ARGS[@]}"} > "${__IN_BUILD}/configure.log" 2>&1; then
		fPrint ERROR "$(tail -n 40 "${__IN_BUILD}/configure.log")" >&2
		fDie "libssh configure failed. Full log: ${__IN_BUILD}/configure.log"
	fi
	fLog "building (log: ${__IN_BUILD}/build.log)"
	if ! cmake --build "${__IN_BUILD}" --parallel "${__A_JOBS}" > "${__IN_BUILD}/build.log" 2>&1; then
		fReportBuildFailure "${__IN_BUILD}"
	fi
	if ! cmake --install "${__IN_BUILD}" > "${__IN_BUILD}/install.log" 2>&1; then
		fPrint ERROR "$(tail -n 40 "${__IN_BUILD}/install.log")" >&2
		fDie "libssh install failed. Full log: ${__IN_BUILD}/install.log"
	fi
	# CMake package and pkg-config files are not part of the static-only output.
	rm -rf "${__IN_PREFIX:?}/lib/cmake" "${__IN_PREFIX:?}/lib/pkgconfig" "${__IN_PREFIX:?}/share" "${__IN_PREFIX:?}/bin"
	fVerifyStaticInstall "${__IN_PREFIX}"
	fVerifyStaticOnly "${__IN_PREFIX}" "${__IN_PREFIX#"${__A_INSTALL_DIR}"/}"
}


# --------------------------
# @fReportBuildFailure
# @description Re-run a failed build serially and verbosely so the real compiler error is not lost
#   in parallel output, print it and terminate.
#
# @arg $1 string Build directory of the failed build.
#
# @stdout Serial rebuild progress.
# @stderr First compiler errors with context, failing compiler command and log paths.
# @exitcode 1 Always (script terminates).

fReportBuildFailure() {

	local __IN_BUILD="$1"
	local __O_LOG="${__IN_BUILD}/build-serial.log" __O_TEXT

	fWarn "parallel build failed, re-running serially to isolate the error (log: ${__O_LOG})"
	if cmake --build "${__IN_BUILD}" --parallel 1 --verbose > "${__O_LOG}" 2>&1; then
		fDie "serial rebuild succeeded; the parallel failure may be a race. Full log: ${__IN_BUILD}/build.log"
	fi

	__O_TEXT="$(grep -nE -B4 -A6 '(error:|fatal error:|undefined reference|Undefined symbols|ld: )' "${__O_LOG}" \
		| head -n 80 || true)"
	[[ -n "${__O_TEXT}" ]] || __O_TEXT="$(tail -n 60 "${__O_LOG}")"
	fPrint ERROR "first compiler errors:" >&2
	fPrint ERROR "${__O_TEXT}" >&2
	__O_TEXT="$(grep -E '(clang|cc|gcc)[^ ]* .* -c ' "${__O_LOG}" | tail -n 1 || true)"
	[[ -z "${__O_TEXT}" ]] || fPrint ERROR "failing compiler command: ${__O_TEXT}" >&2

	fDie "libssh build failed. Full logs: ${__IN_BUILD}/build.log and ${__O_LOG}"
}


# --------------------------
# @fVerifyStaticInstall
# @description Ensure an install prefix contains a valid static libssh.a and no shared libraries.
#
# @arg $1 string Install prefix.
#
# @stdout Confirmation message.
# @stderr Error describing the offending files.
# @exitcode 0 If only static archives were installed.
# @exitcode 1 If libssh.a is missing/invalid or any .so/.dylib is present (script terminates).

fVerifyStaticInstall() {

	local __IN_PREFIX="$1" __O_SHARED_FOUND
	fIsStaticArchive "${__IN_PREFIX}/lib/libssh.a" \
		|| fDie "static libssh.a missing or invalid in ${__IN_PREFIX}/lib"
	__O_SHARED_FOUND="$(find "${__IN_PREFIX}" \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' \) -print)"
	[[ -z "${__O_SHARED_FOUND}" ]] \
		|| fDie "shared libraries found in ${__IN_PREFIX}: ${__O_SHARED_FOUND}"
	fOk "Verified static libssh.a: ${__IN_PREFIX}/lib/libssh.a"
}


# ----------------------------------------------------------------------------
#  Android
# ----------------------------------------------------------------------------

# --------------------------
# @fFindAndroidNdk
# @description Locate the Android NDK and its LLVM toolchain: the --ndk directory when given,
#   otherwise under the system variable ANDROID_HOME (newest ndk/*, or
#   ndk-bundle).
#   @noargs
#
# @set __A_NDK_DIR __A_NDK_TOOLCHAIN
# @stdout Selected NDK path.
# @exitcode 0 If a valid NDK is found.
# @exitcode 1 If ANDROID_HOME is unset/invalid or no usable NDK exists (script terminates).

fFindAndroidNdk() {

	local __O_HOST_TAG
	if [[ -n "${__A_NDK_DIR}" ]]; then
		[[ -d "${__A_NDK_DIR}" ]] || fDie "NDK directory (--ndk) does not exist: ${__A_NDK_DIR}"
	else
		[[ -n "${ANDROID_HOME:-}" ]] || fDie "no --ndk given and ANDROID_HOME is not set"
		[[ -d "${ANDROID_HOME}" ]]   || fDie "ANDROID_HOME does not exist: ${ANDROID_HOME}"

		if [[ -d "${ANDROID_HOME}/ndk" ]]; then
			__A_NDK_DIR="$(find "${ANDROID_HOME}/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
		elif [[ -d "${ANDROID_HOME}/ndk-bundle" ]]; then
			__A_NDK_DIR="${ANDROID_HOME}/ndk-bundle"
		fi
		[[ -n "${__A_NDK_DIR}" && -d "${__A_NDK_DIR}" ]] \
			|| fDie "Android NDK not found under ${ANDROID_HOME} (ndk/<version> or ndk-bundle)"
	fi
	[[ -f "${__A_NDK_DIR}/build/cmake/android.toolchain.cmake" ]] \
		|| fDie "invalid NDK (no android.toolchain.cmake): ${__A_NDK_DIR}"

	case "${__A_HOST_OS}" in
		Linux)  __O_HOST_TAG="linux-x86_64" ;;
		Darwin) __O_HOST_TAG="darwin-x86_64" ;;   # universal binaries on Apple Silicon too
		*)      fDie "unsupported host for Android NDK: ${__A_HOST_OS}" ;;
	esac
	__A_NDK_TOOLCHAIN="${__A_NDK_DIR}/toolchains/llvm/prebuilt/${__O_HOST_TAG}"
	[[ -x "${__A_NDK_TOOLCHAIN}/bin/clang" ]] || fDie "NDK clang not found in ${__A_NDK_TOOLCHAIN}"
	fLog "Using Android NDK: ${__A_NDK_DIR}"
}


# --------------------------
# @fBuildAndroidAbi
# @description Build static libssh for one Android ABI into <install-dir>/android/<abi>.
#
# @arg $1 string Android ABI: arm64-v8a or armeabi-v7a.
#
# @set __A_CC_PROBE __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Build progress and recommended final-link LDFLAGS.
# @stderr Hardening probe warnings.
# @exitcode 0 On success.
# @exitcode 1 On unsupported ABI or build failure (script terminates).

fBuildAndroidAbi() {

	local __IN_ABI="$1"
	local __O_PREFIX="${__A_INSTALL_DIR}/android/${__IN_ABI}"
	local __O_TRIPLE __O_IS_ARM64 __O_FINAL_LDFLAGS

	case "${__IN_ABI}" in
		arm64-v8a)
			__O_TRIPLE="aarch64-linux-android"
			__O_IS_ARM64=1
			__O_FINAL_LDFLAGS="${__A_FINAL_LDFLAGS_ANDROID} ${__A_FINAL_LDFLAGS_ANDROID_ARM64}"
			;;
		armeabi-v7a)
			__O_TRIPLE="armv7a-linux-androideabi"
			__O_IS_ARM64=0
			__O_FINAL_LDFLAGS="${__A_FINAL_LDFLAGS_ANDROID}"
			;;
		*) fDie "unsupported Android ABI: ${__IN_ABI}" ;;
	esac

	fLog "=== Android ${__IN_ABI} (API ${__A_ANDROID_API}) ==="
	fResolveOpenSSL "android/${__IN_ABI}"

	__A_CC_PROBE=("${__A_NDK_TOOLCHAIN}/bin/clang" "--target=${__O_TRIPLE}${__A_ANDROID_API}")
	fHardeningCflags "${__O_IS_ARM64}"
	fAddCompatDefines
	fFuzzFlags "android-${__IN_ABI}" "${__A_CC_PROBE[@]}"
	__A_CUR_CFLAGS="${__A_CUR_CFLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"
	fLog "CFLAGS : ${__A_CUR_CFLAGS}"

	fBuildLibssh "${__A_WORK_DIR}/libssh-android-${__IN_ABI}" "${__O_PREFIX}" \
		"${__A_CUR_CFLAGS}" \
		-DCMAKE_TOOLCHAIN_FILE="${__A_NDK_DIR}/build/cmake/android.toolchain.cmake" \
		-DANDROID_ABI="${__IN_ABI}" \
		-DANDROID_PLATFORM="android-${__A_ANDROID_API}"

	fLog "Final link (app): libssh.a libssl.a libcrypto.a -ldl ${__O_FINAL_LDFLAGS}"
}


# ----------------------------------------------------------------------------
#  iOS (arm64)
# ----------------------------------------------------------------------------

# --------------------------
# @fBuildIos
# @description Build static libssh for iOS arm64 into <install-dir>/ios.
#   @noargs
#
# @set __A_CC_PROBE __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Build progress and recommended final-link LDFLAGS.
# @stderr Hardening probe warnings.
# @exitcode 0 On success.
# @exitcode 1 On SDK lookup or build failure (script terminates).

fBuildIos() {

	local __O_PREFIX="${__A_INSTALL_DIR}/ios"
	local __O_SDK

	fLog "=== iOS arm64 (min ${__A_IOS_MIN}) ==="
	fResolveOpenSSL "ios"

	__O_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
	__A_CC_PROBE=(xcrun --sdk iphoneos clang -arch arm64 -isysroot "${__O_SDK}" "-mios-version-min=${__A_IOS_MIN}")
	fHardeningCflags 1
	fAddCompatDefines
	fFuzzFlags "ios" "${__A_CC_PROBE[@]}"
	__A_CUR_CFLAGS="${__A_CUR_CFLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"
	fLog "CFLAGS : ${__A_CUR_CFLAGS}"

	fBuildLibssh "${__A_WORK_DIR}/libssh-ios" "${__O_PREFIX}" \
		"${__A_CUR_CFLAGS}" \
		-DCMAKE_SYSTEM_NAME=iOS \
		-DCMAKE_OSX_SYSROOT=iphoneos \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_IOS_MIN}"

	fLog "Final link (app): libssh.a libssl.a libcrypto.a ${__A_FINAL_LDFLAGS_APPLE}"
}

# ----------------------------------------------------------------------------
#  iOS Simulator (arm64)
# ----------------------------------------------------------------------------

# --------------------------
# @fBuildIosSimulator
# @description Build static libssh for the iOS Simulator arm64 into <install-dir>/ios-simulator.
#   @noargs
#
# @set __A_CC_PROBE __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Build progress and recommended final-link LDFLAGS.
# @stderr Hardening probe warnings.
# @exitcode 0 On success.
# @exitcode 1 On SDK lookup or build failure (script terminates).

fBuildIosSimulator() {

	local __O_PREFIX="${__A_INSTALL_DIR}/ios-simulator"
	local __O_SDK

	fLog "=== iOS Simulator arm64 (min ${__A_IOS_MIN}) ==="
	fResolveOpenSSL "ios-simulator"

	__O_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
	__A_CC_PROBE=(xcrun --sdk iphonesimulator clang -arch arm64 -isysroot "${__O_SDK}" "-mios-simulator-version-min=${__A_IOS_MIN}")
	fHardeningCflags 1
	fAddCompatDefines
	fFuzzFlags "ios-simulator" "${__A_CC_PROBE[@]}"
	__A_CUR_CFLAGS="${__A_CUR_CFLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"
	fLog "CFLAGS : ${__A_CUR_CFLAGS}"

	fBuildLibssh "${__A_WORK_DIR}/libssh-ios-simulator" "${__O_PREFIX}" \
		"${__A_CUR_CFLAGS}" \
		-DCMAKE_SYSTEM_NAME=iOS \
		-DCMAKE_OSX_SYSROOT=iphonesimulator \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_IOS_MIN}"

	fLog "Final link (app): libssh.a libssl.a libcrypto.a ${__A_FINAL_LDFLAGS_APPLE}"
}


# ----------------------------------------------------------------------------
#  macOS (arm64)
# ----------------------------------------------------------------------------

# --------------------------
# @fBuildMacos
# @description Build static libssh for macOS arm64 into <install-dir>/macos.
#   @noargs
#
# @set __A_CC_PROBE __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Build progress and recommended final-link LDFLAGS.
# @stderr Hardening probe warnings.
# @exitcode 0 On success.
# @exitcode 1 On SDK lookup or build failure (script terminates).

fBuildMacos() {

	local __O_PREFIX="${__A_INSTALL_DIR}/macos"
	local __O_SDK

	fLog "=== macOS arm64 (min ${__A_MACOS_MIN}) ==="
	fResolveOpenSSL "macos"

	__O_SDK="$(xcrun --sdk macosx --show-sdk-path)"
	__A_CC_PROBE=(xcrun --sdk macosx clang -arch arm64 -isysroot "${__O_SDK}" "-mmacosx-version-min=${__A_MACOS_MIN}")
	fHardeningCflags 1
	fAddCompatDefines
	fFuzzFlags "macos" "${__A_CC_PROBE[@]}"
	__A_CUR_CFLAGS="${__A_CUR_CFLAGS}${__A_FUZZ_CFLAGS:+ ${__A_FUZZ_CFLAGS}}"
	fLog "CFLAGS : ${__A_CUR_CFLAGS}"

	fBuildLibssh "${__A_WORK_DIR}/libssh-macos" "${__O_PREFIX}" \
		"${__A_CUR_CFLAGS}" \
		-DCMAKE_OSX_SYSROOT=macosx \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="${__A_MACOS_MIN}"

	fLog "Final link (app): libssh.a libssl.a libcrypto.a ${__A_FINAL_LDFLAGS_APPLE}"
}


# ----------------------------------------------------------------------------
#  Main
# ----------------------------------------------------------------------------

# --------------------------
# @fParseArgs
# @description Parse command line options and targets ("android" and "all" are expanded to single
#   targets); normalise directories to absolute paths.
#
# @arg $@ string Command line: options and targets (see fUsage / the header of this script).
#
# @set __A_TARGETS __A_OPENSSL_DIR __A_INSTALL_DIR __A_WORK_DIR __A_NDK_DIR __A_ANDROID_API
#   __A_HARDENING_LEVEL
# @stdout Usage text for --help.
# @exitcode 0 On success or after --help (script exits).
# @exitcode 1 On unknown argument or missing option value (script terminates).

fParseArgs() {

	local -a __IN_ARGS=("$@")
	local __O_ARG __O_VALUE __O_I=0 __O_ALL=0
	local -a __O_UNIQUE=()

	__A_TARGETS=()
	while (( __O_I < ${#__IN_ARGS[@]} )); do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		case "${__O_ARG}" in
			--*=*)
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%%=*}"
				[[ -n "${__O_VALUE}" ]] || fDie "${__O_ARG} requires a value"
				;;
			-o|--openssl-dir|-i|--install-dir|--out|--work|--ndk|--api|--hardening|--fuzzing|--fuzz-mode)
				(( __O_I + 1 < ${#__IN_ARGS[@]} )) && [[ -n "${__IN_ARGS[__O_I + 1]}" ]] \
					|| fDie "${__O_ARG} requires a value"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "${__O_ARG}" in
			all)                    __O_ALL=1 ;;
			ios|macos|android-arm64-v8a|android-armeabi-v7a)
									__A_TARGETS+=("${__O_ARG}") ;;
			ios-simulator|iossim)   __A_TARGETS+=(ios-simulator) ;;
			android)                __A_TARGETS+=(android-arm64-v8a android-armeabi-v7a) ;;
			-o|--openssl-dir)       __A_OPENSSL_DIR="${__O_VALUE}" ;;
			-i|--install-dir|--out) __A_INSTALL_DIR="${__O_VALUE}" ;;
			--work)                 __A_WORK_DIR="${__O_VALUE}" ;;
			--ndk)                  __A_NDK_DIR="${__O_VALUE}" ;;
			--api)                  __A_ANDROID_API="${__O_VALUE}" ;;
			--hardening)            fSetHardening "${__O_VALUE}" ;;
			--fuzzing)              fSetFuzzing "${__O_VALUE}" ;;
			--fuzz-mode)            fSetFuzzMode "${__O_VALUE}" ;;
			-h|--help)              fUsage; exit 0 ;;
			*)                      fDie "unknown argument: ${__IN_ARGS[__O_I]} (see --help)" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done
	# "all" adds every target this host can build. Explicitly named targets stay
	# in the list, so e.g. "ios all" on Linux still fails the macOS host check.
	if (( __O_ALL )); then
		if [[ "${__A_HOST_OS}" == "Darwin" ]]; then
			__A_TARGETS+=("${__A_ALL_TARGETS[@]}")
		else
			fWarn "host is ${__A_HOST_OS}: \"all\" adds only the Android targets (iOS/macOS require macOS)"
			__A_TARGETS+=(android-arm64-v8a android-armeabi-v7a)
		fi
	fi
	# Drop duplicates (e.g. "android android-arm64-v8a") so no target is built twice.
	__O_UNIQUE=()
	for __O_ARG in ${__A_TARGETS[@]+"${__A_TARGETS[@]}"}; do
		case " ${__O_UNIQUE[*]:-} " in
			*" ${__O_ARG} "*) ;;
			*) __O_UNIQUE+=("${__O_ARG}") ;;
		esac
	done
	__A_TARGETS=(${__O_UNIQUE[@]+"${__O_UNIQUE[@]}"})

	[[ "${__A_ANDROID_API}" =~ ^[0-9]+$ ]] && (( __A_ANDROID_API >= 21 )) \
		|| fDie "Android API level must be a number >= 21 (got '${__A_ANDROID_API}')"
	[[ -n "${__A_INSTALL_DIR}" ]] || fDie "install directory must not be empty"
	__A_INSTALL_DIR="$(fAbsPath "${__A_INSTALL_DIR}")"
	__A_WORK_DIR="$(fAbsPath "${__A_WORK_DIR}")"
	__A_DL_DIR="${__A_WORK_DIR}/downloads"
	__A_SRC_DIR="${__A_WORK_DIR}/src"
	__A_LIBSSH_SRC="${__A_SRC_DIR}/libssh-${__A_LIBSSH_VERSION}"
	[[ -z "${__A_OPENSSL_DIR}" ]] || __A_OPENSSL_DIR="$(fAbsPath "${__A_OPENSSL_DIR}")"
	[[ -z "${__A_NDK_DIR}" ]] || __A_NDK_DIR="$(fAbsPath "${__A_NDK_DIR}")"
}


# --------------------------
# @fMain
# @description Entry point: parse arguments, validate host/tools/OpenSSL/NDK, fetch libssh and build
#   all requested targets.
#
# @arg $@ string Command line arguments (see fParseArgs).
#
# @stdout Build progress and list of produced static libraries.
# @stderr Warnings and errors.
# @exitcode 0 If all requested targets were built.
# @exitcode 1 On any validation or build failure (script terminates).

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_TARGET __O_TOGGLE

	fParseArgs ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
	fResolveFuzzing

	if [[ ${#__A_TARGETS[@]} -eq 0 ]]; then
		if [[ "${__A_HOST_OS}" == "Darwin" ]]; then
			__A_TARGETS=("${__A_ALL_TARGETS[@]}")
		else
			fWarn "host is ${__A_HOST_OS}: iOS/macOS builds require macOS, building Android only"
			__A_TARGETS=(android-arm64-v8a android-armeabi-v7a)
		fi
	fi

	for __O_TARGET in "${__A_TARGETS[@]}"; do
		if [[ "${__O_TARGET}" != android-* && "${__A_HOST_OS}" != "Darwin" ]]; then
			fDie "${__O_TARGET} build requires a macOS host with Xcode"
		fi
	done

	for __O_TOGGLE in __A_WITH_SERVER __A_WITH_SFTP __A_WITH_EXEC; do
		case "${!__O_TOGGLE}" in
			ON|OFF) ;;
			*) fDie "${__O_TOGGLE} must be ON or OFF (got '${!__O_TOGGLE}')" ;;
		esac
	done
	[[ "${__A_LIBSSH_SHA256}" =~ ^[0-9a-f]{64}$ ]] \
		|| fDie "__A_LIBSSH_SHA256 must be set to the SHA-256 of libssh-${__A_LIBSSH_VERSION}.tar.xz (only ${__A_LIBSSH_PINNED_VERSION} is pinned by default)"

	fRequireTool curl tar cmake awk sed grep head find
	[[ "${__A_HOST_OS}" == "Darwin" ]] && fRequireTool xcrun
	fDetectJobs
	fDetectGenerator

	fLog "libssh ${__A_LIBSSH_VERSION} (static only)"
	fLog "targets    : ${__A_TARGETS[*]}"
	fLog "openssl dir: ${__A_OPENSSL_DIR:-<not set>}"
	fLog "install dir: ${__A_INSTALL_DIR}"
	fLog "features   : server=${__A_WITH_SERVER} sftp=${__A_WITH_SFTP} exec=${__A_WITH_EXEC}"
	fLog "jobs: ${__A_JOBS}  generator: ${__A_GENERATOR}"
	fLog "hardening  : ${__A_HARDENING_LEVEL}"

	# Validate inputs and toolchains before downloading anything.
	fValidateOpenSSL "${__A_TARGETS[@]}"
	for __O_TARGET in "${__A_TARGETS[@]}"; do
		if [[ "${__O_TARGET}" == android-* ]]; then
			fFindAndroidNdk
			break
		fi
	done

	fPrepareSources

	for __O_TARGET in "${__A_TARGETS[@]}"; do
		case "${__O_TARGET}" in
			ios)           fBuildIos ;;
			ios-simulator) fBuildIosSimulator ;;
			macos)         fBuildMacos ;;
			android-*)     fBuildAndroidAbi "${__O_TARGET#android-}" ;;
		esac
	done

	fOk "Done. Static libraries in ${__A_INSTALL_DIR}:"
	fOk "$(find "${__A_INSTALL_DIR}" -name '*.a' | sed "s|^${__A_INSTALL_DIR}/||" | LC_ALL=C sort)"
}

fMain "$@"
