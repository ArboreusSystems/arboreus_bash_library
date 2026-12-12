#!/usr/bin/env bash
# =============================================================================
#  build_openssl.sh
#
#  Automatically downloads, verifies and builds the LATEST OpenSSL LTS release
#  (Long Term Support) as STATIC LIBRARIES ONLY (libcrypto.a, libssl.a) for:
#
#     iOS            arm64 (devices)
#     iOS Simulator  arm64
#     Android        arm64-v8a, armeabi-v7a
#     macOS          arm64
#
#  Output is ONLY plain static archives (.a) + public headers per platform.
#  NO frameworks of any kind are produced (no .framework, no .xcframework),
#  no shared libraries (.so / .dylib), no CMake / pkg-config files.
#  This is enforced by fVerifyStaticOnlyOutput (build fails otherwise).
#
#  Output layout (arch sub-folder ONLY for Android):
#     openssl-dist/ios/{lib,include}
#     openssl-dist/ios-simulator/{lib,include}
#     openssl-dist/macos/{lib,include}
#     openssl-dist/android/<abi>/{lib,include}
#
#  Started WITHOUT parameters (or without a target) the script builds ALL
#  platforms for the latest (highest) supported LTS release. The Android NDK
#  is --ndk PATH, or, when not given, the newest NDK in $ANDROID_HOME/ndk.
#
#  Targets (positional, any combination; same names as the other scripts):
#     ios  ios-simulator  macos  android  android-arm64-v8a  android-armeabi-v7a  all
#
#  Only LTS releases are allowed:
#    * The newest LTS series that has not reached End-Of-Life is selected from
#      the table __A_LTS_SERIES_TABLE (source of truth: OpenSSL release
#      strategy https://openssl-library.org/policies/releasestrat/).
#    * The newest patch release of that series is resolved automatically from
#      the official git repository tags.
#    * Tarball integrity is always verified (SHA-256), optionally GPG
#      (with --hardening max whenever gpg is installed): the OpenSSL signing
#      certificate is downloaded into a private keyring and pinned by its
#      primary-key fingerprint (__A_OPENSSL_SIGNING_KEYS).
#
#  Hardening (--hardening off | on | max, default max; see --help):
#    * Every hardening flag is probed with the real target compiler.
#    * _FORTIFY_SOURCE=3 is used when the toolchain + libc headers really
#      support it (verified by a code generation probe), otherwise level 2.
#    * Hardening flags are appended as positional arguments to OpenSSL
#      Configure (which APPENDS them to its own CFLAGS/CPPFLAGS, keeping
#      -O3 etc.). The script then VERIFIES that every flag took effect:
#        1) after Configure : each flag must be present in the Makefile
#        2) after make      : each flag must be present on the real compiler
#                             command line of libcrypto and libssl objects
#      Any missing flag aborts the build. Results go to BUILD_INFO.txt.
#
#  Naming conventions used in this script:
#    * __A_NAME    global variable (UPPERCASE)
#    * __IN_NAME   function parameter (copied from $1, $2, ...)
#    * __O_NAME    function-scope (local) variable
#    * fCamelCase  function
#
#  Requirements:
#    common  : bash (3.2+ OK), curl, git, perl, make, tar
#    Apple   : macOS host + Xcode command line tools (xcrun, clang)
#    Android : Android NDK r26+ (r27/r28 recommended), Linux or macOS host;
#              --ndk PATH or $ANDROID_HOME/ndk/<version>
#
#  Usage: ./build_openssl.sh --help
# =============================================================================

set -Eeuo pipefail


# -----------------------------------------------------------------------------
# Constants
# -----------------------------------------------------------------------------
__A_SCRIPT_NAME="${0##*/}"
__A_START_DIR="$(pwd)"

# OpenSSL LTS series -> End-Of-Life date (YYYY-MM-DD), NEWEST FIRST.
# When OpenSSL designates a new LTS series, add it at the top.
__A_LTS_SERIES_TABLE=(
	"3.5:2030-04-08"
	"3.0:2026-09-07"
)

__A_GIT_URL="https://github.com/openssl/openssl.git"
__A_RELEASE_URL_BASE="https://github.com/openssl/openssl/releases/download"

__A_SUPPORTED_PLATFORMS="ios ios-simulator android macos"
__A_SUPPORTED_ANDROID_ABIS="arm64-v8a armeabi-v7a"

readonly __A_SCRIPT_NAME __A_START_DIR __A_LTS_SERIES_TABLE __A_GIT_URL \
		 __A_RELEASE_URL_BASE __A_SUPPORTED_PLATFORMS __A_SUPPORTED_ANDROID_ABIS


# -----------------------------------------------------------------------------
# User configurable defaults (may be overridden by environment or CLI options)
# -----------------------------------------------------------------------------
__A_PLATFORMS="ios,ios-simulator,android,macos"   # narrowed only by command-line targets
__A_PLATFORMS_EXPLICIT=0
__A_ALL_MODE=0                                   # 1 = started without parameters
__A_ANDROID_ABIS="arm64-v8a,armeabi-v7a"
__A_ANDROID_API="${__A_ANDROID_API:-24}"
__A_ANDROID_NDK=""                               # --ndk; otherwise from $ANDROID_HOME
__A_IOS_MIN="${__A_IOS_MIN:-13.0}"
__A_MACOS_MIN="${__A_MACOS_MIN:-11.0}"
__A_WORK_DIR="${__A_WORK_DIR:-${__A_START_DIR}/openssl-work}"
__A_OUTPUT_DIR="${__A_OUTPUT_DIR:-${__A_START_DIR}/openssl-dist}"   # -o / --output-dir
__A_OUTPUT_MARKER=".openssl-dist"   # marks a directory as owned by this script
__A_JOBS="${__A_JOBS:-}"
__A_OPENSSL_VERSION="${__A_OPENSSL_VERSION:-}"   # optional pin, must belong to latest LTS
__A_FORTIFY_MAX="${__A_FORTIFY_MAX:-3}"          # highest _FORTIFY_SOURCE level to try (2|3)
__A_HARDENING_LEVEL="max"                        # --hardening off|on|max
__A_FUZZING="off"                # --fuzzing on|off
__A_FUZZ_MODE=""                 # --fuzz-mode asan|msan|tsan (default asan with --fuzzing on)
__A_FUZZ_CFLAGS=""               # fuzzing flags of the current target (fFuzzFlags)
__A_VERIFY_GPG="${__A_VERIFY_GPG:-0}"
# OpenPGP trust anchor for release signatures: primary-key fingerprints of the
# OpenSSL signing certificate (https://www.openssl-library.org/source/). The
# signatures are made by the certificate's current signing subkey, which rotates
# yearly; a signature is accepted when its subkey belongs to one of these keys.
#   B146... current OpenSSL signing certificate
#   BA54... retired "OpenSSL (old keys)" certificate (older releases)
__A_OPENSSL_SIGNING_KEYS="B146647E45A7B33947AB226B2A2C87D161692D40 BA5473A2B0587B07FB27CF2D216094DFD0CB81EF"
# Where the public certificate is downloaded from (first that works). The source
# needs no trust: only a key with a pinned fingerprint is accepted.
__A_OPENSSL_KEY_URLS="https://www.openssl-library.org/source/pubkeys.asc https://keys.openpgp.org/vks/v1/by-fingerprint/B146647E45A7B33947AB226B2A2C87D161692D40"
__A_CLEAN="${__A_CLEAN:-0}"


# -----------------------------------------------------------------------------
# Runtime state
# -----------------------------------------------------------------------------
__A_LTS_SERIES=""
__A_LTS_EOL=""
__A_SRC_DIR=""
__A_TARBALL_SHA256=""
__A_HOST_OS="$(uname -s)"
__A_NDK_BIN=""
__A_BUILT_TARGETS=()
__A_PLATFORM_LIST=()
__A_ABI_LIST=()

# Per-target state (set by the platform functions, consumed by fBuildOpenssl)
__A_CUR_LABEL=""
__A_CUR_CONF_TARGET=""
__A_CUR_PREFIX=""
__A_CUR_BUILD_NAME=""      # build sub-dir: arch sub-folder ONLY for android
__A_CUR_FORTIFY_LEVEL=""
__A_CUR_NM=()
__A_CUR_READELF=""
__A_CUR_CC=()
__A_CUR_ENV=()
__A_CUR_CONF_EXTRA=()
__A_CUR_CFLAGS=()


# -----------------------------------------------------------------------------
# OpenSSL configure options (static only + security oriented), all targets
# -----------------------------------------------------------------------------
__A_CONF_COMMON=(
	--release
	--libdir=lib
	--openssldir=/etc/ssl
	no-shared               # STATIC libraries only (no .so / .dylib)
	no-module               # providers (incl. legacy) linked into libcrypto.a
	no-ssl3                 # no SSLv3 protocol
	no-ssl3-method          # no SSLv3 method API
	no-weak-ssl-ciphers     # no RC4 / weak cipher suites
	no-comp                 # no TLS compression (CRIME)
	no-engine               # deprecated ENGINE API
	no-apps                 # do not build the openssl CLI
	no-tests
	no-docs
	-DOPENSSL_TLS_SECURITY_LEVEL=2
)


# -----------------------------------------------------------------------------
# Hardening / security compiler flags
#   REQUIRED : build aborts if the compiler does not accept them
#   OPTIONAL : dropped (with a warning) if unsupported
#   _FORTIFY_SOURCE is handled separately by fDetectFortifyLevel (3 -> 2).
#
# Note: linker hardening (-z relro, -z now, -z noexecstack, 16 KB pages, ...)
# does not apply to static archives; it must be set when the final app /
# shared library is linked. Recommendations are written to BUILD_INFO.txt.
# -----------------------------------------------------------------------------
# --hardening off: only __A_HARDEN_CFLAGS_BASE.
# --hardening on:  __A_HARDEN_CFLAGS_ON (required) and _FORTIFY_SOURCE=2.
# --hardening max: REQUIRED + OPTIONAL (+ ARM64), bounds-check traps and
#                  _FORTIFY_SOURCE up to __A_FORTIFY_MAX.
__A_HARDEN_CFLAGS_BASE=(
	-fPIC                           # PIC: archives can be linked into PIE / .so (ASLR)
)
__A_HARDEN_CFLAGS_ON=(
	-fPIC
	-fstack-protector-strong
	-Wformat
	-Wformat-security
)
__A_HARDEN_CFLAGS_REQUIRED=(
	-fPIC                           # PIC: archives can be linked into PIE / .so (ASLR)
	-fstack-protector-strong        # stack canaries
	-Wformat
	-Wformat-security
	-Werror=format-security         # format string vulnerabilities are errors
)
__A_HARDEN_CFLAGS_OPTIONAL=(
	-fstack-clash-protection        # stack clash protection
	-ftrivial-auto-var-init=zero    # zero-init automatic variables (info leaks)
	-fno-strict-overflow            # no UB-based overflow-check elimination
	-fno-delete-null-pointer-checks # keep NULL checks
	-fno-common
)
__A_HARDEN_CFLAGS_ARM64=(
	-mbranch-protection=standard    # ARMv8.3 PAC + ARMv8.5 BTI (NOP on older CPUs)
)

# Environment variables which must NOT leak from the caller into Configure/make
__A_ENV_SANITIZE=(
	-u CC -u CXX -u CPP -u CFLAGS -u CXXFLAGS -u CPPFLAGS -u LDFLAGS -u LDLIBS
	-u AR -u RANLIB -u CROSS_COMPILE -u CROSS_TOP -u CROSS_SDK -u OPENSSL_CONF
)


# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------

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
# @description ERR trap handler: reports the failing command and line, then exits.
#
# @arg $1 int Line number where the failure happened.
#
# @stderr Error description with the failing command.
# @exitcode * Exit code of the failed command (never returns).

fOnError() {

	local __O_RC=$? __IN_LINE="${1:-?}"
	fPrint ERROR "Unexpected failure (exit ${__O_RC}) at line ${__IN_LINE}: ${BASH_COMMAND}" >&2
	exit "${__O_RC}"
}
trap 'fOnError ${LINENO}' ERR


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
	__A_HARDENING_LEVEL="off"
	fLog "fuzzing on: --fuzz-mode ${__A_FUZZ_MODE} (-fsanitize=fuzzer-no-link,$(fFuzzSanitizers)), hardening switched off"
	if [[ "${__A_FUZZ_MODE}" == "msan" ]]; then
		fWarn "msan: every library linked into the fuzzer (libc++, OpenSSL, libFuzzer.a, ...) must be MSan-instrumented too"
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


# -----------------------------------------------------------------------------
# Help / argument parsing
# -----------------------------------------------------------------------------

# --------------------------
# @fUsage
# @description Print command line help.
#   @noargs
#
# @stdout Usage text.
# @exitcode 0 Always.

fUsage() {

	cat <<EOF
Usage: ${__A_SCRIPT_NAME} [options] [targets]

Builds the latest OpenSSL LTS release as STATIC libraries for
iOS (arm64), iOS Simulator (arm64), Android (arm64-v8a,
armeabi-v7a) and macOS (arm64).

Without any parameters (or without a target): ALL platforms, latest
(highest) supported LTS. Android NDK: --ndk PATH, otherwise the newest NDK
in \$ANDROID_HOME/ndk/*.

Targets (no target given, or "all" = every platform this host can build):
  ios                  iOS device arm64           -> <out>/ios
  ios-simulator        iOS Simulator arm64        -> <out>/ios-simulator   (alias: iossim)
  macos                macOS arm64                -> <out>/macos
  android              android-arm64-v8a + android-armeabi-v7a
  android-arm64-v8a    Android arm64-v8a          -> <out>/android/arm64-v8a
  android-armeabi-v7a  Android armeabi-v7a        -> <out>/android/armeabi-v7a

Options:
  --platforms LIST     Comma separated: ios,ios-simulator,android,macos (default: all)
  --android-abis LIST  Comma separated: arm64-v8a,armeabi-v7a (default: both)
  --api N              Android minimum API level             (default: ${__A_ANDROID_API})
                       (alias: --android-api)
  --ndk PATH           Android NDK root (default: newest in \$ANDROID_HOME/ndk)
  --ios-min VER        iOS deployment target                 (default: ${__A_IOS_MIN})
  --macos-min VER      macOS deployment target               (default: ${__A_MACOS_MIN})
  --version X.Y.Z      Pin a patch release (must belong to the latest LTS series)
  --fortify-max N      Highest _FORTIFY_SOURCE level to try: 2 or 3 (default: ${__A_FORTIFY_MAX})
  --hardening LEVEL    off | on | max                        (default: max)
                       on : -fPIC -fstack-protector-strong -Wformat
                            -Wformat-security, _FORTIFY_SOURCE=2
                       max: on plus -Werror=format-security,
                            -fstack-clash-protection, -ftrivial-auto-var-init=zero,
                            -fno-strict-overflow, -fno-delete-null-pointer-checks,
                            -fno-common, bounds-check traps, PAC/BTI on arm64,
                            _FORTIFY_SOURCE=3 (fallback 2), HTTPS-only redirects,
                            GPG signature check whenever gpg is installed
                       off: -fPIC only
  --fuzzing on|off     Fuzzing build                         (default: off)
                       on = sanitizers + libFuzzer coverage
                       (-fsanitize=fuzzer-no-link,...), hardening switched off
  --fuzz-mode MODE     With --fuzzing on: asan (default) = address,undefined;
                       msan = memory,undefined (C only, no-asm);
                       tsan = thread (own build). Unsupported target/mode
                       pairs stop the build (MSan: not on Android/Apple;
                       TSan: macOS and iOS Simulator only)
  -j, --jobs N         Parallel make jobs                    (default: CPU count)
  --work PATH          Temporary build directory             (default: ./openssl-work)
                       (aliases: -w, --work-dir)
  --out PATH           Output directory for static libs + headers
                       (default: ./openssl-dist). Must be empty, not existing,
                       or a previous output of this script.
                       (aliases: -o, --output-dir)
  --verify-gpg         Also verify the tarball GPG signature (needs gpg + gpgv; the
                       OpenSSL signing certificate is downloaded into
                       <work>/gnupg and pinned by fingerprint, ~/.gnupg is
                       not used)
  --clean              Remove work directory after a successful build
  -h, --help           Show this help

Options taking a value accept both "--opt VALUE" and "--opt=VALUE".

Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors;
Configure/make output goes to <work>/logs/<target>.log (the last lines are
shown on failure). Each target folder may hold only lib/*.a and headers.

Examples:
  ${__A_SCRIPT_NAME}                                   # all platforms -> ./openssl-dist
  ${__A_SCRIPT_NAME} --out ~/libs/openssl              # all platforms -> ~/libs/openssl
  ${__A_SCRIPT_NAME} --out=/opt/deps/openssl android    # both Android ABIs
  ${__A_SCRIPT_NAME} ios-simulator android-arm64-v8a --ndk ~/ndk/27.2.12479018
  __A_OUTPUT_DIR=/tmp/ossl ${__A_SCRIPT_NAME}           # via environment

Most options can also be given as an environment variable (__A_OUTPUT_DIR, __A_ANDROID_API,
__A_IOS_MIN, __A_FORTIFY_MAX, __A_JOBS, ...). Targets and the NDK come only from the
command line (NDK otherwise from \$ANDROID_HOME).
EOF
}


# --------------------------
# @fParseArgs
# @description Parse command line options and targets into __A_* configuration variables.
#   Supports "--opt VALUE", "--opt=VALUE" and short aliases (-o, -j, -w). Positional targets
#   (ios, ios-simulator, macos, android, android-<abi>, all) select platforms and Android ABIs.
#
# @arg $@ string Command line arguments.
#
# @set __A_PLATFORMS __A_PLATFORMS_EXPLICIT __A_ANDROID_ABIS __A_ANDROID_API __A_ANDROID_NDK
#   __A_IOS_MIN __A_MACOS_MIN __A_OPENSSL_VERSION __A_FORTIFY_MAX __A_JOBS __A_WORK_DIR
#   __A_OUTPUT_DIR __A_VERIFY_GPG __A_CLEAN __A_HARDENING_LEVEL __A_FUZZING __A_FUZZ_MODE
# @stdout Help text when -h/--help is given.
# @exitcode 0 On success (or after printing help).
# @exitcode 1 On unknown option or missing option value.

fParseArgs() {

	local -a __IN_ARGS=("$@")
	local __O_ARG __O_VALUE __O_I=0 __O_ALL=0
	local __O_TGT_PLATFORMS="" __O_TGT_ABIS=""

	while (( __O_I < ${#__IN_ARGS[@]} )); do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		case "${__O_ARG}" in
			--*=*)
				# "--opt=value" -> "--opt" "value"
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%%=*}"
				[[ -n "${__O_VALUE}" ]] || fDie "Option '${__O_ARG}' requires a non-empty value"
				;;
			--platforms|--android-abis|--api|--android-api|--ndk|--ios-min|--macos-min|\
			--version|--fortify-max|-j|--jobs|-w|--work|--work-dir|-o|--out|--output-dir|--hardening|\
			--fuzzing|--fuzz-mode)
				(( __O_I + 1 < ${#__IN_ARGS[@]} )) && [[ -n "${__IN_ARGS[__O_I + 1]}" ]] \
					|| fDie "Option '${__O_ARG}' requires a value"
				[[ "${__IN_ARGS[__O_I + 1]}" != --* ]] \
					|| fDie "Option '${__O_ARG}' requires a value, got option '${__IN_ARGS[__O_I + 1]}' (use ${__O_ARG}=VALUE for a value that starts with --)"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "${__O_ARG}" in
			--platforms)              __A_PLATFORMS="${__O_VALUE}"; __A_PLATFORMS_EXPLICIT=1 ;;
			--android-abis)           __A_ANDROID_ABIS="${__O_VALUE}" ;;
			--api|--android-api)      __A_ANDROID_API="${__O_VALUE}" ;;
			--ndk)                    __A_ANDROID_NDK="${__O_VALUE}" ;;
			--ios-min)                __A_IOS_MIN="${__O_VALUE}" ;;
			--macos-min)              __A_MACOS_MIN="${__O_VALUE}" ;;
			--version)                __A_OPENSSL_VERSION="${__O_VALUE}" ;;
			--fortify-max)            __A_FORTIFY_MAX="${__O_VALUE}" ;;
			--hardening)              case "${__O_VALUE}" in
										  off|on|max) __A_HARDENING_LEVEL="${__O_VALUE}" ;;
										  *) fDie "--hardening must be off, on or max (got '${__O_VALUE}')" ;;
									  esac ;;
			--fuzzing)                fSetFuzzing "${__O_VALUE}" ;;
			--fuzz-mode)              fSetFuzzMode "${__O_VALUE}" ;;
			-j|--jobs)                __A_JOBS="${__O_VALUE}" ;;
			-w|--work|--work-dir)     __A_WORK_DIR="${__O_VALUE}" ;;
			-o|--out|--output-dir)    __A_OUTPUT_DIR="${__O_VALUE}" ;;
			--verify-gpg)             __A_VERIFY_GPG=1 ;;
			--clean)                  __A_CLEAN=1 ;;
			-h|--help)                fUsage; exit 0 ;;
			all)                      __O_ALL=1 ;;
			ios|macos)                __O_TGT_PLATFORMS="${__O_TGT_PLATFORMS},${__O_ARG}" ;;
			ios-simulator|iossim)     __O_TGT_PLATFORMS="${__O_TGT_PLATFORMS},ios-simulator" ;;
			android)                  __O_TGT_PLATFORMS="${__O_TGT_PLATFORMS},android"
									  __O_TGT_ABIS="${__O_TGT_ABIS},arm64-v8a,armeabi-v7a" ;;
			android-arm64-v8a|android-armeabi-v7a)
									  __O_TGT_PLATFORMS="${__O_TGT_PLATFORMS},android"
									  __O_TGT_ABIS="${__O_TGT_ABIS},${__O_ARG#android-}" ;;
			*)                        fUsage >&2; fDie "Unknown option: ${__IN_ARGS[__O_I]}" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done

	if (( __O_ALL )); then
		# "all": every platform this host can build (Apple ones skipped off macOS)
		__A_PLATFORMS="ios,ios-simulator,android,macos"
		__A_PLATFORMS_EXPLICIT=0
	elif [[ -n "${__O_TGT_PLATFORMS}" ]]; then
		__A_PLATFORMS="${__O_TGT_PLATFORMS#,}"
		__A_PLATFORMS_EXPLICIT=1
		[[ -z "${__O_TGT_ABIS}" ]] || __A_ANDROID_ABIS="${__O_TGT_ABIS#,}"
	fi
}


# -----------------------------------------------------------------------------
# Generic helpers
# -----------------------------------------------------------------------------

# --------------------------
# @fToLower
# @description Convert a string to lower case (bash 3.2 compatible).
#
# @arg $1 string Input string.
#
# @stdout Lower-cased string.
# @exitcode 0 Always.

fToLower() {

	local __IN_TEXT="$1"
	printf '%s' "${__IN_TEXT}" | tr '[:upper:]' '[:lower:]'
}


# --------------------------
# @fListContains
# @description Check whether a space separated list contains an item.
#
# @arg $1 string Space separated list.
# @arg $2 string Item to look for.
#
# @exitcode 0 If the item is in the list.
# @exitcode 1 If the item is not in the list.

fListContains() {

	local __IN_LIST="$1"
	local __IN_ITEM="$2"
	case " ${__IN_LIST} " in *" ${__IN_ITEM} "*) return 0 ;; *) return 1 ;; esac
}


# --------------------------
# @fAbsPath
# @description Create a directory (if needed) and return its absolute physical path.
#
# @arg $1 string Directory path (relative or absolute).
#
# @stdout Absolute path of the directory.
# @exitcode 0 On success.
# @exitcode 1 If the directory cannot be created or entered.

fAbsPath() {

	local __IN_PATH="$1"
	mkdir -p "${__IN_PATH}"
	(cd "${__IN_PATH}" && pwd -P)
}


# --------------------------
# @fVersionToNumber
# @description Convert a "MAJOR.MINOR.PATCH" version into a comparable integer.
#
# @arg $1 string Version string, e.g. "3.5.4".
#
# @stdout Integer, e.g. 3005004.
# @exitcode 0 Always.

fVersionToNumber() {

	local __IN_VERSION="$1"
	local __O_MAJ __O_MIN __O_PAT
	IFS=. read -r __O_MAJ __O_MIN __O_PAT <<< "${__IN_VERSION}"
	echo $(( 10#${__O_MAJ:-0} * 1000000 + 10#${__O_MIN:-0} * 1000 + 10#${__O_PAT:-0} ))
}


# --------------------------
# @fSha256
# @description Compute the SHA-256 digest of a file (sha256sum or shasum).
#
# @arg $1 string Path to the file.
#
# @stdout Lower-case hex SHA-256 digest.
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
# @fSafeRemove
# @description Recursively remove a path, but only inside the work/output directories.
#
# @arg $1 string Path to remove.
#
# @stderr Error message if the path is outside the allowed directories.
# @exitcode 0 If the path was removed.
# @exitcode 1 If the path is empty, "/" or outside the allowed directories.

fSafeRemove() {

	local __IN_TARGET="$1"
	[[ -n "${__IN_TARGET}" && "${__IN_TARGET}" != "/" ]] || fDie "Refusing to remove '${__IN_TARGET}'"
	case "${__IN_TARGET}" in
		"${__A_WORK_DIR}"/*|"${__A_OUTPUT_DIR}"/*|"${__A_WORK_DIR}") rm -rf -- "${__IN_TARGET}" ;;
		*) fDie "Refusing to remove path outside work/output dir: ${__IN_TARGET}" ;;
	esac
}


# --------------------------
# @fFetch
# @description Download a URL over HTTPS only (TLS 1.2+), with retries.
#
# @arg $1 string Source URL.
# @arg $2 string Destination file path.
#
# @stderr curl error messages.
# @exitcode 0 If the download succeeded.
# @exitcode * curl exit code on failure.

fFetch() {

	local __IN_URL="$1"
	local __IN_DEST="$2"
	local -a __O_REDIR=()
	[[ "${__A_HARDENING_LEVEL}" != "max" ]] || __O_REDIR=(--proto-redir '=https')
	curl --fail --location --silent --show-error \
		 --proto '=https' ${__O_REDIR[@]+"${__O_REDIR[@]}"} --tlsv1.2 \
		 --retry 3 --retry-delay 3 --connect-timeout 30 \
		 --output "${__IN_DEST}" "${__IN_URL}"
}


# --------------------------
# @fRunLogged
# @description Run a command, appending its output to a log file; on failure show the log tail and
#   abort.
#
# @arg $1 string Log file path.
# @arg $@ string Command and its arguments.
#
# @stderr Last 40 lines of the log on failure.
# @exitcode 0 If the command succeeded.
# @exitcode 1 If the command failed (script terminates).

fRunLogged() {

	local __IN_LOG_FILE="$1"
	shift
	local -a __IN_ARGS=("$@")
	printf '\n$ %s\n' "${__IN_ARGS[*]:-}" >> "${__IN_LOG_FILE}"
	if ! ${__IN_ARGS[@]+"${__IN_ARGS[@]}"} >> "${__IN_LOG_FILE}" 2>&1; then
		fPrint ERROR "Command failed: ${__IN_ARGS[*]:-}" >&2
		fPrint ERROR "$(tail -n 40 "${__IN_LOG_FILE}" || true)" >&2
		fDie "Build failed. Full log: ${__IN_LOG_FILE}"
	fi
}


# -----------------------------------------------------------------------------
# Environment / prerequisites
# -----------------------------------------------------------------------------

# --------------------------
# @fExpandPath
# @description Expand a leading "~" (e.g. when the path was quoted in the shell) and make it
#   absolute
#   relative to the directory the script was started from. The path does not have to exist.
#
# @arg $1 string Path given by the user.
#
# @stdout Absolute path (not normalized for "..", not created).
# @exitcode 0 Always.

fExpandPath() {

	local __IN_PATH="$1"
	case "${__IN_PATH}" in
		"~")   __IN_PATH="${HOME}" ;;
		"~/"*) __IN_PATH="${HOME}/${__IN_PATH#\~/}" ;;
	esac
	[[ "${__IN_PATH}" == /* ]] || __IN_PATH="${__A_START_DIR}/${__IN_PATH}"
	# strip trailing slashes (but keep "/")
	while [[ "${__IN_PATH}" == */ && "${__IN_PATH}" != "/" ]]; do __IN_PATH="${__IN_PATH%/}"; done
	echo "${__IN_PATH}"
}


