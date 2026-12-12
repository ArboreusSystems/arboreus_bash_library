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
#   ./build-gnucobol.sh [targets] [clean] --gmp DIR [options]
#
# Targets (no target given, or "all" = every target this host can build;
# Apple targets are skipped on non-macOS hosts):
#   ios                   iOS device arm64            -> <out>/ios
#   ios-simulator         iOS Simulator arm64         -> <out>/ios-simulator  (alias: iossim)
#   macos                 macOS arm64                 -> <out>/macos
#   android               android-arm64-v8a + android-armeabi-v7a
#   android-arm64-v8a     Android arm64-v8a           -> <out>/android/arm64-v8a
#   android-armeabi-v7a   Android armeabi-v7a         -> <out>/android/armeabi-v7a
#   clean                 remove the work and output directories
#
# Options (each value may be given as "--opt VALUE" or "--opt=VALUE"):
#   --gmp DIR          GMP (required)
#   --bdb DIR          Berkeley DB  -> indexed files   (exclusive with --lmdb)
#   --lmdb DIR         LMDB         -> indexed files   (exclusive with --bdb)
#   --libxml2 DIR      libxml2      -> XML GENERATE / XML PARSE
#   --cjson DIR        cJSON        -> JSON GENERATE   (exclusive with --json-c)
#   --json-c DIR       json-c       -> JSON GENERATE   (exclusive with --cjson)
#   --out DIR          output folder (default: dist-gnucobol next to this script)
#   --work DIR         build folder  (default: build-gnucobol next to this script)
#   --ndk DIR          Android NDK; when not given, the newest NDK in
#                      $ANDROID_HOME/ndk/<version> is used
#   --api N            Android API level (default 30)
#   --hardening LEVEL  off | on | max (default: max)
#                      on: compiler/linker hardening flags (each one is
#                      test-compiled first; unsupported ones are skipped):
#                      -D_FORTIFY_SOURCE=3 (else 2) -fstack-protector-strong
#                      -fstack-clash-protection -ftrivial-auto-var-init=zero
#                      -Wformat -Wformat-security
#                      Android: -Wl,-z,relro,-z,now,-z,noexecstack
#                      Android arm64: -mbranch-protection=standard
#                      max: on plus -fsanitize=bounds (trap mode),
#                      HTTPS-only TLS>=1.2 download, refuses a tarball without
#                      a pinned/--sha256 hash, CALL "SYSTEM" disabled everywhere
#   --security         same as --hardening max
#   --fuzzing on|off   fuzzing build (default: off). on = sanitizers +
#                      libFuzzer coverage (-fsanitize=fuzzer-no-link,...),
#                      hardening switched off
#   --fuzz-mode MODE   with --fuzzing on: asan (default) =
#                      address,undefined; msan = memory,undefined;
#                      tsan = thread (own build). Unsupported target/mode
#                      pairs stop the build (MSan: not on Android/Apple;
#                      TSan: macOS and iOS Simulator only)
#   --sha256 HEX       expected SHA-256 of the GnuCOBOL tarball
#
#   The tarball is always SHA-256 verified, the cached one on every run:
#   pinned hash for the default version, or --sha256 HEX, otherwise the hash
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
#   ./build-gnucobol.sh --gmp ../dist-gmp
#   ./build-gnucobol.sh android-arm64-v8a --out ~/libs/gnucobol --ndk ~/ndk/27.2.12479018 \
#       --gmp ../dist-gmp --lmdb ../dist-lmdb --cjson ../dist-cjson
#
# Requirements: Android NDK (--ndk DIR or $ANDROID_HOME/ndk/<version>),
#               Xcode (for ios/ios-simulator/macos), curl, tar, make, perl
#
# Naming conventions used in this file:
#   __A_NAME    global variable (UPPERCASE)
#   __IN_NAME   function parameter (copied from $1, $2, ...)
#   __O_NAME    function-scope (local) variable
#   fCamelCase  function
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
__A_NDK_DIR=""                   # --ndk; otherwise the newest NDK in $ANDROID_HOME/ndk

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
__A_DO_ANDROID_ARM64=0
__A_DO_ANDROID_ARMV7=0

# --hardening off|on|max (default max: hardening flags + security extras)
__A_HARDENING_LEVEL="max"
__A_HARDENING=1
__A_SECURITY=1
__A_FUZZING="off"                # --fuzzing on|off
__A_FUZZ_MODE=""                 # --fuzz-mode asan|msan|tsan (default asan with --fuzzing on)
__A_FUZZ_CFLAGS=""               # fuzzing flags of the current target (fFuzzFlags)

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
# @description ERR trap handler: report the line of the command that failed
#   unexpectedly and terminate the script.
#
# @arg $1 int Line number ($LINENO of the failing command).
#
# @stderr Error message with the line number.
# @exitcode 1 Always (the script exits).

fOnError() {

	local __IN_LINE="$1"
	fDie "unexpected failure at line ${__IN_LINE}"
}


# --------------------------
# @fRun
# @description Run a command inside a directory and append its output to a
#   log file. On failure print the tail of the log (and the first errors of
#   config.log when present) and terminate the script.
#
# @arg $1 string Working directory.
# @arg $2 string Log file (appended to).
# @arg $@ string Command and its arguments (from $3 on).
#
# @stderr Log tail and config.log errors when the command fails (formatted [ERROR] lines).
# @exitcode 0 Command succeeded.
# @exitcode 1 Command failed (script terminates via fDie).

fRun() {

	local __IN_DIR="$1"
	local __IN_LOGFILE="$2"
	shift 2
	local -a __IN_ARGS=("$@")

	printf '\n>>> [%s] %s\n' "${__IN_DIR}" "${__IN_ARGS[*]:-}" >> "${__IN_LOGFILE}"
	if ! ( cd "${__IN_DIR}" && ${__IN_ARGS[@]+"${__IN_ARGS[@]}"} ) >> "${__IN_LOGFILE}" 2>&1; then
		fPrint ERROR "command failed: ${__IN_ARGS[*]:-}" >&2
		fPrint ERROR "last lines of ${__IN_LOGFILE}:" >&2
		fPrint ERROR "$(tail -n 40 "${__IN_LOGFILE}" 2>/dev/null || true)" >&2
		if [[ -f "${__IN_DIR}/config.log" ]]; then
			fPrint ERROR "first errors in ${__IN_DIR}/config.log:" >&2
			fPrint ERROR "$(grep -nE 'error:|cannot |Killed' "${__IN_DIR}/config.log" | head -n 15 || true)" >&2
		fi
		fDie "full log: ${__IN_LOGFILE}"
	fi
}


# --------------------------
# @fDetectJobs
# @description Detect the number of parallel make jobs (CPU count) and store it
#   in __A_JOBS; falls back to 4.
#
# @exitcode 0 Always.

fDetectJobs() {

	if [[ "${__A_HOST_OS}" == "Darwin" ]]; then
		__A_JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
	else
		__A_JOBS="$(nproc 2>/dev/null || echo 4)"
	fi
}


# --------------------------
# @fCheckTools
# @description Verify that every required host tool is installed.
#
# @arg $@ string Tool names.
#
# @stderr Error message naming the first missing tool.
# @exitcode 0 All tools found.
# @exitcode 1 A tool is missing (script terminates via fDie).

fCheckTools() {

	local -a __IN_TOOLS=("$@")
	local __O_TOOL
	for __O_TOOL in ${__IN_TOOLS[@]+"${__IN_TOOLS[@]}"}; do
		command -v "${__O_TOOL}" >/dev/null 2>&1 || fDie "required tool not found: ${__O_TOOL}"
	done
}


