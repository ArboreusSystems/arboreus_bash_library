#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# build-revenuecat.sh
#
# Download the latest RevenueCat SDK releases from GitHub and build:
#   ios-arm64            -> <output>/IOS/Device/RevenueCat.framework
#   ios-simulator-arm64  -> <output>/IOS/Simulator/RevenueCat.framework
#   android-arm64-v8a    -> <output>/Android/arm64-v8a/RevenueCat.aar
#   android-armeabi-v7a  -> <output>/Android/armeabi-v7a/RevenueCat.aar
#
# Sources:
#   https://github.com/RevenueCat/purchases-ios     (latest release)
#   https://github.com/RevenueCat/purchases-android (latest release)
#
# Hardening (--hardening off | on | max, default max):
#   * Downloads: HTTPS only, TLS 1.2+, retries; max also HTTPS-only redirects.
#   * iOS (Swift): every flag is probed with the real target swiftc first.
#       on : -enforce-exclusivity=checked, stack protector
#            (-Xfrontend -enable-stack-protector), optimization -O with
#            runtime safety checks kept (no -Ounchecked, no
#            -remove-runtime-asserts)
#       max: on + -Xfrontend -enable-move-inout-stack-protector (optional)
#     The flags are verified twice: in the resolved Xcode build settings
#     before the build and on the real swiftc command line after it; the
#     framework binary is checked for stack protector symbols.
#   * Android (Kotlin, no native code): on/max verify that the AAR holds no
#     native libraries (nothing that C hardening flags would apply to);
#     max also pins the Gradle distribution SHA-256 and verifies the
#     gradle-wrapper.jar checksum against services.gradle.org.
#
# Fuzzing (--fuzzing on|off, --fuzz-mode asan|msan|tsan):
#   * iOS: -sanitize=fuzzer-no-link,<sanitizers> (libFuzzer coverage +
#     sanitizers), or -sanitize=<sanitizers> with explicit
#     -sanitize-coverage=... when fuzzer-no-link is not supported, plus -g.
#     The sanitizer runtime is linked with -fsanitize=<sanitizers>.
#     Each target/mode pair is probed (compile + link); an unsupported pair
#     stops the build. Hardening is switched off with --fuzzing on.
#   * Android: not supported (Kotlin/JVM library) - the build stops.
#
# Output: every line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors.
# xcodebuild / Gradle output goes to <work>/logs/<target>.log (the last
# lines are shown on failure; the work directory is kept on failure).
#
# Compatible with bash 3.2 (macOS default shell).
# ----------------------------------------------------------------------------

set -o errexit
set -o nounset
set -o pipefail

__A_SCRIPT_NAME="$(basename "${0}")"
__A_ALL_ARCHS="ios-arm64 ios-simulator-arm64 android-arm64-v8a android-armeabi-v7a"
__A_ARCHS=""
__A_OUTPUT_DIR="$(pwd)/RevenueCat"
__A_ANDROID_NDK=""
__A_ANDROID_SDK=""
__A_WORK_DIR=""
__A_IOS_REPO="RevenueCat/purchases-ios"
__A_ANDROID_REPO="RevenueCat/purchases-android"
__A_IOS_SOURCE_DIR=""
__A_ANDROID_SOURCE_DIR=""
__A_PRODUCT_NAME="RevenueCat"

__A_HARDENING_LEVEL="max"
__A_FUZZING="off"
__A_FUZZ_MODE=""
__A_FUZZ_SWIFT_FLAGS=""
__A_FUZZ_LDFLAGS=""

# Swift hardening flags (one entry = one flag, may be several words)
__A_HARDEN_SWIFT_ON=(
	"-enforce-exclusivity=checked"
	"-Xfrontend -enable-stack-protector"
)
__A_HARDEN_SWIFT_OPTIONAL=(
	"-Xfrontend -enable-move-inout-stack-protector"
)
# Xcode build settings of --hardening on/max: keep Swift runtime safety checks
__A_HARDEN_XCODE_SETTINGS=(
	"SWIFT_OPTIMIZATION_LEVEL=-O"
	"SWIFT_DISABLE_SAFETY_CHECKS=NO"
)

# Per-target state (set by fBuildAppleFramework)
__A_CUR_LABEL=""
__A_CUR_LOG=""
__A_CUR_SDK=""
__A_CUR_SWIFTC=()
__A_CUR_XCODE_ARGS=()
__A_CUR_SWIFT_FLAGS=()
__A_CUR_LDFLAGS=()
__A_CUR_SETTINGS=()


# --------------------------
# @fLog
# @description Print a timestamped, uncolored log line in the format
#              "<UNIX ms> (<HH:MM:SS>) [<LEVEL>] <message>".
#
# @arg $1 string Log level label (INFO, OK, WARN, ERROR).
# @arg $@ string Message text.
#
# @stderr Formatted log line.
# @exitcode 0 Always.

fLog() {

	local __IN_LEVEL="${1}"
	shift
	local __O_TIMESTAMP
	__O_TIMESTAMP="$(perl -MPOSIX -MTime::HiRes=time -e '$t = time; printf("%d (%s)", int($t * 1000), strftime("%H:%M:%S", localtime($t)));')"
	printf '%s [%-5s] %s\n' "${__O_TIMESTAMP}" "${__IN_LEVEL}" "$*" >&2
	return 0
}

# --------------------------
# @fDie
# @description Print an error log line and terminate the script.
#
# @arg $@ string Error message text.
#
# @stderr Formatted error line.
# @exitcode 1 Always.

fDie() {

	fLog "ERROR" "$*"
	exit 1
}

# --------------------------
# @fPrintUsage
# @description Print the script usage help.
#
# @stdout Usage text.
# @exitcode 0 Always.

fPrintUsage() {

	cat <<EOF
Usage: ${__A_SCRIPT_NAME} [options]

Options:
  -a, --arch <list>      Comma-separated list of targets to build (may be repeated).
                         Supported: ${__A_ALL_ARCHS// /, }
                         Default: all of them.
  -o, --output <dir>     Output build directory.
                         Default: ${__A_OUTPUT_DIR}
  -n, --ndk <dir>        Android NDK path.
                         Default: latest NDK found in \$ANDROID_HOME/ndk
  --hardening <level>    off | on | max                        (default: max)
                         on : iOS  -enforce-exclusivity=checked,
                                   -Xfrontend -enable-stack-protector,
                                   -O with runtime safety checks kept
                              Android  AAR must hold no native code
                         max: on plus
                              iOS  -Xfrontend -enable-move-inout-stack-protector
                              Android  Gradle distribution SHA-256 pinned,
                                       gradle-wrapper.jar checksum verified
                              HTTPS-only redirects for all downloads
                         off: no hardening flags
  --fuzzing <on|off>     Fuzzing build                         (default: off)
                         on = sanitizers + libFuzzer coverage
                         (-sanitize=fuzzer-no-link,...), hardening switched off.
                         iOS targets only (Android is a Kotlin/JVM library).
  --fuzz-mode <mode>     With --fuzzing on: asan (default) = address,undefined;
                         msan = memory,undefined; tsan = thread.
                         Unsupported target/mode pairs stop the build
                         (msan: not supported by Swift; tsan: iOS Simulator only)
  -h, --help             Show this help.

Options taking a value accept both "--opt VALUE" and "--opt=VALUE".

Output layout:
  <output>/IOS/Device/RevenueCat.framework
  <output>/IOS/Simulator/RevenueCat.framework
  <output>/Android/arm64-v8a/RevenueCat.aar
  <output>/Android/armeabi-v7a/RevenueCat.aar

Every output line is "<UNIX ms> (HH:MM:SS) [STATUS] message", no colors.
xcodebuild / Gradle output goes to <work>/logs/<target>.log.
EOF
	return 0
}

# --------------------------
# @fIsSupportedArch
# @description Check whether a target name is one of the supported targets.
#
# @arg $1 string Target name (e.g. ios-arm64).
#
# @exitcode 0 Target is supported.
# @exitcode 1 Target is not supported.

fIsSupportedArch() {

	local __IN_ARCH="${1}"
	case " ${__A_ALL_ARCHS} " in
		*" ${__IN_ARCH} "*) return 0 ;;
	esac
	return 1
}

