# AHCL documentation (English)

[简体中文](../../MyApplication/docs/README.md) · **English**

AHCL (AyakaOverleaf) is a third-party open-source HarmonyOS client for self-hosted Overleaf-compatible (Ayakaleaf) LaTeX services. Start with the project README for an overview; the app connects to the Ayakaleaf service you deploy or are authorized to use. [Project README](../../README.en.md)

| What you need | Document |
| --- | --- |
| Understand the app modules and the client/service split | [Docs index (Chinese)](../../MyApplication/docs/README.md) |
| Report an issue or submit a change | [Contributing to AHCL](../../CONTRIBUTING.en.md) |
| Identify a release snapshot, its source commit and file hashes | [Source snapshot manifest](../../MyApplication/SOURCE_SNAPSHOT.json) |
| Read the license for AHCL code and the terms for third-party files | [License](../../MyApplication/LICENSE) · [Notices](../../MyApplication/NOTICE) · [Third-party license texts](../../MyApplication/third-party-notices/README.md) |

The dependency lock and component manifests identify the build inputs; product definitions record the device and channel configuration, and the build scripts determine which inputs each product uses. [Dependency lock](../../MyApplication/deps.lock) · [Product definitions](../../MyApplication/config/products.json)

The public snapshot keeps the source, scripts and runtime resources needed to rebuild the app. Raw device logs, private diagnostics, internal work logs and release signing procedures stay outside the snapshot. Building a HAP requires your own HarmonyOS toolchain; signing an installable package additionally requires your own signing configuration.