# --------------------------
# @fSha256
# @description Compute the SHA-256 of a file with shasum (macOS) or sha256sum
#   (Linux).
#
# @arg $1 string File path.
#
# @stdout Hex digest.
# @exitcode 0 On success.

fSha256() {

	local __IN_FILE="$1"
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "${__IN_FILE}" | awk '{print $1}'
	else
		sha256sum "${__IN_FILE}" | awk '{print $1}'
	fi
}


# --------------------------
# @fExpectedSha
# @description Print the expected SHA-256 of this script's source tarball: the
#   --sha256 / environment override, else the hash pinned in this script when
#   the requested version is the pinned one, else nothing.
#
# @stdout Hex digest, or nothing when no hash is known.
# @exitcode 0 Always.

fExpectedSha() {

	if [[ -n "${__A_DEP_SHA256}" ]]; then
		printf '%s\n' "${__A_DEP_SHA256}"
	elif [[ "${__A_DEP_VERSION}" == "${__A_PIN_VERSION}" ]]; then
		printf '%s\n' "${__A_PIN_SHA256}"
	fi
}


# --------------------------
# @fPinLookup
# @description Look up a SHA-256 recorded on first download in the local pin
#   file (checksums.sha256 next to the script).
#
# @arg $1 string File name (without directory).
#
# @stdout Hex digest, or nothing when the file is not recorded.
# @exitcode 0 Always.

fPinLookup() {

	local __IN_FILE_NAME="$1"
	if [[ -f "${__A_PIN_FILE}" ]]; then
		awk -v F="${__IN_FILE_NAME}" '$2 == F { print $1; exit }' "${__A_PIN_FILE}"
	fi
}


# --------------------------
# @fPinRecord
# @description Record the SHA-256 of a first download in the local pin file
#   (checksums.sha256), in "sha256sum" format.
#
# @arg $1 string File name (without directory).
# @arg $2 string Hex digest.
#
# @exitcode 0 Always.

fPinRecord() {

	local __IN_FILE_NAME="$1"
	local __IN_DIGEST="$2"
	printf '%s  %s\n' "${__IN_DIGEST}" "${__IN_FILE_NAME}" >> "${__A_PIN_FILE}"
}


# --------------------------
# @fFetchUrl
# @description Download a URL to a file via a .part file. With --security only
#   HTTPS (including redirects) and TLS 1.2 or newer are allowed.
#
# @arg $1 string URL.
# @arg $2 string Destination file.
#
# @stdout Progress message (fLog).
# @stderr curl progress and errors.
# @exitcode 0 Download succeeded.
# @exitcode 1 Download failed (script terminates via fDie).

fFetchUrl() {

	local __IN_URL="$1"
	local __IN_DEST="$2"

	fLog "downloading ${__IN_URL}"
	if (( __A_SECURITY )); then
		curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
			--connect-timeout 30 --retry 3 -o "${__IN_DEST}.part" "${__IN_URL}" \
			|| fDie "download failed: ${__IN_URL}"
	else
		curl -fL --connect-timeout 30 --retry 3 -o "${__IN_DEST}.part" "${__IN_URL}" \
			|| fDie "download failed: ${__IN_URL}"
	fi
	mv "${__IN_DEST}.part" "${__IN_DEST}"
}


# --------------------------
# @fDownload
# @description Download a file (cached) and verify its SHA-256 on EVERY run,
#   cached or not. Expected hash: the argument (pinned / --sha256), else a
#   hash recorded locally on first download. A mismatching file is deleted
#   and downloaded once more before failing. With no known hash the first
#   download is recorded and reported as unverified (refused with --security).
#
# @arg $1 string URL.
# @arg $2 string Destination file.
# @arg $3 string Expected SHA-256 (empty = unknown).
#
# @stdout Verification result (fLog).
# @stderr Warnings for unverified or mismatching files.
# @exitcode 0 File present and verified (or recorded on first download).
# @exitcode 1 Download failed or hash mismatch (script terminates via fDie).

fDownload() {

	local __IN_URL="$1"
	local __IN_DEST="$2"
	local __IN_EXPECTED="$3"
	local __O_LABEL="${__IN_DEST##*/}"
	local __O_ORIGIN="pinned"
	local __O_ACTUAL
	local __O_TRY

	mkdir -p "$(dirname "${__IN_DEST}")"

	if [[ -n "${__IN_EXPECTED}" && "${__IN_EXPECTED}" == "${__A_DEP_SHA256}" ]]; then
		__O_ORIGIN="--sha256"
	fi
	if [[ -z "${__IN_EXPECTED}" ]]; then
		if (( __A_SECURITY )); then
			fDie "--hardening max: no pinned SHA-256 for ${__O_LABEL} (version ${__A_DEP_VERSION}); pass --sha256=HEX"
		fi
		__IN_EXPECTED="$(fPinLookup "${__O_LABEL}")"
		__O_ORIGIN="recorded in ${__A_PIN_FILE}"
	fi

	for __O_TRY in 1 2; do
		if [[ ! -f "${__IN_DEST}" ]]; then
			fFetchUrl "${__IN_URL}" "${__IN_DEST}"
		fi
		__O_ACTUAL="$(fSha256 "${__IN_DEST}")"

		if [[ -z "${__IN_EXPECTED}" ]]; then
			fPinRecord "${__O_LABEL}" "${__O_ACTUAL}"
			fWarn "NOT VERIFIED: no known SHA-256 for ${__O_LABEL}"
			fWarn "  recorded ${__O_ACTUAL} in ${__A_PIN_FILE}"
			fWarn "  check it against the upstream release; later runs are verified against it"
			return 0
		fi
		if [[ "${__O_ACTUAL}" == "${__IN_EXPECTED}" ]]; then
			fOk "SHA-256 verified: ${__O_LABEL} (${__O_ORIGIN})"
			return 0
		fi

		fWarn "SHA-256 mismatch for ${__O_LABEL} (try ${__O_TRY}): expected ${__IN_EXPECTED}, got ${__O_ACTUAL}"
		rm -f "${__IN_DEST}"
	done

	fDie "SHA-256 mismatch for ${__O_LABEL} after a fresh download" \
		"(expected ${__IN_EXPECTED}, got ${__O_ACTUAL})." \
		"If the upstream file legitimately changed, remove its line from" \
		"${__A_PIN_FILE} or pass --sha256=HEX"
}


# --------------------------
# @fExpandPath
# @description Expand a leading ~ in a path given as an option value (the shell
#   does not do it for --opt=~/path).
#
# @arg $1 string Path.
#
# @stdout The path with a leading ~ replaced by $HOME.
# @exitcode 0 Always.

fExpandPath() {

	local __IN_PATH="$1"
	case "${__IN_PATH}" in
		"~")   printf '%s\n' "${HOME}" ;;
		"~/"*) printf '%s\n' "${HOME}/${__IN_PATH}#\~/}" ;;
		*)     printf '%s\n' "${__IN_PATH}" ;;
	esac
}


# --------------------------
# @fSetAndroidApi
# @description Validate the Android API level (a number, 21 or higher) and
#   store it in __A_ANDROID_API.
#
# @arg $1 string API level.
#
# @stderr Error message for an invalid value.
# @exitcode 0 Valid.
# @exitcode 1 Invalid (script terminates via fDie).

fSetAndroidApi() {

	local __IN_API="$1"
	[[ "${__IN_API}" =~ ^[0-9]+$ ]] || fDie "invalid Android API level: ${__IN_API}"
	(( ${__IN_API} >= 21 )) || fDie "Android API level must be >= 21 (got ${__IN_API})"
	__A_ANDROID_API="${__IN_API}"
}


# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening:
#   off = no hardening flags; on = compiler/linker hardening flags;
#   max = on plus bounds-check traps, HTTPS-only TLS 1.2+ downloads, a
#   mandatory pinned SHA-256 and risky features disabled (the default).
#
# @arg $1 string Level: off, on or max.
#
# @stderr Error message for an unknown level.
# @exitcode 0 Valid level.
# @exitcode 1 Unknown level (script terminates via fDie).

fSetHardening() {

	local __IN_LEVEL="$1"
	case "${__IN_LEVEL}" in
		off) __A_HARDENING=0; __A_SECURITY=0 ;;
		on)  __A_HARDENING=1; __A_SECURITY=0 ;;
		max) __A_HARDENING=1; __A_SECURITY=1 ;;
		*)   fDie "--hardening must be off, on or max (got '${__IN_LEVEL}')" ;;
	esac
	__A_HARDENING_LEVEL="${__IN_LEVEL}"
}


# --------------------------
# @fInitDirs
# @description Derive the work and output directories from __A_DEP_NAME unless
#   they were given with --work / --out (build-<dep> and dist-<dep> next to
#   the script), and the download, build and log folders inside the work
#   directory.
#
# @exitcode 0 Always.

fInitDirs() {

	[[ -n "${__A_WORK_DIR}" ]] || __A_WORK_DIR="${__A_ROOT_DIR}/build-${__A_DEP_NAME}"
	[[ -n "${__A_OUT_DIR}" ]] || __A_OUT_DIR="${__A_ROOT_DIR}/dist-${__A_DEP_NAME}"
	__A_DOWNLOAD_DIR="${__A_WORK_DIR}/downloads"
	__A_BUILD_DIR="${__A_WORK_DIR}/build"
	__A_LOG_DIR="${__A_WORK_DIR}/logs"
}


# --------------------------
# @fResolvePlatforms
# @description Select every target when none was requested (Apple targets only
#   on a macOS host) and reject Apple targets on non-macOS hosts. Reads and
#   updates the __A_DO_* target flags.
#
# @stdout The selected targets when none was given (fLog).
# @stderr Warning when Apple targets are skipped; error when they were requested on a non-macOS
#   host.
# @exitcode 0 Success.
# @exitcode 1 Apple target requested on a non-macOS host (script terminates via fDie).

fResolvePlatforms() {

	if (( __A_DO_IOS + __A_DO_IOSSIM + __A_DO_MACOS + __A_DO_ANDROID_ARM64 + __A_DO_ANDROID_ARMV7 == 0 )); then
		fLog "no platform given - building all: ios ios-simulator macos android-arm64-v8a android-armeabi-v7a"
		__A_DO_IOS=1
		__A_DO_IOSSIM=1
		__A_DO_MACOS=1
		__A_DO_ANDROID_ARM64=1
		__A_DO_ANDROID_ARMV7=1
		if [[ "${__A_HOST_OS}" != "Darwin" ]]; then
			fWarn "host is ${__A_HOST_OS}, not macOS - skipping ios, ios-simulator and macos"
			__A_DO_IOS=0
			__A_DO_IOSSIM=0
			__A_DO_MACOS=0
		fi
	fi
	if (( __A_DO_IOS + __A_DO_IOSSIM + __A_DO_MACOS > 0 )) && [[ "${__A_HOST_OS}" != "Darwin" ]]; then
		fDie "ios/ios-simulator/macos can only be built on macOS"
	fi
}


# --------------------------
# @fResolveSecurity
# @description Report the active hardening level (off, on or max; max implies
#   the hardening flags).
#
# @stdout The active level (fLog).
# @stderr Warning when hardening is off (fWarn).
# @exitcode 0 Always.

fResolveSecurity() {

	if (( __A_SECURITY )); then
		__A_HARDENING=1
		fLog "hardening ${__A_HARDENING_LEVEL}: hardening flags, bounds traps," \
			"HTTPS-only + pinned SHA-256 downloads, risky features off"
	elif (( __A_HARDENING )); then
		fLog "hardening ${__A_HARDENING_LEVEL}: compiler/linker hardening flags"
	else
		fWarn "hardening off: no hardening flags"
	fi
}


# --------------------------
# @fFlagSupported
# @description Test whether the current target compiler accepts a group of
#   flags by compiling an empty program with warnings about unknown or
#   unused options turned into errors.
#
# @arg $@ string Flags to test together.
#
# @exitcode 0 Supported.
# @exitcode 1 Not supported.

fFlagSupported() {

	local -a __IN_FLAGS=("$@")
	local __O_TMP="${__A_WORK_DIR}/flagtest"
	local -a __O_CC_WORDS

	mkdir -p "${__O_TMP}"
	printf 'int main(void) { return 0; }\n' > "${__O_TMP}/t.c"
	read -r -a __O_CC_WORDS <<< "${__A_T_CC}"
	# shellcheck disable=SC2086
	"${__O_CC_WORDS[@]}" ${__A_T_CFLAGS} ${__IN_FLAGS[@]+"${__IN_FLAGS[@]}"} \
		-Werror=unused-command-line-argument -Werror=unknown-warning-option \
		-c "${__O_TMP}/t.c" -o "${__O_TMP}/t.o" >/dev/null 2>&1
}


# --------------------------
# @fFortifyLevel
# @description Pick the highest _FORTIFY_SOURCE level for the current target:
#   3 needs __builtin_dynamic_object_size in the compiler and the SDK's
#   <string.h> must build with it; otherwise 2.
#
# @stdout 3, 2 or nothing (not supported at all).
# @exitcode 0 Always.