# --------------------------
# @fHasArch
# @description Check whether a target was selected for this build.
#
# @arg $1 string Target name (e.g. android-arm64-v8a).
#
# @exitcode 0 Target is selected.
# @exitcode 1 Target is not selected.

fHasArch() {

	local __IN_ARCH="${1}"
	case " ${__A_ARCHS} " in
		*" ${__IN_ARCH} "*) return 0 ;;
	esac
	return 1
}

# --------------------------
# @fHasAppleArch
# @description Check whether any Apple target (iOS, iOS Simulator) was selected.
#
# @exitcode 0 At least one Apple target is selected.
# @exitcode 1 No Apple target is selected.

fHasAppleArch() {

	if fHasArch "ios-arm64" || fHasArch "ios-simulator-arm64"; then
		return 0
	fi
	return 1
}

# --------------------------
# @fHasAndroidArch
# @description Check whether any Android target was selected.
#
# @exitcode 0 At least one Android target is selected.
# @exitcode 1 No Android target is selected.

fHasAndroidArch() {

	if fHasArch "android-arm64-v8a" || fHasArch "android-armeabi-v7a"; then
		return 0
	fi
	return 1
}

# --------------------------
# @fAddArchList
# @description Validate a comma-separated target list and append it to the selected targets.
#
# @arg $1 string Comma-separated target list (e.g. "ios-arm64,android-arm64-v8a").
#
# @stderr Error message for an unsupported target.
# @exitcode 0 All targets added.
# @exitcode 1 An unsupported target was given (script terminates).

fAddArchList() {

	local __IN_LIST="${1}"
	local __O_ARCH=""
	for __O_ARCH in ${__IN_LIST//,/ }; do
		if ! fIsSupportedArch "${__O_ARCH}"; then
			fDie "Unsupported arch '${__O_ARCH}'. Supported: ${__A_ALL_ARCHS}"
		fi
		if ! fHasArch "${__O_ARCH}"; then
			__A_ARCHS="${__A_ARCHS:+${__A_ARCHS} }${__O_ARCH}"
		fi
	done
	return 0
}

# --------------------------
# @fSetHardening
# @description Set the hardening level from --hardening.
#
# @arg $1 string off, on or max.
#
# @stderr Error message for any other value.
# @exitcode 0 Valid value.
# @exitcode 1 Invalid value (script terminates).

fSetHardening() {

	local __IN_VALUE="${1}"
	case "${__IN_VALUE}" in
		off|on|max) __A_HARDENING_LEVEL="${__IN_VALUE}" ;;
		*) fDie "--hardening must be off, on or max (got '${__IN_VALUE}')." ;;
	esac
	return 0
}

# --------------------------
# @fSetFuzzing
# @description Set the fuzzing switch from --fuzzing.
#
# @arg $1 string on or off.
#
# @stderr Error message for any other value.
# @exitcode 0 Valid value.
# @exitcode 1 Invalid value (script terminates).

fSetFuzzing() {

	local __IN_VALUE="${1}"
	case "${__IN_VALUE}" in
		on|off) __A_FUZZING="${__IN_VALUE}" ;;
		*) fDie "--fuzzing must be on or off (got '${__IN_VALUE}')." ;;
	esac
	return 0
}

# --------------------------
# @fSetFuzzMode
# @description Set the sanitizer mode of a fuzzing build from --fuzz-mode:
#              asan = address,undefined, msan = memory,undefined, tsan = thread.
#
# @arg $1 string asan, msan or tsan.
#
# @stderr Error message for any other value.
# @exitcode 0 Valid value.
# @exitcode 1 Invalid value (script terminates).

fSetFuzzMode() {

	local __IN_MODE="${1}"
	case "${__IN_MODE}" in
		asan|msan|tsan) __A_FUZZ_MODE="${__IN_MODE}" ;;
		*) fDie "--fuzz-mode must be asan, msan or tsan (got '${__IN_MODE}')." ;;
	esac
	return 0
}

# --------------------------
# @fParseArguments
# @description Parse shell parameters into global variables (__A_ARCHS, __A_OUTPUT_DIR,
#              __A_ANDROID_NDK, __A_HARDENING_LEVEL, __A_FUZZING, __A_FUZZ_MODE).
#
# @arg $@ string Script command line parameters.
#
# @stdout Usage text when --help is given.
# @stderr Error message on invalid parameters.
# @exitcode 0 Parameters parsed.
# @exitcode 1 Invalid parameter (script terminates).

fParseArguments() {

	while [ "$#" -gt 0 ]; do
		case "${1}" in
			-a|--arch)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				fAddArchList "${2}"
				shift 2
				;;
			--arch=*)
				fAddArchList "${1#*=}"
				shift
				;;
			-o|--output)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				__A_OUTPUT_DIR="${2}"
				shift 2
				;;
			--output=*)
				__A_OUTPUT_DIR="${1#*=}"
				shift
				;;
			-n|--ndk)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				__A_ANDROID_NDK="${2}"
				shift 2
				;;
			--ndk=*)
				__A_ANDROID_NDK="${1#*=}"
				shift
				;;
			--hardening)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				fSetHardening "${2}"
				shift 2
				;;
			--hardening=*)
				fSetHardening "${1#*=}"
				shift
				;;
			--fuzzing)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				fSetFuzzing "${2}"
				shift 2
				;;
			--fuzzing=*)
				fSetFuzzing "${1#*=}"
				shift
				;;
			--fuzz-mode)
				[ -n "${2:-}" ] || fDie "Option ${1} requires a value."
				fSetFuzzMode "${2}"
				shift 2
				;;
			--fuzz-mode=*)
				fSetFuzzMode "${1#*=}"
				shift
				;;
			-h|--help)
				fPrintUsage
				exit 0
				;;
			*)
				fPrintUsage >&2
				fDie "Unknown parameter '${1}'."
				;;
		esac
	done

	if [ -z "${__A_ARCHS}" ]; then
		__A_ARCHS="${__A_ALL_ARCHS}"
	fi

	[ -n "${__A_OUTPUT_DIR}" ] || fDie "Output directory must not be empty."
	mkdir -p "${__A_OUTPUT_DIR}" || fDie "Cannot create output directory '${__A_OUTPUT_DIR}'."
	__A_OUTPUT_DIR="$(cd "${__A_OUTPUT_DIR}" && pwd)"
	return 0
}

# --------------------------
# @fFuzzSanitizers
# @description Print the sanitizer list of the current --fuzz-mode.
#
# @stdout address,undefined | memory,undefined | thread
# @exitcode 0 Always.

fFuzzSanitizers() {

	case "${__A_FUZZ_MODE}" in
		asan) printf 'address,undefined' ;;
		msan) printf 'memory,undefined' ;;
		tsan) printf 'thread' ;;
	esac
	return 0
}

# --------------------------
# @fResolveFuzzing
# @description Check the fuzzing options after parsing. --fuzz-mode needs --fuzzing on;
#              with --fuzzing on the mode defaults to asan and hardening is switched off.
#              Android targets cannot be fuzzing builds (Kotlin/JVM library without
#              native code), so selecting one stops the build.
#
# @stderr Fuzzing mode, or the reason the options were refused.
# @exitcode 0 Valid options.
# @exitcode 1 Invalid combination (script terminates).

