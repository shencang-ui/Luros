<p align="center">
  <img src="Documents/Site/icon.png" width="108" alt="Luros">
</p>

<h1 align="center">Luros</h1>

<p align="center">
  <strong>Write, build, debug, and ship — right on your iPhone or iPad.</strong>
</p>

<p align="center">
  <a href="https://github.com/1103945342/Luros/releases"><img src="https://img.shields.io/github/v/release/1103945342/Luros?style=flat-square&color=5E28D6&label=Release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/iOS%20%7C%20iPadOS-16.0%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="iOS and iPadOS 16.0 or later">
  <img src="https://img.shields.io/badge/Bootstrap-RootHide%20%7C%20Rootless-14B8A6?style=flat-square" alt="RootHide and Rootless">
  <img src="https://img.shields.io/badge/UI-13%20Languages-6366F1?style=flat-square" alt="13 Languages">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square" alt="MIT License"></a>
</p>

<p align="center">
  <b>English</b> · <a href="README.zh-Hans.md">简体中文</a>
  &nbsp;|&nbsp;
  <a href="https://1103945342.github.io/Luros/">Package Source</a> ·
  <a href="https://github.com/1103945342/Luros/releases">Releases</a> ·
  <a href="Documents/Releases/">Changelog</a>
</p>

<p align="center">
  <img src="Documents/screenshots.jpg" alt="Luros" width="100%">
</p>

Luros is a full-featured on-device IDE for jailbroken iOS and iPadOS 16.0+ (both RootHide and rootless). Write, compile, sign, package, install, inspect logs, symbolicate crashes, and ship iOS tweaks, apps, command-line tools, preference bundles, and Android APKs directly from your device — no Mac, no Xcode, and no Apple ID required.

---

## Core Highlights

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>iOS On-Device Build Pipeline</h3>
      <ul>
        <li><strong>Apple CLT &amp; SDKs:</strong> Side-by-side Command Line Tools (14.2–27.2) for C, C++, Objective-C &amp; Swift with automatic self-tests, plus SDK import from archives, folders, or Git branches.</li>
        <li><strong>Templates &amp; Formats:</strong> UIKit apps (<code>.deb</code> or <code>.ipa</code> with <code>PlugIns/</code> extensions &amp; in-place bundle ID replacement), tweaks, CLI tools, preference bundles, custom build workspaces, and auto-generated <code>.xcodeproj</code> files.</li>
        <li><strong>Protection &amp; Signing:</strong> Built-in LLVM IR string encryption, control-flow obfuscation, Objective-C symbol renaming, symbol stripping, incremental build caching, <code>ldid</code> signing, bundled installer daemon, and cross-bootstrap release publishing.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>Android Development &amp; Wireless ADB</h3>
      <ul>
        <li><strong>On-Device Toolchain:</strong> Managed OpenJDK 17, Android SDK, Build-Tools, Gradle, CMake, and NDK setup with live download progress and cache management.</li>
        <li><strong>Kotlin, Compose &amp; NDK:</strong> Compile Gradle projects directly on the phone with adaptive memory/CPU build profiles, release keystore injection, and <code>apksigner</code> verification.</li>
        <li><strong>Wireless ADB:</strong> Pair once over Wi-Fi, manage connected Android devices, install signed APKs, and stream live <code>logcat</code> directly from Settings or the AI agent.</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>Multi-Provider AI Agent</h3>
      <ul>
        <li><strong>Flexible Backends:</strong> GitHub Copilot, Claude, ChatGPT Codex, DeepSeek, OpenCode, Antigravity, Trae, Raccoon, WorkBuddy, custom OpenAI-compatible endpoints, or API keys — with visual context &amp; quota progress bars.</li>
        <li><strong>Safe Autonomous Workflow:</strong> Plan, Strict, Relaxed, and Full approval modes; every edit is checkpointed in Git for instant rewind, fork, or replay; mid-turn message queuing and steering.</li>
        <li><strong>Deep Capabilities:</strong> Multi-agent sub-conversation delegation, editable on-device Memory, Skills &amp; slash commands, WeChat channel, Capstone disassembler, and Keystone assembler.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>Full-Stack JS &amp; Native UIKit Plugins</h3>
      <ul>
        <li><strong>Complete Plugin Surface:</strong> Extend Luros with <code>manifest.json</code>, <code>backend.js</code>, and HTML panels (sheet or full-screen, safe-area &amp; keyboard aware) without restarting the app.</li>
        <li><strong>Rich Integration Points:</strong> Custom agent tools, lifecycle hooks, prompt injections, chat cards, composer/navbar slots, sidebar entries, and scheduled background jobs.</li>
        <li><strong>Direct UIKit Runtime (<code>ctx.native</code>):</strong> Safely inspect the view tree, hook Objective-C methods, and attach custom layers, paths, transforms, and animations — automatically tracked and cleanly reverted on unload.</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>Desktop Pet HUD</h3>
      <ul>
        <li><strong>System-Wide Overlay:</strong> A floating desktop companion visible across every app displaying live agent activity, speech bubbles, and interactive action menus.</li>
        <li><strong>Tactile Interaction:</strong> Configurable size and lifetime, instant hide toggle, custom sprite packs, and accurate docked edge hit-testing that follows the drawn frame.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>Self-Contained Workspace &amp; Git</h3>
      <ul>
        <li><strong>Built-In Essentials:</strong> Syntax-highlighted Runestone code editor, flicker-free PTY terminal with responsive keyboard resizing, structured file browser, and Third-Party Tools dependency resolver.</li>
        <li><strong>Git &amp; GitHub Integration:</strong> Branches, stashes, squash, force-with-lease previews, automatic <code>luros-backup/&lt;time&gt;</code> safety snapshots, plus GitHub Issues &amp; Pull Requests review/merge.</li>
        <li><strong>Stealth &amp; Maintenance:</strong> Isolated RootHide control paths inside the bootstrap, single-file toolchain/SDK/project portability, in-app self-updates with SHA-256 verification, and 13 interface languages.</li>
      </ul>
    </td>
  </tr>