fFortifyLevel() {

	local __O_TMP="${__A_WORK_DIR}/flagtest"
	local __O_LEVEL
	local -a __O_CC_WORDS

	mkdir -p "${__O_TMP}"
	cat > "${__O_TMP}/fortify.c" <<'EOF'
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
	read -r -a __O_CC_WORDS <<< "${__A_T_CC}"

	for __O_LEVEL in 3 2; do
		if [[ "${__O_LEVEL}" == "2" ]]; then
			# level 2 does not need the dynamic builtin
			printf '#include <string.h>\nint fortify_test(char *d, const char *s, size_t n) { memcpy(d, s, n); return (int) strlen(d); }\n' \
				> "${__O_TMP}/fortify.c"
		fi
		# shellcheck disable=SC2086
		if "${__O_CC_WORDS[@]}" ${__A_T_CFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE="${__O_LEVEL}" \
				-Werror -c "${__O_TMP}/fortify.c" -o "${__O_TMP}/fortify.o" >/dev/null 2>&1; then
			printf '%s\n' "${__O_LEVEL}"
			return 0
		fi
	done
}


# --------------------------
# @fApplyHardening
# @description Append the hardening (and --security) flags that the current
#   target compiler accepts to __A_T_CFLAGS / __A_T_LDFLAGS. Groups joined
#   with "@" are tested and added together. Does nothing with --hardening off.
#
# @stdout The flags that were added (fLog).
# @stderr The flags that were skipped as unsupported (fWarn).
# @exitcode 0 Always.

fApplyHardening() {

	local __O_LIST
	local __O_GROUP
	local __O_FLAGS
	local __O_ADDED=""
	local __O_SKIPPED=""
	local __O_FORTIFY

	(( __A_HARDENING )) || return 0

	__O_FORTIFY="$(fFortifyLevel)"
	if [[ -n "${__O_FORTIFY}" ]]; then
		__A_T_CFLAGS="${__A_T_CFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=${__O_FORTIFY}"
		__O_ADDED="${__O_ADDED} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=${__O_FORTIFY}"
	else
		__O_SKIPPED="${__O_SKIPPED} -D_FORTIFY_SOURCE"
	fi

	__O_LIST="-fstack-protector-strong"
	__O_LIST="${__O_LIST} -fstack-clash-protection"
	__O_LIST="${__O_LIST} -ftrivial-auto-var-init=zero"
	__O_LIST="${__O_LIST} -Wformat@-Wformat-security"
	if [[ "${__A_T_PLATFORM}" == "android" && "${__A_T_ABI}" == "arm64-v8a" ]]; then
		__O_LIST="${__O_LIST} -mbranch-protection=standard"
	fi
	if (( __A_SECURITY )); then
		# out-of-bounds array access traps instead of corrupting memory;
		# trap mode needs no sanitizer runtime in the final app
		__O_LIST="${__O_LIST} -fsanitize=bounds@-fsanitize-trap=bounds"
	fi

	for __O_GROUP in ${__O_LIST}; do
		__O_FLAGS="${__O_GROUP//@/ }"
		# shellcheck disable=SC2086
		if fFlagSupported ${__O_FLAGS}; then
			__A_T_CFLAGS="${__A_T_CFLAGS} ${__O_FLAGS}"
			__O_ADDED="${__O_ADDED} ${__O_FLAGS}"
		else
			__O_SKIPPED="${__O_SKIPPED} ${__O_FLAGS}"
		fi
	done

	if [[ "${__A_T_PLATFORM}" == "android" ]]; then
		__A_T_LDFLAGS="${__A_T_LDFLAGS} -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack"
		__O_ADDED="${__O_ADDED} -Wl,-z,relro,-z,now,-z,noexecstack"
	fi

	fLog "[${__A_T_NAME}] hardening flags:${__O_ADDED}"
	if [[ -n "${__O_SKIPPED}" ]]; then
		fWarn "[${__A_T_NAME}] not supported by this compiler, skipped:${__O_SKIPPED}"
	fi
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
# @fApplyFuzzing
# @description With --fuzzing on, append the fuzzing flags of the current
#   target (fFuzzFlags) to __A_T_CFLAGS.
#   @noargs
#
# @stdout The selected flags (fLog).
# @stderr Error when the mode is not supported for this target.
# @exitcode 0 Success or --fuzzing off.
# @exitcode 1 Mode not supported (script terminates via fDie).

fApplyFuzzing() {

	local -a __O_CC_WORDS=()
	[[ "${__A_FUZZING}" == "on" ]] || return 0
	read -r -a __O_CC_WORDS <<< "${__A_T_CC}"
	# shellcheck disable=SC2086  # CFLAGS is a flag list
	fFuzzFlags "${__A_T_NAME}" "${__O_CC_WORDS[@]}" ${__A_T_CFLAGS}
	__A_T_CFLAGS="${__A_T_CFLAGS} ${__A_FUZZ_CFLAGS}"
}


# ---------------------------------------------------------------------------
# Toolchains
# ---------------------------------------------------------------------------

# --------------------------
# @fSetupAppleTarget
# @description Fill the __A_T_* target description for an Apple arm64 target:
#   SDK, compiler (target flags live in CC itself), binutils, flags and the
#   install prefix <out>/<platform> (no architecture subfolder).
#
# @arg $1 string Platform: ios | iossim | macos.
#
# @stdout Hardening flags (fApplyHardening).
# @stderr Error message for an unknown platform or a missing SDK.
# @exitcode 0 Success.
# @exitcode 1 Unknown platform or SDK missing (script terminates via fDie).

fSetupAppleTarget() {

	local __IN_PLATFORM="$1"
	local __O_SDK_NAME
	local __O_MIN_FLAG
	local __O_SUBDIR="${__IN_PLATFORM}"

	case "${__IN_PLATFORM}" in
		ios)
			__O_SDK_NAME="iphoneos"
			__A_T_MIN_VERSION="${__A_IOS_MIN}"
			__O_MIN_FLAG="-miphoneos-version-min=${__A_IOS_MIN}"
			;;
		iossim)
			# iOS Simulator, arm64 only (Apple Silicon Macs)
			__O_SDK_NAME="iphonesimulator"
			__A_T_MIN_VERSION="${__A_IOS_MIN}"
			__O_MIN_FLAG="-mios-simulator-version-min=${__A_IOS_MIN}"
			__O_SUBDIR="ios-simulator"
			;;
		macos)
			__O_SDK_NAME="macosx"
			__A_T_MIN_VERSION="${__A_MACOS_MIN}"
			__O_MIN_FLAG="-mmacosx-version-min=${__A_MACOS_MIN}"
			;;
		*)
			fDie "unknown Apple platform: ${__IN_PLATFORM}"
			;;
	esac

	__A_T_SDK_PATH="$(xcrun --sdk "${__O_SDK_NAME}" --show-sdk-path)" \
		|| fDie "SDK not found: ${__O_SDK_NAME}"

	__A_T_NAME="${__O_SUBDIR}"
	__A_T_PLATFORM="${__IN_PLATFORM}"
	__A_T_SUBDIR="${__O_SUBDIR}"
	__A_T_HOST="aarch64-apple-darwin"
	__A_T_CC_BIN="$(xcrun --sdk "${__O_SDK_NAME}" -f clang)"
	# Target flags live in CC itself: some configure checks run the compiler /
	# preprocessor with CPPFLAGS only (no CFLAGS), which would lose the SDK.
	__A_T_CC="${__A_T_CC_BIN} -arch arm64 -isysroot ${__A_T_SDK_PATH} ${__O_MIN_FLAG}"
	__A_T_CFLAGS="-O2 -fPIC"
	__A_T_LDFLAGS=""
	__A_T_AR="$(xcrun --sdk "${__O_SDK_NAME}" -f ar)"
	__A_T_RANLIB="$(xcrun --sdk "${__O_SDK_NAME}" -f ranlib)"
	__A_T_NM="$(xcrun --sdk "${__O_SDK_NAME}" -f nm)"
	__A_T_ABI="arm64"
	__A_T_API=""
	__A_T_PREFIX="${__A_OUT_DIR}/${__A_T_SUBDIR}"
	fApplyHardening
	fApplyFuzzing
}


# --------------------------
# @fFindNdk
# @description Locate the Android NDK and store it in __A_NDK_DIR: the --ndk
#   directory when given, otherwise the newest NDK under $ANDROID_HOME/ndk
#   (or $ANDROID_HOME/ndk-bundle).
#
# @stdout The NDK in use (fLog).
# @stderr Error message when no NDK can be found.
# @exitcode 0 NDK found, __A_NDK_DIR set.
# @exitcode 1 NDK not found (script terminates via fDie).

fFindNdk() {

	if [[ -n "${__A_NDK_DIR}" ]]; then
		[[ -d "${__A_NDK_DIR}" ]] || fDie "NDK directory (--ndk) does not exist: ${__A_NDK_DIR}"
		return 0
	fi

	[[ -n "${ANDROID_HOME:-}" ]] || fDie "no --ndk given and ANDROID_HOME is not set"

	if [[ -d "${ANDROID_HOME}/ndk" ]]; then
		__A_NDK_DIR="$(find "${ANDROID_HOME}/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
	fi
	if [[ -z "${__A_NDK_DIR}" && -d "${ANDROID_HOME}/ndk-bundle" ]]; then
		__A_NDK_DIR="${ANDROID_HOME}/ndk-bundle"
	fi

	[[ -n "${__A_NDK_DIR}" ]] || fDie "no NDK found in ${ANDROID_HOME}/ndk"
	fLog "using NDK: ${__A_NDK_DIR}"
}