fResolveFuzzing() {

	local __O_ARCH=""
	if [ "${__A_FUZZING}" != "on" ]; then
		[ -z "${__A_FUZZ_MODE}" ] || fDie "--fuzz-mode needs --fuzzing on."
		return 0
	fi
	[ -n "${__A_FUZZ_MODE}" ] || __A_FUZZ_MODE="asan"
	__A_HARDENING_LEVEL="off"
	for __O_ARCH in android-arm64-v8a android-armeabi-v7a; do
		if fHasArch "${__O_ARCH}"; then
			fDie "[${__O_ARCH}] --fuzz-mode ${__A_FUZZ_MODE} is not supported for this target (Kotlin/JVM library without native code: no sanitizer or libFuzzer instrumentation). Use -a ios-arm64,ios-simulator-arm64."
		fi
	done
	fLog "INFO" "Fuzzing on: --fuzz-mode ${__A_FUZZ_MODE} (-sanitize=fuzzer-no-link,$(fFuzzSanitizers)), hardening switched off"
	return 0
}

# --------------------------
# @fCheckTools
# @description Verify that required command line tools are available.
#
# @arg $@ string Tool names to check.
#
# @stderr Error message for a missing tool.
# @exitcode 0 All tools found.
# @exitcode 1 A tool is missing (script terminates).

fCheckTools() {

	local __O_TOOL=""
	for __O_TOOL in "$@"; do
		command -v "${__O_TOOL}" >/dev/null 2>&1 || fDie "Required tool '${__O_TOOL}' not found in PATH."
	done
	return 0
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

	local __IN_FILE="${1}"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "${__IN_FILE}" | awk '{print tolower($1)}'
	else
		shasum -a 256 "${__IN_FILE}" | awk '{print tolower($1)}'
	fi
}

# --------------------------
# @fFetch
# @description Download a URL over HTTPS only (TLS 1.2+), with retries.
#              With --hardening max redirects must stay on HTTPS as well.
#
# @arg $1 string Source URL.
# @arg $2 string Destination file path.
#
# @stderr curl error messages.
# @exitcode 0 If the download succeeded.
# @exitcode * curl exit code on failure.

fFetch() {

	local __IN_URL="${1}"
	local __IN_DEST="${2}"
	local __O_REDIR=()
	[ "${__A_HARDENING_LEVEL}" != "max" ] || __O_REDIR=(--proto-redir '=https')
	curl --fail --location --silent --show-error \
		--proto '=https' ${__O_REDIR[@]+"${__O_REDIR[@]}"} --tlsv1.2 \
		--retry 3 --retry-delay 3 --connect-timeout 30 \
		--output "${__IN_DEST}" "${__IN_URL}"
}

# --------------------------
# @fRunLogged
# @description Run a command, appending its output to a log file; on failure show the
#              last 40 log lines as formatted ERROR lines and terminate.
#
# @arg $1 string Log file path.
# @arg $@ string Command and its arguments (from $2 on).
#
# @stderr Formatted error lines on failure.
# @exitcode 0 If the command succeeded.
# @exitcode 1 If the command failed (script terminates).

fRunLogged() {

	local __IN_LOG_FILE="${1}"
	shift
	local __O_LINE=""
	printf '\n$ %s\n' "$*" >> "${__IN_LOG_FILE}"
	if ! "$@" >> "${__IN_LOG_FILE}" 2>&1; then
		fLog "ERROR" "Command failed: $*"
		while IFS= read -r __O_LINE; do
			fLog "ERROR" "${__O_LINE}"
		done < <(tail -n 40 "${__IN_LOG_FILE}")
		fDie "Build failed. Full log: ${__IN_LOG_FILE}"
	fi
	return 0
}

# --------------------------
# @fResolveAndroidNdk
# @description Resolve the Android NDK and SDK paths. NDK comes from the shell parameter,
#              otherwise the newest version under $ANDROID_HOME/ndk (or $ANDROID_HOME/ndk-bundle).
#              SDK comes from $ANDROID_HOME, otherwise it is derived from the NDK path (<sdk>/ndk/<version>).
#              Sets __A_ANDROID_NDK and __A_ANDROID_SDK.
#
# @stderr Log lines with resolved paths, error message when a path cannot be resolved.
# @exitcode 0 Paths resolved.
# @exitcode 1 NDK or SDK not found (script terminates).

fResolveAndroidNdk() {

	local __O_ANDROID_HOME="${ANDROID_HOME:-}"
	local __O_NDK_VERSION=""

	if [ -z "${__A_ANDROID_NDK}" ]; then
		[ -n "${__O_ANDROID_HOME}" ] || fDie "Android NDK not given (--ndk) and ANDROID_HOME is not set."
		if [ -d "${__O_ANDROID_HOME}/ndk" ]; then
			__O_NDK_VERSION="$(ls -1 "${__O_ANDROID_HOME}/ndk" | grep -E '^[0-9]+\.' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 || true)"
		fi
		if [ -n "${__O_NDK_VERSION}" ]; then
			__A_ANDROID_NDK="${__O_ANDROID_HOME}/ndk/${__O_NDK_VERSION}"
		elif [ -d "${__O_ANDROID_HOME}/ndk-bundle" ]; then
			__A_ANDROID_NDK="${__O_ANDROID_HOME}/ndk-bundle"
		else
			fDie "No Android NDK found in '${__O_ANDROID_HOME}/ndk'."
		fi
	fi

	[ -d "${__A_ANDROID_NDK}" ] || fDie "Android NDK directory '${__A_ANDROID_NDK}' does not exist."
	[ -f "${__A_ANDROID_NDK}/source.properties" ] || fDie "'${__A_ANDROID_NDK}' does not look like an Android NDK (no source.properties)."
	__A_ANDROID_NDK="$(cd "${__A_ANDROID_NDK}" && pwd)"

	if [ -n "${__O_ANDROID_HOME}" ]; then
		__A_ANDROID_SDK="${__O_ANDROID_HOME}"
	else
		__A_ANDROID_SDK="$(cd "${__A_ANDROID_NDK}/../.." && pwd)"
	fi
	[ -d "${__A_ANDROID_SDK}/platforms" ] || fDie "Android SDK directory '${__A_ANDROID_SDK}' is not valid (no platforms/)."

	fLog "INFO" "Android SDK: ${__A_ANDROID_SDK}"
	fLog "INFO" "Android NDK: ${__A_ANDROID_NDK}"
	return 0
}

# --------------------------
# @fGetLatestReleaseTag
# @description Query the GitHub API for the tag name of the latest release of a repository.
#
# @arg $1 string GitHub repository in "owner/name" form.
#
# @stdout Latest release tag name.
# @stderr Error message on failure.
# @exitcode 0 Tag found.
# @exitcode 1 Request failed or tag not found.

fGetLatestReleaseTag() {

	local __IN_REPO="${1}"
	local __O_JSON_FILE=""
	local __O_TAG=""

	__O_JSON_FILE="${__A_WORK_DIR}/$(basename "${__IN_REPO}")-latest.json"

	fFetch "https://api.github.com/repos/${__IN_REPO}/releases/latest" "${__O_JSON_FILE}" || {
		fLog "ERROR" "GitHub API request for ${__IN_REPO} failed."
		return 1
	}
	__O_TAG="$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${__O_JSON_FILE}" | head -n 1)"
	rm -f "${__O_JSON_FILE}"
	if [ -z "${__O_TAG}" ]; then
		fLog "ERROR" "No tag_name in latest release of ${__IN_REPO}."
		return 1
	fi
	printf '%s\n' "${__O_TAG}"
	return 0
}

# --------------------------
# @fDownloadLatestRelease
# @description Download and unpack the source archive of the latest GitHub release of a repository.
#              With --hardening max a warning notes that RevenueCat publishes no checksum or
#              signature for source archives (integrity relies on HTTPS + TLS 1.2+).
#
# @arg $1 string GitHub repository in "owner/name" form.
# @arg $2 string Destination directory for the unpacked sources (created, must not exist).
#
# @stdout Release tag name.
# @stderr Log lines, error message on failure.
# @exitcode 0 Sources downloaded and unpacked.
# @exitcode 1 Download or unpack failed.