# --------------------------
# @fPrepareOutputDir
# @description Validate and create the output directory given by -o/--output-dir (or
#   __A_OUTPUT_DIR).
#   Protects user data: the directory must not exist, be empty, or carry this script's marker
#   file from a previous run. System/home/root directories and overlap with the work dir are
#   refused.
#   @noargs
#
# @set __A_OUTPUT_DIR (absolute, physical path)
# @stderr Selected output directory, or the reason it was refused.
# @exitcode 0 If the output directory is ready.
# @exitcode 1 If the directory is unsafe, not empty/foreign, or not writable (script terminates).

fPrepareOutputDir() {

	local __O_DIR __O_CONTENT
	[[ -n "${__A_OUTPUT_DIR}" ]] || fDie "Output directory must not be empty"
	__O_DIR="$(fExpandPath "${__A_OUTPUT_DIR}")"

	case "${__O_DIR}" in
		/|/bin|/sbin|/usr|/usr/*|/etc|/etc/*|/System|/System/*|/Library|/Applications|/var|/opt|/tmp|"${HOME}")
			fDie "Refusing to use '${__O_DIR}' as output directory - choose a dedicated sub-directory" ;;
	esac

	if [[ -e "${__O_DIR}" && ! -d "${__O_DIR}" ]]; then
		fDie "Output path exists and is not a directory: ${__O_DIR}"
	fi
	if [[ -d "${__O_DIR}" ]]; then
		__O_CONTENT="$(ls -A "${__O_DIR}" 2>/dev/null || true)"
		if [[ -n "${__O_CONTENT}" && ! -f "${__O_DIR}/${__A_OUTPUT_MARKER}" ]]; then
			fDie "Output directory '${__O_DIR}' is not empty and was not created by this script - use an empty or new directory"
		fi
	fi

	mkdir -p "${__O_DIR}" 2>/dev/null || fDie "Cannot create output directory: ${__O_DIR}"
	[[ -w "${__O_DIR}" ]] || fDie "Output directory is not writable: ${__O_DIR}"
	__A_OUTPUT_DIR="$(cd "${__O_DIR}" && pwd -P)"

	case "${__A_WORK_DIR}/" in
		"${__A_OUTPUT_DIR}/"*) fDie "Work directory must not be inside the output directory" ;;
	esac
	case "${__A_OUTPUT_DIR}/" in
		"${__A_WORK_DIR}/"*) fDie "Output directory must not be inside the work directory" ;;
	esac

	echo "Created by ${__A_SCRIPT_NAME}: OpenSSL static libraries output directory." \
		> "${__A_OUTPUT_DIR}/${__A_OUTPUT_MARKER}"
	fLog "Output directory: ${__A_OUTPUT_DIR}"
}


# --------------------------
# @fDetectJobs
# @description Determine the number of parallel make jobs (CPU count) unless given.
#   @noargs
#
# @set __A_JOBS
# @stderr Log lines and errors (fLog* / fDie).
# @exitcode 0 On success.
# @exitcode 1 If a user supplied value is not a number.

fDetectJobs() {

	if [[ -n "${__A_JOBS}" ]]; then
		[[ "${__A_JOBS}" =~ ^[0-9]+$ ]] || fDie "--jobs must be a number"
		return 0
	fi
	if command -v nproc >/dev/null 2>&1; then
		__A_JOBS="$(nproc)"
	elif command -v sysctl >/dev/null 2>&1 && sysctl -n hw.ncpu >/dev/null 2>&1; then
		__A_JOBS="$(sysctl -n hw.ncpu)"
	else
		__A_JOBS=4
	fi
}


# --------------------------
# @fCheckPrerequisites
# @description Verify required host tools and validate numeric options.
#   @noargs
#
# @stderr Error message for the first missing tool / invalid option.
# @exitcode 0 If all prerequisites are satisfied.
# @exitcode 1 If a tool is missing or an option is invalid.

fCheckPrerequisites() {

	local __O_CMD
	for __O_CMD in curl git perl make tar awk sed grep; do
		command -v "${__O_CMD}" >/dev/null 2>&1 || fDie "Required tool not found: ${__O_CMD}"
	done
	if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
		fDie "Required tool not found: sha256sum or shasum"
	fi
	if [[ "${__A_VERIFY_GPG}" == "1" ]]; then
		command -v gpg >/dev/null 2>&1 || fDie "--verify-gpg requested but gpg is not installed"
		command -v gpgv >/dev/null 2>&1 || fDie "--verify-gpg requested but gpgv is not installed"
	fi
	[[ "${__A_ANDROID_API}" =~ ^[0-9]+$ ]] || fDie "Invalid Android API level: ${__A_ANDROID_API}"
	[[ "${__A_FORTIFY_MAX}" == "2" || "${__A_FORTIFY_MAX}" == "3" ]] \
		|| fDie "--fortify-max must be 2 or 3"
}


# --------------------------
# @fResolvePlatforms
# @description Validate and normalize requested platforms and Android ABIs for this host.
#   @noargs
#
# @set __A_PLATFORM_LIST __A_ABI_LIST
# @stderr Warnings for platforms skipped on a non-macOS host.
# @exitcode 0 If at least one platform can be built.
# @exitcode 1 On unsupported platform/ABI or if nothing can be built.

fResolvePlatforms() {

	local __O_RAW_LIST=() __O_ITEM __O_LOWER
	IFS=',' read -r -a __O_RAW_LIST <<< "${__A_PLATFORMS}"
	__A_PLATFORM_LIST=()
	for __O_ITEM in ${__O_RAW_LIST[@]+"${__O_RAW_LIST[@]}"}; do
		__O_LOWER="$(fToLower "${__O_ITEM// /}")"
		[[ -n "${__O_LOWER}" ]] || continue
		fListContains "${__A_SUPPORTED_PLATFORMS}" "${__O_LOWER}" \
			|| fDie "Unsupported platform '${__O_ITEM}' (supported: ${__A_SUPPORTED_PLATFORMS})"
		fListContains "${__A_PLATFORM_LIST[*]:-}" "${__O_LOWER}" && continue    # skip duplicates
		if [[ "${__O_LOWER}" != "android" && "${__A_HOST_OS}" != "Darwin" ]]; then
			if [[ "${__A_PLATFORMS_EXPLICIT}" == "1" ]]; then
				fDie "Platform '${__O_LOWER}' can only be built on a macOS host with Xcode"
			fi
			fWarn "Skipping '${__O_LOWER}': requires a macOS host with Xcode"
			continue
		fi
		__A_PLATFORM_LIST+=("${__O_LOWER}")
	done
	[[ ${#__A_PLATFORM_LIST[@]} -gt 0 ]] || fDie "Nothing to build on this host"

	__O_RAW_LIST=()
	IFS=',' read -r -a __O_RAW_LIST <<< "${__A_ANDROID_ABIS}"
	__A_ABI_LIST=()
	for __O_ITEM in ${__O_RAW_LIST[@]+"${__O_RAW_LIST[@]}"}; do
		__O_ITEM="${__O_ITEM// /}"
		[[ -n "${__O_ITEM}" ]] || continue
		fListContains "${__A_SUPPORTED_ANDROID_ABIS}" "${__O_ITEM}" \
			|| fDie "Unsupported Android ABI '${__O_ITEM}' (supported: ${__A_SUPPORTED_ANDROID_ABIS})"
		fListContains "${__A_ABI_LIST[*]:-}" "${__O_ITEM}" && continue    # skip duplicates
		__A_ABI_LIST+=("${__O_ITEM}")
	done
}


# --------------------------
# @fFindNewestNdkIn
# @description Find the newest NDK (highest version directory name) inside an SDK "ndk" directory.
#
# @arg $1 string Directory containing side-by-side NDKs (e.g. $ANDROID_HOME/ndk).
#
# @stdout Path of the newest valid NDK, or nothing if none was found.
# @exitcode 0 Always.

fFindNewestNdkIn() {

	local __IN_DIR="$1" __O_CAND __O_NAME __O_NUM __O_BEST="" __O_BEST_NUM=-1
	[[ -d "${__IN_DIR}" ]] || return 0
	for __O_CAND in "${__IN_DIR}"/*; do
		[[ -f "${__O_CAND}/source.properties" ]] || continue
		__O_NAME="${__O_CAND##*/}"
		[[ "${__O_NAME}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
		# NDK build numbers are large: compare major.minor first, then build
		__O_NUM="$(( $(fVersionToNumber "${__O_NAME%.*}.0") * 100000000 + 10#${__O_NAME##*.} ))"
		if [[ "${__O_NUM}" -gt "${__O_BEST_NUM}" ]]; then
			__O_BEST="${__O_CAND}"
			__O_BEST_NUM="${__O_NUM}"
		fi
	done
	[[ -n "${__O_BEST}" ]] && echo "${__O_BEST}"
	return 0
}


# --------------------------
# @fAutoDetectNdk
# @description Locate an Android NDK when none was given with --ndk: the newest side-by-side NDK
#   in $ANDROID_HOME/ndk (or the legacy $ANDROID_HOME/ndk-bundle).
#   @noargs
#
# @set __A_ANDROID_NDK
# @stderr Detected NDK path.
# @exitcode 0 If an NDK was found (or was already set).
# @exitcode 1 If no NDK could be found (script terminates).

fAutoDetectNdk() {

	local __O_SDK="${ANDROID_HOME:-}" __O_FOUND=""
	[[ -n "${__A_ANDROID_NDK}" ]] && return 0
	[[ -n "${__O_SDK}" ]] || fDie "Android NDK not found: no --ndk given and ANDROID_HOME is not set"
	__O_FOUND="$(fFindNewestNdkIn "${__O_SDK}/ndk")"
	if [[ -z "${__O_FOUND}" && -f "${__O_SDK}/ndk-bundle/source.properties" ]]; then
		__O_FOUND="${__O_SDK}/ndk-bundle"
	fi
	[[ -n "${__O_FOUND}" ]] || fDie "Android NDK not found in ${__O_SDK}/ndk: install it (SDK Manager -> NDK) or use --ndk"
	__A_ANDROID_NDK="${__O_FOUND}"
	fLog "Auto-detected Android NDK: ${__A_ANDROID_NDK}"
}


# --------------------------
# @fPreflightToolchains
# @description Check every required toolchain BEFORE downloading/building, so missing tools fail
#   fast.
#   @noargs
#
# @stderr Error for the first missing toolchain.
# @exitcode 0 If all toolchains for the selected platforms are available.
# @exitcode 1 If a toolchain/SDK is missing (script terminates).

fPreflightToolchains() {

	local __O_PLATFORM
	for __O_PLATFORM in "${__A_PLATFORM_LIST[@]}"; do
		case "${__O_PLATFORM}" in
			ios)           fCheckApple iphoneos ;;
			ios-simulator) fCheckApple iphonesimulator ;;
			macos)         fCheckApple macosx ;;
			android)       [[ ${#__A_ABI_LIST[@]} -gt 0 ]] || fDie "No Android ABIs selected"
						   fCheckAndroidNdk ;;
		esac
	done
	fOk "Toolchains OK for: ${__A_PLATFORM_LIST[*]}"
}


# --------------------------
# @fCheckApple
# @description Verify the host can build for an Apple SDK (macOS host, xcrun, SDK installed).
#
# @arg $1 string Apple SDK name ("iphoneos" or "macosx").
#
# @stderr Error message if the toolchain or SDK is missing.
# @exitcode 0 If the SDK is available.
# @exitcode 1 If the host/toolchain/SDK is not usable.

fCheckApple() {

	local __IN_SDK="$1"
	[[ "${__A_HOST_OS}" == "Darwin" ]] || fDie "Apple targets require a macOS host"
	command -v xcrun >/dev/null 2>&1 || fDie "xcrun not found: install Xcode / command line tools"
	xcrun --sdk "${__IN_SDK}" --show-sdk-path >/dev/null 2>&1 \
		|| fDie "Apple SDK '${__IN_SDK}' not found (install Xcode, run 'xcode-select -s')"
}


# --------------------------
# @fCheckAndroidNdk
# @description Validate the Android NDK location (auto-detected if not set), host toolchain and
#   version.
#   @noargs
#
# @set __A_ANDROID_NDK __A_NDK_BIN
# @stderr NDK information and warnings for old NDK versions.
# @exitcode 0 If the NDK is usable.
# @exitcode 1 If the NDK is missing or invalid.

fCheckAndroidNdk() {

	local __O_HOST_TAG __O_NDK_REV __O_NDK_MAJOR
	fAutoDetectNdk
	[[ -f "${__A_ANDROID_NDK}/source.properties" ]] || fDie "Not a valid NDK: ${__A_ANDROID_NDK}"
	__A_ANDROID_NDK="$(cd "${__A_ANDROID_NDK}" && pwd -P)"

	case "${__A_HOST_OS}" in
		Linux)  __O_HOST_TAG="linux-x86_64" ;;
		Darwin) __O_HOST_TAG="darwin-x86_64" ;;   # universal binaries on Apple Silicon
		*)      fDie "Unsupported host for Android NDK: ${__A_HOST_OS}" ;;
	esac
	__A_NDK_BIN="${__A_ANDROID_NDK}/toolchains/llvm/prebuilt/${__O_HOST_TAG}/bin"
	[[ -x "${__A_NDK_BIN}/clang" ]] || fDie "NDK clang not found in ${__A_NDK_BIN}"

	__O_NDK_REV="$(sed -n 's/^Pkg\.Revision *= *//p' "${__A_ANDROID_NDK}/source.properties" | tr -d '\r')"
	__O_NDK_MAJOR="${__O_NDK_REV%%.*}"
	fLog "Android NDK ${__O_NDK_REV} (${__A_ANDROID_NDK})"
	if [[ "${__O_NDK_MAJOR}" =~ ^[0-9]+$ ]] && [[ "${__O_NDK_MAJOR}" -lt 26 ]]; then
		fWarn "NDK r${__O_NDK_MAJOR} is old; r27+ is recommended (newer hardening support)"
	fi
}