# --------------------------
# @fNdkToolchainDir
# @description Print the NDK's prebuilt LLVM toolchain directory for this host
#   (darwin-x86_64 is a universal binary, also on Apple Silicon).
#
# @stdout Toolchain directory.
# @stderr Error message for an unsupported host or a missing toolchain.
# @exitcode 0 Success.
# @exitcode 1 Unsupported host or toolchain missing (script terminates via fDie).

fNdkToolchainDir() {

	local __O_TAG
	local __O_DIR

	case "${__A_HOST_OS}" in
		Darwin) __O_TAG="darwin-x86_64" ;;
		Linux)  __O_TAG="linux-x86_64" ;;
		*)      fDie "unsupported host for Android NDK: ${__A_HOST_OS}" ;;
	esac

	__O_DIR="${__A_NDK_DIR}/toolchains/llvm/prebuilt/${__O_TAG}"
	[[ -d "${__O_DIR}" ]] || fDie "NDK toolchain not found: ${__O_DIR}"
	printf '%s\n' "${__O_DIR}"
}


# --------------------------
# @fSetupAndroidTarget
# @description Fill the __A_T_* target description for one Android ABI: NDK
#   clang for the API level, LLVM binutils, flags and the install prefix
#   <out>/android/<abi>.
#
# @arg $1 string ABI: arm64-v8a | armeabi-v7a.
#
# @stdout Hardening flags (fApplyHardening).
# @stderr Error message for an unknown ABI or a missing compiler.
# @exitcode 0 Success.
# @exitcode 1 Unknown ABI or compiler missing (script terminates via fDie).

fSetupAndroidTarget() {

	local __IN_ABI="$1"
	local __O_TC
	local __O_CLANG_TRIPLE
	local __O_EXTRA_CFLAGS=""

	__O_TC="$(fNdkToolchainDir)"

	case "${__IN_ABI}" in
		arm64-v8a)
			__A_T_HOST="aarch64-linux-android"
			__O_CLANG_TRIPLE="aarch64-linux-android"
			;;
		armeabi-v7a)
			__A_T_HOST="arm-linux-androideabi"
			__O_CLANG_TRIPLE="armv7a-linux-androideabi"
			__O_EXTRA_CFLAGS=" -mthumb"
			;;
		*)
			fDie "unknown Android ABI: ${__IN_ABI}"
			;;
	esac

	__A_T_NAME="android-${__IN_ABI}"
	__A_T_PLATFORM="android"
	__A_T_SUBDIR="android/${__IN_ABI}"
	__A_T_CC_BIN="${__O_TC}/bin/${__O_CLANG_TRIPLE}${__A_ANDROID_API}-clang"
	__A_T_CC="${__A_T_CC_BIN}"
	__A_T_CFLAGS="-O2 -fPIC -DANDROID${__O_EXTRA_CFLAGS}"
	__A_T_LDFLAGS=""
	__A_T_AR="${__O_TC}/bin/llvm-ar"
	__A_T_RANLIB="${__O_TC}/bin/llvm-ranlib"
	__A_T_NM="${__O_TC}/bin/llvm-nm"
	__A_T_SDK_PATH=""
	__A_T_MIN_VERSION=""
	__A_T_ABI="${__IN_ABI}"
	__A_T_API="${__A_ANDROID_API}"
	__A_T_PREFIX="${__A_OUT_DIR}/${__A_T_SUBDIR}"

	[[ -x "${__A_T_CC_BIN}" ]] \
		|| fDie "compiler not found: ${__A_T_CC_BIN} (API ${__A_ANDROID_API} supported by this NDK?)"
	fApplyHardening
	fApplyFuzzing
}


# --------------------------
# @fClean
# @description Remove the work and output directories.
#
# @stdout What is being removed (fLog).
# @exitcode 0 Always.

fClean() {

	fLog "removing ${__A_WORK_DIR} and ${__A_OUT_DIR}"
	rm -rf "${__A_WORK_DIR}" "${__A_OUT_DIR}"
}


# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

# --------------------------
# @fCheckExclusive
# @description Fail if an exclusive feature (ISAM / JSON) is already set.
#
# @arg $1 string Current value of the feature (empty if unset)
# @arg $2 string Option group label for errors (e.g. "--bdb/--lmdb")
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 Not set yet
# @exitcode 1 Already set

fCheckExclusive() {

	local __IN_CURRENT="$1"
	local __IN_GROUP="$2"
	[[ -z "${__IN_CURRENT}" ]] || fDie "only one of ${__IN_GROUP} may be given"
}


# --------------------------
# @fAbsDepDir
# @description Make a dependency folder absolute; it must exist.
#
# @arg $1 string Option name (for errors)
# @arg $2 string Directory
#
# @stdout Absolute path
# @exitcode 0 Exists
# @exitcode 1 Missing

fAbsDepDir() {

	local __IN_OPTION="$1"
	local __IN_DIR="$2"
	[[ -d "${__IN_DIR}" ]] || fDie "--${__IN_OPTION}: folder not found: ${__IN_DIR}"
	(cd "${__IN_DIR}" && pwd)
}


# --------------------------
# @fCheckDepForPlatforms
# @description Check a dependency folder has include/ and lib/<library> for
#   every platform that will be built, before anything is compiled.
#
# @arg $1 string Dependency name
# @arg $2 string Dependency root folder
# @arg $3 string Library file expected in lib/ (e.g. libgmp.a)
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 All present
# @exitcode 1 Something missing

fCheckDepForPlatforms() {

	local __IN_NAME="$1"
	local __IN_ROOT="$2"
	local __IN_LIB="$3"
	local __O_SUB
	local __O_SUBS=""

	if (( __A_DO_IOS )); then __O_SUBS="${__O_SUBS} ios"; fi
	if (( __A_DO_IOSSIM )); then __O_SUBS="${__O_SUBS} ios-simulator"; fi
	if (( __A_DO_MACOS )); then __O_SUBS="${__O_SUBS} macos"; fi
	if (( __A_DO_ANDROID_ARM64 )); then __O_SUBS="${__O_SUBS} android/arm64-v8a"; fi
	if (( __A_DO_ANDROID_ARMV7 )); then __O_SUBS="${__O_SUBS} android/armeabi-v7a"; fi

	for __O_SUB in ${__O_SUBS}; do
		[[ -d "${__IN_ROOT}/${__O_SUB}/include" ]] \
			|| fDie "--${__IN_NAME}: missing ${__IN_ROOT}/${__O_SUB}/include"
		[[ -f "${__IN_ROOT}/${__O_SUB}/lib/${__IN_LIB}" ]] \
			|| fDie "--${__IN_NAME}: missing ${__IN_ROOT}/${__O_SUB}/lib/${__IN_LIB}"
	done
}


# --------------------------
# @fValidateDeps
# @description Validate dependency parameters: GMP is required, every given
#   folder must exist and cover all selected platforms.
#
# @stderr Warnings and errors (fWarn / fDie).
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


# --------------------------
# @fCheckDepPrefix
# @description Check that a dependency prefix for the current target exists.
#
# @arg $1 string Dependency name
# @arg $2 string Prefix directory
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 Present
# @exitcode 1 Missing