fDownloadLatestRelease() {

	local __IN_REPO="${1}"
	local __IN_DESTINATION="${2}"
	local __O_TAG=""
	local __O_ARCHIVE=""

	__O_TAG="$(fGetLatestReleaseTag "${__IN_REPO}")" || return 1
	__O_ARCHIVE="${__A_WORK_DIR}/$(basename "${__IN_REPO}")-${__O_TAG}.tar.gz"

	fLog "INFO" "Downloading ${__IN_REPO} ${__O_TAG}"
	fFetch "https://github.com/${__IN_REPO}/archive/refs/tags/${__O_TAG}.tar.gz" "${__O_ARCHIVE}" || {
		fLog "ERROR" "Download of ${__IN_REPO} ${__O_TAG} failed."
		return 1
	}
	if [ "${__A_HARDENING_LEVEL}" = "max" ]; then
		fLog "WARN" "${__IN_REPO} ${__O_TAG}: no published checksum or signature for source archives, integrity relies on HTTPS (TLS 1.2+) only"
	fi

	mkdir -p "${__IN_DESTINATION}"
	tar -xzf "${__O_ARCHIVE}" -C "${__IN_DESTINATION}" --strip-components 1 || {
		fLog "ERROR" "Unpacking ${__O_ARCHIVE} failed."
		return 1
	}
	rm -f "${__O_ARCHIVE}"

	printf '%s\n' "${__O_TAG}"
	return 0
}

# --------------------------
# @fJoinEntries
# @description Join flag entries into one space-separated string.
#
# @arg $@ string Flag entries.
#
# @stdout Joined string (no newline).
# @exitcode 0 Always.

fJoinEntries() {

	local __O_ENTRY=""
	local __O_RESULT=""
	for __O_ENTRY in "$@"; do
		__O_RESULT="${__O_RESULT:+${__O_RESULT} }${__O_ENTRY}"
	done
	printf '%s' "${__O_RESULT}"
	return 0
}

# --------------------------
# @fEntryInLine
# @description Check whether a flag entry (one or more words) appears as whole words in a line.
#
# @arg $1 string Line of text (normalized: single spaces, no quotes, no "\=").
# @arg $2 string Flag entry (e.g. "-Xfrontend -enable-stack-protector").
#
# @exitcode 0 The entry is present.
# @exitcode 1 Otherwise.

fEntryInLine() {

	local __IN_LINE="${1}"
	local __IN_ENTRY="${2}"
	case " ${__IN_LINE} " in
		*" ${__IN_ENTRY} "*) return 0 ;;
	esac
	return 1
}

# --------------------------
# @fNormalizeCommandLine
# @description Normalize a logged command line for token matching: Xcode prints "=" as "\=",
#              quotes and tabs are dropped, repeated spaces collapsed.
#
# @arg $1 string Command line.
#
# @stdout Normalized line (no newline).
# @exitcode 0 Always.

fNormalizeCommandLine() {

	local __IN_LINE="${1}"
	__IN_LINE="${__IN_LINE//\\=/=}"
	__IN_LINE="${__IN_LINE//[\"\']/}"
	printf '%s' "${__IN_LINE}" | tr '\t' ' ' | tr -s ' '
	return 0
}

# --------------------------
# @fProbeDir
# @description Return (and create) the per-target directory used for compiler probes.
#
# @stdout Absolute path of the probe directory.
# @exitcode 0 On success.

fProbeDir() {

	local __O_DIR="${__A_WORK_DIR}/probe/${__A_CUR_LABEL}"
	mkdir -p "${__O_DIR}"
	printf '%s\n' "${__O_DIR}"
	return 0
}

# --------------------------
# @fTestSwiftFlags
# @description Check that the current target swiftc compiles a module with the given
#              flag entries without any warning (-warnings-as-errors).
#
# @arg $@ string Flag entries to test together.
#
# @exitcode 0 The flags are accepted.
# @exitcode 1 The flags are rejected or produce a warning.

fTestSwiftFlags() {

	local __O_DIR=""
	local __O_ENTRY=""
	local __O_WORDS=()
	local __O_ALL=()
	__O_DIR="$(fProbeDir)"
	printf 'public func probe(_ value: Int) -> Int { return value &+ 1 }\n' > "${__O_DIR}/flag.swift"
	for __O_ENTRY in "$@"; do
		read -r -a __O_WORDS <<< "${__O_ENTRY}"
		__O_ALL+=("${__O_WORDS[@]}")
	done
	"${__A_CUR_SWIFTC[@]}" -parse-as-library -module-name Probe -O -warnings-as-errors \
		${__O_ALL[@]+"${__O_ALL[@]}"} -c "${__O_DIR}/flag.swift" -o "${__O_DIR}/flag.o" >/dev/null 2>&1
}

# --------------------------
# @fAddSwiftFlags
# @description Probe Swift flag entries one by one and append the supported ones to
#              __A_CUR_SWIFT_FLAGS.
#
# @arg $1 string Policy: "required" (terminate if unsupported) or "optional" (warn and skip).
# @arg $@ string Flag entries to probe (from $2 on).
#
# @stderr Warning for every skipped optional flag, error for a required one.
# @exitcode 0 All required flags are supported.
# @exitcode 1 A required flag is not supported (script terminates).

fAddSwiftFlags() {

	local __IN_POLICY="${1}"
	shift
	local __O_ENTRY=""
	for __O_ENTRY in "$@"; do
		if fTestSwiftFlags "${__O_ENTRY}"; then
			__A_CUR_SWIFT_FLAGS+=("${__O_ENTRY}")
		elif [ "${__IN_POLICY}" = "required" ]; then
			fDie "[${__A_CUR_LABEL}] swiftc does not support required hardening flag: ${__O_ENTRY}"
		else
			fLog "WARN" "[${__A_CUR_LABEL}] optional hardening flag not supported, skipped: ${__O_ENTRY}"
		fi
	done
	return 0
}

# --------------------------
# @fFuzzFlags
# @description Find the fuzzing flags of the current target with --fuzzing on:
#              -sanitize=fuzzer-no-link,<sanitizers> (libFuzzer coverage + sanitizers), or,
#              for a swiftc without fuzzer-no-link, -sanitize=<sanitizers> with
#              -sanitize-coverage=edge,indirect-calls,trace-cmp,inline-8bit-counters,pc-table;
#              plus -g. A test library is compiled AND linked with the flags first, so the
#              sanitizer runtime must exist for the target. An unsupported mode stops the build.
#              Sets __A_FUZZ_SWIFT_FLAGS and __A_FUZZ_LDFLAGS (-fsanitize=<sanitizers> for
#              the framework link).
#
# @stderr Selected flags, or the error for an unsupported target/mode pair.
# @exitcode 0 Flags found, or --fuzzing off.
# @exitcode 1 Mode not supported for this target (script terminates).