# -----------------------------------------------------------------------------
# OpenSSL LTS resolution
# -----------------------------------------------------------------------------

# --------------------------
# @fResolveLtsSeries
# @description Select the newest OpenSSL LTS series from __A_LTS_SERIES_TABLE that is not
#   End-Of-Life.
#   @noargs
#
# @set __A_LTS_SERIES __A_LTS_EOL
# @stderr Selected LTS series.
# @exitcode 0 If a supported LTS series was found.
# @exitcode 1 If every series in the table is EOL.

fResolveLtsSeries() {

	local __O_TODAY __O_ENTRY __O_SERIES __O_EOL
	__O_TODAY="$(date -u '+%Y-%m-%d')"
	for __O_ENTRY in "${__A_LTS_SERIES_TABLE[@]}"; do
		__O_SERIES="${__O_ENTRY%%:*}"
		__O_EOL="${__O_ENTRY##*:}"
		if [[ "${__O_EOL}" > "${__O_TODAY}" ]]; then
			__A_LTS_SERIES="${__O_SERIES}"
			__A_LTS_EOL="${__O_EOL}"
			fLog "Latest supported OpenSSL LTS series: ${__A_LTS_SERIES} (EOL ${__A_LTS_EOL})"
			return 0
		fi
	done
	fDie "No supported LTS series in __A_LTS_SERIES_TABLE (all EOL) - update the table"
}


# --------------------------
# @fResolveOpensslVersion
# @description Find the newest stable patch release of the LTS series from git tags (or validate a
#   pinned one).
#   @noargs
#
# @set __A_OPENSSL_VERSION
# @stderr Selected version and notes about newer non-LTS series.
# @exitcode 0 If a valid LTS release was resolved.
# @exitcode 1 If tags cannot be fetched, or the pinned version is invalid / not LTS.

