#!/bin/sh
# Fast incremental on-device build & in-place install for LurosDev.
#
# Automatically detects which targets/binaries changed, recompiles only what is
# needed, and atomically installs only changed files into the already-installed
# LurosDev package (skipping .deb compression and dpkg -i). Falls back to a
# full .deb + dpkg -i install automatically if LurosDev is not installed yet.
#
# Examples:
#   sh Scripts/dev-install.sh              # Auto-detect all 7 products, rebuild & install only changed ones
#   sh Scripts/dev-install.sh Luros        # Only build & install Luros app (fastest for UI/app edits)
#   sh Scripts/dev-install.sh --app        # Alias for `Luros`
#   sh Scripts/dev-install.sh lurosd       # Only build & install lurosd-dev (restarts daemon)
#   sh Scripts/dev-install.sh luros-agent  # Only build & install luros-agent
#   sh Scripts/dev-install.sh --deb        # Force full .deb pack + dpkg -i
#   sh Scripts/dev-install.sh --debug Luros

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="${LUROS_PROJECT_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
cd "$PROJECT_ROOT"

FLAVOR="dev"
CONFIG="${LUROS_CONFIGURATION:-release}"
DEB_MODE=0
NO_RESOURCES=0
SKIP_AGENT=0
CLEAN=0
JOBS=""
PRODUCTS=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            PRODUCTS="$PRODUCTS Luros"
            shift
            ;;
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
        --deb)
            DEB_MODE=1
            shift
            ;;
        --no-resources)
            NO_RESOURCES=1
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
        -j|--jobs)
            JOBS="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,16p' "$0"
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
        *)
            PRODUCTS="$PRODUCTS $1"
            shift
            ;;
    esac
done

set -- python3 -m Scripts.ondevice deploy --flavor "$FLAVOR" --config "$CONFIG"
if [ "$DEB_MODE" -eq 1 ]; then
    set -- "$@" --deb
fi
if [ "$NO_RESOURCES" -eq 1 ]; then
    set -- "$@" --no-resources
fi
if [ "$SKIP_AGENT" -eq 1 ]; then
    set -- "$@" --skip-agent
fi
if [ "$CLEAN" -eq 1 ]; then
    set -- "$@" --clean
fi
if [ -n "$JOBS" ]; then
    set -- "$@" --jobs "$JOBS"
fi
for p in $PRODUCTS; do
    set -- "$@" "$p"
done

exec "$@"