fFuzzFlags() {

	local __O_SAN=""
	local __O_CAND=""
	local __O_DIR=""
	local __O_WORDS=()
	__A_FUZZ_SWIFT_FLAGS=""
	__A_FUZZ_LDFLAGS=""
	[ "${__A_FUZZING}" = "on" ] || return 0
	__O_SAN="$(fFuzzSanitizers)"
	__O_DIR="$(fProbeDir)"
	printf 'public func probe(_ value: Int) -> Int { return value &+ 1 }\n' > "${__O_DIR}/fuzz.swift"
	for __O_CAND in "-sanitize=fuzzer-no-link,${__O_SAN}" \
			"-sanitize=${__O_SAN} -sanitize-coverage=edge,indirect-calls,trace-cmp,inline-8bit-counters,pc-table"; do
		read -r -a __O_WORDS <<< "${__O_CAND}"
		if "${__A_CUR_SWIFTC[@]}" -parse-as-library -module-name Probe -O -emit-library \
				"${__O_WORDS[@]}" -o "${__O_DIR}/libProbe.dylib" "${__O_DIR}/fuzz.swift" >/dev/null 2>&1; then
			__A_FUZZ_SWIFT_FLAGS="${__O_CAND} -g"
			__A_FUZZ_LDFLAGS="-fsanitize=${__O_SAN}"
			fLog "INFO" "[${__A_CUR_LABEL}] fuzzing ${__A_FUZZ_MODE}: ${__A_FUZZ_SWIFT_FLAGS} (link: ${__A_FUZZ_LDFLAGS})"
			return 0
		fi
	done
	fDie "[${__A_CUR_LABEL}] --fuzz-mode ${__A_FUZZ_MODE} (-sanitize=fuzzer-no-link,${__O_SAN}) is not supported for this target (swiftc or sanitizer runtime missing)"
}

# --------------------------
# @fCollectHardeningFlags
# @description Build the Swift flag, linker flag and Xcode setting lists of the current target:
#              off = none; on = __A_HARDEN_SWIFT_ON (required) + __A_HARDEN_XCODE_SETTINGS;
#              max = on + __A_HARDEN_SWIFT_OPTIONAL (optional). Fuzzing flags are added last.
#              Sets __A_CUR_SWIFT_FLAGS, __A_CUR_LDFLAGS and __A_CUR_SETTINGS.
#
# @stderr Final flag lists, warnings for skipped optional flags.
# @exitcode 0 On success.
# @exitcode 1 A required flag is unsupported (script terminates).

fCollectHardeningFlags() {

	local __O_WORDS=()
	__A_CUR_SWIFT_FLAGS=()
	__A_CUR_LDFLAGS=()
	__A_CUR_SETTINGS=()
	case "${__A_HARDENING_LEVEL}" in
		off)
			fLog "WARN" "[${__A_CUR_LABEL}] hardening off: no hardening flags"
			;;
		on)
			fAddSwiftFlags required "${__A_HARDEN_SWIFT_ON[@]}"
			__A_CUR_SETTINGS=("${__A_HARDEN_XCODE_SETTINGS[@]}")
			;;
		max)
			fAddSwiftFlags required "${__A_HARDEN_SWIFT_ON[@]}"
			fAddSwiftFlags optional "${__A_HARDEN_SWIFT_OPTIONAL[@]}"
			__A_CUR_SETTINGS=("${__A_HARDEN_XCODE_SETTINGS[@]}")
			;;
	esac
	fFuzzFlags
	if [ -n "${__A_FUZZ_SWIFT_FLAGS}" ]; then
		read -r -a __O_WORDS <<< "${__A_FUZZ_SWIFT_FLAGS}"
		__A_CUR_SWIFT_FLAGS+=("${__O_WORDS[@]}")
		__A_CUR_LDFLAGS+=("${__A_FUZZ_LDFLAGS}")
	fi
	fLog "INFO" "[${__A_CUR_LABEL}] OTHER_SWIFT_FLAGS: $(fJoinEntries ${__A_CUR_SWIFT_FLAGS[@]+"${__A_CUR_SWIFT_FLAGS[@]}"})"
	fLog "INFO" "[${__A_CUR_LABEL}] OTHER_LDFLAGS: $(fJoinEntries ${__A_CUR_LDFLAGS[@]+"${__A_CUR_LDFLAGS[@]}"})"
	fLog "INFO" "[${__A_CUR_LABEL}] settings: $(fJoinEntries ${__A_CUR_SETTINGS[@]+"${__A_CUR_SETTINGS[@]}"})"
	return 0
}

# --------------------------
# @fBuildSettingValue
# @description Read one build setting value from xcodebuild -showBuildSettings output.
#
# @arg $1 string File with -showBuildSettings output.
# @arg $2 string Setting name (e.g. OTHER_SWIFT_FLAGS).
#
# @stdout Setting value (first match), empty if not found.
# @exitcode 0 Always.

fBuildSettingValue() {

	local __IN_FILE="${1}"
	local __IN_NAME="${2}"
	sed -n "s/^[[:space:]]*${__IN_NAME} = //p" "${__IN_FILE}" | head -n 1
	return 0
}

# --------------------------
# @fVerifyConfiguredFlags
# @description Before the build, resolve the Xcode build settings with all hardening/fuzzing
#              flags and ensure every flag landed in OTHER_SWIFT_FLAGS / OTHER_LDFLAGS and every
#              setting has the requested value. Fails fast before the long build.
#
# @arg $@ string Complete xcodebuild arguments of the build (without the action).
#
# @stderr OK line, or the list of missing flags.
# @exitcode 0 All flags and settings present.
# @exitcode 1 Any flag or setting missing (script terminates).

fVerifyConfiguredFlags() {

	local __O_FILE="${__A_WORK_DIR}/logs/${__A_CUR_LABEL}.settings.txt"
	local __O_SWIFT=""
	local __O_LD=""
	local __O_ENTRY=""
	local __O_MISSING=""
	: > "${__O_FILE}"
	fRunLogged "${__O_FILE}" xcodebuild -showBuildSettings "$@"
	__O_SWIFT="$(fNormalizeCommandLine "$(fBuildSettingValue "${__O_FILE}" OTHER_SWIFT_FLAGS)")"
	__O_LD="$(fNormalizeCommandLine "$(fBuildSettingValue "${__O_FILE}" OTHER_LDFLAGS)")"
	for __O_ENTRY in ${__A_CUR_SWIFT_FLAGS[@]+"${__A_CUR_SWIFT_FLAGS[@]}"}; do
		fEntryInLine "${__O_SWIFT}" "${__O_ENTRY}" || __O_MISSING="${__O_MISSING} ${__O_ENTRY}"
	done
	for __O_ENTRY in ${__A_CUR_LDFLAGS[@]+"${__A_CUR_LDFLAGS[@]}"}; do
		fEntryInLine "${__O_LD}" "${__O_ENTRY}" || __O_MISSING="${__O_MISSING} ${__O_ENTRY}"
	done
	for __O_ENTRY in ${__A_CUR_SETTINGS[@]+"${__A_CUR_SETTINGS[@]}"}; do
		[ "$(fBuildSettingValue "${__O_FILE}" "${__O_ENTRY%%=*}")" = "${__O_ENTRY#*=}" ] || __O_MISSING="${__O_MISSING} ${__O_ENTRY}"
	done
	[ -z "${__O_MISSING}" ] || fDie "[${__A_CUR_LABEL}] Xcode build settings dropped flags:${__O_MISSING}"
	fLog "OK" "[${__A_CUR_LABEL}] all ${#__A_CUR_SWIFT_FLAGS[@]} Swift flags, ${#__A_CUR_LDFLAGS[@]} linker flags and ${#__A_CUR_SETTINGS[@]} settings present in build settings"
	return 0
}

# --------------------------
# @fVerifyCompileFlags
# @description After the build, take the real swiftc command line of the RevenueCat module
#              (driver line, else a swift-frontend line with -Xfrontend unwrapped) and the
#              framework link line from the build log, and ensure every flag was passed.
#              With --hardening on/max also ensure -O is used without -Ounchecked or
#              -remove-runtime-asserts.
#
# @stderr OK lines, or the list of missing flags.
# @exitcode 0 All flags confirmed.
# @exitcode 1 Command line not found or any flag missing (script terminates).