fResolveOpensslVersion() {

	local __O_TAGS_RAW __O_LINE __O_VER __O_SERIES __O_NUM
	local __O_BEST="" __O_BEST_NUM=-1 __O_NEWER_SERIES="" __O_PIN_FOUND=0
	local __O_SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'
	local __O_LTS_NUM
	__O_LTS_NUM="$(fVersionToNumber "${__A_LTS_SERIES}.0")"

	fLog "Querying release tags from ${__A_GIT_URL} ..."
	__O_TAGS_RAW="$(git ls-remote --tags --refs "${__A_GIT_URL}" 'openssl-*')" \
		|| fDie "Unable to query OpenSSL tags (network?)"

	while IFS= read -r __O_LINE; do
		__O_VER="${__O_LINE##*refs/tags/openssl-}"
		[[ "${__O_VER}" =~ ${__O_SEMVER_RE} ]] || continue       # skip alpha/beta/rc
		__O_SERIES="${__O_VER%.*}"
		if [[ "${__O_SERIES}" == "${__A_LTS_SERIES}" ]]; then
			[[ "${__O_VER}" == "${__A_OPENSSL_VERSION}" ]] && __O_PIN_FOUND=1
			__O_NUM="$(fVersionToNumber "${__O_VER}")"
			if [[ "${__O_NUM}" -gt "${__O_BEST_NUM}" ]]; then
				__O_BEST="${__O_VER}"
				__O_BEST_NUM="${__O_NUM}"
			fi
		elif [[ "$(fVersionToNumber "${__O_SERIES}.0")" -gt "${__O_LTS_NUM}" ]]; then
			fListContains "${__O_NEWER_SERIES}" "${__O_SERIES}" || __O_NEWER_SERIES="${__O_NEWER_SERIES} ${__O_SERIES}"
		fi
	done <<< "${__O_TAGS_RAW}"

	[[ -n "${__O_BEST}" ]] || fDie "No stable release found for LTS series ${__A_LTS_SERIES}"

	if [[ -n "${__O_NEWER_SERIES}" ]]; then
		fLog "Newer non-LTS series exist (ignored):${__O_NEWER_SERIES}"
		fLog "If one of them became LTS, add it to __A_LTS_SERIES_TABLE."
	fi

	if [[ -n "${__A_OPENSSL_VERSION}" ]]; then
		[[ "${__A_OPENSSL_VERSION%.*}" == "${__A_LTS_SERIES}" ]] \
			|| fDie "Pinned version ${__A_OPENSSL_VERSION} is not in the latest LTS series ${__A_LTS_SERIES}"
		[[ "${__O_PIN_FOUND}" == "1" ]] || fDie "Pinned version ${__A_OPENSSL_VERSION} does not exist"
		[[ "${__A_OPENSSL_VERSION}" == "${__O_BEST}" ]] \
			|| fWarn "Pinned ${__A_OPENSSL_VERSION} is older than latest LTS patch ${__O_BEST}"
	else
		__A_OPENSSL_VERSION="${__O_BEST}"
	fi
	fOk "OpenSSL version to build: ${__A_OPENSSL_VERSION} (LTS ${__A_LTS_SERIES})"
}


# --------------------------
# @fFetchOpensslKeys
# @description Download the OpenSSL signing certificate (first URL of
#   __A_OPENSSL_KEY_URLS that works) and convert it into a binary keyring for
#   gpgv. A private gpg home is used, so the user's ~/.gnupg is not touched.
#
# @arg $1 string Private gpg home directory (created with mode 700).
# @arg $2 string Keyring file to write.
#
# @stdout Progress messages (fLog).
# @stderr curl errors; error message if no URL worked (fDie).
# @exitcode 0 Keyring written.
# @exitcode 1 No URL worked or conversion failed (script terminates via fDie).

fFetchOpensslKeys() {

	local __IN_GPG_HOME="$1"
	local __IN_KEYRING="$2"
	local __O_ASC="${__IN_GPG_HOME}/openssl-keys.asc"
	local __O_URL

	mkdir -p "${__IN_GPG_HOME}"
	chmod 700 "${__IN_GPG_HOME}"
	rm -f "${__O_ASC}" "${__O_ASC}.part" "${__IN_KEYRING}"
	for __O_URL in ${__A_OPENSSL_KEY_URLS}; do
		fLog "Downloading the OpenSSL signing certificate: ${__O_URL}"
		if fFetch "${__O_URL}" "${__O_ASC}.part" && [[ -s "${__O_ASC}.part" ]]; then
			mv -f "${__O_ASC}.part" "${__O_ASC}"
			break
		fi
		rm -f "${__O_ASC}.part"
		fWarn "Could not download ${__O_URL}"
	done
	[[ -s "${__O_ASC}" ]] \
		|| fDie "Could not download the OpenSSL signing certificate from: ${__A_OPENSSL_KEY_URLS}"
	gpg --homedir "${__IN_GPG_HOME}" --batch --quiet --yes --dearmor \
		--output "${__IN_KEYRING}" "${__O_ASC}" >/dev/null 2>&1 \
		|| fDie "Could not read the OpenSSL signing certificate ${__O_ASC}"
}


# --------------------------
# @fVerifyOpensslSignature
# @description Verify the detached OpenPGP signature of the release tarball
#   with gpgv against the OpenSSL signing certificate (fFetchOpensslKeys, cached
#   in <work>/gnupg). The signature is accepted only if gpgv reports it valid
#   (VALIDSIG) and the PRIMARY key of the signing (sub)key is one of the pinned
#   fingerprints in __A_OPENSSL_SIGNING_KEYS; a revoked key is refused. When a
#   cached keyring does not know the signing key (e.g. after a yearly subkey
#   rotation), the certificate is downloaded again once.
#
# @arg $1 string Tarball.
# @arg $2 string Detached signature (.asc).
#
# @stdout Progress and the verified signer (fLog / fOk).
# @stderr Errors (fDie).
# @exitcode 0 Signature valid and made by a pinned OpenSSL signing certificate.
# @exitcode 1 Anything else (script terminates via fDie).

fVerifyOpensslSignature() {

	local __IN_TARBALL="$1"
	local __IN_ASC="$2"
	local __O_GPG_HOME="${__A_WORK_DIR}/gnupg"
	local __O_KEYRING="${__A_WORK_DIR}/gnupg/openssl-keys.gpg"
	local __O_STATUS __O_LINE __O_SIGNER="" __O_PRIMARY="" __O_REVOKED=0 __O_PIN __O_TRY
	local -a __O_FIELDS=()

	for __O_TRY in 1 2; do
		if [[ ! -s "${__O_KEYRING}" ]]; then
			fFetchOpensslKeys "${__O_GPG_HOME}" "${__O_KEYRING}"
		fi
		__O_STATUS="$(gpgv --keyring "${__O_KEYRING}" --status-fd 1 \
			"${__IN_ASC}" "${__IN_TARBALL}" 2>/dev/null || true)"
		__O_SIGNER=""; __O_PRIMARY=""; __O_REVOKED=0
		while IFS= read -r __O_LINE; do
			case "${__O_LINE}" in
				"[GNUPG:] VALIDSIG "*)
					read -r -a __O_FIELDS <<< "${__O_LINE}"
					__O_SIGNER="${__O_FIELDS[2]:-}"
					__O_PRIMARY="${__O_FIELDS[11]:-}" ;;
				"[GNUPG:] REVKEYSIG "*)
					__O_REVOKED=1 ;;
			esac
		done <<< "${__O_STATUS}"
		[[ -z "${__O_PRIMARY}" && "${__O_TRY}" == "1" ]] || break
		if [[ "${__O_STATUS}" == *"[GNUPG:] NO_PUBKEY "* ]]; then
			fLog "Cached OpenSSL signing certificate does not know the signing key: downloading it again"
			rm -f "${__O_KEYRING}"
		else
			break
		fi
	done

	[[ -n "${__O_PRIMARY}" ]] \
		|| fDie "GPG signature verification FAILED for $(basename "${__IN_TARBALL}"): no valid signature by the OpenSSL signing certificate"
	(( __O_REVOKED == 0 )) || fDie "GPG signature made by a REVOKED key (${__O_SIGNER})"
	for __O_PIN in ${__A_OPENSSL_SIGNING_KEYS}; do
		if [[ "${__O_PRIMARY}" == "${__O_PIN}" ]]; then
			fOk "GPG signature verified: signing key ${__O_SIGNER} of OpenSSL certificate ${__O_PRIMARY} (pinned)"
			return 0
		fi
	done
	fDie "GPG signature made by key ${__O_SIGNER} of certificate ${__O_PRIMARY}, which is not a pinned OpenSSL signing certificate (__A_OPENSSL_SIGNING_KEYS)"
}


# --------------------------
# @fDownloadAndVerifySource
# @description Download the release tarball, verify SHA-256 (and GPG with --verify-gpg, or with
#   --hardening max whenever gpg and gpgv are installed, see fVerifyOpensslSignature), and extract it.
#   @noargs
#
# @set __A_SRC_DIR __A_TARBALL_SHA256
# @stderr Download and verification progress.
# @exitcode 0 If the source is downloaded, verified and extracted.
# @exitcode 1 On download failure, checksum/signature mismatch or bad tarball layout.

fDownloadAndVerifySource() {

	local __O_NAME="openssl-${__A_OPENSSL_VERSION}"
	local __O_DL_DIR="${__A_WORK_DIR}/download"
	local __O_TARBALL="${__O_DL_DIR}/${__O_NAME}.tar.gz"
	local __O_URL="${__A_RELEASE_URL_BASE}/${__O_NAME}/${__O_NAME}.tar.gz"
	local __O_EXPECTED __O_ACTUAL __O_EXTRACT_DIR

	mkdir -p "${__O_DL_DIR}"
	if [[ ! -f "${__O_TARBALL}" ]]; then
		fLog "Downloading ${__O_URL}"
		fFetch "${__O_URL}" "${__O_TARBALL}.part" || fDie "Download failed: ${__O_URL}"
		mv -f "${__O_TARBALL}.part" "${__O_TARBALL}"
	else
		fLog "Using cached ${__O_TARBALL}"
	fi

	fFetch "${__O_URL}.sha256" "${__O_TARBALL}.sha256" || fDie "Download failed: ${__O_URL}.sha256"
	__O_EXPECTED="$(awk 'NR==1 {print tolower($1)}' "${__O_TARBALL}.sha256")"
	[[ "${__O_EXPECTED}" =~ ^[0-9a-f]{64}$ ]] || fDie "Malformed SHA-256 file for ${__O_NAME}"
	__O_ACTUAL="$(fSha256 "${__O_TARBALL}")"
	if [[ "${__O_EXPECTED}" != "${__O_ACTUAL}" ]]; then
		rm -f "${__O_TARBALL}"
		fDie "SHA-256 mismatch for ${__O_NAME}.tar.gz (expected ${__O_EXPECTED}, got ${__O_ACTUAL})"
	fi
	__A_TARBALL_SHA256="${__O_ACTUAL}"
	fOk "SHA-256 verified: ${__O_ACTUAL}"

	# --hardening max: verify the GPG signature whenever gpg is installed.
	if [[ "${__A_HARDENING_LEVEL}" == "max" && "${__A_VERIFY_GPG}" != "1" ]]; then
		if command -v gpg >/dev/null 2>&1 && command -v gpgv >/dev/null 2>&1; then
			__A_VERIFY_GPG=1
		else
			fWarn "--hardening max: gpg/gpgv not found, the tarball GPG signature is not verified (SHA-256 only)"
		fi
	fi
	if [[ "${__A_VERIFY_GPG}" == "1" ]]; then
		fFetch "${__O_URL}.asc" "${__O_TARBALL}.asc" || fDie "Download failed: ${__O_URL}.asc"
		fVerifyOpensslSignature "${__O_TARBALL}" "${__O_TARBALL}.asc"
	fi

	__O_EXTRACT_DIR="${__A_WORK_DIR}/src"
	[[ -d "${__O_EXTRACT_DIR}" ]] && fSafeRemove "${__O_EXTRACT_DIR}"
	mkdir -p "${__O_EXTRACT_DIR}"
	tar -xzf "${__O_TARBALL}" -C "${__O_EXTRACT_DIR}" --no-same-owner
	__A_SRC_DIR="${__O_EXTRACT_DIR}/${__O_NAME}"
	[[ -f "${__A_SRC_DIR}/Configure" ]] || fDie "Unexpected tarball layout: ${__A_SRC_DIR}"
}


# -----------------------------------------------------------------------------
# Hardening flag detection (each flag is probed with the real target compiler)
# -----------------------------------------------------------------------------

# --------------------------
# @fProbeDir
# @description Return (and create) the per-target directory used for compiler probes.
#   @noargs
#
# @stdout Absolute path of the probe directory.
# @exitcode 0 On success.

fProbeDir() {

	local __O_DIR="${__A_WORK_DIR}/probe/${__A_CUR_LABEL}"
	mkdir -p "${__O_DIR}"
	echo "${__O_DIR}"
}


