[![YouTube](https://img.shields.io/badge/YouTube-@ArboreusSystems-FF0000?style=flat&logo=youtube&logoColor=white)](https://www.youtube.com/@ArboreusSystems) [![Telegram](https://img.shields.io/badge/Telegram-@ArboreusSystems-26A5E4?style=flat&logo=telegram&logoColor=white)](https://t.me/ArboreusSystems)
====================
# Arboreus build scripts for static third-party libraries on iOS, Android and macOS

A set of bash scripts that download, verify and cross-compile third-party C/C++ libraries as **static libraries plus headers** for mobile and desktop Qt 6 applications. Every script builds the same five targets, takes the same core command-line parameters, prints the same plain-text log format and writes the same output layout, so the results can be linked side by side from one CMake project. Every script except libFuzzer can also make **fuzzing builds** (sanitizers + libFuzzer coverage) of its library.

The RevenueCat script is the exception: it builds the RevenueCat in-app purchase SDK, which is Swift (iOS) and Kotlin (Android) code, as a framework and an AAR, with its own command line and output layout. See [RevenueCat SDK](#revenuecat-sdk).

| Library                                    | Script                   | Default version                                                              | Purpose                                                                    | Status    |
|--------------------------------------------|--------------------------|------------------------------------------------------------------------------|----------------------------------------------------------------------------|-----------|
| [OpenSSL](OpenSSL)                         | `build_openssl.sh`       | latest 3.5.x LTS (resolved at run time)                                      | TLS and crypto (`libssl.a`, `libcrypto.a`)                                 | Available |
| [libssh](LibSSH)                           | `build_libssh.sh`        | 0.12.2                                                                       | SSH client library, OpenSSL backend                                        | Available |
| [libzip](LibZIP)                           | `LibZIP/build_libzip.sh` | 1.11.4                                                                       | ZIP archives with AES encryption (OpenSSL)                                 | Available |
| [Erlang/OTP runtime](LibErlang)            | `build_liberlang.sh`     | 28.5.0.10                                                                    | The BEAM VM as one static `liberlang.a`                                    | Available |
| [Erlang erl_interface](LibErlangInterface) | `build_erl_interface.sh` | latest OTP release                                                           | `libei.a`, `libei_st.a`                                                    | Available |
| [GnuCOBOL runtime](LibGnuCOBOL)            | `build-gnucobol.sh`      | 3.2                                                                          | `libcob.a` with optional ISAM / XML / JSON                                 | Available |
| [GMP](LibGMP)                              | `build-gmp.sh`           | 6.3.0                                                                        | Arbitrary precision arithmetic (required by GnuCOBOL)                      | Available |
| [Berkeley DB](LibBDB)                      | `build-bdb.sh`           | 5.3.28                                                                       | ISAM backend for GnuCOBOL                                                  | Available |
| [LMDB](LibLMDB)                            | `build-lmdb.sh`          | 0.9.36                                                                       | ISAM backend for GnuCOBOL                                                  | Available |
| [libxml2](LibXML2)                         | `build-libxml2.sh`       | 2.15.4                                                                       | XML support for GnuCOBOL                                                   | Available |
| [cJSON](LibCJSON)                          | `build-cjson.sh`         | 1.7.19                                                                       | JSON support for GnuCOBOL                                                  | Available |
| [json-c](LibJSONC)                         | `build-json-c.sh`        | 0.19                                                                         | JSON support for GnuCOBOL                                                  | Available |
| [libFuzzer](LibFuzzer)                     | `build_libfuzzer.sh`     | LLVM 21.1.8                                                                  | Fuzzing engine for test targets                                            | Available |
| [RevenueCat SDK](RevenueCat)               | `build_revenuecat.sh`    | latest `purchases-ios` / `purchases-android` releases (resolved at run time) | In-app purchases: `RevenueCat.framework` (iOS), `RevenueCat.aar` (Android) | Available |

The scripts build for iOS (arm64 device), iOS Simulator (arm64), macOS (arm64), and Android (arm64-v8a, armeabi-v7a). Apple targets need a macOS host with Xcode; Android targets build on macOS or Linux with the Android NDK. When a script is started without a target, it builds every target the host can build; on a Linux host the Apple targets are skipped.

Only static archives (`.a`) and headers are produced: no shared libraries, frameworks or XCFrameworks. The RevenueCat script is the only exception (iOS, iOS Simulator and Android only, frameworks and AARs, see [RevenueCat SDK](#revenuecat-sdk)). Each library keeps its own upstream license (see [Licenses of the built libraries](#licenses-of-the-built-libraries)).

## Build Architecture

### Common Command Line — all scripts

Every script except RevenueCat accepts the same targets and core options (RevenueCat: see [RevenueCat SDK](#revenuecat-sdk)). Option values can be written as `--opt VALUE` or `--opt=VALUE`. Targets are taken only from the command line; with no target, every target is built.

| Target                | Platform                         | Output folder               |
|-----------------------|----------------------------------|-----------------------------|
| `ios`                 | iOS device, arm64                | `<out>/ios`                 |
| `ios-simulator`       | iOS Simulator, arm64             | `<out>/ios-simulator`       |
| `macos`               | macOS, arm64                     | `<out>/macos`               |
| `android-arm64-v8a`   | Android arm64-v8a                | `<out>/android/arm64-v8a`   |
| `android-armeabi-v7a` | Android armeabi-v7a              | `<out>/android/armeabi-v7a` |
| `android`             | both Android ABIs                |                             |
| `all` (or no target)  | every target this host can build |                             |

| Option              | Meaning                                                                                                                                  |
|---------------------|------------------------------------------------------------------------------------------------------------------------------------------|
| `--out DIR`         | Output directory for the finished libraries and headers                                                                                  |
| `--work DIR`        | Work directory for downloads, sources, build trees, probes and logs                                                                      |
| `--ndk DIR`         | Android NDK. When not given, the newest NDK in `$ANDROID_HOME/ndk/<version>` is used (no other environment variable is read for the NDK) |
| `--api N`           | Minimum Android API level (default 30; 24 for OpenSSL, libssh, libzip, Erlang and libFuzzer)                                             |
| `--hardening LEVEL` | `off`, `on` or `max` (default `max`); every script except libFuzzer, see [Hardening](#hardening)                                         |
| `--fuzzing on\|off` | Fuzzing build (default `off`); every script except libFuzzer, see [Fuzzing Builds](#fuzzing-builds)                                      |
| `--fuzz-mode MODE`  | With `--fuzzing on` only: `asan` (default), `msan` or `tsan`                                                                             |
| `-h`, `--help`      | Show the script's help                                                                                                                   |

Older option names of each script still work as aliases (for example `--install-dir`, `--output-dir`, `--build-dir`, `--work-dir`, `--android-api`, `iossim`, `ios-arm64`).

### Output Layout

Only Android has architecture sub-folders; the Apple targets are arm64 only:

```
<out>/
├── ios/{include,lib}
├── ios-simulator/{include,lib}
├── macos/{include,lib}
└── android/
    ├── arm64-v8a/{include,lib}
    └── armeabi-v7a/{include,lib}
```

The `android/<abi>` folders use the same names as CMake's `ANDROID_ABI`, so a Qt for Android project can select the right library with `${ANDROID_ABI}`.

**Static Libraries Only:** after each target is built, its folder is checked. It may hold only:

* `lib/*.a` that are real static libraries: a plain `!<arch>` archive, or a universal (fat) Mach-O file whose every architecture slice is such an archive (Erlang Interface merges its Apple libraries with `lipo -create`, which gives a universal file even for one architecture). The check reads the magic bytes as hex text and extracts each slice with `xcrun lipo -thin`.
* headers under `include/` (`.h`, `.hpp`, `.hh`, `.inc`, `.def`).
* the scripts' own plain-text notes: `hardening.txt` (Erlang), `HARDENING.txt` and `LINKING.txt` (libzip).

CMake package and pkg-config files are removed after install. Anything else stops the build: shared libraries (`.so`, `.dylib`), frameworks (`.framework`, `.xcframework`), libraries that are symbolic links, or other files. `BUILD_INFO.txt` (OpenSSL, libFuzzer) and `SHA256SUMS` (Erlang Interface) sit in the output root, outside the target folders.

### Console Output

All output is plain text without colors, one line per message:

```
<UNIX time in ms> (HH:MM:SS) [STATUS] message
1797058792123 (01:12:32) [OK   ] [android-armeabi-v7a] libcrypto.a: stack protector present
```

* **Status:** `OK`, `INFO`, `WARN` or `ERROR`, padded to five characters. `INFO` and `OK` go to stdout, `WARN` and `ERROR` to stderr.
* **Tool Output:** configure, CMake, make and compiler output goes to log files in the work directory. When a step fails, the end of its log is printed in the same format, followed by the log path; autoconf scripts also print the first errors from `config.log`.
* **Configure Notes (Erlang):** OTP's "applications disabled" summary is shown as `INFO`, its `configure: WARNING:` lines as `WARN`, each prefixed with the target name.
* **curl** keeps its own progress output.
* **RevenueCat:** every line goes to stderr; xcodebuild and Gradle output goes to `<work>/logs/<target>.log`.

### Source Integrity

* **Pinned SHA-256:** Every tarball is verified against a SHA-256 pinned in the script, on every run, including cached downloads. A different version needs its own hash (`--sha256`, `__A_<LIB>_SHA256`, or the script's documented variable).
* **HTTPS Only:** Downloads use HTTPS with TLS 1.2 or newer (always in the OpenSSL, libssh, libzip, Erlang and libFuzzer scripts; with `--hardening max` in the template scripts). With `--hardening max`, OpenSSL and libzip also refuse non-HTTPS redirects.
* **OpenSSL:** The newest patch release of the newest supported LTS series is resolved from the official git tags; the tarball is checked against the published SHA-256. The GPG signature is checked with `--verify-gpg`, and with `--hardening max` whenever gpg is installed (import the OpenSSL release keys first, or use `--hardening on`).
* **Berkeley DB `config.sub` / `config.guess`:** BDB 5.3.28 needs current copies of these two files.
  * With `--hardening max` (default) they come from a fixed commit of the GCC mirror on GitHub, whose content never changes, and each file is checked against a SHA-256 pinned in the script. A cached copy is used only while it matches the pin. If the download fails, the local automake copy is used; automake is not required otherwise.
  * With `--hardening on|off` (and so with `--fuzzing on`) they come from the moving upstream branch; their hash is recorded on first use in `checksums.sha256` next to the script and checked on later runs.
* **libFuzzer:** The LLVM tarball must carry a valid OpenPGP signature from a pinned LLVM release-manager key and match a pinned SHA-256. The script runs in a scrubbed environment and refuses to run as root.
* **RevenueCat:** the latest releases of `purchases-ios` and `purchases-android` are resolved through the GitHub API and downloaded over HTTPS with TLS 1.2 or newer; with `--hardening max` redirects must stay on HTTPS. RevenueCat publishes no checksums or signatures for its source archives, so `--hardening max` prints a warning that HTTPS is the only protection. With `--hardening max` the Android build also checks `gradle-wrapper.jar` against the checksum published on services.gradle.org and pins the SHA-256 of the Gradle distribution.
* **Archive Checks:** Archive members with absolute paths, `..` or links are rejected where the script extracts untrusted archives.

### Hardening

Every script except libFuzzer takes `--hardening off|on|max`; without it, `max` is used. Each flag is test-compiled with the real target compiler first and only kept when the compiler accepts it; skipped flags are reported as `WARN`.

| Level           | What it does                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
|-----------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `off`           | No hardening flags (a warning is printed)                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `on`            | Basic set: `-fstack-protector-strong`, `_FORTIFY_SOURCE=2` (template scripts: 3, else 2), `-Wformat -Wformat-security`; Android linker notes                                                                                                                                                                                                                                                                                                                                                      |
| `max` (default) | Everything below, plus bounds-check traps (`-fsanitize=bounds -fsanitize-trap=bounds`, no sanitizer runtime needed) and the strictest source checks of each script: pinned hash required and risky features off (template scripts), pinned `config.sub`/`config.guess` (Berkeley DB), no unverifiable local OTP source tree (Erlang), no OTP `SHA256.txt`-only trust (Erlang Interface), strict prebuilt-OpenSSL checks (libzip), GPG check when gpg is installed (OpenSSL), HTTPS-only redirects |

Flags used with `max`:

* **Stack Protection:** `-fstack-protector-strong`, `-fstack-clash-protection` (not available for 32-bit ARM and Apple targets; skipped with a warning there).
* **Fortify:** `_FORTIFY_SOURCE=3` when the toolchain and its C library really implement it (checked with a probe), otherwise `2`.
* **Initialisation & Overflow:** `-ftrivial-auto-var-init=zero`, `-fno-strict-overflow`, `-fno-delete-null-pointer-checks` (OpenSSL, libssh, libzip, Erlang).
* **Format Security:** `-Wformat -Wformat-security`, `-Werror=format-security` where supported.
* **arm64:** `-mbranch-protection=standard` (PAC + BTI) where the compiler accepts it.
* **Android Linker Notes:** `-z relro`, `-z now`, `-z noexecstack` and 16 KB page alignment. A static library cannot set linker flags of the final app, so the scripts document the flags the application must use.
* **Template Scripts** (GMP, Berkeley DB, LMDB, libxml2, cJSON, json-c, GnuCOBOL): `--security` is kept as another name for `--hardening max`.
* **RevenueCat:** Swift and Kotlin code, so the C flags above do not apply; it has its own flag set, see [RevenueCat SDK](#revenuecat-sdk).
* **libFuzzer:** built WITHOUT hardening flags, the way upstream builds it, for full fuzzing functionality: `-O2 -g`, frame pointers kept, libFuzzer itself not instrumented (`-fno-sanitize=all`), `-fPIC`. Both `libFuzzer.a` (with `main`) and `libFuzzerNoMain.a` (for `LLVMFuzzerRunDriver`) plus `FuzzedDataProvider.h` are produced. The compiler's own defaults (for example a default stack protector) still apply.

### Fuzzing Builds

Every script except libFuzzer takes `--fuzzing on|off` (default `off`). With `--fuzzing on`, the library is built for fuzzing with libFuzzer, and hardening is switched off completely (as with `--hardening off`), because fortify and zero-initialisation hide the bugs the sanitizers look for. `--fuzz-mode` is only accepted with `--fuzzing on`.

| `--fuzz-mode`    | Flags                                         | Notes                                                                                                                                                                                    |
|------------------|-----------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `asan` (default) | `-fsanitize=fuzzer-no-link,address,undefined` | Buffer overflows, use-after-free and undefined behaviour in one build                                                                                                                    |
| `msan`           | `-fsanitize=fuzzer-no-link,memory,undefined`  | Uninitialised reads + undefined behaviour. Every library linked into the fuzzer (libc++, OpenSSL, `libFuzzer.a`, ...) must be MSan-instrumented too; OpenSSL is then built with `no-asm` |
| `tsan`           | `-fsanitize=fuzzer-no-link,thread`            | ThreadSanitizer conflicts with ASan and MSan, so it is always its own build                                                                                                              |

ASan + MSan and TSan + ASan/MSan are not offered: those sanitizers cannot be combined.

| Target                          | `asan` | `msan` | `tsan` |
|---------------------------------|--------|--------|--------|
| iOS device                      | yes    | no     | no     |
| iOS Simulator                   | yes    | no     | yes    |
| macOS                           | yes    | no     | yes    |
| Android arm64-v8a / armeabi-v7a | yes    | no     | no     |

* **RevenueCat:** iOS targets only, with Swift's `-sanitize=` options; `msan` is not available (Swift has no MemorySanitizer) and Android targets stop the build. See [RevenueCat SDK](#revenuecat-sdk).
* **Common Flags:** `-g -fno-omit-frame-pointer` for readable stack traces. `fuzzer-no-link` adds libFuzzer's coverage instrumentation to the library without linking libFuzzer itself.
* **Probe per Target:** before each target is built, a small test program with a function call and a comparison (so the coverage hooks are referenced just like in configure's and CMake's own tests) is compiled **and linked** with the fuzzing flags. The probe files are kept in `<work>/flagtest/` (libzip: `<out>/flagtest/`; scripts with the earlier probe pipe it through stdin, see [Limitations](#limitations)). The first candidate that links is used:
  1. `-fsanitize=fuzzer-no-link,<sanitizers>` — the full set (Apple targets).
  2. the same plus `-fno-sanitize-coverage=stack-depth` — **Android NDK**: its sanitizer runtime lacks libFuzzer's `__sancov_lowest_stack` (`__emutls_v.__sancov_lowest_stack` at API < 29), so every configure/CMake link test would fail. Only the optional stack-depth metric is dropped; sanitizers, coverage counters and comparison tracing stay.
  3. `-fsanitize=<sanitizers> -fsanitize-coverage=inline-8bit-counters,indirect-calls,trace-cmp,pc-table` — compilers without `fuzzer-no-link`.

  If none links, the build stops with `--fuzz-mode X ... is not supported for this target (compiler or sanitizer runtime missing)`.
* **Erlang on Android:** the sanitizer runtime exports functions bionic does not have at the target API level (for example `mallopt` before API 26). With `--fuzzing on`, every function OTP's configure looks for is linked twice, plainly against bionic and with the fuzzing flags; a function that links only with the fuzzing flags is reported to configure as missing (`ac_cv_func_<name>=no`), as in a build without fuzzing.
* **Erlang on iOS:** OTP's build-time driver modules (`dyntrace.so` and others) are linked with the target's LDFLAGS, so they get the sanitizer runtime too.
* **Output:** use a separate `--out` for fuzzing builds, so they do not replace the release libraries. A changed flag set makes the scripts rebuild the affected target from scratch. A fuzzer is linked with `-fsanitize=fuzzer,<same sanitizers>` against these libraries; libzip should use a fuzzing build of OpenSSL as well (its OpenSSL hardening check only warns with `--fuzzing on`).

### Dependencies Between Scripts

* **OpenSSL first:** `build_libssh.sh`, `LibZIP/build_libzip.sh` and `build_liberlang.sh` link against a **prebuilt static OpenSSL** in the output layout above. Build it with `build_openssl.sh`, then pass the folder with `--openssl-dir DIR`. libzip checks the library itself (`lib/libcrypto.a` must be a static archive, the OpenSSL headers must exist) and stops when `--openssl-dir` is missing or wrong.
* **GnuCOBOL last:** `build-gnucobol.sh` builds only `libcob.a`. Build GMP (required) and the optional backends first, then pass their output folders: `--gmp`, `--bdb` or `--lmdb`, `--libxml2`, `--cjson` or `--json-c`.

### RevenueCat SDK

`RevenueCat/build_revenuecat.sh` downloads the latest GitHub releases of [purchases-ios](https://github.com/RevenueCat/purchases-ios) and [purchases-android](https://github.com/RevenueCat/purchases-android) and builds:

* **iOS / iOS Simulator:** the `RevenueCat` scheme of `RevenueCat.xcworkspace`, archived with `xcodebuild` for arm64 only, the same way RevenueCat builds its own XCFramework (`BUILD_LIBRARY_FOR_DISTRIBUTION=YES`, `RC_XCFRAMEWORK`). The result is a dynamic `RevenueCat.framework` with Swift module interfaces, usable with `@import RevenueCat`. The device framework is unsigned, the simulator framework is ad-hoc signed; sign it when embedding it into the app.
* **Android:** the `purchases` module (`:purchases:assembleDefaultsRelease`) with the project's Gradle wrapper. The library is Kotlin only, so the same `RevenueCat.aar` is copied into each ABI folder. The AAR does not contain its Maven dependencies (Play Billing, AndroidX, ...); the app's Gradle file must declare them.

| Target                | Platform             | Output                                     |
|-----------------------|----------------------|--------------------------------------------|
| `ios-arm64`           | iOS device, arm64    | `<out>/IOS/Device/RevenueCat.framework`    |
| `ios-simulator-arm64` | iOS Simulator, arm64 | `<out>/IOS/Simulator/RevenueCat.framework` |
| `android-arm64-v8a`   | Android arm64-v8a    | `<out>/Android/arm64-v8a/RevenueCat.aar`   |
| `android-armeabi-v7a` | Android armeabi-v7a  | `<out>/Android/armeabi-v7a/RevenueCat.aar` |

| Option               | Meaning                                                                                                                                                  |
|----------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------|
| `-a`, `--arch LIST`  | Comma-separated targets from the table above (may be repeated); without it, all targets are built                                                        |
| `-o`, `--output DIR` | Output directory (default `./RevenueCat`)                                                                                                                |
| `-n`, `--ndk DIR`    | Android NDK. When not given, the newest NDK in `$ANDROID_HOME/ndk/<version>`. The Android SDK is `$ANDROID_HOME`, or the folder two levels above the NDK |
| `--hardening LEVEL`  | `off`, `on` or `max` (default `max`)                                                                                                                     |
| `--fuzzing on\|off`  | Fuzzing build (default `off`), iOS targets only                                                                                                          |
| `--fuzz-mode MODE`   | With `--fuzzing on` only: `asan` (default), `msan` or `tsan`                                                                                             |
| `-h`, `--help`       | Show the script's help                                                                                                                                   |

The work directory is a temporary folder: it is removed after a successful run and kept (with its logs) when the build fails.

**Hardening.** Each Swift flag is test-compiled with the real `swiftc` of the target first. Before the build, the flags must be present in the resolved Xcode build settings; after the build, they must be on the real `swiftc` command line of the RevenueCat module, and the framework binary is checked for the stack protector symbols.

| Level           | iOS (Swift)                                                                                                                                                         | Android (Kotlin)                                                                     |
|-----------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------|
| `off`           | No hardening flags (a warning is printed)                                                                                                                           | No checks                                                                            |
| `on`            | `-enforce-exclusivity=checked`, `-Xfrontend -enable-stack-protector`, `-O` with Swift's runtime safety checks kept (no `-Ounchecked`, no `-remove-runtime-asserts`) | The AAR must hold no native libraries (`jni/*.so`)                                   |
| `max` (default) | `on` plus `-Xfrontend -enable-move-inout-stack-protector` (skipped with a warning when not supported)                                                               | `on` plus `gradle-wrapper.jar` checksum check and pinned Gradle distribution SHA-256 |

**Fuzzing.** With `--fuzzing on`, hardening is switched off and the iOS frameworks are built with `-sanitize=fuzzer-no-link,<sanitizers> -g`, or with `-sanitize=<sanitizers> -sanitize-coverage=edge,indirect-calls,trace-cmp,inline-8bit-counters,pc-table` when `swiftc` has no `fuzzer-no-link`. The sanitizer runtime is linked into the framework with `-fsanitize=<sanitizers>`, so the app must be built with the same sanitizer. Before each target, a small Swift library is compiled and linked with these flags; if none of them works, the build stops.

| Target                          | `asan` | `msan` | `tsan` |
|---------------------------------|--------|--------|--------|
| iOS device                      | yes    | no     | no     |
| iOS Simulator                   | yes    | no     | yes    |
| Android arm64-v8a / armeabi-v7a | no     | no     | no     |

Android is a Kotlin/JVM library without native code, so it cannot be a fuzzing build: `--fuzzing on` with an Android target (also the default "all targets") stops the build. Use `-a ios-arm64,ios-simulator-arm64`.

---

## Setup

### 1. Requirements

* bash (3.2 or newer, the macOS system bash works), curl, tar, make, perl (plus cmake for json-c, cJSON, libssh and libzip; git for OpenSSL; gpg for libFuzzer).
* Xcode with command line tools (iOS, iOS Simulator, macOS targets).
* Android NDK r26+ recommended (r23+ for some scripts, tested up to r30), installed with the Android SDK Manager. Set `ANDROID_HOME` to the Android SDK or pass `--ndk DIR`.
* automake is optional: Berkeley DB uses its `config.sub`/`config.guess` only as a fallback.
* RevenueCat: Xcode (iOS targets); JDK 17 or newer, the Android SDK and unzip (Android targets, Gradle 9).

### 2. Build OpenSSL and the libraries that need it

```bash
# All targets this host can build, into ./deps/openssl
./OpenSSL/build_openssl.sh --out ./deps/openssl

# libssh, libzip and Erlang against that OpenSSL
./LibSSH/build_libssh.sh       --openssl-dir ./deps/openssl --out ./deps/libssh
./LibZIP/build_libzip.sh       --openssl-dir ./deps/openssl --out ./deps/libzip
./LibErlang/build_liberlang.sh --openssl-dir ./deps/openssl --out ./deps/liberlang
```

### 3. Build only some targets

```bash
# One Android ABI with a specific NDK and API level
./LibGMP/build-gmp.sh android-arm64-v8a --ndk ~/Library/Android/sdk/ndk/27.2.12479018 --api 30 --out ./deps/gmp

# iOS device and simulator only
./LibFuzzer/build_libfuzzer.sh ios ios-simulator --out ./deps/libfuzzer
```

### 4. Build GnuCOBOL with its dependencies

```bash
./LibGMP/build-gmp.sh        --out ./deps/gmp
./LibLMDB/build-lmdb.sh      --out ./deps/lmdb
./LibXML2/build-libxml2.sh   --out ./deps/libxml2
./LibCJSON/build-cjson.sh    --out ./deps/cjson

./LibGnuCOBOL/build-gnucobol.sh --out ./deps/gnucobol \
    --gmp ./deps/gmp --lmdb ./deps/lmdb --libxml2 ./deps/libxml2 --cjson ./deps/cjson
```

Every template script uses `--hardening max` by default, so the dependencies are hardened like `libcob.a`. Pass the same `--hardening LEVEL` to all of them if you need another level.

### 5. Fuzzing builds

```bash
# libFuzzer itself (always without hardening, no fuzzing options)
./LibFuzzer/build_libfuzzer.sh --out ./fuzz/libfuzzer

# ASan + UBSan builds of the libraries, into a separate tree
./OpenSSL/build_openssl.sh --fuzzing on --out ./fuzz/openssl
./LibZIP/build_libzip.sh   --fuzzing on --openssl-dir ./fuzz/openssl --out ./fuzz/libzip

# ThreadSanitizer: macOS and iOS Simulator only
./LibGMP/build-gmp.sh macos ios-simulator --fuzzing on --fuzz-mode tsan --out ./fuzz-tsan/gmp
```

### 6. RevenueCat SDK

```bash
# All targets: iOS device + simulator frameworks and the Android AAR, into ./deps/RevenueCat
./RevenueCat/build_revenuecat.sh --output ./deps/RevenueCat

# iOS only
./RevenueCat/build_revenuecat.sh -a ios-arm64,ios-simulator-arm64 -o ./deps/RevenueCat

# Android only, with a specific NDK
./RevenueCat/build_revenuecat.sh -a android-arm64-v8a,android-armeabi-v7a --ndk ~/Library/Android/sdk/ndk/27.2.12479018 -o ./deps/RevenueCat

# ASan + UBSan fuzzing build of the iOS frameworks, into a separate tree
./RevenueCat/build_revenuecat.sh -a ios-arm64,ios-simulator-arm64 --fuzzing on -o ./fuzz/RevenueCat
```

## Licenses of the built libraries

| Library                                           | License                                    |
|---------------------------------------------------|--------------------------------------------|
| OpenSSL 3                                         | Apache License 2.0                         |
| libssh                                            | LGPL 2.1                                   |
| libzip                                            | BSD 3-Clause                               |
| Erlang/OTP                                        | Apache License 2.0                         |
| GnuCOBOL (libcob)                                 | LGPL 3                                     |
| GMP                                               | LGPL 3 or GPL 2 (dual)                     |
| Berkeley DB 5.3                                   | Sleepycat License (6.x and later are AGPL) |
| LMDB                                              | OpenLDAP Public License                    |
| libxml2, cJSON, json-c                            | MIT                                        |
| libFuzzer (LLVM)                                  | Apache License 2.0 with LLVM Exceptions    |
| RevenueCat SDK (purchases-ios, purchases-android) | MIT                                        |

## Limitations

* The scripts cross-compile and check the produced archives, but they cannot set the linker hardening of the final application, and they do not test the libraries at run time on devices.
* Only the listed targets are built: iOS arm64, iOS Simulator arm64, macOS arm64, Android arm64-v8a and armeabi-v7a (RevenueCat: no macOS).
* RevenueCat always builds the latest releases; there is no version pin and no checksum for its source archives.
* MSan is not available for any of these targets, and TSan only for macOS and the iOS Simulator (see [Fuzzing Builds](#fuzzing-builds)).
* The fuzzing probe with the Android stack-depth fallback is in the BDB, GMP, GnuCOBOL, json-c, Erlang, libssh and libzip scripts. `build-cjson.sh`, `build-lmdb.sh`, `build-libxml2.sh`, `build_erl_interface.sh` and `build_openssl.sh` still use the earlier probe (a `main` without calls, piped to the compiler), so their Android fuzzing builds can fail with `undefined symbol: __sancov_lowest_stack`.

## Support developing 

If you like this module, you could be supporting it:
* via [![Tribute](https://img.shields.io/badge/Tribute-Donate-2CA5E0?style=flat)](https://web.tribute.tg/d/W0E)
* via [![Telegram](https://img.shields.io/badge/Telegram-Donate-26A5E4?style=flat&logo=telegram&logoColor=white)](https://t.me/tribute/app?startapp=dW0E)
* just by giving the star to this repository

## Author

* **Arboreus Systems** – [arboreus.systems](https://arboreus.systems)
* **Alexandr Kirilov** – [alexandr.kirilov.center](https://alexandr.kirilov.center/)