fVerifyCompileFlags() {

	local __O_LINE=""
	local __O_LD_LINE=""
	local __O_ENTRY=""
	local __O_CHECK=""
	local __O_FRONTEND=0
	local __O_MISSING=""

	if [ "${__A_HARDENING_LEVEL}" = "off" ] && [ "${#__A_CUR_SWIFT_FLAGS[@]}" -eq 0 ] && [ "${#__A_CUR_LDFLAGS[@]}" -eq 0 ]; then
		return 0
	fi
	__O_LINE="$(grep -E 'swiftc .*-module-name RevenueCat( |$)' "${__A_CUR_LOG}" | head -n 1 || true)"
	if [ -z "${__O_LINE}" ]; then
		__O_LINE="$(grep -E 'swift-frontend .*-module-name RevenueCat( |$)' "${__A_CUR_LOG}" | head -n 1 || true)"
		__O_FRONTEND=1
	fi
	[ -n "${__O_LINE}" ] || fDie "[${__A_CUR_LABEL}] no RevenueCat swiftc command found in ${__A_CUR_LOG}"
	__O_LINE="$(fNormalizeCommandLine "${__O_LINE}")"

	for __O_ENTRY in ${__A_CUR_SWIFT_FLAGS[@]+"${__A_CUR_SWIFT_FLAGS[@]}"}; do
		__O_CHECK="${__O_ENTRY}"
		[ "${__O_FRONTEND}" = "0" ] || __O_CHECK="${__O_CHECK#-Xfrontend }"
		fEntryInLine "${__O_LINE}" "${__O_CHECK}" || __O_MISSING="${__O_MISSING} ${__O_ENTRY}"
	done
	if [ "${__A_HARDENING_LEVEL}" != "off" ]; then
		fEntryInLine "${__O_LINE}" "-O" || __O_MISSING="${__O_MISSING} -O"
		case " ${__O_LINE} " in
			*" -Ounchecked "*|*" -remove-runtime-asserts "*) __O_MISSING="${__O_MISSING} (runtime safety checks removed)" ;;
		esac
	fi
	[ -z "${__O_MISSING}" ] || fDie "[${__A_CUR_LABEL}] flags missing on RevenueCat swiftc command line:${__O_MISSING}"
	fLog "OK" "[${__A_CUR_LABEL}] RevenueCat: all Swift flags confirmed on swiftc command line"

	if [ "${#__A_CUR_LDFLAGS[@]}" -gt 0 ]; then
		__O_LD_LINE="$(grep -E ' -dynamiclib .*RevenueCat\.framework/RevenueCat' "${__A_CUR_LOG}" | head -n 1 || true)"
		[ -n "${__O_LD_LINE}" ] || fDie "[${__A_CUR_LABEL}] no RevenueCat link command found in ${__A_CUR_LOG}"
		__O_LD_LINE="$(fNormalizeCommandLine "${__O_LD_LINE}")"
		for __O_ENTRY in "${__A_CUR_LDFLAGS[@]}"; do
			fEntryInLine "${__O_LD_LINE}" "${__O_ENTRY}" || __O_MISSING="${__O_MISSING} ${__O_ENTRY}"
		done
		[ -z "${__O_MISSING}" ] || fDie "[${__A_CUR_LABEL}] flags missing on RevenueCat link command line:${__O_MISSING}"
		fLog "OK" "[${__A_CUR_LABEL}] RevenueCat: all linker flags confirmed on link command line"
	fi
	return 0
}

# --------------------------
# @fVerifyBinaryHardening
# @description Inspect the built framework binary: stack protector symbols (hardening on/max),
#              sanitizer coverage symbols and the linked sanitizer runtime (fuzzing on).
#
# @arg $1 string Path of the framework binary.
#
# @stderr OK / WARN lines.
# @exitcode 0 Always (findings are reported as warnings).

fVerifyBinaryHardening() {

	local __IN_BINARY="${1}"
	local __O_SYMS=""
	local __O_LIBS=""
	__O_SYMS="$(xcrun --sdk "${__A_CUR_SDK}" nm -u "${__IN_BINARY}" 2>/dev/null || true)"

	if [ "${__A_HARDENING_LEVEL}" != "off" ]; then
		if grep -q '__stack_chk_fail' <<< "${__O_SYMS}"; then
			fLog "OK" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: stack protector present"
		else
			fLog "WARN" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: stack protector symbols not found"
		fi
	fi

	if [ "${__A_FUZZING}" = "on" ]; then
		if grep -Eq '__sanitizer_cov_8bit_counters_init|__sanitizer_cov_trace_cmp' <<< "${__O_SYMS}"; then
			fLog "OK" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: libFuzzer coverage instrumentation present"
		else
			fLog "WARN" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: libFuzzer coverage symbols not found"
		fi
		__O_LIBS="$(xcrun --sdk "${__A_CUR_SDK}" otool -L "${__IN_BINARY}" 2>/dev/null || true)"
		if grep -Eq 'libclang_rt\.(asan|tsan|ubsan)' <<< "${__O_LIBS}"; then
			fLog "OK" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: sanitizer runtime linked ($(grep -o 'libclang_rt\.[a-z_]*\.dylib' <<< "${__O_LIBS}" | head -n 1))"
		else
			fLog "WARN" "[${__A_CUR_LABEL}] ${__A_PRODUCT_NAME}: no sanitizer runtime linked"
		fi
	fi
	return 0
}

# --------------------------
# @fBuildAppleFramework
# @description Archive the RevenueCat framework for one Apple platform (arm64 only) with the
#              hardening / fuzzing flags of the current options, verify the flags, and copy
#              RevenueCat.framework into the output subdirectory.
#
# @arg $1 string xcodebuild destination (e.g. "generic/platform=iOS Simulator").
# @arg $2 string Build name used for archive, DerivedData, log and messages (e.g. ios-simulator-arm64).
# @arg $3 string Output subdirectory relative to the output directory (e.g. IOS/Simulator).
# @arg $4 string Apple SDK name (iphoneos or iphonesimulator).
# @arg $5 string Target triple suffix ("" for device, "-simulator" for the simulator).
#
# @stderr Log lines, error message on failure.
# @exitcode 0 Framework built, verified and copied.
# @exitcode 1 Build or verification failed (script terminates).