# --------------------------
# @fTestCompilerFlag
# @description Check that the current target compiler accepts flags without any warning.
#
# @arg $@ string Compiler flags to test together.
#
# @exitcode 0 If the flags are accepted (compile with -Werror).
# @exitcode 1 If the flag is rejected or produces a warning.

fTestCompilerFlag() {

	local -a __IN_FLAGS=("$@")
	local __O_DIR
	__O_DIR="$(fProbeDir)"
	printf 'int main(void) { return 0; }\n' > "${__O_DIR}/flag.c"
	"${__A_CUR_CC[@]}" -O2 -Werror ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} -c "${__O_DIR}/flag.c" \
		-o "${__O_DIR}/flag.o" >/dev/null 2>&1
}


# --------------------------
# @fAddCompilerFlags
# @description Probe flags and append the supported ones to __A_CUR_CFLAGS.
#
# @arg $1 string Policy: "required" (abort if unsupported) or "optional" (warn and skip).
# @arg $@ string Compiler flags to probe.
#
# @set __A_CUR_CFLAGS
# @stderr Warning for every skipped optional flag.
# @exitcode 0 If all required flags are supported.
# @exitcode 1 If a required flag is not supported (script terminates).

fAddCompilerFlags() {

	local __IN_POLICY="$1" __O_FLAG
	shift
	local -a __IN_ARGS=("$@")
	for __O_FLAG in ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}; do
		if fTestCompilerFlag "${__O_FLAG}"; then
			__A_CUR_CFLAGS+=("${__O_FLAG}")
		elif [[ "${__IN_POLICY}" == "required" ]]; then
			fDie "[${__A_CUR_LABEL}] compiler does not support required hardening flag: ${__O_FLAG}"
		else
			fWarn "[${__A_CUR_LABEL}] optional hardening flag not supported, skipped: ${__O_FLAG}"
		fi
	done
}


# --------------------------
# @fProbeFortifyLevel
# @description Check that a _FORTIFY_SOURCE level compiles cleanly AND is really effective.
#   Level 3 must make the compiler emit __memcpy_chk for a malloc()'ed buffer of
#   runtime size (needs __builtin_dynamic_object_size support in compiler + libc
#   headers). Level 2 must emit __memcpy_chk for a fixed-size buffer.
#   If libc headers silently ignore the level, no *_chk call appears -> rejected.
#
# @arg $1 int Fortify level to probe (2 or 3).
#
# @exitcode 0 If the level is supported and effective for the current target.
# @exitcode 1 Otherwise.

fProbeFortifyLevel() {

	local __IN_LEVEL="$1" __O_DIR __O_ASM
	__O_DIR="$(fProbeDir)"
	cat > "${__O_DIR}/fortify.c" <<'EOF'
#include <stdlib.h>
#include <string.h>
/* dynamic size: object size known only at run time -> needs FORTIFY 3 */
void *probe_dynamic(const void *s, size_t n, size_t m) {
    char *d = (char *)malloc(n);
    if (d != NULL) { memcpy(d, s, m); }
    return d;
}
/* static size: object size known at compile time -> FORTIFY 2 is enough */
void probe_static(char *out, const void *s, size_t m) {
    char d[16];
    memcpy(d, s, m);
    memcpy(out, d, sizeof(d));
}
EOF
	"${__A_CUR_CC[@]}" -O2 -Werror "-D_FORTIFY_SOURCE=${__IN_LEVEL}" -S \
		"${__O_DIR}/fortify.c" -o "${__O_DIR}/fortify${__IN_LEVEL}.s" >/dev/null 2>&1 || return 1
	__O_ASM="$(cat "${__O_DIR}/fortify${__IN_LEVEL}.s")"

	if [[ "${__IN_LEVEL}" == "3" ]]; then
		# Extract only the body of probe_dynamic and look for a checked memcpy
		awk '/probe_dynamic:/{f=1} /probe_static:/{f=0} f' <<< "${__O_ASM}" | grep -q 'memcpy_chk'
	else
		grep -q 'memcpy_chk' <<< "${__O_ASM}"
	fi
}


# --------------------------
# @fDetectFortifyLevel
# @description Choose the highest effective _FORTIFY_SOURCE level and add it to CFLAGS:
#   --hardening max: 3 (when __A_FORTIFY_MAX is 3), fallback 2; --hardening on: 2.
#   @noargs
#
# @set __A_CUR_FORTIFY_LEVEL __A_CUR_CFLAGS
# @stderr Selected fortify level and fallback warnings.
# @exitcode 0 If level 3 or 2 is effective.
# @exitcode 1 If even level 2 is not effective (script terminates).

fDetectFortifyLevel() {

	__A_CUR_FORTIFY_LEVEL=""
	if [[ "${__A_FORTIFY_MAX}" == "3" && "${__A_HARDENING_LEVEL}" == "max" ]]; then
		if fProbeFortifyLevel 3; then
			__A_CUR_FORTIFY_LEVEL=3
		else
			fWarn "[${__A_CUR_LABEL}] _FORTIFY_SOURCE=3 not effective with this toolchain/libc, falling back to 2"
		fi
	fi
	if [[ -z "${__A_CUR_FORTIFY_LEVEL}" ]]; then
		fProbeFortifyLevel 2 || fDie "[${__A_CUR_LABEL}] _FORTIFY_SOURCE=2 is not effective with this toolchain"
		__A_CUR_FORTIFY_LEVEL=2
	fi
	__A_CUR_CFLAGS+=("-D_FORTIFY_SOURCE=${__A_CUR_FORTIFY_LEVEL}")
	fOk "[${__A_CUR_LABEL}] _FORTIFY_SOURCE=${__A_CUR_FORTIFY_LEVEL} verified effective"
}


# --------------------------
# @fCollectHardeningFlags
# @description Build the CFLAGS list of the --hardening level for the current target:
#   off = __A_HARDEN_CFLAGS_BASE; on = __A_HARDEN_CFLAGS_ON and _FORTIFY_SOURCE=2;
#   max = REQUIRED, _FORTIFY_SOURCE up to __A_FORTIFY_MAX, OPTIONAL, ARM64 and
#   -fsanitize=bounds -fsanitize-trap=bounds (probed together).
#
# @arg $1 string Architecture: "arm64" or "arm".
#
# @set __A_CUR_CFLAGS __A_CUR_FORTIFY_LEVEL
# @stdout Final CFLAGS list.
# @stderr Warnings for skipped optional flags.
# @exitcode 0 On success.
# @exitcode 1 If a required flag / fortify level 2 is unsupported.

fCollectHardeningFlags() {

	local __IN_ARCH="$1"
	local -a __O_FUZZ=()
	__A_CUR_CFLAGS=()
	__A_CUR_FORTIFY_LEVEL="none"
	case "${__A_HARDENING_LEVEL}" in
		off)
			fAddCompilerFlags required "${__A_HARDEN_CFLAGS_BASE[@]}"
			fWarn "[${__A_CUR_LABEL}] hardening off: no hardening flags" ;;
		on)
			fAddCompilerFlags required "${__A_HARDEN_CFLAGS_ON[@]}"
			fDetectFortifyLevel ;;
		max)
			fAddCompilerFlags required "${__A_HARDEN_CFLAGS_REQUIRED[@]}"
			fDetectFortifyLevel
			fAddCompilerFlags optional "${__A_HARDEN_CFLAGS_OPTIONAL[@]}"
			case "${__IN_ARCH}" in
				arm64)  fAddCompilerFlags optional "${__A_HARDEN_CFLAGS_ARM64[@]}" ;;
			esac
			# Array bounds checks that trap: no sanitizer runtime is needed.
			if fTestCompilerFlag -fsanitize=bounds -fsanitize-trap=bounds; then
				__A_CUR_CFLAGS+=(-fsanitize=bounds -fsanitize-trap=bounds)
			else
				fWarn "[${__A_CUR_LABEL}] optional hardening flags not supported, skipped: -fsanitize=bounds -fsanitize-trap=bounds"
			fi ;;
	esac
	# --fuzzing on: sanitizers + libFuzzer coverage (checked like all other flags)
	fFuzzFlags "${__A_CUR_LABEL}" "${__A_CUR_CC[@]}"
	if [[ -n "${__A_FUZZ_CFLAGS}" ]]; then
		read -r -a __O_FUZZ <<< "${__A_FUZZ_CFLAGS}"
		__A_CUR_CFLAGS+=("${__O_FUZZ[@]}")
	fi
	fLog "[${__A_CUR_LABEL}] CFLAGS: ${__A_CUR_CFLAGS[*]}"
}


# -----------------------------------------------------------------------------
# Verification that hardening flags passed to Configure really took effect
# -----------------------------------------------------------------------------

# --------------------------
# @fFlagInLine
# @description Check whether a flag appears as a whole, space separated token in a line.
#
# @arg $1 string Line of text (e.g. compiler command line).
# @arg $2 string Flag to look for (e.g. "-D_FORTIFY_SOURCE=3").
#
# @exitcode 0 If the flag is present as a whole token.
# @exitcode 1 Otherwise.

fFlagInLine() {

	local __IN_LINE="$1"
	local __IN_FLAG="$2"
	case " ${__IN_LINE} " in *" ${__IN_FLAG} "*) return 0 ;; *) return 1 ;; esac
}


# --------------------------
# @fVerifyConfiguredFlags
# @description After Configure, ensure every hardening flag landed in the generated Makefile
#   (CFLAGS / CPPFLAGS / CPPDEFINES). Fails fast before the long compile.
#
# @arg $1 string Path to the generated Makefile.
#
# @stderr OK line, or the list of missing flags.
# @exitcode 0 If all flags are present.
# @exitcode 1 If any flag is missing (script terminates).

fVerifyConfiguredFlags() {

	local __IN_MAKEFILE="$1" __O_FLAGS_LINES __O_FLAG __O_MISSING=""
	[[ -f "${__IN_MAKEFILE}" ]] || fDie "[${__A_CUR_LABEL}] Makefile not generated: ${__IN_MAKEFILE}"
	# Variable definitions are matched token-wise; the authoritative check is
	# fVerifyCompileFlags on the real compiler command line after make.
	__O_FLAGS_LINES="$(grep -E '^[A-Z_]*(CFLAGS|CPPFLAGS|CPPDEFINES)[A-Z_]*=' "${__IN_MAKEFILE}" | tr '\n\t' '  ' || true)"
	# Quotes and parentheses around flags would hide them from the token match.
	__O_FLAGS_LINES="${__O_FLAGS_LINES//[\"\'()]/ }"
	for __O_FLAG in ${__A_CUR_CFLAGS[@]+"${__A_CUR_CFLAGS[@]}"}; do
		fFlagInLine "${__O_FLAGS_LINES}" "${__O_FLAG}" || __O_MISSING="${__O_MISSING} ${__O_FLAG}"
	done
	[[ -z "${__O_MISSING}" ]] \
		|| fDie "[${__A_CUR_LABEL}] Configure dropped hardening flags:${__O_MISSING}"
	fOk "[${__A_CUR_LABEL}] all ${#__A_CUR_CFLAGS[@]} hardening flags present in Makefile"
}


# --------------------------
# @fVerifyCompileFlags
# @description After make, take a real compiler command line of a library C object from the build
#   log and ensure every hardening flag was passed to the compiler.
#
# @arg $1 string Path to the build log (make echoes compiler commands).
# @arg $2 string Library name: "libcrypto" or "libssl".
#
# @stderr OK line, or the list of missing flags.
# @exitcode 0 If all flags are on the compiler command line.
# @exitcode 1 If the command line is not found or any flag is missing (script terminates).