</table>

---

## Installation

### Package Source (Recommended)

Add the official repository to your preferred package manager, or visit the [Luros Package Source](https://1103945342.github.io/Luros/) page:

```text
https://1103945342.github.io/Luros/repo/
```

Once Luros is installed, future releases can be checked, verified against `SHA256SUMS`, and installed directly inside the app via **Settings ▸ About ▸ Check for Updates**.

### Direct `.deb` Download

Download the package matching your jailbreak bootstrap from [Releases](https://github.com/1103945342/Luros/releases) and verify its checksum against `SHA256SUMS`:

| Bootstrap | Architecture | Package Filename |
| --- | --- | --- |
| **RootHide** | `iphoneos-arm64e` | `com.fluoxetine.luros_<version>_iphoneos-arm64e.deb` |
| **Rootless** (`/var/jb`) | `iphoneos-arm64` | `com.fluoxetine.luros_<version>_iphoneos-arm64.deb` |

> [!NOTE]
> **Requirements:** iOS or iPadOS 16.0 or later on an A12 chip or newer. Luros ships as a single self-contained `.deb` — no external installer daemon, terminal, or file browser package is required. Check [Compatibility](Documents/Compatibility.md) for Swift toolchain OS/CPU support.

<details>
<summary>Bundled Templates &amp; Agent Extensions (included inside Luros.app)</summary>

Luros carries all four project templates and the agent's assembler and disassembler out of the box. Installing a standalone copy overrides the bundled version, and Luros continues working if any extension is removed.

| Component | Provides |
| --- | --- |
| `com.fluoxetine.luros.dev.app` | UIKit apps in Objective-C or Swift |
| `com.fluoxetine.luros.dev.tweak` | Tweaks (requires an injection framework on the target device; Luros itself does not) |
| `com.fluoxetine.luros.dev.cli` | Command-line tools in C or Objective-C |
| `com.fluoxetine.luros.dev.preferences` | Settings preference bundles |
| `com.fluoxetine.luros.agent-tools.disassembler` | Agent disassembler powered by Capstone |
| `com.fluoxetine.luros.agent-tools.assembler` | Agent assembler powered by Keystone (GPL-2.0; source published with each release) |

</details>

---

## Open in Luros

Repository READMEs can include an **Open in Luros** badge so users can inspect and import a repository with confirmation before anything runs:

```markdown
[![Open in Luros](https://1103945342.github.io/Luros/open/badge.svg)](https://1103945342.github.io/Luros/open/?url=https%3A%2F%2Fgithub.com%2Fowner%2Frepo)
```

Set `url` to the URL-encoded HTTPS repository address and optionally append `&branch=<name>`. No commands, prompts, or credentials are passed through the link. Private repositories require signing in under **Settings ▸ Git**.

---

## Build from Source

Luros supports both **on-device incremental builds** and **macOS Xcode builds** (there is no Simulator target):

- **On-Device Self-Build:** Follow [On-Device Build Guide](Documents/OnDeviceBuild.md) (`Scripts/build-on-device.sh` / `Scripts/ondevice`).
- **Mac / Xcode Build:** Open `Luros.xcodeproj` in the latest Xcode. Install `dpkg`, `ldid`, `zstd`, and `swiftformat` from your preferred package manager, then run:

```sh
make harness      # run unit & harness tests on Mac
make check        # project, packaging, string, and accessibility gates
make deb-all      # package both RootHide and rootless .debs
make install DEVICE_HOST=<address> FLAVOR=roothide
```

Contributor conventions are documented in [AGENTS.md](AGENTS.md), and [Console](Documents/Console.md) documents headless scripted automation.

---

## Documentation

| Guide | Topic |
| --- | --- |
| [Releases](Documents/Releases/) | Per-version changelogs (`main` tracks ahead of the latest tag) |
| [Compatibility](Documents/Compatibility.md) | iOS version, architecture & Swift toolchain compatibility matrix |
| [Plugins](Documents/Plugins.md) | Full-stack JavaScript plugin manifest, hooks, panels & UI slots |
| [Native UI (Plugins)](Documents/PluginNative.md) | `ctx.native` Objective-C runtime, view tree & tracked hooks |
| [On-Device Build](Documents/OnDeviceBuild.md) | Building & deploying Luros directly on a jailbroken iOS device |
| [Distribution](Documents/Distribution.md) | Cross-bootstrap packaging, validation & repository publishing |
| [Xcode Integration](Documents/Xcode.md) | Generated `.xcodeproj` workflows & Mac synchronization |
| [Headless Console](Documents/Console.md) | Scripted headless agent & IDE automation |

---

## Privacy & Feedback

- **Privacy:** Agent and Git credentials live strictly in the local device Keychain and never sync. There is zero telemetry — prompts go only to the provider you configure, and diagnostic journals are redacted before disk write.
- **Report a Problem:** Use **Settings ▸ Report a Problem** or [open a GitHub issue](https://github.com/1103945342/Luros/issues/new). Please search existing issues first and attach logs from **Settings ▸ Logs** after reviewing them for private project names or paths.

## Acknowledgements & License

Apple's Command Line Tools and iPhoneOS SDKs remain Apple's property under Apple's terms and are never distributed by Luros; the default SDK index points to [1103945342/iOS-SDKs](https://github.com/1103945342/iOS-SDKs). Third-party open-source notices are available in [Licenses/](Licenses/) and in-app under **Settings ▸ Open Source Licenses**.

Released under the [MIT License](LICENSE).
