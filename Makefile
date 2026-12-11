# Luros Xcode build and jailbreak Debian packaging (roothide, rootless)

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

ROOT_DIR            := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
PROJECT             := $(ROOT_DIR)/Luros.xcodeproj
# The app scheme builds lurosd too: the app target depends on the daemon.
SCHEME              := Luros
CONFIGURATION       ?= Release
# Inside the repository, which .gitignore covers. A copy under /private/tmp is
# a clean build after every reboot and every periodic clean-up — minutes here —
# so the incremental build the loop relies on never survived the night. CI
# passes its own path, so a runner still starts clean.
DERIVED_DATA        ?= $(ROOT_DIR)/build/DerivedData

DEVICE_DESTINATION  := generic/platform=iOS
PRODUCTS_DIR        := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)-iphoneos
TARGET_INTERMEDIATES := $(DERIVED_DATA)/Build/Intermediates.noindex/Luros.build/$(CONFIGURATION)-iphoneos
APP_BUNDLE          := $(PRODUCTS_DIR)/Luros.app
DAEMON_BINARY       := $(PRODUCTS_DIR)/lurosd
# The workers lurosd's session host spawns; each one's entitlements are
# Packaging/Workers/<name>.entitlements.
WORKERS             := luros-environment luros-build luros-agent luros-diagnostics luros-log-reader
WORKER_ENTITLEMENTS := $(addprefix $(ROOT_DIR)/Packaging/Workers/,$(addsuffix .entitlements,$(WORKERS)))
PACKAGE_ID          := com.fluoxetine.luros
BUNDLE_ID           := com.fluoxetine.luros
DAEMON_ID           := com.fluoxetine.lurosd
PROJECT_OBJECT_VERSION := 77

# Which jailbreak layout the .deb is built for. roothide relocates the package
# into the jbroot it picked this boot, so its paths ship unprefixed; a rootless
# bootstrap lives at a fixed /var/jb that every path in the package has to
# name. The binaries are identical — only the layout and the architecture
# label differ.
FLAVOR              ?= roothide
ifeq ($(FLAVOR),roothide)
PACKAGE_PREFIX      :=
PACKAGE_ARCHITECTURE := iphoneos-arm64e
else ifeq ($(FLAVOR),rootless)
PACKAGE_PREFIX      := /var/jb
PACKAGE_ARCHITECTURE := iphoneos-arm64
else
$(error FLAVOR must be roothide or rootless, got '$(FLAVOR)')
endif

CONFIG_DIR          := $(ROOT_DIR)/Configuration
VERSION_CONFIG      := $(CONFIG_DIR)/Version.xcconfig
xcconfig_setting     = $(strip $(shell awk -F= '$$1 ~ /^[[:space:]]*$(1)[[:space:]]*$$/ { gsub(/[[:space:]]/, "", $$2); print $$2; exit }' "$(VERSION_CONFIG)"))
APP_VERSION         := $(call xcconfig_setting,MARKETING_VERSION)
# The build number is passed on the xcodebuild line and never written back to
# Version.xcconfig: CI passes its run number, a local build the commit count.
# The xcconfig's own number is what an Xcode-run build carries.
BUILD_NUMBER        ?= $(shell git -C "$(ROOT_DIR)" rev-list --count HEAD 2>/dev/null || echo 1)
DEB_OUTPUT          ?= $(ROOT_DIR)/build/Packages/$(PACKAGE_ID)_$(APP_VERSION)_$(PACKAGE_ARCHITECTURE).deb