fCheckDepPrefix() {

	local __IN_DEP_NAME="$1"
	local __IN_PREFIX="$2"
	[[ -d "${__IN_PREFIX}/include" && -d "${__IN_PREFIX}/lib" ]] \
		|| fDie "${__IN_DEP_NAME} for ${__A_T_NAME} not found (expected ${__IN_PREFIX}/include and ${__IN_PREFIX}/lib)"
}


# --------------------------
# @fCheckConfigureOption
# @description Make sure this GnuCOBOL's configure knows a --with-<name> option.
#
# @arg $1 string GnuCOBOL source directory
# @arg $2 string Option name (db, lmdb, xml2, json)
#
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 Supported
# @exitcode 1 Not supported

fCheckConfigureOption() {

	local __IN_SRC_DIR="$1"
	local __IN_OPTION="$2"
	local __O_HELP
	__O_HELP="$(cd "${__IN_SRC_DIR}" && ./configure --help)"
	grep -qE -- "--with(out)?-${__IN_OPTION}([^a-z0-9-]|$)" <<< "${__O_HELP}" \
		|| fDie "GnuCOBOL ${__A_DEP_VERSION} configure has no --with-${__IN_OPTION} option"
}

# ---------------------------------------------------------------------------
# GnuCOBOL build steps
# ---------------------------------------------------------------------------


# --------------------------
# @fPatchNoSystem
# @description Replace system() calls in libcob with a stub returning -1, so
#   CALL "SYSTEM" cannot run shell commands. Needed on iOS device and
#   simulator (system() is unavailable) and everywhere with --security. Called
#   after configure, so configure runs with unchanged flags. Member calls
#   (ptr->system( / obj.system() are not touched.
#
# @arg $1 string GnuCOBOL source directory
#
# @exitcode 0 Success

