#!/bin/sh
# One-command on-device build & packaging entry point for Luros (no Xcode, no SwiftPM).
#
# Works both standalone from a terminal on the device AND through Luros's
# external build runner (`luros_project_build`, which sets LUROS_PACKAGE_DIR).
#
# Examples:
#   sh Scripts/build-on-device.sh                      # LurosDev .deb (release, all 7 binaries incl. luros-agent)
#   sh Scripts/build-on-device.sh --install            # Build LurosDev .deb and install with dpkg -i
#   sh Scripts/build-on-device.sh --flavor dev --debug # LurosDev .deb (debug, faster incremental rebuilds)
#   sh Scripts/build-on-device.sh --flavor release     # Release-shaped Luros .deb
#   sh Scripts/build-on-device.sh --sync-vendor        # Sync Vendor/packages/ first, then build & package
#   sh Scripts/build-on-device.sh --skip-agent         # Faster UI-only dev build (symlinks installed luros-agent)

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="${LUROS_PROJECT_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
cd "$PROJECT_ROOT"

FLAVOR="dev"
CONFIG="${LUROS_CONFIGURATION:-release}"
SYNC_VENDOR=0
SKIP_AGENT=0
CLEAN=0
INSTALL=0
JOBS=""
OUT_DIR="${LUROS_PACKAGE_DIR:-}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --flavor)
            FLAVOR="$2"
            shift 2
            ;;
        --dev)
            FLAVOR="dev"
            shift
            ;;
        --release-flavor)
            FLAVOR="release"
            shift
            ;;
        --debug)
            CONFIG="debug"
            shift
            ;;
        --release)
            CONFIG="release"
            shift
            ;;
        --sync-vendor)
            SYNC_VENDOR=1
            shift
            ;;
        --skip-agent)
            SKIP_AGENT=1
            shift
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        --install)
            INSTALL=1
            shift
            ;;
        -j|--jobs)
            JOBS="$2"
            shift 2
            ;;
        --output-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ "$SYNC_VENDOR" -eq 1 ]; then
    python3 -m Scripts.ondevice vendor --sync --force kwwk libwebp libpng swift-collections swift-nio swift-nio-ssl swift-nio-http2 swift-asn1
fi

set -- python3 -m Scripts.ondevice package --flavor "$FLAVOR" --config "$CONFIG"
if [ "$SKIP_AGENT" -eq 1 ]; then
    set -- "$@" --skip-agent
fi
if [ "$CLEAN" -eq 1 ]; then
    set -- "$@" --clean
fi
if [ "$INSTALL" -eq 1 ]; then
    set -- "$@" --install
fi
if [ -n "$JOBS" ]; then
    set -- "$@" --jobs "$JOBS"
fi
if [ -n "$OUT_DIR" ]; then
    set -- "$@" --output-dir "$OUT_DIR"
fi

exec "$@"
