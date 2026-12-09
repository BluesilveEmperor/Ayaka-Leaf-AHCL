<div align="center">
  <img src="./assets/ahcl-icon-216.png" width="112" height="112" alt="AHCL icon">
  <h1>AHCL · AyakaOverleaf</h1>
  <p>Use your own Ayakaleaf (Overleaf-compatible) LaTeX services on HarmonyOS</p>
  <p><a href="README.md" lang="zh-CN">简体中文</a> · <strong>English</strong></p>
  <p><a href="https://github.com/LZZLHY/amcl/releases">GitHub releases</a> · <a href="CONTRIBUTING.md">Contributing</a> · <a href="https://github.com/LZZLHY/amcl/issues">Issues</a></p>
</div>

AHCL (AyakaOverleaf) is a third-party open-source HarmonyOS client for self-hosted Overleaf-compatible (Ayakaleaf) LaTeX services, aligned with Plain Craft Launcher 2. Starting with 2.0.0 the app transforms from the AMCL Minecraft launcher: Minecraft launching is removed and the home screen is rebuilt around four tabs — Service, Workbench, Projects & Templates, and Settings. Documents compile on the Ayakaleaf service you connect to; the app handles connection, editing, templates, projects and sync management.

## Device requirements

- **Full hosting features** require a HarmonyOS 2in1 / desktop-form device (such as a MateBook): the app guides you through installing the Ayakaleaf service stack (Agent) locally, with deployment guidance, a service dashboard, start/stop control and backups. The stack runs inside the openEuler environment provided by the **Fusion Dev Engine** (installable from AppGallery); see the [deployment guide](docs/ayakaleaf-deploy-guide.md) for setup steps.
- **Join-collaboration mode** targets all device form factors (phones / tablets / computers): no local hosting needed — paste the host's invitation code to join a collaboration and use the workbench (cross-network scenarios are meshed via EasyTier; see the "Remote collaboration" section of the deployment guide).
- App updates move to an independent line as of 2.0.0 ([ahcl/](ahcl/)): AHCL clients read only the new line; the frozen AMCL 1.x line and the new line never push to each other.

## Service stack and variants

Document compilation depends on the Ayakaleaf service stack (Overleaf-compatible services + a TeX Live distribution), which is **never embedded in the app package (HAP)**: the stack ships as a standalone distribution package hosted on any HTTP(S) static host, with both in-app online download and offline import channels (per-chunk SHA256 verification + resumable transfer). Each stackVersion offers three variants — `full` (curated complete package set, default) / `cn` (Chinese-typesetting slim set) / `hs` (nine high-school subjects) — differing only in the TeX Live package collection; installs cross-check the manifest `variant` field against the selected variant and abort on mismatch. See the [deployment & release guide](docs/ayakaleaf-deploy-guide.md) for artifact conventions and operations.

## Building from source

The public application project lives in [`MyApplication/`](MyApplication/) — import that directory in DevEco Studio. Routine builds go through `MyApplication/build-hap.ps1` (parameterized by Product / HapKind / BuildMode), or the DevEco / Hvigor entry points; install the HarmonyOS toolchain and your own signing configuration yourself. Each release publishes a source snapshot whose manifest and originating commit can be verified in [SOURCE_SNAPSHOT.json](MyApplication/SOURCE_SNAPSHOT.json).

The interface uses ArkTS / ArkUI. Update feeds and version records live at the repository root (frozen AMCL line: `update.json`, `changelog.json`, `updates/`) and under [`ahcl/`](ahcl/) (the AHCL line).

## Licensing

AHCL's own code is licensed under GPL-3.0-only; third-party components retain their respective licenses and copyrights. **Service-stack distribution boundary**: the HAP embeds no service-stack binaries — ayakaleaf-pro (AGPL-3.0), MongoDB (SSPL), TeX Live (LPPL/GPL), plus nginx, Node.js, EasyTier and others are obtained either through stack distribution packages (built and hosted by publishers themselves) or downloaded from their official sources at deploy time; distribution compliance for those components is the responsibility of whoever builds and hosts the stack package. This project is not affiliated with or endorsed by Overleaf (Digital Science) or any Ayakaleaf service operator; the Overleaf name and trademark belong to their respective owners. [License](LICENSE) · [Notices](MyApplication/NOTICE) · [Contributing](CONTRIBUTING.md)

## Documentation

- [Deployment & release guide](docs/ayakaleaf-deploy-guide.md) — hosting conventions, three-line version relationships, deployment steps (shared folder / one-command deploy / variants / remote collaboration) and the troubleshooting FAQ;
- [SyncTeX acceptance checklist](docs/synctex-acceptance.md) — injection-script porting fidelity records and full-scenario acceptance items;
- [US0 decoupling audit](docs/us0-decouple-audit.md) — the zero-residue audit of the AMCL → AHCL transformation.

This README was written with AI.
