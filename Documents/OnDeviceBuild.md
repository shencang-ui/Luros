# On-Device Build Workflow (No Xcode / No SwiftPM)

`Scripts/ondevice/` compiles, links, signs, and packages the entire Luros project directly on a jailbroken iOS device (roothide or rootless) using the local Luros Swift 5.10 / Clang toolchain and iPhoneOS 17.4 SDK — **without touching Xcode project files, SwiftPM manifests, CI workflows, or repository Swift sources**, so macOS / Xcode / GitHub Actions builds remain 100% unaffected.

## Design Principles

1. **Zero Mac/CI interference**:
   - All generated overlays (`xpc/xpc.h`, `libxpc.tbd`, `libSystemOverlay.tbd`, `libswiftUIKit.tbd`), Swift 5.10 staged source copies, dev-flavor identifier transforms, object files, static archives, and `.deb` packages live exclusively under `.build/ondevice/` (gitignored).
   - Vendored SwiftPM checkouts live under `Vendor/packages/` (gitignored) and never alter `Luros.xcodeproj` or `Package.resolved`.
2. **Manifest-driven dependency graph (`Scripts/ondevice/manifests.py`)**:
   - Automatically parses every `Packages/*/Package.swift`, `Vendor/packages/*/Package.swift`, and `Luros.xcodeproj/project.pbxproj` (synchronized groups, exclusions, bridging header, package product dependencies, linker settings, and `.xcframework` slices).
   - No hand-maintained 100-module list that goes stale when files or targets are added.
3. **Parallel, incremental, content-cached compilation (`Scripts/ondevice/compiler.py`)**:
   - Native per-file Swift incremental compilation (`-incremental -j N -output-file-map` with `.swiftdeps`) for large first-party executables (`Luros`, `lurosd`) and `--debug` builds so editing a single Swift file recompiles only that file in seconds; multi-threaded Swift WMO (`-wmo -num-threads N`) for static/library modules; parallel C/C++/ObjC/asm compilation into static archives (`lib<Target>.a`), all stat- and SHA-256-cached.
   - Native mixed Swift + Objective-C support (e.g., `Luros` with `Luros/PetHUD/*.m`, `PluginNativeExceptionGuard.m`, and `LurosPetHUD-Bridging-Header.h`).
   - Preserves unstripped binaries under `.build/ondevice/<flavor>-<config>-<arch>/symbols/` for crash symbolication while running `strip -x` on release outputs and packing with `dpkg-deb -Zzstd -z3` (~54 MB `.deb`, matching Xcode release output).
4. **Full 7-binary coverage**:
   - Builds `lurosd`, `luros-build`, `luros-environment`, `luros-diagnostics`, `luros-log-reader`, **`luros-agent`** (including `kwwk`, `swift-nio`, `NIOHTTP2`, `NIOSSL`/BoringSSL, `swift-crypto`, `libwebp`, `libpng`, `Cstb`, `LurosAgent`, `LurosAgentWorker`), and `Luros`.
   - Compiles all binaries as `arm64` (matching Xcode and `GhosttyKit.xcframework/ios-arm64`), while setting the Debian package `Architecture:` to `iphoneos-arm64e` on roothide and `iphoneos-arm64` on rootless.
5. **Coexisting `LurosDev` flavor**:
   - `--flavor dev` (default) applies staged-only identifier transforms (`com.fluoxetine.luros.dev`, `LurosDev.app`, `lurosd-dev`, `/usr/libexec/luros-dev/`, `com.fluoxetine.luros.service.dev`) so the device-built package installs cleanly beside release `Luros.app` and shares `~/Documents/com.fluoxetine.luros`.

## Quick Start

### 1. First-time vendor sync (only needed once or after `Package.resolved` updates)

```sh
python3 -m Scripts.ondevice vendor --sync --force kwwk libwebp libpng swift-collections swift-nio swift-nio-ssl swift-nio-http2 swift-asn1
```

> `vendor.py` pins `swift-collections` (`1.1.4`), `swift-nio` (`2.82.0`), `swift-nio-ssl` (`2.31.0`), and `swift-nio-http2` (`1.36.0`) to their semver-compatible native Swift 5.10 releases on-device and automatically initializes git submodules (`libwebp`, `libpng`, `zlib`). macOS/CI stays on `Package.resolved`.

### 2. Fast incremental build & in-place install (`LurosDev`, recommended for daily dev)

```sh
# Auto-detect changes across all 7 products; compile & atomically replace ONLY changed files
sh Scripts/dev-install.sh

# Only check, incrementally compile, and install the Luros app (skip daemon & workers)
sh Scripts/dev-install.sh Luros
# or: sh Scripts/dev-install.sh --app

# Only build & install lurosd-dev (restarts com.fluoxetine.lurosd.dev) or a single worker
sh Scripts/dev-install.sh lurosd
sh Scripts/dev-install.sh luros-agent

# Force full .deb packaging + dpkg -i (also runs automatically on first install)
sh Scripts/dev-install.sh --deb
```

### 3. Full `.deb` build & package (`LurosDev` `.deb`)

```sh
sh Scripts/build-on-device.sh
# Or build + install via dpkg -i:
sh Scripts/build-on-device.sh --install
```

Output: `.build/ondevice/dev-release-arm64/packages/com.fluoxetine.luros.dev_<version>+<build>_iphoneos-arm64e.deb`

### 4. Common workflows

```sh
# Inspect auto-discovered dependency DAG
python3 -m Scripts.ondevice graph

# Check vendored package status
python3 -m Scripts.ondevice vendor

# Incremental rebuild of a single binary (e.g. Luros or luros-agent)
python3 -m Scripts.ondevice build --flavor dev --config release --products Luros
python3 -m Scripts.ondevice build --flavor dev --config release --products luros-agent

# Faster debug build
sh Scripts/build-on-device.sh --debug

# Release-shaped package (com.fluoxetine.luros)
sh Scripts/build-on-device.sh --release-flavor

# Clean build
sh Scripts/build-on-device.sh --clean
```

## Module Layout

| File | Responsibility |
| --- | --- |
| `Scripts/build-on-device.sh` | One-command shell entry point (terminal & Luros external build runner) |
| `Scripts/ondevice/env.py` | Auto-discovers toolchain, SDK, version, bootstrap, and generates `.build/ondevice/overlay/` (`xpc/xpc.h`, `libxpc.tbd`, `libSystemOverlay.tbd`, `libswiftUIKit.tbd`) |
| `Scripts/ondevice/manifests.py` | Parses `Package.swift` manifests & `Luros.xcodeproj/project.pbxproj` into a dependency DAG |
| `Scripts/ondevice/vendor.py` | Syncs `Vendor/packages/` from `Package.resolved` (with Swift 5.10 pin overrides & submodule init) |
| `Scripts/ondevice/compat.py` | Token-aware Swift 6 -> 5.10 source staging + staged dev-flavor overlay |
| `Scripts/ondevice/compiler.py` | Parallel C/C++/ObjC/asm + multi-threaded Swift WMO compiler, archiver, linker, `otool -L` libvroot check, and `ldid` signer |
| `Scripts/ondevice/packager.py` | Compiles `Localizable.xcstrings`, synthesizes `Info.plist`, bundles resources/LaunchDaemon/`DEBIAN/*`, signs binaries, and runs `dpkg-deb` |
| `Scripts/ondevice/cli.py` | CLI dispatcher (`graph`, `vendor`, `build`, `package`) |