# The clang module holding the SDK's XPC_TYPE_* macros as C functions. Xcode
# reaches it through SWIFT_INCLUDE_PATHS in Configuration/Base.xcconfig; the
# hand-rolled harness compile needs the same -I.
XPC_SHIM_DIR        := $(ROOT_DIR)/Shared/XPCShim
XCODEBUILD_WRAPPER  := $(ROOT_DIR)/Scripts/run-xcodebuild.sh
DEB_PACKAGER        := $(ROOT_DIR)/Scripts/package-deb.sh
DEVICE_INSTALLER    := $(ROOT_DIR)/Scripts/install-device.sh
VERSION_APPLIER     := $(ROOT_DIR)/Scripts/apply-version.sh
LICENSE_COLLECTOR   := $(ROOT_DIR)/Scripts/collect-licenses.py
ACCESSIBILITY_CHECK := $(ROOT_DIR)/Scripts/check-accessibility.py
STALE_STRINGS_CHECK := $(ROOT_DIR)/Scripts/check-stale-strings.py
FORMAT_STRINGS_CHECK := $(ROOT_DIR)/Scripts/check-format-strings.py
TRANSLATIONS_CHECK := $(ROOT_DIR)/Scripts/check-translations.py
CATALOG_KEYS_CHECK := $(ROOT_DIR)/Scripts/check-catalog-keys.py
SHELL_DELETES_CHECK := $(ROOT_DIR)/Scripts/check-shell-deletes.py
PERSISTED_READS_CHECK := $(ROOT_DIR)/Scripts/check-persisted-reads.py
OBJC_DATA_CHECK := $(ROOT_DIR)/Scripts/check-objc-data.py
CHAT_PAIRING_CHECK := $(ROOT_DIR)/Scripts/check-chat-pairing.py
RETIRED_APPS_CHECK := $(ROOT_DIR)/Scripts/check-retired-apps.py
CONTROL_DIRECTORY_CHECK := $(ROOT_DIR)/Scripts/check-control-directory.py
SYMBOL_CHECK        := $(ROOT_DIR)/Scripts/check-symbol-availability.py
RPATH_CHECK         := $(ROOT_DIR)/Scripts/check-rpath-dependencies.py
# The agent's system prompt is Packages/LurosAgent/Prompts/*.md, compiled in
# as SystemPromptText.swift; --check fails when the two differ.
PROMPTS_EMBEDDER    := $(ROOT_DIR)/Packages/LurosAgent/Scripts/embed-prompts.py
# The device harness: console scripts and suites on a vphone or a device,
# from the Mac (Documents/Console.md ▸ From the Mac).
DEVICE_TOOL         := $(ROOT_DIR)/Scripts/device.py
CONTROL_TEMPLATE    := $(ROOT_DIR)/Packaging/DEBIAN/control
ENTITLEMENTS        := $(ROOT_DIR)/Packaging/Luros.entitlements
DAEMON_ENTITLEMENTS := $(ROOT_DIR)/Packaging/Lurosd.entitlements
# The widget extension's (Widgets/Extension): sandboxed, the App Group alone.
WIDGET_ENTITLEMENTS := $(ROOT_DIR)/Packaging/LurosWidgets.entitlements
# The development templates whose product is an executable signed with its
# own entitlements, an app or a command-line tool: both carry the app's GPU
# list. A tweak or a preference bundle is a library and runs with the
# entitlements of the process that loads it.
TEMPLATE_ENTITLEMENTS := $(wildcard $(ROOT_DIR)/Extensions/Development/com.fluoxetine.luros.dev.app/templates/*/Packaging/*.entitlements) \
	$(wildcard $(ROOT_DIR)/Extensions/Development/com.fluoxetine.luros.dev.cli/templates/*/Packaging/*.entitlements)
# The one App Group the app and the widget extension share; the snapshot's
# store names it too (Widgets/Shared/ChatWidgetSnapshot.swift).
APP_GROUP           := group.com.fluoxetine.luros
LAUNCH_DAEMON       := $(ROOT_DIR)/Packaging/$(DAEMON_ID).plist
# Every Swift source root, for the greps and the gates that read source.
SOURCE_ROOTS        := $(ROOT_DIR)/Luros $(ROOT_DIR)/Lurosd $(ROOT_DIR)/Shared $(ROOT_DIR)/Widgets $(ROOT_DIR)/Workers $(ROOT_DIR)/Packages/LurosKit/Sources
# The shared package: `make harness` runs its tests on the Mac.
LUROSKIT           := $(ROOT_DIR)/Packages/LurosKit
SWIFTPM_SCRATCH     ?= $(LUROSKIT)/.build
# LurosToolHost links into lurosd's session host; the harness builds it to
# typecheck lurosd, in the scratch path its tests use below.
TOOLHOST            := $(ROOT_DIR)/Packages/LurosToolHost
# The editor's text view and grammars, vendored (Packages/Runestone/README.md).
RUNESTONE           := $(ROOT_DIR)/Packages/Runestone
TOOLHOST_SCRATCH    ?= $(call package_scratch,LurosToolHost)
# Irisin's installer, compiled into lurosd from source (Packages/IrisinKit).
IRISIN_PACKAGE      := $(ROOT_DIR)/Packages/IrisinKit
IRISIN_SCRATCH      ?= $(call package_scratch,IrisinKit)
# Every other standalone package under Packages/ (LurosFormats,
# LurosDiagnostics, LurosAgent, LurosToolHost, and any added later) has
# its tests run by `make harness` too, each in a scratch path of its own:
# its own .build by default, or <SWIFTPM_SCRATCH>-<name> when SWIFTPM_SCRATCH
# is given. Live and network tests stay off unless their variable is set.
# Runestone is UIKit and has no Mac build, so the harness skips it.
HARNESS_PACKAGES    := $(filter-out LurosKit Runestone,$(notdir $(patsubst %/Package.swift,%,$(wildcard $(ROOT_DIR)/Packages/*/Package.swift))))
ifeq ($(origin SWIFTPM_SCRATCH),file)
package_scratch      = $(ROOT_DIR)/Packages/$(1)/.build
else
package_scratch      = $(SWIFTPM_SCRATCH)-$(1)
endif
# The extensions, packaged beside the IDE into build/Packages/: the four
# development extensions (data only) and the agent tool extensions (their
# own executables, the GPL assembler's corresponding source beside them).
PACKAGES_DIR        := $(ROOT_DIR)/build/Packages
SCHEMA_FIXTURES_CHECK := $(ROOT_DIR)/Documents/Schemas/Tools/check-fixtures.py
TEMPLATES_CHECK     := $(ROOT_DIR)/Extensions/Development/check-templates.py
EXTENSIONS_PACKAGER := $(ROOT_DIR)/Extensions/Development/package-extensions.sh
AGENT_TOOLS_BUILDER := $(ROOT_DIR)/Extensions/AgentTools/Disassembler/Scripts/build-agent-tools.sh
AGENT_TOOLS_SCRATCH ?= $(DERIVED_DATA)/AgentToolsSPM
# The four development extensions, which ride inside the app bundle so the IDE
# installs alone. Their own packages remain, to update one without the IDE.
# Agent tool extensions are never recommended (some are GPL; the user installs
# them on purpose).
DEV_EXTENSIONS      := com.fluoxetine.luros.dev.app com.fluoxetine.luros.dev.tweak com.fluoxetine.luros.dev.cli com.fluoxetine.luros.dev.preferences
# The worker packages' scratch paths, which the worker typechecks read.
LUROS_DIAGNOSTICS  := $(ROOT_DIR)/Packages/LurosDiagnostics
DIAGNOSTICS_SCRATCH := $(call package_scratch,LurosDiagnostics)
AGENT_SCRATCH       := $(call package_scratch,LurosAgent)
# The oldest iOS the package claims. `check` refuses one in project.pbxproj.
IOS_DEPLOYMENT_FLOOR := $(shell sed -n 's/^[[:space:]]*IPHONEOS_DEPLOYMENT_TARGET[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' "$(CONFIG_DIR)/Base.xcconfig")
# The oldest iPhoneOS SDK the app is linked against. The SDK, not the floor,
# picks how an iPhone Duo treats the app: linked against iOS 27.1 or later
# it runs edge to edge, its bars laid out vertically beside the content;
# against 27.0 it stays clear of the status bar's edge; against 26 or older
# it sits centred with empty space around it. `build` and `install-app`
# refuse an older SDK, and `_package` reads the SDK back from the app it
# ships. Pick the Xcode with xcode-select or DEVELOPER_DIR (AGENTS.md ▸
# Decisions ▸ The SDK tier).
IOS_SDK_TIER        := 27.1

# A device on the network or behind `iproxy $(DEVICE_PORT) 22`. Set
# DEVICE_PASSWORD empty to use an ssh key instead.
DEVICE_HOST         ?= 127.0.0.1
DEVICE_PORT         ?= 2333
DEVICE_USER         ?= mobile
DEVICE_PASSWORD     ?= alpine
# The vphone VM: VPHONE names it as vphone-launchpad does and its address is
# read from the guest; VPHONE_HOST gives the address instead. With neither,
# the one vphone that is running.
VPHONE              ?=
VPHONE_HOST         ?=
# What the device harness is told: the vphone, and DEVICE_HOST only when it
# was given, so the default loopback port never hides a running vphone.
DEVICE_TOOL_ENV      = VPHONE=$(call shell_word,$(VPHONE)) VPHONE_HOST=$(call shell_word,$(VPHONE_HOST)) \
	DEVICE_USER=$(call shell_word,$(DEVICE_USER)) DEVICE_PASSWORD=$(call shell_word,$(DEVICE_PASSWORD)) \
	$(if $(filter-out file,$(origin DEVICE_HOST)),DEVICE_HOST=$(call shell_word,$(DEVICE_HOST)) DEVICE_PORT=$(call shell_word,$(DEVICE_PORT)))
# `make device-test` runs this suite (Documents/Console/device-harness.json).
SUITE               ?= smoke

# OTHER_CFLAGS on the command line reaches the package targets too, which do
# not read Configuration/Base.xcconfig: BoringSSL (in luros-agent, through
# swift-nio-ssl) spells __FILE__ in its error macros, and without the map
# every one is a derived-data path in the shipped binary. The vendored
# tree-sitter runtime (Packages/Runestone) asserts with __FILE__ the same
# way, from inside the repository.
XCODEBUILD := $(XCODEBUILD_WRAPPER) \
	-project "$(PROJECT)" \
	-scheme "$(SCHEME)" \
	-derivedDataPath "$(DERIVED_DATA)" \
	-skipMacroValidation \
	-skipPackagePluginValidation \
	CODE_SIGNING_ALLOWED=NO \
	CODE_SIGNING_REQUIRED=NO \
	CODE_SIGN_IDENTITY="" \
	CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
	OTHER_CFLAGS='$$(inherited) -ffile-prefix-map=$(DERIVED_DATA)=DerivedData -ffile-prefix-map=$(ROOT_DIR)=.'