fVerifyCompileFlags() {

	local __IN_LOG_FILE="$1" __IN_LIB="$2" __O_LINE __O_FLAG __O_MISSING=""
	__O_LINE="$(grep -E " -c -o [^ ]*${__IN_LIB}-lib-[^ ]*\.o [^ ]*\.c\$" "${__IN_LOG_FILE}" | head -n 1 || true)"
	if [[ -z "${__O_LINE}" ]]; then
		__O_LINE="$(grep -E " -c .*${__IN_LIB}-lib-" "${__IN_LOG_FILE}" | head -n 1 || true)"
	fi
	[[ -n "${__O_LINE}" ]] \
		|| fDie "[${__A_CUR_LABEL}] no ${__IN_LIB} compiler command found in ${__IN_LOG_FILE}"
	for __O_FLAG in ${__A_CUR_CFLAGS[@]+"${__A_CUR_CFLAGS[@]}"}; do
		fFlagInLine "${__O_LINE}" "${__O_FLAG}" || __O_MISSING="${__O_MISSING} ${__O_FLAG}"
	done
	[[ -z "${__O_MISSING}" ]] \
		|| fDie "[${__A_CUR_LABEL}] flags missing on ${__IN_LIB} compiler command line:${__O_MISSING}"
	fOk "[${__A_CUR_LABEL}] ${__IN_LIB}: all hardening flags confirmed on compiler command line"
}


# -----------------------------------------------------------------------------
# Generic OpenSSL configure + build + install
# -----------------------------------------------------------------------------

# --------------------------
# @fBuildOpenssl
# @description Configure, compile and install OpenSSL (static) for the current target state
#   (__A_CUR_*).
#   @noargs
#
# @set __A_BUILT_TARGETS
# @stderr Build progress; log tail on failure.
# @exitcode 0 If libcrypto.a and libssl.a were built and installed.
# @exitcode 1 On configure/compile/install failure or missing/unexpected outputs.