fBuildAppleFramework() {

	local __IN_DESTINATION="${1}"
	local __IN_NAME="${2}"
	local __IN_OUTPUT_SUBDIR="${3}"
	local __IN_SDK="${4}"
	local __IN_TRIPLE_SUFFIX="${5}"
	local __O_ARCHIVE_PATH="${__A_WORK_DIR}/archives/${__IN_NAME}.xcarchive"
	local __O_DERIVED_DATA="${__A_WORK_DIR}/DerivedData/${__IN_NAME}"
	local __O_FRAMEWORK="${__O_ARCHIVE_PATH}/Products/Library/Frameworks/${__A_PRODUCT_NAME}.framework"
	local __O_TARGET_DIR="${__A_OUTPUT_DIR}/${__IN_OUTPUT_SUBDIR}"
	local __O_BASE_SETTINGS="${__A_WORK_DIR}/logs/${__IN_NAME}.base-settings.txt"
	local __O_MIN_IOS=""
	local __O_BUILD_ARGS=()

	__A_CUR_LABEL="${__IN_NAME}"
	__A_CUR_SDK="${__IN_SDK}"
	__A_CUR_LOG="${__A_WORK_DIR}/logs/${__IN_NAME}.log"
	mkdir -p "${__A_WORK_DIR}/logs"
	: > "${__A_CUR_LOG}"
	: > "${__O_BASE_SETTINGS}"

	fLog "INFO" "[${__IN_NAME}] Building ${__A_PRODUCT_NAME}.framework (log: ${__A_CUR_LOG})"

	__A_CUR_XCODE_ARGS=(
		-workspace "${__A_IOS_SOURCE_DIR}/RevenueCat.xcworkspace"
		-scheme "RevenueCat"
		-configuration Release
		-destination "${__IN_DESTINATION}"
		-derivedDataPath "${__O_DERIVED_DATA}"
		ARCHS=arm64
		ONLY_ACTIVE_ARCH=NO
		SKIP_INSTALL=NO
		BUILD_LIBRARY_FOR_DISTRIBUTION=YES
		CODE_SIGN_IDENTITY=
		CODE_SIGNING_REQUIRED=NO
		CODE_SIGNING_ALLOWED=NO
		'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RC_XCFRAMEWORK'
	)

	fRunLogged "${__O_BASE_SETTINGS}" xcodebuild -showBuildSettings "${__A_CUR_XCODE_ARGS[@]}"
	__O_MIN_IOS="$(fBuildSettingValue "${__O_BASE_SETTINGS}" IPHONEOS_DEPLOYMENT_TARGET)"
	[ -n "${__O_MIN_IOS}" ] || fDie "[${__IN_NAME}] IPHONEOS_DEPLOYMENT_TARGET not found in build settings."
	__A_CUR_SWIFTC=(xcrun --sdk "${__IN_SDK}" swiftc -target "arm64-apple-ios${__O_MIN_IOS}${__IN_TRIPLE_SUFFIX}")
	fLog "INFO" "[${__IN_NAME}] deployment target iOS ${__O_MIN_IOS}, hardening ${__A_HARDENING_LEVEL}, fuzzing ${__A_FUZZING}${__A_FUZZ_MODE:+ (${__A_FUZZ_MODE})}"

	fCollectHardeningFlags

	__O_BUILD_ARGS=("${__A_CUR_XCODE_ARGS[@]}")
	__O_BUILD_ARGS+=(${__A_CUR_SETTINGS[@]+"${__A_CUR_SETTINGS[@]}"})
	if [ "${#__A_CUR_SWIFT_FLAGS[@]}" -gt 0 ]; then
		__O_BUILD_ARGS+=("OTHER_SWIFT_FLAGS=\$(inherited) $(fJoinEntries "${__A_CUR_SWIFT_FLAGS[@]}")")
	fi
	if [ "${#__A_CUR_LDFLAGS[@]}" -gt 0 ]; then
		__O_BUILD_ARGS+=("OTHER_LDFLAGS=\$(inherited) $(fJoinEntries "${__A_CUR_LDFLAGS[@]}")")
	fi

	fVerifyConfiguredFlags "${__O_BUILD_ARGS[@]}"
	fRunLogged "${__A_CUR_LOG}" xcodebuild archive -archivePath "${__O_ARCHIVE_PATH}" "${__O_BUILD_ARGS[@]}"
	fVerifyCompileFlags

	[ -d "${__O_FRAMEWORK}" ] || fDie "[${__IN_NAME}] Framework not found at '${__O_FRAMEWORK}'."
	fVerifyBinaryHardening "${__O_FRAMEWORK}/${__A_PRODUCT_NAME}"

	mkdir -p "${__O_TARGET_DIR}"
	rm -rf "${__O_TARGET_DIR}/${__A_PRODUCT_NAME}.framework"
	cp -R "${__O_FRAMEWORK}" "${__O_TARGET_DIR}/" || fDie "Cannot copy framework to '${__O_TARGET_DIR}'."

	fLog "OK" "${__O_TARGET_DIR}/${__A_PRODUCT_NAME}.framework"
	return 0
}

# --------------------------
# @fAdHocSignFramework
# @description Ad-hoc sign a framework in the output directory (creates _CodeSignature/).
#
# @arg $1 string Output subdirectory relative to the output directory (e.g. IOS/Simulator).
#
# @stderr Log line and codesign output, error message on failure.
# @exitcode 0 Framework signed.
# @exitcode 1 Signing failed (script terminates).

fAdHocSignFramework() {

	local __IN_OUTPUT_SUBDIR="${1}"
	local __O_FRAMEWORK="${__A_OUTPUT_DIR}/${__IN_OUTPUT_SUBDIR}/${__A_PRODUCT_NAME}.framework"

	fCheckTools codesign
	codesign --force --sign - --timestamp=none "${__O_FRAMEWORK}" || fDie "Ad-hoc signing of '${__O_FRAMEWORK}' failed."
	fLog "OK" "Ad-hoc signed ${__O_FRAMEWORK}"
	return 0
}

# --------------------------
# @fPinGradleWrapper
# @description --hardening max: verify the project's gradle-wrapper.jar against the official
#              checksum and pin the Gradle distribution SHA-256 (distributionSha256Sum), so
#              the wrapper refuses a tampered distribution. Both checksums come from
#              services.gradle.org over HTTPS.
#
# @stderr OK lines, error message on failure.
# @exitcode 0 Wrapper verified and distribution pinned.
# @exitcode 1 Unexpected wrapper setup, download failure or checksum mismatch (script terminates).

fPinGradleWrapper() {

	local __O_PROPS="${__A_ANDROID_SOURCE_DIR}/gradle/wrapper/gradle-wrapper.properties"
	local __O_JAR="${__A_ANDROID_SOURCE_DIR}/gradle/wrapper/gradle-wrapper.jar"
	local __O_URL=""
	local __O_NAME=""
	local __O_VERSION=""
	local __O_DIST_SHA=""
	local __O_JAR_EXPECTED=""
	local __O_JAR_ACTUAL=""

	[ -f "${__O_PROPS}" ] && [ -f "${__O_JAR}" ] || fDie "[android] Gradle wrapper files not found."
	__O_URL="$(sed -n 's/^distributionUrl=//p' "${__O_PROPS}" | sed 's/\\:/:/g' | tr -d '\r' | head -n 1)"
	case "${__O_URL}" in
		https://services.gradle.org/distributions/gradle-*-bin.zip|https://services.gradle.org/distributions/gradle-*-all.zip) ;;
		*) fDie "[android] unexpected Gradle distributionUrl: '${__O_URL}'" ;;
	esac
	__O_NAME="${__O_URL##*/}"
	__O_VERSION="${__O_NAME#gradle-}"
	__O_VERSION="${__O_VERSION%-bin.zip}"
	__O_VERSION="${__O_VERSION%-all.zip}"

	fFetch "https://services.gradle.org/distributions/gradle-${__O_VERSION}-wrapper.jar.sha256" "${__A_WORK_DIR}/gradle-wrapper.jar.sha256" \
		|| fDie "[android] cannot download gradle-wrapper.jar checksum for Gradle ${__O_VERSION}"
	__O_JAR_EXPECTED="$(awk 'NR==1 {print tolower($1)}' "${__A_WORK_DIR}/gradle-wrapper.jar.sha256")"
	__O_JAR_ACTUAL="$(fSha256 "${__O_JAR}")"
	[ "${__O_JAR_EXPECTED}" = "${__O_JAR_ACTUAL}" ] \
		|| fDie "[android] gradle-wrapper.jar checksum mismatch (expected ${__O_JAR_EXPECTED}, got ${__O_JAR_ACTUAL})"
	fLog "OK" "[android] gradle-wrapper.jar verified: ${__O_JAR_ACTUAL}"

	fFetch "${__O_URL}.sha256" "${__A_WORK_DIR}/gradle-dist.sha256" \
		|| fDie "[android] cannot download Gradle distribution checksum: ${__O_URL}.sha256"
	__O_DIST_SHA="$(awk 'NR==1 {print tolower($1)}' "${__A_WORK_DIR}/gradle-dist.sha256")"
	case "${__O_DIST_SHA}" in
		*[!0-9a-f]*|"") fDie "[android] malformed Gradle distribution checksum" ;;
	esac
	[ "${#__O_DIST_SHA}" -eq 64 ] || fDie "[android] malformed Gradle distribution checksum"
	grep -v '^distributionSha256Sum=' "${__O_PROPS}" > "${__O_PROPS}.tmp" || true
	printf 'distributionSha256Sum=%s\n' "${__O_DIST_SHA}" >> "${__O_PROPS}.tmp"
	mv -f "${__O_PROPS}.tmp" "${__O_PROPS}"
	fLog "OK" "[android] Gradle ${__O_VERSION} distribution SHA-256 pinned: ${__O_DIST_SHA}"
	return 0
}