ifeq ($(APP_VERSION),)
$(error MARKETING_VERSION is missing from Configuration/Version.xcconfig)
endif

shell_word = '$(subst ','\'',$(1))'

.PHONY: checklist sdk-tier all help print-version print-build-number print-deb-path set-version check format harness build _package deb fast deb-roothide deb-rootless deb-all deb-extensions deb-agent-tools template-archive install vphone install-app vphone-app device-status device-install device-test device-run old-runtime clean

all: deb

help:
	@echo "Luros:"
	@echo "  harness       Host tests on the Mac: RoothideRoot, ExecutableWatch, every package under Packages/, lurosd and the workers typechecked"
	@echo "  check         Validate the project and packaging inputs (the checklist first)"
	@echo "  build         Build the unsigned Luros.app and lurosd for iPhoneOS (iOS $(IOS_SDK_TIER) SDK or later)"
	@echo "  deb           Build, ad-hoc sign and package the .deb (FLAVOR=$(FLAVOR))"
	@echo "  deb-roothide  Package for roothide (unprefixed, iphoneos-arm64e)"
	@echo "  deb-rootless  Package for a rootless bootstrap (/var/jb, iphoneos-arm64)"
	@echo "  deb-all       Both packages from one build, then every extension package"
	@echo "  fast          Build the app per file and put it on the vphone (make vphone-app INCREMENTAL=1): the local loop"
	@echo "  deb-extensions  The four development extensions, roothide and rootless"
	@echo "  deb-agent-tools The agent tool extensions and the assembler's source archive"
	@echo "  install       Package for FLAVOR and update the installation on DEVICE_HOST:DEVICE_PORT"
	@echo "  vphone        Package roothide and update the installation on the vphone (VPHONE=<name>, or the one running)"
	@echo "  vphone-app    Build and put only Luros.app over the vphone's installed one (no gates, harness or package)"
	@echo "  vphone-app INCREMENTAL=1  The same with per-file incremental Swift instead of Release's whole-module: the fast loop"
	@echo "  install-app   The same onto DEVICE_HOST:DEVICE_PORT"
	@echo "  device-status   What the vphone or device has installed, registered and running"
	@echo "  device-install  Install every built package (Luros and its extensions) without building"
	@echo "  device-test     Run a suite of console scripts on it (SUITE=$(SUITE); Scripts/device.py list)"
	@echo "  device-run      Run console scripts by name (SCRIPT='i1-smoke terminal')"
	@echo "  Scripts/device.py --help covers the rest: call, out, open, kill-host, crashes, screenshot, logs, shell"
	@echo "  set-version   Write VERSION=x.y.z [BUILD=n] into Configuration/Version.xcconfig"
	@echo "  clean         Remove derived data and generated packages"

print-version:
	@echo "$(APP_VERSION)"

print-build-number:
	@echo "$(BUILD_NUMBER)"

print-deb-path:
	@echo "$(DEB_OUTPUT)"

set-version:
	@test -n "$(VERSION)" || { echo "usage: make set-version VERSION=1.2.3 [BUILD=42]" >&2; exit 64; }
	@"$(VERSION_APPLIER)" "$(VERSION)" $(BUILD)

checklist:
	@Scripts/check-checklist.sh CHECKLIST.md

# The selected Xcode's iPhoneOS SDK, against IOS_SDK_TIER.
sdk-tier:
	@sdk="$$(xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || true)"; \
	if [[ -z "$$sdk" || "$$(printf '%s\n%s\n' "$(IOS_SDK_TIER)" "$$sdk" | sort -V | head -n1)" != "$(IOS_SDK_TIER)" ]]; then \
		echo "error: the iPhoneOS SDK is $${sdk:-missing}; Luros is linked against iOS $(IOS_SDK_TIER) or later: select Xcode $(IOS_SDK_TIER) or later with xcode-select or DEVELOPER_DIR" >&2; \
		exit 69; \
	fi; \
	echo "ok: iPhoneOS SDK $$sdk"

check harness vphone deb-extensions deb-agent-tools template-archive: checklist

# Swift sources as SwiftFormat writes them for Swift 6.2 (`.swiftformat`:
# vendored code, the templates and generated files are left alone).
format:
	@command -v swiftformat >/dev/null || { echo "error: swiftformat is required (install it with your preferred package manager)" >&2; exit 69; }
	swiftformat "$(ROOT_DIR)"