fBuildOpenssl() {

	local __O_BUILD_DIR="${__A_WORK_DIR}/build/${__A_CUR_BUILD_NAME:-${__A_CUR_LABEL}}"
	local __O_LOG_FILE="${__A_WORK_DIR}/logs/${__A_CUR_LABEL}.log"
	local __O_CONF_ARGS=() __O_UNEXPECTED

	[[ -d "${__O_BUILD_DIR}" ]] && fSafeRemove "${__O_BUILD_DIR}"
	[[ -d "${__A_CUR_PREFIX}" ]] && fSafeRemove "${__A_CUR_PREFIX}"
	mkdir -p "${__O_BUILD_DIR}" "${__A_WORK_DIR}/logs"
	: > "${__O_LOG_FILE}"

	__O_CONF_ARGS=("${__A_CUR_CONF_TARGET}" "--prefix=${__A_CUR_PREFIX}" "${__A_CONF_COMMON[@]}")
	__O_CONF_ARGS+=(${__A_CUR_CONF_EXTRA[@]+"${__A_CUR_CONF_EXTRA[@]}"})
	# MemorySanitizer cannot see into assembly code: C only.
	[[ "${__A_FUZZ_MODE}" != "msan" ]] || __O_CONF_ARGS+=(no-asm)
	__O_CONF_ARGS+=(${__A_CUR_CFLAGS[@]+"${__A_CUR_CFLAGS[@]}"})

	pushd "${__O_BUILD_DIR}" >/dev/null
	fLog "[${__A_CUR_LABEL}] Configuring (${__A_CUR_CONF_TARGET}) ..."
	fRunLogged "${__O_LOG_FILE}" env "${__A_CUR_ENV[@]}" perl "${__A_SRC_DIR}/Configure" "${__O_CONF_ARGS[@]}"
	fVerifyConfiguredFlags "${__O_BUILD_DIR}/Makefile"
	fLog "[${__A_CUR_LABEL}] Compiling with ${__A_JOBS} jobs (log: ${__O_LOG_FILE}) ..."
	fRunLogged "${__O_LOG_FILE}" env "${__A_CUR_ENV[@]}" make -j"${__A_JOBS}" build_libs
	fVerifyCompileFlags "${__O_LOG_FILE}" libcrypto
	fVerifyCompileFlags "${__O_LOG_FILE}" libssl
	fLog "[${__A_CUR_LABEL}] Installing to ${__A_CUR_PREFIX} ..."
	fRunLogged "${__O_LOG_FILE}" env "${__A_CUR_ENV[@]}" make install_dev
	popd >/dev/null

	[[ -f "${__A_CUR_PREFIX}/lib/libcrypto.a" && -f "${__A_CUR_PREFIX}/lib/libssl.a" ]] \
		|| fDie "[${__A_CUR_LABEL}] build finished but static libraries are missing"
	# Keep ONLY the static archives: drop CMake / pkg-config metadata from lib/
	fSafeRemove "${__A_CUR_PREFIX}/lib/cmake"
	fSafeRemove "${__A_CUR_PREFIX}/lib/pkgconfig"
	__O_UNEXPECTED="$(find "${__A_CUR_PREFIX}/lib" -mindepth 1 ! -name 'libcrypto.a' ! -name 'libssl.a' -print 2>/dev/null || true)"
	[[ -z "${__O_UNEXPECTED}" ]] || fDie "[${__A_CUR_LABEL}] unexpected (non static) outputs: ${__O_UNEXPECTED}"
	fVerifyStaticOnly "${__A_CUR_PREFIX}" "${__A_CUR_LABEL}"

	{
		echo "[${__A_CUR_LABEL}]"
		echo "  configure target : ${__A_CUR_CONF_TARGET}"
		echo "  hardening level  : ${__A_HARDENING_LEVEL}"
		echo "  fuzzing          : ${__A_FUZZING}${__A_FUZZ_MODE:+ (${__A_FUZZ_MODE})}"
		echo "  fortify level    : ${__A_CUR_FORTIFY_LEVEL}"
		echo "  hardening CFLAGS : ${__A_CUR_CFLAGS[*]}"
		echo "  flags verified   : Makefile + libcrypto/libssl compiler command lines"
		echo "  configure args   : ${__O_CONF_ARGS[*]}"
		echo
	} >> "${__A_OUTPUT_DIR}/BUILD_INFO.txt"

	case "${__A_CUR_PREFIX}" in
		"${__A_OUTPUT_DIR}"/*) __A_BUILT_TARGETS+=("${__A_CUR_LABEL} -> ${__A_CUR_PREFIX}") ;;
	esac
	fOk "[${__A_CUR_LABEL}] done"
}


# -----------------------------------------------------------------------------
# Post-build hardening verification (static archives)
# -----------------------------------------------------------------------------

# --------------------------
# @fVerifyArchiveHardening
# @description Inspect the produced static archives for stack-protector and fortify (*_chk)
#   references;
#   on ELF targets also check every object carries a non-executable .note.GNU-stack.
#   Skipped with --hardening off.
#   @noargs
#
# @stdout OK lines per archive.
# @stderr WARN lines per archive.
# @exitcode 0 Always (findings are reported as warnings).

fVerifyArchiveHardening() {

	local __O_LIB __O_ARCHIVE __O_SYMS __O_SECTIONS __O_OBJ_COUNT __O_STACK_COUNT
	[[ "${__A_HARDENING_LEVEL}" != "off" ]] || return 0
	for __O_LIB in libcrypto libssl; do
		__O_ARCHIVE="${__A_CUR_PREFIX}/lib/${__O_LIB}.a"
		# Capture output first: avoids SIGPIPE false negatives with pipefail
		__O_SYMS="$("${__A_CUR_NM[@]}" -u "${__O_ARCHIVE}" 2>/dev/null || true)"

		if grep -q '__stack_chk_fail' <<< "${__O_SYMS}"; then
			fOk "[${__A_CUR_LABEL}] ${__O_LIB}.a: stack protector present"
		else
			fWarn "[${__A_CUR_LABEL}] ${__O_LIB}.a: stack protector symbols not found"
		fi
		if grep -Eq '__[a-z0-9_]+_chk$' <<< "${__O_SYMS}"; then
			fOk "[${__A_CUR_LABEL}] ${__O_LIB}.a: fortified libc calls present (_FORTIFY_SOURCE=${__A_CUR_FORTIFY_LEVEL})"
		else
			fWarn "[${__A_CUR_LABEL}] ${__O_LIB}.a: no fortified (*_chk) libc calls found"
		fi

		if [[ -n "${__A_CUR_READELF}" && -x "${__A_CUR_READELF}" ]]; then
			__O_SECTIONS="$("${__A_CUR_READELF}" -SW "${__O_ARCHIVE}" 2>/dev/null || true)"
			__O_OBJ_COUNT="$(grep -c '^File: ' <<< "${__O_SECTIONS}" || true)"
			__O_STACK_COUNT="$(grep -c '\.note\.GNU-stack' <<< "${__O_SECTIONS}" || true)"
			if [[ "${__O_OBJ_COUNT}" -gt 0 && "${__O_OBJ_COUNT}" == "${__O_STACK_COUNT}" ]]; then
				fOk "[${__A_CUR_LABEL}] ${__O_LIB}.a: all ${__O_OBJ_COUNT} objects have .note.GNU-stack (NX stack)"
			else
				fWarn "[${__A_CUR_LABEL}] ${__O_LIB}.a: ${__O_STACK_COUNT}/${__O_OBJ_COUNT} objects have .note.GNU-stack - link the app with -Wl,-z,noexecstack"
			fi
		fi
	done
	return 0
}


# -----------------------------------------------------------------------------
# Platforms
# -----------------------------------------------------------------------------

# --------------------------
# @fBuildIos
# @description Build static OpenSSL for iOS arm64 (device).
#   @noargs
#
# @set __A_CUR_* (per-target state)
# @stderr Build progress.
# @exitcode 0 On success.
# @exitcode 1 On missing SDK or build failure.

fBuildIos() {

	fCheckApple iphoneos
	__A_CUR_LABEL="ios-arm64"
	__A_CUR_BUILD_NAME="ios"
	__A_CUR_CONF_TARGET="ios64-xcrun"
	__A_CUR_PREFIX="${__A_OUTPUT_DIR}/ios"
	__A_CUR_CC=(xcrun --sdk iphoneos clang -arch arm64 "-mios-version-min=${__A_IOS_MIN}")
	__A_CUR_NM=(xcrun --sdk iphoneos nm)
	__A_CUR_READELF=""
	__A_CUR_ENV=("${__A_ENV_SANITIZE[@]}")
	# no-async: ucontext API is unavailable/deprecated on iOS
	__A_CUR_CONF_EXTRA=(no-async enable-ec_nistp_64_gcc_128 "-mios-version-min=${__A_IOS_MIN}")
	fCollectHardeningFlags arm64
	fBuildOpenssl
	fVerifyArchiveHardening
}


# --------------------------
# @fPickConfTarget
# @description Use a preferred OpenSSL Configure target if this OpenSSL release defines it.
#
# @arg $1 string Preferred Configure target (e.g. "iossimulator-arm64-xcrun").
#
# @set __A_CUR_CONF_TARGET (only when the target exists)
# @exitcode 0 If the preferred target exists and was selected.
# @exitcode 1 If the target does not exist in this OpenSSL release.

fPickConfTarget() {

	local __IN_CONF_TARGET="$1"
	if grep -q "\"${__IN_CONF_TARGET}\"" "${__A_SRC_DIR}"/Configurations/*.conf 2>/dev/null; then
		__A_CUR_CONF_TARGET="${__IN_CONF_TARGET}"
		return 0
	fi
	return 1
}


# --------------------------
# @fBuildIosSimulator
# @description Build static OpenSSL for the iOS Simulator arm64 (iphonesimulator SDK) into
#   <output>/ios-simulator. Uses the dedicated "iossimulator-arm64-xcrun" target (with
#   assembler) when available, otherwise the generic "iossimulator-xcrun" target with an
#   explicit -arch arm64 (C only).
#   @noargs
#
# @set __A_CUR_* (per-target state)
# @stderr Build progress.
# @exitcode 0 On success.
# @exitcode 1 On build failure.

fBuildIosSimulator() {

	__A_CUR_LABEL="ios-simulator-arm64"
	__A_CUR_BUILD_NAME="ios-simulator"
	__A_CUR_PREFIX="${__A_OUTPUT_DIR}/ios-simulator"
	__A_CUR_CC=(xcrun --sdk iphonesimulator clang -arch arm64 "-mios-simulator-version-min=${__A_IOS_MIN}")
	__A_CUR_NM=(xcrun --sdk iphonesimulator nm)
	__A_CUR_READELF=""
	__A_CUR_ENV=("${__A_ENV_SANITIZE[@]}")
	__A_CUR_CONF_EXTRA=(no-async enable-ec_nistp_64_gcc_128 "-mios-simulator-version-min=${__A_IOS_MIN}")
	if ! fPickConfTarget "iossimulator-arm64-xcrun"; then
		__A_CUR_CONF_TARGET="iossimulator-xcrun"
		# "-arch X" is two words; Configure would treat X as a target name,
		# so the arch is given through CC (Configure honours CC from env).
		__A_CUR_ENV+=("CC=xcrun -sdk iphonesimulator clang -arch arm64")
		fWarn "[${__A_CUR_LABEL}] dedicated target not available, using iossimulator-xcrun (no asm)"
	fi
	fCollectHardeningFlags arm64
	fBuildOpenssl
	fVerifyArchiveHardening
}


# --------------------------
# @fBuildMacos
# @description Build static OpenSSL for macOS arm64 (Apple Silicon).
#   @noargs
#
# @set __A_CUR_* (per-target state)
# @stderr Build progress.
# @exitcode 0 On success.
# @exitcode 1 On missing SDK or build failure.

fBuildMacos() {

	fCheckApple macosx
	__A_CUR_LABEL="macos-arm64"
	__A_CUR_BUILD_NAME="macos"
	__A_CUR_CONF_TARGET="darwin64-arm64-cc"
	__A_CUR_PREFIX="${__A_OUTPUT_DIR}/macos"
	__A_CUR_CC=(xcrun --sdk macosx clang -arch arm64 "-mmacosx-version-min=${__A_MACOS_MIN}")
	__A_CUR_NM=(xcrun --sdk macosx nm)
	__A_CUR_READELF=""
	__A_CUR_ENV=("${__A_ENV_SANITIZE[@]}")
	__A_CUR_CONF_EXTRA=(enable-ec_nistp_64_gcc_128 "-mmacosx-version-min=${__A_MACOS_MIN}")
	fCollectHardeningFlags arm64
	fBuildOpenssl
	fVerifyArchiveHardening
}


# --------------------------
# @fBuildAndroidAbi
# @description Build static OpenSSL for a single Android ABI.
#
# @arg $1 string Android ABI: "arm64-v8a" or "armeabi-v7a".
#
# @set __A_CUR_* (per-target state)
# @stderr Build progress.
# @exitcode 0 On success.
# @exitcode 1 On unsupported ABI or build failure.

fBuildAndroidAbi() {

	local __IN_ABI="$1" __O_ARCH __O_TRIPLE
	case "${__IN_ABI}" in
		arm64-v8a)   __A_CUR_CONF_TARGET="android-arm64"; __O_TRIPLE="aarch64-linux-android";    __O_ARCH="arm64" ;;
		armeabi-v7a) __A_CUR_CONF_TARGET="android-arm";   __O_TRIPLE="armv7a-linux-androideabi"; __O_ARCH="arm" ;;
		*)           fDie "Unsupported Android ABI: ${__IN_ABI}" ;;
	esac
	__A_CUR_LABEL="android-${__IN_ABI}"
	__A_CUR_BUILD_NAME="android/${__IN_ABI}"
	__A_CUR_PREFIX="${__A_OUTPUT_DIR}/android/${__IN_ABI}"
	__A_CUR_CC=("${__A_NDK_BIN}/clang" "--target=${__O_TRIPLE}${__A_ANDROID_API}")
	__A_CUR_NM=("${__A_NDK_BIN}/llvm-nm")
	__A_CUR_READELF="${__A_NDK_BIN}/llvm-readelf"
	__A_CUR_ENV=("${__A_ENV_SANITIZE[@]}" "ANDROID_NDK_ROOT=${__A_ANDROID_NDK}" "PATH=${__A_NDK_BIN}:${PATH}")
	__A_CUR_CONF_EXTRA=("-D__ANDROID_API__=${__A_ANDROID_API}")
	if [[ "${__O_ARCH}" == "arm64" ]]; then
		__A_CUR_CONF_EXTRA+=(enable-ec_nistp_64_gcc_128)
	fi
	fCollectHardeningFlags "${__O_ARCH}"
	fBuildOpenssl
	fVerifyArchiveHardening
}


# --------------------------
# @fBuildAndroid
# @description Build static OpenSSL for every selected Android ABI (NDK validated by preflight).
#   @noargs
#
# @stderr Build progress.
# @exitcode 0 If all ABIs were built.
# @exitcode 1 On invalid NDK or build failure.

fBuildAndroid() {

	local __O_ABI
	[[ -n "${__A_NDK_BIN}" ]] || fCheckAndroidNdk
	for __O_ABI in "${__A_ABI_LIST[@]}"; do
		fBuildAndroidAbi "${__O_ABI}"
	done
}


# --------------------------
# @fVerifyStaticOnlyOutput
# @description Enforce that the whole output directory contains ONLY static archives (.a),
#   public headers, BUILD_INFO.txt and the ownership marker: no frameworks (.framework /
#   .xcframework),
#   no shared libraries (.so / .dylib / .dll) and no other files.
#   @noargs
#
# @stderr OK line, or the list of offending paths.
# @exitcode 0 If only static libraries + headers are present.
# @exitcode 1 If anything else is found (script terminates).

fVerifyStaticOnlyOutput() {

	local __O_BAD
	__O_BAD="$(find "${__A_OUTPUT_DIR}" \( -name '*.framework' -o -name '*.xcframework' \) -print 2>/dev/null || true)"
	[[ -z "${__O_BAD}" ]] || fDie "Frameworks are not allowed in output:"$'\n'"${__O_BAD}"

	__O_BAD="$(find "${__A_OUTPUT_DIR}" -type f \
		! -path '*/lib/*.a' \
		! -path '*/include/*' \
		! -path "${__A_OUTPUT_DIR}/BUILD_INFO.txt" \
		! -path "${__A_OUTPUT_DIR}/${__A_OUTPUT_MARKER}" -print 2>/dev/null || true)"
	[[ -z "${__O_BAD}" ]] || fDie "Non static-library files found in output:"$'\n'"${__O_BAD}"

	fOk "Output verified: ONLY static libraries (.a) + headers, no frameworks / shared libs"
}


# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

# --------------------------
# @fWriteBuildInfoHeader
# @description Create BUILD_INFO.txt with version, checksum, targets and app link recommendations.
#   @noargs
#
# @exitcode 0 On success.
# @exitcode 1 If the output directory is not writable.

fWriteBuildInfoHeader() {

	mkdir -p "${__A_OUTPUT_DIR}"
	{
		echo "OpenSSL ${__A_OPENSSL_VERSION} (LTS series ${__A_LTS_SERIES}, EOL ${__A_LTS_EOL})"
		echo "Library type   : STATIC only (libcrypto.a, libssl.a) - no frameworks, no shared libs"
		echo "Source SHA-256 : ${__A_TARBALL_SHA256}"
		echo "Built on       : $(date -u '+%Y-%m-%dT%H:%M:%SZ') ($(uname -sm))"
		echo "Android API    : ${__A_ANDROID_API}"
		echo "iOS min        : ${__A_IOS_MIN}"
		echo "iOS Sim archs  : arm64"
		echo "macOS min      : ${__A_MACOS_MIN}"
		echo
		echo "Linker hardening must be applied when linking YOUR app / shared library:"
		echo "  Android : -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack -Wl,-z,max-page-size=16384"
		echo "  Apple   : ld64 defaults (PIE, NX, ASLR) are already hardened"
		echo
	} > "${__A_OUTPUT_DIR}/BUILD_INFO.txt"
}


# --------------------------
# @fPrintSummary
# @description Print the list of built targets and the BUILD_INFO location.
#   @noargs
#
# @stdout Summary lines.
# @exitcode 0 Always.

fPrintSummary() {

	local __O_ITEM
	fOk "OpenSSL ${__A_OPENSSL_VERSION} (LTS ${__A_LTS_SERIES}) static libraries built:"
	for __O_ITEM in "${__A_BUILT_TARGETS[@]}"; do
		fOk "${__O_ITEM}"
	done
	fLog "Build info: ${__A_OUTPUT_DIR}/BUILD_INFO.txt"
}


# --------------------------
# @fMain
# @description Entry point: parse options and targets, preflight toolchains, resolve the latest LTS,
#   download, build all selected platforms. Without parameters: ALL platforms, latest highest LTS.
#
# @arg $@ string Command line arguments (see fUsage); may be empty.
#
# @set __A_ALL_MODE (1 when started without parameters)
# @stdout Help text when requested.
# @stderr Progress, warnings and errors.
# @exitcode 0 If every requested platform was built.
# @exitcode 1 On any validation, download, verification or build error.

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_PLATFORM
	if [[ ${#__IN_ARGS[@]} -eq 0 ]]; then
		__A_ALL_MODE=1
		__A_PLATFORMS="ios,ios-simulator,android,macos"
		__A_OPENSSL_VERSION=""
		fLog "No parameters: building ALL platforms for the latest (highest) supported OpenSSL LTS"
	fi
	fParseArgs ${__IN_ARGS[@]+"${__IN_ARGS[@]}"}
	fResolveFuzzing
	fCheckPrerequisites
	fDetectJobs
	__A_WORK_DIR="$(fAbsPath "$(fExpandPath "${__A_WORK_DIR}")")"
	fPrepareOutputDir
	fResolvePlatforms
	fLog "Platforms: ${__A_PLATFORM_LIST[*]} | jobs: ${__A_JOBS} | static only | hardening: ${__A_HARDENING_LEVEL}"
	fPreflightToolchains

	fResolveLtsSeries
	fResolveOpensslVersion
	fDownloadAndVerifySource
	fWriteBuildInfoHeader

	for __O_PLATFORM in "${__A_PLATFORM_LIST[@]}"; do
		case "${__O_PLATFORM}" in
			ios)           fBuildIos ;;
			ios-simulator) fBuildIosSimulator ;;
			android)       fBuildAndroid ;;
			macos)         fBuildMacos ;;
		esac
	done

	fVerifyStaticOnlyOutput

	if [[ "${__A_CLEAN}" == "1" ]]; then
		fLog "Cleaning ${__A_WORK_DIR}"
		fSafeRemove "${__A_WORK_DIR}"
	fi
	fPrintSummary
}

fMain "$@"