# --------------------------
# @fVerifyAarNoNative
# @description --hardening on/max: ensure the AAR holds no native libraries (jni/*.so). The
#              Android library is Kotlin only; native code would need C hardening flags that
#              this build does not apply.
#
# @arg $1 string Path of the built AAR.
#
# @stderr OK line, error message when native code is found.
# @exitcode 0 No native code.
# @exitcode 1 Native code found (script terminates).

fVerifyAarNoNative() {

	local __IN_AAR="${1}"
	local __O_NATIVE=""
	__O_NATIVE="$(unzip -Z1 "${__IN_AAR}" 2>/dev/null | grep -E '^jni/.*\.so$' || true)"
	[ -z "${__O_NATIVE}" ] || fDie "[android] AAR contains native code, C hardening flags are not applied: $(printf '%s' "${__O_NATIVE}" | tr '\n' ' ')"
	fLog "OK" "[android] AAR holds no native code (Kotlin/JVM only)"
	return 0
}

# --------------------------
# @fBuildAndroidAar
# @description Build the RevenueCat "purchases" Android library (defaults flavor, release)
#              with the project's Gradle wrapper, using the resolved Android SDK and NDK.
#              Gradle output goes to <work>/logs/android.log.
#
# @stdout Absolute path of the built AAR.
# @stderr Log lines, error message on failure.
# @exitcode 0 AAR built.
# @exitcode 1 Build failed (script terminates).

fBuildAndroidAar() {

	local __O_AAR="${__A_ANDROID_SOURCE_DIR}/purchases/build/outputs/aar/purchases-defaults-release.aar"
	local __O_LOG="${__A_WORK_DIR}/logs/android.log"

	mkdir -p "${__A_WORK_DIR}/logs"
	: > "${__O_LOG}"
	fLog "INFO" "[android] Building ${__A_PRODUCT_NAME}.aar (purchases, defaults release, log: ${__O_LOG})"

	printf 'sdk.dir=%s\n' "${__A_ANDROID_SDK}" > "${__A_ANDROID_SOURCE_DIR}/local.properties"
	chmod +x "${__A_ANDROID_SOURCE_DIR}/gradlew"
	if [ "${__A_HARDENING_LEVEL}" = "max" ]; then
		fPinGradleWrapper
	fi

	fRunLogged "${__O_LOG}" env \
		ANDROID_HOME="${__A_ANDROID_SDK}" \
		ANDROID_SDK_ROOT="${__A_ANDROID_SDK}" \
		ANDROID_NDK_HOME="${__A_ANDROID_NDK}" \
		"${__A_ANDROID_SOURCE_DIR}/gradlew" -p "${__A_ANDROID_SOURCE_DIR}" --no-daemon --console=plain :purchases:assembleDefaultsRelease

	[ -f "${__O_AAR}" ] || fDie "AAR not found at '${__O_AAR}'."
	if [ "${__A_HARDENING_LEVEL}" != "off" ]; then
		fVerifyAarNoNative "${__O_AAR}"
	fi
	printf '%s\n' "${__O_AAR}"
	return 0
}

# --------------------------
# @fInstallAndroidAar
# @description Copy the built AAR into the Android arch subdirectory of the output directory.
#
# @arg $1 string Path of the built AAR.
# @arg $2 string Android ABI name (arm64-v8a or armeabi-v7a).
#
# @stderr Log line, error message on failure.
# @exitcode 0 AAR copied.
# @exitcode 1 Copy failed (script terminates).

fInstallAndroidAar() {

	local __IN_AAR="${1}"
	local __IN_ABI="${2}"
	local __O_TARGET_DIR="${__A_OUTPUT_DIR}/Android/${__IN_ABI}"

	mkdir -p "${__O_TARGET_DIR}"
	cp -f "${__IN_AAR}" "${__O_TARGET_DIR}/${__A_PRODUCT_NAME}.aar" || fDie "Cannot copy AAR to '${__O_TARGET_DIR}'."
	fLog "OK" "${__O_TARGET_DIR}/${__A_PRODUCT_NAME}.aar"
	return 0
}

# --------------------------
# @fCleanup
# @description Remove the temporary work directory on success (called on script exit).
#              On failure the work directory (with its logs) is kept.
#
# @stderr Kept work directory path on failure.
# @exitcode 0 Always.

fCleanup() {

	local __O_RC=$?
	if [ -n "${__A_WORK_DIR}" ] && [ -d "${__A_WORK_DIR}" ]; then
		if [ "${__O_RC}" -eq 0 ]; then
			rm -rf "${__A_WORK_DIR}"
		else
			fLog "ERROR" "Work directory kept: ${__A_WORK_DIR}"
		fi
	fi
	return 0
}

# --------------------------
# @fMain
# @description Script entry point: parse parameters, download the latest releases
#              and build every selected target.
#
# @arg $@ string Script command line parameters.
#
# @stderr Log lines.
# @exitcode 0 All selected targets built.
# @exitcode 1 Any step failed.

fMain() {

	local __O_TAG=""
	local __O_AAR=""

	fParseArguments ${1+"$@"}
	fResolveFuzzing
	fCheckTools curl tar sed grep sort awk tr perl

	fLog "INFO" "Targets: ${__A_ARCHS}"
	fLog "INFO" "Output:  ${__A_OUTPUT_DIR}"
	fLog "INFO" "Hardening: ${__A_HARDENING_LEVEL} | fuzzing: ${__A_FUZZING}${__A_FUZZ_MODE:+ (${__A_FUZZ_MODE})}"

	if fHasAppleArch; then
		[ "$(uname -s)" = "Darwin" ] || fDie "Apple targets can only be built on macOS."
		fCheckTools xcodebuild xcrun
	fi
	if fHasAndroidArch; then
		fCheckTools java unzip
		if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
			fDie "Required tool 'sha256sum' or 'shasum' not found in PATH."
		fi
		fResolveAndroidNdk
	fi

	__A_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/revenuecat-build.XXXXXX")"
	trap fCleanup EXIT

	if fHasAppleArch; then
		__A_IOS_SOURCE_DIR="${__A_WORK_DIR}/purchases-ios"
		__O_TAG="$(fDownloadLatestRelease "${__A_IOS_REPO}" "${__A_IOS_SOURCE_DIR}")" || fDie "Cannot get ${__A_IOS_REPO}."
		fLog "OK" "${__A_IOS_REPO} ${__O_TAG}"

		if fHasArch "ios-arm64"; then
			fBuildAppleFramework "generic/platform=iOS" "ios-arm64" "IOS/Device" "iphoneos" ""
		fi
		if fHasArch "ios-simulator-arm64"; then
			fBuildAppleFramework "generic/platform=iOS Simulator" "ios-simulator-arm64" "IOS/Simulator" "iphonesimulator" "-simulator"
			fAdHocSignFramework "IOS/Simulator"
		fi
	fi

	if fHasAndroidArch; then
		__A_ANDROID_SOURCE_DIR="${__A_WORK_DIR}/purchases-android"
		__O_TAG="$(fDownloadLatestRelease "${__A_ANDROID_REPO}" "${__A_ANDROID_SOURCE_DIR}")" || fDie "Cannot get ${__A_ANDROID_REPO}."
		fLog "OK" "${__A_ANDROID_REPO} ${__O_TAG}"

		__O_AAR="$(fBuildAndroidAar)"
		if fHasArch "android-arm64-v8a"; then
			fInstallAndroidAar "${__O_AAR}" "arm64-v8a"
		fi
		if fHasArch "android-armeabi-v7a"; then
			fInstallAndroidAar "${__O_AAR}" "armeabi-v7a"
		fi
	fi

	fLog "OK" "Done."
	return 0
}

fMain ${1+"$@"}