check:
	@command -v xcodebuild >/dev/null || { echo "error: xcodebuild is required" >&2; exit 69; }
	@command -v ldid >/dev/null || { echo "error: ldid is required (install it with your preferred package manager)" >&2; exit 69; }
	@command -v dpkg-deb >/dev/null || { echo "error: dpkg-deb is required (install it with your preferred package manager)" >&2; exit 69; }
	@test -d "$(PROJECT)" || { echo "error: Luros.xcodeproj is missing" >&2; exit 66; }
	@for script in "$(DEB_PACKAGER)" "$(DEVICE_INSTALLER)" "$(VERSION_APPLIER)" "$(XCODEBUILD_WRAPPER)" \
		"$(LICENSE_COLLECTOR)" "$(ACCESSIBILITY_CHECK)" "$(STALE_STRINGS_CHECK)" "$(FORMAT_STRINGS_CHECK)" "$(TRANSLATIONS_CHECK)" \
		"$(CATALOG_KEYS_CHECK)" "$(SHELL_DELETES_CHECK)" "$(PERSISTED_READS_CHECK)" "$(OBJC_DATA_CHECK)" \
		"$(CHAT_PAIRING_CHECK)" "$(RETIRED_APPS_CHECK)" "$(CONTROL_DIRECTORY_CHECK)" \
		"$(SYMBOL_CHECK)" "$(RPATH_CHECK)" "$(PROMPTS_EMBEDDER)" "$(SCHEMA_FIXTURES_CHECK)" "$(TEMPLATES_CHECK)" \
		"$(EXTENSIONS_PACKAGER)" "$(AGENT_TOOLS_BUILDER)" "$(DEVICE_TOOL)"; do \
		test -x "$$script" || { echo "error: $${script#$(ROOT_DIR)/} is not executable" >&2; exit 66; }; \
	done
	@for xcconfig in Version Base Development Release; do \
		test -f "$(CONFIG_DIR)/$$xcconfig.xcconfig" || { echo "error: Configuration/$$xcconfig.xcconfig is missing" >&2; exit 66; }; \
	done
	@[[ "$(APP_VERSION)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$$ ]] || { echo "error: MARKETING_VERSION must look like 1.2.3, got '$(APP_VERSION)'" >&2; exit 65; }
	@[[ "$(BUILD_NUMBER)" =~ ^[0-9]+$$ ]] || { echo "error: the build number must be an integer, got '$(BUILD_NUMBER)'" >&2; exit 65; }
	@[[ -n "$(IOS_DEPLOYMENT_FLOOR)" ]] || { echo "error: IPHONEOS_DEPLOYMENT_TARGET is missing from Configuration/Base.xcconfig" >&2; exit 65; }
	@objver="$$(sed -n 's/^[[:space:]]*objectVersion = \([0-9]*\);.*/\1/p' "$(PROJECT)/project.pbxproj")"; \
		[[ "$$objver" == "$(PROJECT_OBJECT_VERSION)" ]] || { echo "error: project.pbxproj objectVersion must stay $(PROJECT_OBJECT_VERSION), got '$$objver'" >&2; exit 65; }
	@! grep -nE '^[[:space:]]*(MARKETING_VERSION|CURRENT_PROJECT_VERSION|IPHONEOS_DEPLOYMENT_TARGET) =' "$(PROJECT)/project.pbxproj" \
		|| { echo "error: versions and the deployment target live in Configuration/*.xcconfig, not project.pbxproj — a target-level value shadows the xcconfig" >&2; exit 65; }
	@grep -qF 'collect-licenses.py' "$(PROJECT)/project.pbxproj" \
		|| { echo "error: the Collect Licenses build phase is missing from the Luros target — Settings ▸ About ▸ Licenses would be empty" >&2; exit 65; }
	@test -f "$(ROOT_DIR)/Licenses/review.json" || { echo "error: Licenses/review.json is missing" >&2; exit 66; }
	@# Runestone is vendored source: the runtime and each grammar keep their
	@# upstream LICENSE beside them, and every LICENSE in the package has the
	@# same text in a Licenses/ folder, which the Licenses screen is built from.
	@for grammar in "$(RUNESTONE)"/Sources/TreeSitter*/; do \
		test -f "$$grammar/LICENSE" || { echo "error: $${grammar#$(ROOT_DIR)/} has no LICENSE beside it" >&2; exit 65; }; \
	done
	@for license in "$(RUNESTONE)/LICENSE" "$(RUNESTONE)"/Sources/*/LICENSE; do \
		found=; for notice in "$(ROOT_DIR)"/Licenses/*/LICENSE; do cmp -s "$$license" "$$notice" && { found=1; break; }; done; \
		[[ -n "$$found" ]] || { echo "error: $${license#$(ROOT_DIR)/} has no copy in Licenses/<name>/LICENSE — the Licenses screen would miss it" >&2; exit 65; }; \
	done
	@test -f "$(CONTROL_TEMPLATE)" || { echo "error: Debian control template is missing" >&2; exit 66; }
	@for script in postinst prerm postrm; do \
		sh -n "$(ROOT_DIR)/Packaging/DEBIAN/$$script" || { echo "error: Packaging/DEBIAN/$$script does not parse" >&2; exit 65; }; \
		[[ "$$(grep -c '$(DAEMON_ID)' "$(ROOT_DIR)/Packaging/DEBIAN/$$script")" == 1 ]] \
			|| { echo "error: Packaging/DEBIAN/$$script must name $(DAEMON_ID) exactly once, alone on its line" >&2; exit 65; }; \
	done
	@! grep -nE '[A-Za-z0-9_@]2>' "$(ROOT_DIR)"/Packaging/DEBIAN/* \
		|| { echo "error: a redirect is glued to the word before it above — launchctl would be handed '<label>2' and its errors would show" >&2; exit 65; }
	@python3 "$(ROOT_DIR)/Scripts/test-daemon-registration.py"
	@! grep -nw 'uicache' "$(ROOT_DIR)"/Packaging/DEBIAN/* \
		|| { echo "error: a maintainer hook calls uicache — the bundled icli registers the app" >&2; exit 65; }
	@grep -qE '^Depends:.*firmware \(>= $(IOS_DEPLOYMENT_FLOOR)\).*launchctl' "$(CONTROL_TEMPLATE)" \
		|| { echo "error: control must depend on firmware (>= $(IOS_DEPLOYMENT_FLOOR)) and launchctl" >&2; exit 65; }
	@# The four development extensions ride inside the app bundle, so the IDE
	@# depends on none of them and recommends none of them: a package manager
	@# installs the IDE alone, and one of the four installed on its own only
	@# updates the copy the bundle carries.
	@! grep -nE '^(Pre-Depends|Depends|Recommends|Suggests):.*wiki\.qaq\.luros\.(dev|agent-tools)\.' "$(CONTROL_TEMPLATE)" \
		|| { echo "error: the IDE depends on, recommends or suggests an extension (above)" >&2; exit 65; }
	@# The tool the IDE cannot work without rides inside its bundle too: icli
	@# is committed under Vendor/ with its digest, and the package depends on
	@# none of those packages. The installer is source (Packages/IrisinKit),
	@# compiled into lurosd, so there is no daemon to register or remove.
	@python3 "$(ROOT_DIR)/Scripts/check-vendored-tools.py" "$(ROOT_DIR)"
	@# The terminal and the file browser are the app's own pages: no source
	@# opens a Fila or iGhostVT URL or queries one, and the package depends on
	@# neither. Attribution in a comment names no URL and passes.
	@python3 "$(RETIRED_APPS_CHECK)" "$(ROOT_DIR)"
	@# One control directory, inside mobile's home (<jbroot>/var/mobile/.l.<uid>
	@# on roothide, /var/mobile/.l.<uid> on rootless), never in /tmp or /var/tmp.
	@python3 "$(CONTROL_DIRECTORY_CHECK)" "$(ROOT_DIR)"
	@for extension in $(DEV_EXTENSIONS); do \
		test -f "$(ROOT_DIR)/Extensions/Development/$$extension/manifest.json" \
			|| { echo "error: the app bundle carries $$extension, which Extensions/Development does not have" >&2; exit 66; }; \
	done
	@# Every deb names its package manager icon, one Pages serves from
	@# Documents/Site (Scripts/render-package-icons.py draws the extensions').
	@for control in "$(CONTROL_TEMPLATE)" "$(ROOT_DIR)"/Extensions/*/*/Packaging/*/control "$(ROOT_DIR)"/Extensions/Development/Packaging/*/control; do \
		icon="$$(sed -n 's#^Icon: https://1103945342.github.io/Luros/##p' "$$control")"; \
		[[ -n "$$icon" && -f "$(ROOT_DIR)/Documents/Site/$$icon" ]] \
			|| { echo "error: $${control#$(ROOT_DIR)/} has no Icon: a file in Documents/Site served by Pages" >&2; exit 65; }; \
	done
	@icon="$$(sed -n 's#.*"https://1103945342.github.io/Luros/\(icons/[^"]*\)".*#\1#p' "$(ROOT_DIR)/Packages/LurosKit/Sources/LurosEnvironment/Toolchain/ToolchainPackaging.swift")"; \
		[[ -n "$$icon" && -f "$(ROOT_DIR)/Documents/Site/$$icon" ]] \
			|| { echo "error: the toolchain deb's Icon is not a file in Documents/Site" >&2; exit 65; }
	@# The extension formats against their fixtures, and every development
	@# extension's manifest and templates; the Mac build of the templates is
	@# deb-extensions'.
	@python3 -I -B "$(SCHEMA_FIXTURES_CHECK)" >/dev/null
	@python3 -I -B "$(TEMPLATES_CHECK)" --no-build >/dev/null
	@# Every console script says what a device run needs, sets up and checks.
	@python3 -I -B "$(DEVICE_TOOL)" lint
	@plutil -lint "$(ENTITLEMENTS)" "$(DAEMON_ENTITLEMENTS)" "$(WIDGET_ENTITLEMENTS)" "$(LAUNCH_DAEMON)" $(WORKER_ENTITLEMENTS)
	@for entitlements in $(WORKER_ENTITLEMENTS); do \
		! /usr/libexec/PlistBuddy -c 'Print :com.fluoxetine.luros.client' "$$entitlements" >/dev/null 2>&1 \
			|| { echo "error: $${entitlements#$(ROOT_DIR)/} carries the client entitlement; workers reach the session host by socketpair only" >&2; exit 65; }; \
	done
	@"$(ROOT_DIR)/Scripts/check-gpu-entitlements.py" "$(ENTITLEMENTS)" $(TEMPLATE_ENTITLEMENTS)
	@"$(ROOT_DIR)/Scripts/check-launchd-paths.py" "$(LAUNCH_DAEMON)" --substituted-by "$(DEB_PACKAGER)"
	@# On demand (owner, 2026-10-16): launchd starts lurosd for a message to
	@# its Mach service, and lurosd exits itself once idle. RunAtLoad or
	@# KeepAlive would fight the idle exit — the scaffold's daemon was
	@# restarted, throttled, every few seconds that way.
	@for key in RunAtLoad KeepAlive AbandonProcessGroup; do \
		! /usr/libexec/PlistBuddy -c "Print :$$key" "$(LAUNCH_DAEMON)" >/dev/null 2>&1 \
			|| { echo "error: lurosd is on demand; its launchd plist must not set $$key" >&2; exit 65; }; \
	done
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :MachServices:com.fluoxetine.luros.service' "$(LAUNCH_DAEMON)")" == true ]] \
		|| { echo "error: the launchd plist must advertise com.fluoxetine.luros.service, which is what starts lurosd" >&2; exit 65; }
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :SoftResourceLimits:NumberOfFiles' "$(LAUNCH_DAEMON)")" == "10240" ]] \
		|| { echo "error: the daemon and its sessions require a 10240 soft file-descriptor limit" >&2; exit 65; }
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$(LAUNCH_DAEMON)")" == "@PREFIX@/usr/libexec/lurosd" ]] \
		|| { echo "error: the launchd plist must start @PREFIX@/usr/libexec/lurosd" >&2; exit 65; }
	@# One App Group, the same on the app and the widget extension and in the
	@# snapshot's store; the packager reads both back out of the signed binaries.
	@for entitlements in "$(ENTITLEMENTS)" "$(WIDGET_ENTITLEMENTS)"; do \
		[[ "$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$$entitlements" 2>/dev/null | sed -n 's/^ *\(group\.[^ ]*\)$$/\1/p')" == "$(APP_GROUP)" ]] \
			|| { echo "error: $${entitlements#$(ROOT_DIR)/} must carry exactly the App Group $(APP_GROUP)" >&2; exit 65; }; \
	done
	@grep -qF 'appGroup = "$(APP_GROUP)"' "$(ROOT_DIR)/Widgets/Shared/ChatWidgetSnapshot.swift" \
		|| { echo "error: ChatWidgetStore.appGroup must be $(APP_GROUP), the App Group both targets carry" >&2; exit 65; }
	@for key in com.fluoxetine.luros.client com.apple.private.security.no-sandbox platform-application com.apple.security.exception.mach-lookup.global-name; do \
		! /usr/libexec/PlistBuddy -c "Print :$$key" "$(WIDGET_ENTITLEMENTS)" >/dev/null 2>&1 \
			|| { echo "error: Packaging/LurosWidgets.entitlements carries $$key; the widget extension stays sandboxed and unprivileged" >&2; exit 65; }; \
	done
	@test -f "$(XPC_SHIM_DIR)/module.modulemap" -a -f "$(XPC_SHIM_DIR)/shim.h" \
		|| { echo "error: Shared/XPCShim is missing — the XPC_TYPE_* macros are read through the CAppXPC module" >&2; exit 66; }
	@grep -qF 'SWIFT_INCLUDE_PATHS' "$(CONFIG_DIR)/Base.xcconfig" \
		|| { echo "error: Configuration/Base.xcconfig must add Shared/XPCShim to SWIFT_INCLUDE_PATHS" >&2; exit 65; }
	@# Naming the SDK's XPC macros in Swift links libswiftXPC.dylib, which an
	@# older iOS does not have: dyld kills the process before main. One path on
	@# every OS, so the floor stays honest whatever it is.
	@hits="$$(grep -rnE '\bXPC_(TYPE|ERROR|ARRAY_APPEND)[A-Z_0-9]*' --include='*.swift' $(SOURCE_ROOTS) "$(ROOT_DIR)/Tests" || true)"; \
	if [[ -n "$$hits" ]]; then \
		echo "error: an SDK XPC macro is named in Swift below — read it through AppXPC (Shared/Protocol/AppXPC.swift):" >&2; \
		echo "$$hits" >&2; \
		exit 65; \
	fi
	@hits="$$(grep -rnE 'NSLocalizedString|String\(localized: *"[A-Z0-9_]+"' --include='*.swift' $(SOURCE_ROOTS) || true)"; \
	if [[ -n "$$hits" ]]; then \
		echo "error: user-facing text is a String.LocalizationValue spelled out in English, never NSLocalizedString or a SHOUTING_KEY:" >&2; \
		echo "$$hits" >&2; \
		exit 65; \
	fi
	@hits="$$(grep -rnE 'UIImage\(named: *"AppIcon"' --include='*.swift' $(SOURCE_ROOTS) || true)"; \
	if [[ -n "$$hits" ]]; then \
		echo "error: the app icon is never looked up by name — draw the AppIconMark image set:" >&2; \
		echo "$$hits" >&2; \
		exit 65; \
	fi
	@hits="$$(grep -rnwE 'exit|_exit' --include='*.swift' "$(ROOT_DIR)/Luros" | grep -vE '^[^:]+/QuietExit\.swift:|^[^:]+:[0-9]+:[[:space:]]*//' | grep -E '\b_?exit\(' || true)"; \
	if [[ -n "$$hits" ]]; then \
		echo "error: the app exits through QuietExit.run only:" >&2; \
		echo "$$hits" >&2; \
		exit 65; \
	fi
	@test ! -e "$(ROOT_DIR)/CLAUDE.md" || { echo "error: AGENTS.md is the only notes file; remove CLAUDE.md" >&2; exit 65; }
	@"$(ACCESSIBILITY_CHECK)" "$(ROOT_DIR)/Luros"
	@# Discipline: keys Xcode cannot see stay `extractionState: manual`, pruned
	@# by hand with prune-xcstrings.py (Xcode closed, every source root
	@# passed). `stale` is what Xcode writes during a build and never survives.
	@"$(STALE_STRINGS_CHECK)" "$(ROOT_DIR)/Luros" "$(ROOT_DIR)/Widgets"
	@"$(FORMAT_STRINGS_CHECK)" "$(ROOT_DIR)/Luros" "$(ROOT_DIR)/Widgets"
	@"$(TRANSLATIONS_CHECK)" "$(ROOT_DIR)/Luros" "$(ROOT_DIR)/Widgets"
	@"$(SYMBOL_CHECK)" "$(IOS_DEPLOYMENT_FLOOR)" $(SOURCE_ROOTS)
	@# An empty variable in a removed path removes from /, the bootstrap's
	@# root on roothide: every recursive rm checks its variables with :?.
	@"$(SHELL_DELETES_CHECK)" "$(ROOT_DIR)"
	@# One saved entry that does not decode never takes the others with it,
	@# nor turns into an empty state the next save writes (issue #33).
	@"$(PERSISTED_READS_CHECK)" "$(ROOT_DIR)"
	@# The system prompt is edited in Prompts/*.md; the Swift it compiles to
	@# is generated (CI regenerates it first, sync-prompts.sh), never by hand.
	@"$(PROMPTS_EMBEDDER)" --check
	@# Data through an @objc dynamic thunk stays in the autorelease pool on
	@# older iOS: unpacking a toolchain reached 5.5 GB there, and none here.
	@"$(OBJC_DATA_CHECK)" "$(ROOT_DIR)"
	@# A conversation reaches the page and the sidebar's highlight through one
	@# call (`open(_:picked:)`): a second way in moved the highlight and left
	@# the page on the previous conversation.
	@"$(CHAT_PAIRING_CHECK)" "$(ROOT_DIR)"

# The Mac half of "where things get tested": what can run without a device.
# RoothideRoot against libroothide's own name rule, ExecutableWatch against a
# real executable replaced, unlinked and rolled back the way dpkg does it,
# LurosKit's tests (the wire, the worker channel, paths, projects against the
# schema fixtures, and the tweak template built end to end into both debs with
# Xcode's tools when the iPhoneOS SDK is there), the tests of every other
# package under Packages/ (HARNESS_PACKAGES; the diagnostics, log-reader and
# agent workers' logic among them), the rule that what the root processes
# link is system code, the session host's tests (the toolchain setup end to
# end among them: luros-environment-harness, the real environment worker
# with a fake backend, against the install bridge and a fake install service), and
# lurosd and every worker typechecked for macOS —
# against the package scratch it imports — so a change that only compiles on
# iOS shows.
# Generated module maps for C targets are under out/ with swift-build (Xcode
# 27, which CI runs) and beside each C target's objects with the native build
# system (Xcode 26); module_flags passes both.
# A binary framework (libarchive, libgit2) is passed by its macOS slice in
# artifacts/, which both build systems unpack there. An editor's
# SourceKit-LSP keeps a second build in <scratch>/index-build with the same
# module maps; passing those too redefines every C module, so they are left
# out.
harness:
	@bash "$(ROOT_DIR)/Scripts/test-team-brief.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-ledger.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-delegation-store.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-assignment-store.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-confined-writer.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-delegation-handler.sh"
	@bash "$(ROOT_DIR)/Scripts/test-team-report-relay.sh"
	@bash "$(ROOT_DIR)/Scripts/test-application-install.sh"
	@bash "$(ROOT_DIR)/Scripts/test-file-browser.sh"
	@bash "$(ROOT_DIR)/Scripts/test-storage.sh"
	@bash "$(ROOT_DIR)/Tests/TerminalUI/run.sh"
	@python3 -I -B "$(ROOT_DIR)/Tests/ToolchainAudit/test_inventory.py"
	@harness_dir="$$(mktemp -d /private/tmp/luros-harness.XXXXXX)"; \
	trap 'rm -rf -- "$${harness_dir:?}"' EXIT; \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Shared/RoothideRoot.swift" \
		"$(ROOT_DIR)/Tests/RoothideRoot/main.swift" \
		-o "$$harness_dir/roothide-root" && \
	"$$harness_dir/roothide-root" && echo "ok: RoothideRoot" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Interface/Chats/Messages/MessageImageLayout.swift" \
		"$(ROOT_DIR)/Tests/MessageImageLayout/main.swift" \
		-o "$$harness_dir/message-image-layout" && \
	"$$harness_dir/message-image-layout" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Interface/Chats/Messages/TokenClimb.swift" \
		"$(ROOT_DIR)/Tests/TokenClimb/main.swift" \
		-o "$$harness_dir/token-climb" && \
	"$$harness_dir/token-climb" && \
	xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos13.0 \
		"$(ROOT_DIR)/Luros/Interface/Settings/Git/GitHubDeviceFlow.swift" \
		"$(ROOT_DIR)/Tests/GitHubDeviceFlow/main.swift" \
		-o "$$harness_dir/github-device-flow" && \
	"$$harness_dir/github-device-flow" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Interface/Chats/Composer/ComposerDropPolicy.swift" \
		"$(ROOT_DIR)/Tests/ComposerDrop/main.swift" \
		-o "$$harness_dir/composer-drop" && \
	"$$harness_dir/composer-drop" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Interface/Chats/Composer/Input/ComposerTips.swift" \
		"$(ROOT_DIR)/Tests/ComposerTips/main.swift" \
		-o "$$harness_dir/composer-tips" && \
		"$$harness_dir/composer-tips" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Interface/Settings/Logs/JournalFiles.swift" \
		"$(ROOT_DIR)/Luros/Interface/Settings/Logs/JournalLines.swift" \
		"$(ROOT_DIR)/Packages/LurosKit/Sources/LurosCore/LogText.swift" \
		"$(ROOT_DIR)/Packages/LurosAgent/Sources/LurosAgent/Journal/DiagnosticJournal.swift" \
		"$(ROOT_DIR)/Tests/Journal/main.swift" \
		-o "$$harness_dir/journal" && \
	"$$harness_dir/journal" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Application/DeviceOwnerCheck.swift" \
		"$(ROOT_DIR)/Tests/DeviceOwnerCheck/main.swift" \
		-o "$$harness_dir/device-owner-check" && \
	"$$harness_dir/device-owner-check" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Packages/LurosKit/Sources/LurosCore/SkillFolder.swift" \
		"$(ROOT_DIR)/Tests/SkillFolder/main.swift" \
		-o "$$harness_dir/skill-folder" && \
	"$$harness_dir/skill-folder" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Widgets/Shared/LurosLink.swift" \
		"$(ROOT_DIR)/Widgets/Shared/ChatWidgetSnapshot.swift" \
		"$(ROOT_DIR)/Luros/Interface/Projects/RepositoryImport/RepositoryImportPlan.swift" \
		"$(ROOT_DIR)/Tests/LurosLink/main.swift" \
		-o "$$harness_dir/luros-link" && \
	"$$harness_dir/luros-link" && \
	xcrun --sdk macosx swiftc -swift-version 5 \
		"$(ROOT_DIR)/Luros/Application/ExecutableWatch.swift" \
		"$(ROOT_DIR)/Tests/ExecutableWatch/main.swift" \
		-o "$$harness_dir/executable-watch" && \
	for mode in unchanged remove immediate-remove replace dpkg rollback; do \
		cp -p "$$harness_dir/executable-watch" "$$harness_dir/$$mode" && "$$harness_dir/$$mode" "$$mode" \
			|| { echo "error: ExecutableWatch failed in mode $$mode" >&2; exit 1; }; \
	done && echo "ok: ExecutableWatch" && \
	swift test --package-path "$(LUROSKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" && echo "ok: LurosKit tests" && \
	$(foreach package,$(HARNESS_PACKAGES),swift test --package-path "$(ROOT_DIR)/Packages/$(package)" --scratch-path "$(call package_scratch,$(package))" && echo "ok: $(package) tests" && ) \
	"$(ROOT_DIR)/Scripts/check-system-only.py" "$(LUROSKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" \
		--toolhost-scratch-path "$(TOOLHOST_SCRATCH)" --diagnostics-scratch-path "$(DIAGNOSTICS_SCRATCH)" && \
	swift build --package-path "$(TOOLHOST)" --scratch-path "$(TOOLHOST_SCRATCH)" --target LurosToolHost \
		|| { echo "error: a harness step above failed" >&2; exit 1; }; \
	toolhost_modules=; \
	for candidate in "$(TOOLHOST_SCRATCH)/out/Products/Debug" "$(TOOLHOST_SCRATCH)/debug/Modules" "$(TOOLHOST_SCRATCH)/debug"; do \
		if [[ -e "$$candidate/LurosToolHost.swiftmodule" ]]; then toolhost_modules="$$candidate"; break; fi; \
	done; \
	[[ -n "$$toolhost_modules" ]] || { echo "error: no LurosToolHost.swiftmodule under $(TOOLHOST_SCRATCH)" >&2; exit 1; }; \
	module_flags() { \
		local scratch="$$1" module="$${2:-LurosProtocol}" candidate; \
		for candidate in "$$scratch/out/Products/Debug" "$$scratch/debug/Modules" "$$scratch/debug"; do \
			if [[ -e "$$candidate/$$module.swiftmodule" ]]; then echo "-I $$candidate"; break; fi; \
		done; \
		{ find "$$scratch/out" -name '*.modulemap' -path '*GeneratedModuleMaps*' 2>/dev/null; \
		  find "$$scratch" -path '*/debug/*.build/module.modulemap' -not -path '*/out/*' -not -path '*/index-build/*' 2>/dev/null; \
		  find "$$scratch/checkouts" -name module.modulemap -not -path '*/Tests/*' 2>/dev/null; } \
			| sed 's/^/-Xcc -fmodule-map-file=/'; \
		find "$$scratch/artifacts" -type d -name '*.framework' -path '*/macos-*' -prune 2>/dev/null \
			| xargs -n1 dirname | sort -u | sed 's/^/-F /'; \
	}; \
	modules=; \
	for candidate in "$(SWIFTPM_SCRATCH)/out/Products/Debug" "$(SWIFTPM_SCRATCH)/debug/Modules" "$(SWIFTPM_SCRATCH)/debug"; do \
		if [[ -e "$$candidate/LurosProtocol.swiftmodule" ]]; then modules="$$candidate"; break; fi; \
	done; \
	[[ -n "$$modules" ]] || { echo "error: no LurosProtocol.swiftmodule under $(SWIFTPM_SCRATCH)" >&2; exit 1; }; \
	kit_flags="$$(module_flags "$(SWIFTPM_SCRATCH)")"; \
	iris_flags="$$(module_flags "$(IRISIN_SCRATCH)" IrisinInstaller)"; \
	[[ -n "$$iris_flags" ]] || { echo "error: no IrisinInstaller.swiftmodule under $(IRISIN_SCRATCH)" >&2; exit 1; }; \
	"$(ROOT_DIR)/Scripts/test-chat-transcript.sh" "$$modules" && \
	"$(ROOT_DIR)/Scripts/test-onboarding.sh" "$$modules" && \
	xcrun --sdk macosx swiftc -swift-version 5 -typecheck -target arm64-apple-macos13.0 -I "$(XPC_SHIM_DIR)" $$kit_flags $$iris_flags -I "$$toolhost_modules" \
		$$(find "$(ROOT_DIR)/Shared/Protocol" "$(ROOT_DIR)/Lurosd" -name '*.swift' | sort) "$(ROOT_DIR)/Shared/RoothideRoot.swift" && \
	echo "ok: lurosd typechecks for macOS" && \
	swift build --package-path "$(LUROSKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" --product luros-environment-harness && \
	environment_harness="$$(swift build --package-path "$(LUROSKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" --show-bin-path)/luros-environment-harness" && \
	"$(ROOT_DIR)/Scripts/test-session-host.sh" "$$modules" "$$environment_harness" && echo "ok: session host tests (toolchain setup end to end included)" && \
	for worker in "$(ROOT_DIR)"/Workers/*/; do \
		flags="$$kit_flags"; \
		if grep -qE '^import (LurosDiagnosticsWorker|LurosLogReaderWorker)$$' "$$worker"*.swift; then flags="$$(module_flags "$(DIAGNOSTICS_SCRATCH)")"; fi; \
		if grep -qE '^import LurosAgentWorker$$' "$$worker"*.swift; then flags="$$(module_flags "$(AGENT_SCRATCH)")"; fi; \
		xcrun --sdk macosx swiftc -swift-version 5 -typecheck -target arm64-apple-macos14.0 $$flags \
			$$(find "$$worker" -name '*.swift' | sort) \
			|| { echo "error: $${worker#$(ROOT_DIR)/} does not typecheck for macOS" >&2; exit 1; }; \
	done && echo "ok: the workers typecheck for macOS"

# The loop's compile mode. Release builds whole-module: one edited Swift file
# recompiles the app's every file, a minute at a time. INCREMENTAL=1 asks
# xcodebuild for per-file compilation instead, still in Release and still
# against the dependencies already built there, so a change rewrites only what
# it touched — the fast loop while working on the app:
#
#   make vphone-app INCREMENTAL=1
ifeq ($(INCREMENTAL),1)
SWIFT_COMPILATION_MODE_SETTING = SWIFT_COMPILATION_MODE=incremental
endif

# The iPhoneOS build every package is made from, and the app's inner loop.
IOS_BUILD = XCBUILD_LABEL=build-ios $(XCODEBUILD) \
	-configuration "$(CONFIGURATION)" \
	-destination "$(DEVICE_DESTINATION)" \
	ARCHS=arm64 \
	ONLY_ACTIVE_ARCH=YES \
	ENABLE_DEBUG_DYLIB=NO \
	$(SWIFT_COMPILATION_MODE_SETTING) \
	$(if $(filter 1,$(FAST)),COMPILER_INDEX_STORE_ENABLE=NO) \
	build

# FAST=1 is the local loop with every gate and test taken out: the same build
# and the same packager, and nothing else. The checklist, the greps and the
# catalog gate stay commit-time work — CI runs `check` and `harness` on every
# commit, and a release ships what CI built, never a second local build.
ifeq ($(FAST),1)
build: sdk-tier
else ifeq ($(SKIP_HARNESS),1)
build: sdk-tier check
else
build: sdk-tier check harness
endif
	$(IOS_BUILD)
ifeq ($(FAST),1)
	@# No catalog gate either: a string added mid-edit may not be in the
	@# catalog yet, and that is a question for the commit, not the loop.
else
	@# xcodebuild never merges what the compiler extracted into a catalog, so a
	@# new string is only there if someone put it there.
	@"$(CATALOG_KEYS_CHECK)" \
		"$(ROOT_DIR)/Luros/Resources/Localizable.xcstrings" "$(TARGET_INTERMEDIATES)/Luros.build" \
		"$(ROOT_DIR)/Widgets/Extension/Resources/Localizable.xcstrings" "$(TARGET_INTERMEDIATES)/LurosWidgets.build"
endif

# The packaging half of `deb`, without a build: CI and deb-all package one
# build twice through it.
_package:
	@sdk="$$(xcrun vtool -show-build "$(APP_BUNDLE)/Luros" | awk '$$1 == "sdk" { print $$2; exit }')"; \
	if [[ -z "$$sdk" || "$$(printf '%s\n%s\n' "$(IOS_SDK_TIER)" "$$sdk" | sort -V | head -n1)" != "$(IOS_SDK_TIER)" ]]; then \
		echo "error: Luros.app is linked against the iOS $${sdk:-unknown} SDK, older than $(IOS_SDK_TIER); build it again with Xcode $(IOS_SDK_TIER) or later" >&2; \
		exit 65; \
	fi
	LUROS_AGENT_TOOLS="$(PACKAGES_DIR)" CONFIGURATION="$(CONFIGURATION)" "$(DEB_PACKAGER)" \
		"$(APP_BUNDLE)" \
		"$(DAEMON_BINARY)" \
		"$(CONTROL_TEMPLATE)" \
		"$(ENTITLEMENTS)" \
		"$(DAEMON_ENTITLEMENTS)" \
		"$(LAUNCH_DAEMON)" \
		"$(DEB_OUTPUT)" \
		"$(PACKAGE_ID)" \
		"$(APP_VERSION)" \
		"$(PACKAGE_ARCHITECTURE)" \
		"$(PACKAGE_PREFIX)" \
		"$(FLAVOR)" \
		"$(PRODUCTS_DIR)"

deb: build
	@$(MAKE) --no-print-directory deb-agent-tools
	@$(MAKE) --no-print-directory _package FLAVOR="$(FLAVOR)" BUILD_NUMBER="$(BUILD_NUMBER)"

# The fastest way from a source change to an installable package: build and
# package with FAST=1, nothing else. `make vphone FAST=1` is the same straight
# onto the vphone. Do not tag what this produces — CI builds and verifies what
# a release ships.
# The loop: the app built with per-file incremental Swift and put over the one
# installed on the vphone. The same as `make vphone-app INCREMENTAL=1`, and the
# one command to remember while working on the app. A package still takes
# `make vphone FAST=1`, which skips the gates the same way and ships the daemon
# and the workers with it.
fast:
	@$(MAKE) --no-print-directory vphone-app INCREMENTAL=1

deb-roothide:
	@$(MAKE) --no-print-directory FLAVOR=roothide deb

deb-rootless:
	@$(MAKE) --no-print-directory FLAVOR=rootless deb

# Both layouts share the build; only the packaging step differs. Then every
# extension package, each with its own id and version, into the same folder.
# The two agent tool packages are built first: the IDE's own package carries
# both tools inside the app, so they have to exist before it is packaged.
deb-all: build
	@$(MAKE) --no-print-directory deb-agent-tools
	@$(MAKE) --no-print-directory _package FLAVOR=roothide BUILD_NUMBER="$(BUILD_NUMBER)"
	@$(MAKE) --no-print-directory _package FLAVOR=rootless BUILD_NUMBER="$(BUILD_NUMBER)"
	@$(MAKE) --no-print-directory deb-extensions template-archive

# The four development extensions, roothide and rootless: data only, each
# template built on the Mac with the iPhoneOS SDK first, and every package
# read back and verified.
template-archive:
	python3 "$(ROOT_DIR)/Scripts/package-templates.py" --version "$(APP_VERSION)" --output "$(ROOT_DIR)/build/Packages"

deb-extensions:
	"$(EXTENSIONS_PACKAGER)" "$(PACKAGES_DIR)" roothide rootless

# The agent tool extensions, built for iPhoneOS with SwiftPM, packaged per
# layout and verified; the GPL assembler's corresponding-source archive is
# written beside its debs and ships wherever they do.
deb-agent-tools:
	SCRATCH_PATH="$(AGENT_TOOLS_SCRATCH)" "$(AGENT_TOOLS_BUILDER)" "$(PACKAGES_DIR)"

# Updates an existing installation; the first one still goes through the
# device's package manager. Confirm the payload and the launch: a locked
# device can accept an installation while refusing to open the app.
install: deb
	@DEVICE_HOST=$(call shell_word,$(DEVICE_HOST)) DEVICE_PORT=$(call shell_word,$(DEVICE_PORT)) \
	DEVICE_USER=$(call shell_word,$(DEVICE_USER)) DEVICE_PASSWORD=$(call shell_word,$(DEVICE_PASSWORD)) \
	"$(DEVICE_INSTALLER)" "$(DEB_OUTPUT)" --launch

# The vphone VM is roothide and answers ssh on its own address, which the
# harness reads from the guest when only its name (or nothing) is given.
vphone:
	@host=$(call shell_word,$(VPHONE_HOST)); \
	if [[ -z "$$host" ]]; then host="$$(VPHONE=$(call shell_word,$(VPHONE)) DEVICE_HOST= "$(DEVICE_TOOL)" address)" || exit 69; fi; \
	$(MAKE) --no-print-directory install FLAVOR=roothide DEVICE_HOST="$$host" DEVICE_PORT=22

# The inner loop while working on the app: no gates, no harness, no
# package. The same build, incremental, then only Luros.app goes over the
# installed one, signed as the packager signs it. The daemon, the workers
# and dpkg's record stay as the last package left them: a change outside the
# app, and anything that ships, goes through `make vphone`.
install-app: sdk-tier
	$(IOS_BUILD)
	@DEVICE_HOST=$(call shell_word,$(DEVICE_HOST)) DEVICE_PORT=$(call shell_word,$(DEVICE_PORT)) \
	DEVICE_USER=$(call shell_word,$(DEVICE_USER)) DEVICE_PASSWORD=$(call shell_word,$(DEVICE_PASSWORD)) \
	"$(DEVICE_INSTALLER)" --app "$(APP_BUNDLE)" --launch

vphone-app:
	@host=$(call shell_word,$(VPHONE_HOST)); \
	if [[ -z "$$host" ]]; then host="$$(VPHONE=$(call shell_word,$(VPHONE)) DEVICE_HOST= "$(DEVICE_TOOL)" address)" || exit 69; fi; \
	$(MAKE) --no-print-directory install-app FLAVOR=roothide DEVICE_HOST="$$host" DEVICE_PORT=22

# What only an old Foundation shows, on Apple's iOS 15.5 runtime, unbooted.
# The first run downloads 5.4 GB; CI runs it, so no tag ships without it.
old-runtime:
	@"$(ROOT_DIR)/Scripts/old-runtime/check.sh"

# The device half of "where things get tested", against what is installed:
# nothing here builds. `make vphone` (or device-install after deb-all) first.
device-status:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" status

device-install:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" install --all

device-test:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" suite $(call shell_word,$(SUITE))

device-run:
	@test -n "$(SCRIPT)" || { echo "usage: make device-run SCRIPT='i1-smoke terminal'" >&2; exit 64; }
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" run $(SCRIPT)

clean:
	@test -n "$(DERIVED_DATA)" && test -n "$(ROOT_DIR)" \
		|| { echo "error: DERIVED_DATA and ROOT_DIR must name folders; refusing to remove anything" >&2; exit 64; }
	rm -rf -- "$(DERIVED_DATA)"
	rm -rf -- "$(ROOT_DIR)/build/Packages"
