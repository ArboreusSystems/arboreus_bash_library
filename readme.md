# Arboreus BASH Scripts Library

A collection of BASH scripts by [Arboreus Systems](https://arboreus.systems) for building, configuring, and managing third-party C/C++ and system libraries for using for MacOS, iOS, Android.

## Resources

* [https://arboreus.systems](https://arboreus.systems)
* [https://www.linkedin.com/company/arboreus-systems](https://www.linkedin.com/company/arboreus-systems)
* [https://t.me/ArboreusSystems](https://t.me/ArboreusSystems)

## Overview

This repository provides modular BASH scripts organized by library to automate setup and build workflows for environments including MacOS, Android, and iOS.

## Included Libraries & Modules

The repository contains script directories for the following dependencies:

* **LibBDB** – Berkeley DB build/setup scripts
* **LibCJSON** – cJSON parser scripts
* **LibErlang** – Erlang runtime/library scripts
* **LibErlangInterface** – Erlang C interface (`erl_interface`) scripts
* **LibGMP** – GNU Multiple Precision Arithmetic Library scripts
* **LibGnuCOBOL** – GnuCOBOL compiler/library scripts
* **LibJSONC** – JSON-C library scripts
* **LibLMDB** – Lightning Memory-Mapped Database scripts
* **LibSSH** – libssh networking library scripts
* **LibXML2** – XML C parser and toolkit scripts
* **LibZIP** – C library for reading, creating, and modifying zip archives
* **OpenSSL** – Cryptography and SSL/TLS toolkit scripts

## Supported Platforms & Ecosystems

Based on the repository configuration, these scripts target workflows involving:
* **Operating Systems / Targets:** Tested successfully on MacOS, Android, iOS. Not tested on Linux or Windows systems (BASH)
* **Ecosystems & Tooling:** Qt / QtQuick / Bash / Xcode / Android SDK

## Repository Structure

```text
arboreus_bash_library/
├── LibBDB/
├── LibCJSON/
├── LibErlang/
├── LibErlangInterface/
├── LibGMP/
├── LibGnuCOBOL/
├── LibJSONC/
├── LibLMDB/
├── LibSSH/
├── LibXML2/
├── LibZIP/
├── OpenSSL/
├── INFO
├── LICENSE
└── readme.md
```

## Getting Started

1. **Clone the repository:**
   ```bash
   git clone https://github.com
   cd arboreus_bash_library
   ```

2. **Navigate to a target library folder:**
   ```bash
   cd OpenSSL
   ```

3. **Review and run the desired script:**
   Inspect the script variables/paths before executing, then make it executable and run it:
   ```bash
   chmod +x <script_name>.sh
   ./<script_name>.sh
   ```

## License

See the [LICENSE](LICENSE) file in this repository for licensing details.

## Author

* **Arboreus Systems** – [arboreus.systems](https://arboreus.systems)