fPatchNoSystem() {

	local __IN_SRC="$1"
	local __O_FILE
	local __O_TMP

	while IFS= read -r __O_FILE; do
		__O_TMP="${__O_FILE}.ios"
		{
			printf '/* added by build-gnucobol.sh: system() disabled (iOS / --security) */\n'
			printf 'static int cob_ios_no_system (const char *cmd) { (void) cmd; return -1; }\n'
			perl -pe 's/(?<![A-Za-z0-9_.>])system(\s*)\(/cob_ios_no_system$1(/g' "${__O_FILE}"
		} > "${__O_TMP}"
		mv "${__O_TMP}" "${__O_FILE}"
	done < <(grep -lE '(^|[^A-Za-z0-9_.>])system[[:space:]]*\(' "${__IN_SRC}"/libcob/*.c || true)
}


# --------------------------
# @fBuildLibcob
# @description Configure GnuCOBOL with the selected features and build/install
#   only the runtime (libcob) as a static library.
#
# @arg $1 string GnuCOBOL source directory
# @arg $2 string Log file
#
# @stdout Progress messages (fLog).
# @exitcode 0 Success

fBuildLibcob() {

	local __IN_SRC="$1"
	local __IN_LOGFILE="$2"
	local __O_GMP_P="${__A_GMP_DIR}/${__A_T_SUBDIR}"
	local __O_CPPFLAGS="-I${__O_GMP_P}/include"
	local __O_LDFLAGS="-L${__O_GMP_P}/lib"
	local __O_P
	local __O_XML_LIBS
	local -a __O_CONF_ARGS

	fCheckDepPrefix gmp "${__O_GMP_P}"

	__O_CONF_ARGS=(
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
		GMP_CFLAGS="-I${__O_GMP_P}/include"
		GMP_LIBS="-L${__O_GMP_P}/lib -lgmp"
	)

	# --- ISAM
	case "${__A_ISAM}" in
		bdb)
			__O_P="${__A_ISAM_DIR}/${__A_T_SUBDIR}"
			fCheckDepPrefix bdb "${__O_P}"
			fCheckConfigureOption "${__IN_SRC}" db
			__O_CONF_ARGS+=(
				--with-db
				BDB_CFLAGS="-I${__O_P}/include"
				BDB_LIBS="-L${__O_P}/lib -ldb"
			)
			__O_CPPFLAGS="${__O_CPPFLAGS} -I${__O_P}/include"
			__O_LDFLAGS="${__O_LDFLAGS} -L${__O_P}/lib"
			;;
		lmdb)
			__O_P="${__A_ISAM_DIR}/${__A_T_SUBDIR}"
			fCheckDepPrefix lmdb "${__O_P}"
			fCheckConfigureOption "${__IN_SRC}" lmdb
			__O_CONF_ARGS+=( --without-db --with-lmdb )
			__O_CPPFLAGS="${__O_CPPFLAGS} -I${__O_P}/include"
			__O_LDFLAGS="${__O_LDFLAGS} -L${__O_P}/lib"
			;;
		*)
			__O_CONF_ARGS+=( --without-db )
			;;
	esac

	# --- XML
	case "${__A_XML}" in
		libxml2)
			__O_P="${__A_XML_DIR}/${__A_T_SUBDIR}"
			fCheckDepPrefix libxml2 "${__O_P}"
			fCheckConfigureOption "${__IN_SRC}" xml2
			__O_XML_LIBS="-L${__O_P}/lib -lxml2 -lm"
			if [[ "${__A_T_PLATFORM}" != "android" ]]; then
				__O_XML_LIBS="${__O_XML_LIBS} -liconv"
			fi
			__O_CONF_ARGS+=(
				--with-xml2
				XML2_CFLAGS="-I${__O_P}/include/libxml2"
				XML2_LIBS="${__O_XML_LIBS}"
			)
			;;
		*)
			__O_CONF_ARGS+=( --without-xml2 )
			;;
	esac

	# --- JSON
	case "${__A_JSON}" in
		cjson)
			__O_P="${__A_JSON_DIR}/${__A_T_SUBDIR}"
			fCheckDepPrefix cjson "${__O_P}"
			fCheckConfigureOption "${__IN_SRC}" json
			__O_CONF_ARGS+=(
				--with-json=cjson
				CJSON_CFLAGS="-I${__O_P}/include -I${__O_P}/include/cjson"
				CJSON_LIBS="-L${__O_P}/lib -lcjson"
			)
			__O_CPPFLAGS="${__O_CPPFLAGS} -I${__O_P}/include"
			__O_LDFLAGS="${__O_LDFLAGS} -L${__O_P}/lib"
			;;
		json-c)
			__O_P="${__A_JSON_DIR}/${__A_T_SUBDIR}"
			fCheckDepPrefix json-c "${__O_P}"
			fCheckConfigureOption "${__IN_SRC}" json
			__O_CONF_ARGS+=(
				--with-json=json-c
				JSON_C_CFLAGS="-I${__O_P}/include -I${__O_P}/include/json-c"
				JSON_C_LIBS="-L${__O_P}/lib -ljson-c"
			)
			__O_CPPFLAGS="${__O_CPPFLAGS} -I${__O_P}/include"
			__O_LDFLAGS="${__O_LDFLAGS} -L${__O_P}/lib"
			;;
		*)
			__O_CONF_ARGS+=( --without-json )
			;;
	esac

	__O_CONF_ARGS+=(
		CPPFLAGS="${__O_CPPFLAGS}"
		LDFLAGS="${__A_T_LDFLAGS} ${__O_LDFLAGS}"
	)

	fLog "[${__A_T_NAME}] configuring GnuCOBOL ${__A_DEP_VERSION} (isam=${__A_ISAM:-none} xml=${__A_XML:-none} json=${__A_JSON:-none})"
	fRun "${__IN_SRC}" "${__IN_LOGFILE}" ./configure "${__O_CONF_ARGS[@]}"

	if [[ "${__A_T_PLATFORM}" == "ios" || "${__A_T_PLATFORM}" == "iossim" ]] || (( __A_SECURITY )); then
		fPatchNoSystem "${__IN_SRC}"
	fi

	# Only the runtime library is needed on device; cobc stays on the host.
	fLog "[${__A_T_NAME}] building libcob"
	fRun "${__IN_SRC}" "${__IN_LOGFILE}" make -C libcob -j"${__A_JOBS}"
	fRun "${__IN_SRC}" "${__IN_LOGFILE}" make -C libcob install

	if [[ -f "${__IN_SRC}/libcob.h" ]]; then
		install -m 0644 "${__IN_SRC}/libcob.h" "${__A_T_PREFIX}/include/libcob.h"
	fi
}


# --------------------------
# @fVerifyStaticOnly
# @description Check that a target's output holds ONLY static libraries and
#   headers: every file must be lib/*.a (a real "!<arch>" archive) or a
#   header under include/ (.h, .hpp, .hh, .inc, .def). Shared libraries
#   (.so, .dylib), frameworks, .la/.pc/CMake files or anything else stop the
#   build. At least one static library must exist.
#
# @arg $1 string Install prefix of the target.
#
# @stdout Summary line (fOk).
# @stderr The offending files (fDie).
# @exitcode 0 Static libraries and headers only.
# @exitcode 1 Anything else found, or no static library (script terminates via fDie).

fVerifyStaticOnly() {

	local __IN_PREFIX="$1"
	local __O_FILE __O_REL __O_BAD="" __O_LIBS=0 __O_HDRS=0
	while IFS= read -r __O_FILE; do
		__O_REL="${__O_FILE#"${__IN_PREFIX}"/}"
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
		|| fDie "[${__A_T_NAME}] output must hold only static libraries and headers, found:${__O_BAD}"
	(( __O_LIBS > 0 )) || fDie "[${__A_T_NAME}] no static library (lib/*.a) in ${__IN_PREFIX}"
	fOk "[${__A_T_NAME}] static only: static libraries ${__O_LIBS}, headers ${__O_HDRS}"
}


# --------------------------
# @fBuildTarget
# @description Full GnuCOBOL build for the current target: extract a fresh source
#   tree, configure and build libcob (fBuildLibcob), then keep only the static
#   library and headers.
#
# @stdout Progress messages (fLog).
# @stderr Log tail and errors when a step fails.
# @exitcode 0 Success.
# @exitcode 1 Build failure (script terminates via fDie).

fBuildTarget() {

	local __O_SRC_ROOT="${__A_BUILD_DIR}/${__A_T_NAME}"
	local __O_LOGFILE="${__A_LOG_DIR}/${__A_T_NAME}.log"

	rm -rf "${__O_SRC_ROOT}" "${__A_T_PREFIX}"
	mkdir -p "${__O_SRC_ROOT}" "${__A_T_PREFIX}" "${__A_LOG_DIR}"
	: > "${__O_LOGFILE}"

	fLog "[${__A_T_NAME}] extracting GnuCOBOL"
	tar -xf "${__A_DOWNLOAD_DIR}/${__A_TARBALL}" -C "${__O_SRC_ROOT}"

	fBuildLibcob "${__O_SRC_ROOT}/${__A_SRC_DIRNAME}" "${__O_LOGFILE}"

	# Keep only the static library and headers
	rm -rf "${__A_T_PREFIX}/share" "${__A_T_PREFIX}/bin" "${__A_T_PREFIX}/lib/pkgconfig"
	rm -f "${__A_T_PREFIX}"/lib/*.la

	fVerifyStaticOnly "${__A_T_PREFIX}"
	fOk "[${__A_T_NAME}] done -> ${__A_T_PREFIX}"
}


# --------------------------
# @fBuildApple
# @description Build one Apple platform: set up the toolchain, then run the
#   full build for it.
#
# @arg $1 string Platform: ios | iossim | macos.
#
# @stdout Progress messages.
# @stderr Warnings and errors.
# @exitcode 0 Success.
# @exitcode 1 Toolchain or build failure (script terminates via fDie).

fBuildApple() {

	local __IN_PLATFORM="$1"
	fCheckTools xcrun
	fSetupAppleTarget "${__IN_PLATFORM}"
	fBuildTarget
}


# --------------------------
# @fBuildAndroid
# @description Build the selected Android ABIs (arm64-v8a, armeabi-v7a), each
#   into <out>/android/<abi>.
#
# @stdout Progress messages.
# @stderr Warnings and errors.
# @exitcode 0 Success.
# @exitcode 1 NDK, toolchain or build failure (script terminates via fDie).

fBuildAndroid() {

	fFindNdk
	if (( __A_DO_ANDROID_ARM64 )); then
		fSetupAndroidTarget arm64-v8a
		fBuildTarget
	fi
	if (( __A_DO_ANDROID_ARMV7 )); then
		fSetupAndroidTarget armeabi-v7a
		fBuildTarget
	fi
}


# --------------------------
# @fPrintSummary
# @description Print which libraries to link, in order, per target.
#
# @stdout Link summary
# @exitcode 0 Always

fPrintSummary() {

	local __O_LIBS="libcob.a"
	local __O_SYS=""

	case "${__A_ISAM}" in
		bdb)  __O_LIBS="${__O_LIBS}  libdb.a" ;;
		lmdb) __O_LIBS="${__O_LIBS}  liblmdb.a" ;;
	esac
	if [[ -n "${__A_XML}" ]]; then
		__O_LIBS="${__O_LIBS}  libxml2.a"
		__O_SYS=" (+ -liconv on iOS/macOS)"
	fi
	case "${__A_JSON}" in
		cjson)  __O_LIBS="${__O_LIBS}  libcjson.a" ;;
		json-c) __O_LIBS="${__O_LIBS}  libjson-c.a" ;;
	esac
	__O_LIBS="${__O_LIBS}  libgmp.a"

	fLog "link in this order: ${__O_LIBS}"
	fLog "system libs: Android -lm -ldl${__O_SYS}"
	fLog "libcob: ${__A_OUT_DIR}"
	fLog "gmp:    ${__A_GMP_DIR}"
	if [[ -n "${__A_ISAM}" ]]; then fLog "${__A_ISAM}: ${__A_ISAM_DIR}"; fi
	if [[ -n "${__A_XML}" ]]; then fLog "${__A_XML}: ${__A_XML_DIR}"; fi
	if [[ -n "${__A_JSON}" ]]; then fLog "${__A_JSON}: ${__A_JSON_DIR}"; fi
	fOk "$(find "${__A_OUT_DIR}" -name '*.a' -print | LC_ALL=C sort)"
}


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

# --------------------------
# @fUsage
# @description Print the command-line help: targets and options.
#
# @stdout Usage text.
# @exitcode 0 Always.

fUsage() {

	printf 'Usage: %s [targets] [clean] --gmp DIR [options]\n' "$(basename "$0")"
	printf '  Targets (no target, or "all" = every target this host can build):\n'
	printf '    ios                  iOS device arm64            -> <out>/ios\n'
	printf '    ios-simulator        iOS Simulator arm64         -> <out>/ios-simulator   (alias: iossim)\n'
	printf '    macos                macOS arm64                 -> <out>/macos\n'
	printf '    android              both Android ABIs below\n'
	printf '    android-arm64-v8a    Android arm64-v8a           -> <out>/android/arm64-v8a\n'
	printf '    android-armeabi-v7a  Android armeabi-v7a         -> <out>/android/armeabi-v7a\n'
	printf '    clean                remove the work and output directories\n'
	printf '  Options (value given as "--opt VALUE" or "--opt=VALUE"):\n'
	printf '    --out DIR      output directory (default: dist-%s next to this script)\n' "${__A_DEP_NAME}"
	printf '    --work DIR     work directory   (default: build-%s next to this script)\n' "${__A_DEP_NAME}"
	printf '    --ndk DIR      Android NDK (default: newest in $ANDROID_HOME/ndk)\n'
	printf '    --api N        Android API level (default 30)\n'
	printf '    --hardening L  off | on | max (default: max)\n'
	printf '                   on  = compiler/linker hardening flags (FORTIFY, stack protector, ...)\n'
	printf '                   max = on + bounds traps, HTTPS-only, pinned hash required,\n'
	printf '                   CALL "SYSTEM" disabled on all platforms\n'
	printf '    --fuzzing V    on | off (default: off); on = sanitizers + libFuzzer coverage\n'
	printf '                   (-fsanitize=fuzzer-no-link,...), hardening switched off\n'
	printf '    --fuzz-mode M  with --fuzzing on: asan (default) = address,undefined;\n'
	printf '                   msan = memory,undefined; tsan = thread (own build)\n'
	printf '    --sha256 HEX   expected SHA-256 of the GnuCOBOL tarball (default: pinned)\n'
	printf '  Dependencies (a feature is enabled only when its folder is given):\n'
	printf '    --gmp DIR      GMP (required)\n'
	printf '    --bdb DIR      Berkeley DB -> indexed files (or --lmdb)\n'
	printf '    --lmdb DIR     LMDB        -> indexed files (or --bdb)\n'
	printf '    --libxml2 DIR  libxml2     -> XML support\n'
	printf '    --cjson DIR    cJSON       -> JSON support (or --json-c)\n'
	printf '    --json-c DIR   json-c      -> JSON support (or --cjson)\n'
	printf '    dependency DIR layout: DIR/<ios|ios-simulator|macos|android/<abi>>/{include,lib}\n'
}


# --------------------------
# @fMain
# @description Entry point: parse targets and options, resolve the target list,
#   download and verify the sources, then build every selected target.
#
# @arg $@ string Targets and options (see fUsage).
#
# @stdout Progress messages and the list of built libraries.
# @stderr Warnings and errors (fWarn / fDie).
# @exitcode 0 All requested targets built (or help printed / clean done).
# @exitcode 1 Any failure (script terminates via fDie).

fMain() {

	local -a __IN_ARGS=("$@")
	local __O_ARG
	local __O_VALUE
	local __O_DO_CLEAN=0
	local __O_ALL=0
	local __O_I=0

	while (( __O_I < ${#__IN_ARGS[@]} )); do
		__O_ARG="${__IN_ARGS[__O_I]}"
		__O_VALUE=""
		case "${__O_ARG}" in
			--*=*)
				__O_VALUE="${__O_ARG#*=}"
				__O_ARG="${__O_ARG%=*}"
				;;
			--api|--out|--work|--ndk|--sha256|--hardening|--fuzzing|--fuzz-mode|--gmp|--bdb|--lmdb|--libxml2|--cjson|--json-c)
				(( __O_I + 1 < ${#__IN_ARGS[@]} )) || fDie "${__O_ARG} needs a value"
				__O_I=$(( __O_I + 1 ))
				__O_VALUE="${__IN_ARGS[__O_I]}"
				;;
		esac
		case "${__O_ARG}" in
			--api|--out|--work|--ndk|--sha256|--hardening|--fuzzing|--fuzz-mode|--gmp|--bdb|--lmdb|--libxml2|--cjson|--json-c)
				[[ -n "${__O_VALUE}" ]] || fDie "${__O_ARG} needs a value"
				;;
		esac
		case "${__O_ARG}" in
			all)                    __O_ALL=1 ;;
			ios)                    __A_DO_IOS=1 ;;
			ios-simulator|iossim)   __A_DO_IOSSIM=1 ;;
			macos)                  __A_DO_MACOS=1 ;;
			android)                __A_DO_ANDROID_ARM64=1; __A_DO_ANDROID_ARMV7=1 ;;
			android-arm64-v8a|arm64-v8a)     __A_DO_ANDROID_ARM64=1 ;;
			android-armeabi-v7a|armeabi-v7a) __A_DO_ANDROID_ARMV7=1 ;;
			clean)        __O_DO_CLEAN=1 ;;
			--api)        fSetAndroidApi "${__O_VALUE}" ;;
			--out)        __A_OUT_DIR="$(fExpandPath "${__O_VALUE}")" ;;
			--work)       __A_WORK_DIR="$(fExpandPath "${__O_VALUE}")" ;;
			--ndk)        __A_NDK_DIR="$(fExpandPath "${__O_VALUE}")" ;;
			--sha256)     __A_DEP_SHA256="${__O_VALUE}" ;;
			--hardening)  fSetHardening "${__O_VALUE}" ;;
			--security)   fSetHardening max ;;
			--fuzzing)    fSetFuzzing "${__O_VALUE}" ;;
			--fuzz-mode)  fSetFuzzMode "${__O_VALUE}" ;;
			--gmp)        __A_GMP_DIR="$(fExpandPath "${__O_VALUE}")" ;;
			--bdb)
				fCheckExclusive "${__A_ISAM}" "--bdb/--lmdb"
				__A_ISAM="bdb"
				__A_ISAM_DIR="$(fExpandPath "${__O_VALUE}")"
				;;
			--lmdb)
				fCheckExclusive "${__A_ISAM}" "--bdb/--lmdb"
				__A_ISAM="lmdb"
				__A_ISAM_DIR="$(fExpandPath "${__O_VALUE}")"
				;;
			--libxml2)
				__A_XML="libxml2"
				__A_XML_DIR="$(fExpandPath "${__O_VALUE}")"
				;;
			--cjson)
				fCheckExclusive "${__A_JSON}" "--cjson/--json-c"
				__A_JSON="cjson"
				__A_JSON_DIR="$(fExpandPath "${__O_VALUE}")"
				;;
			--json-c)
				fCheckExclusive "${__A_JSON}" "--cjson/--json-c"
				__A_JSON="json-c"
				__A_JSON_DIR="$(fExpandPath "${__O_VALUE}")"
				;;
			-h|--help)    fUsage; return 0 ;;
			*)            fUsage; fDie "unknown argument: ${__IN_ARGS[__O_I]}" ;;
		esac
		__O_I=$(( __O_I + 1 ))
	done
	if (( __O_ALL )); then
		# "all" = the same as no platform at all: every target this host can build
		__A_DO_IOS=0
		__A_DO_IOSSIM=0
		__A_DO_MACOS=0
		__A_DO_ANDROID_ARM64=0
		__A_DO_ANDROID_ARMV7=0
	fi

	if [[ -n "${__A_WORK_DIR}" ]]; then
		mkdir -p "${__A_WORK_DIR}"
		__A_WORK_DIR="$(cd "${__A_WORK_DIR}" && pwd)"
	fi
	if [[ -n "${__A_OUT_DIR}" ]]; then
		mkdir -p "${__A_OUT_DIR}"
		__A_OUT_DIR="$(cd "${__A_OUT_DIR}" && pwd)"
	fi
	fInitDirs
	if (( __O_DO_CLEAN )); then
		fClean
		return 0
	fi

	fResolvePlatforms
	fResolveFuzzing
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
	if (( __A_DO_ANDROID_ARM64 + __A_DO_ANDROID_ARMV7 )); then fBuildAndroid; fi

	fPrintSummary
}

trap 'fOnError ${LINENO}' ERR
fMain "$@"
