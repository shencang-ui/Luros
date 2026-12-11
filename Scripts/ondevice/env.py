"""Environment, toolchain, SDK discovery, and minimal SDK XPC overlay."""

from __future__ import annotations

import json
import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
BUILD_ROOT = ROOT / ".build" / "ondevice"
DEFAULT_LUROS_DATA = Path("/private/var/mobile/Containers/Shared/AppGroup")


def _parse_xcconfig(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("//", 1)[0].strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        values[k.strip()] = v.strip()
    return values


def _discover_luros_data_root() -> Path | None:
    """Locate ~/Documents/com.fluoxetine.luros using the physical path visible to swiftc."""
    # Walk up from ROOT if we are inside .../Documents/com.fluoxetine.luros/Projects/<proj>
    for parent in ROOT.parents:
        if parent.name == "com.fluoxetine.luros" and (parent / "SDKs").is_dir():
            return parent
    for candidate in (
        Path.home() / "Documents" / "com.fluoxetine.luros",
        Path("/var/mobile/Documents/com.fluoxetine.luros"),
    ):
        if (candidate / "SDKs").is_dir():
            return candidate
    return None


def _discover_sdk(data_root: Path | None) -> str:
    env_sdk = os.environ.get("SDKROOT", "").strip()
    if env_sdk and os.path.isdir(env_sdk):
        return env_sdk
    if data_root is not None:
        sdks_dir = data_root / "SDKs"
        if sdks_dir.is_dir():
            # Prefer iPhoneOS 17.4 SDK (matches Swift 5.10 toolchain)
            candidates = sorted(sdks_dir.glob("iphoneos17.4*"))
            if not candidates:
                candidates = sorted(
                    p for p in sdks_dir.iterdir()
                    if p.is_dir() and not p.name.startswith(".")
                )
            for cand in candidates:
                if (cand / "SDKSettings.json").is_file():
                    return str(cand)
    raise SystemExit("Could not locate an iPhoneOS SDK. Set SDKROOT or install an SDK in Luros.")


def _discover_toolchain_bin(data_root: Path | None) -> str:
    env_bin = os.environ.get("LUROS_TOOLCHAIN_BIN", "").strip()
    if env_bin and os.path.isdir(env_bin):
        return env_bin
    swiftc = shutil.which("swiftc")
    if swiftc:
        return str(Path(swiftc).parent)
    if data_root is not None:
        reg = data_root / "Environment" / "Toolchains" / "registry.json"
        if reg.is_file():
            try:
                data = json.loads(reg.read_text(encoding="utf-8"))
                for tc in data.get("toolchains", []):
                    p = tc.get("path", "")
                    if p:
                        # Rebase jbroot prefix if needed
                        m = re.search(r"(/usr/lib/luros/toolchains/[^/]+)$", p)
                        if m:
                            for base in Path("/private/var/containers/Bundle/Application").glob(".jbroot-*"):
                                cand = base / m.group(1).lstrip("/") / "usr" / "bin"
                                if (cand / "swiftc").exists():
                                    return str(cand)
            except Exception:
                pass
    raise SystemExit("Could not locate swiftc toolchain. Set LUROS_TOOLCHAIN_BIN or PATH.")


@dataclass(frozen=True)
class BuildEnv:
    root: Path
    build_dir: Path
    sdk: str
    toolchain_bin: str
    arch: str
    bootstrap: str
    deployment_target: str
    marketing_version: str
    build_number: str
    config: str
    flavor: str
    jobs: int
    module_cache: Path

    @property
    def target_triple(self) -> str:
        return f"{self.arch}-apple-ios{self.deployment_target}"

    @property
    def debian_arch(self) -> str:
        return "iphoneos-arm64e" if self.bootstrap == "roothide" else "iphoneos-arm64"

    @property
    def install_prefix(self) -> str:
        return "" if self.bootstrap == "roothide" else "/var/jb"

    @property
    def rootfs_prefix(self) -> str:
        return "/rootfs" if self.bootstrap == "roothide" else ""

    @property
    def is_dev(self) -> bool:
        return self.flavor == "dev"

    def tool(self, name: str) -> str:
        cand = Path(self.toolchain_bin) / name
        if cand.exists():
            return str(cand)
        found = shutil.which(name)
        if not found:
            raise SystemExit(f"Required tool not found on PATH: {name}")
        return found

    def rel(self, path: Path | str) -> str:
        """Relative path from project root (required for vroot-linked roothide drivers)."""
        return os.path.relpath(str(path), str(self.root))


def detect_env(
    config: str = "release",
    flavor: str = "dev",
    jobs: int | None = None,
    arch: str | None = None,
    bootstrap: str | None = None,
) -> BuildEnv:
    data_root = _discover_luros_data_root()
    sdk = _discover_sdk(data_root)
    tc_bin = _discover_toolchain_bin(data_root)

    base_cfg = _parse_xcconfig(ROOT / "Configuration" / "Base.xcconfig")
    ver_cfg = _parse_xcconfig(ROOT / "Configuration" / "Version.xcconfig")
    deployment = os.environ.get("IPHONEOS_DEPLOYMENT_TARGET", base_cfg.get("IPHONEOS_DEPLOYMENT_TARGET", "16.0"))
    marketing = ver_cfg.get("MARKETING_VERSION", "1.0.0")
    build_num = ver_cfg.get("CURRENT_PROJECT_VERSION", "1")

    if bootstrap is None:
        bootstrap = os.environ.get("LUROS_BOOTSTRAP", "").strip()
        if not bootstrap:
            bootstrap = "roothide" if ".jbroot-" in str(ROOT) or ".jbroot-" in tc_bin else "rootless"
    if arch is None:
        # Standalone iOS apps, daemons, and workers compile as `arm64` (matching Xcode
        # and GhosttyKit.xcframework's ios-arm64 slice), while the .deb Architecture
        # tag uses `iphoneos-arm64e` on roothide and `iphoneos-arm64` on rootless.
        arch = os.environ.get("LUROS_BINARY_ARCH", "").strip() or "arm64"

    if jobs is None:
        cpus = os.cpu_count() or 4
        jobs = max(1, min(cpus, 4))

    # Reuse the existing warm module cache if present to avoid a ~4-minute cold rebuild of UIKit/Foundation pcms.
    warm_cache = ROOT / "Builds" / "Device" / "module-cache"
    module_cache = warm_cache if warm_cache.is_dir() else (BUILD_ROOT / "module-cache")
    module_cache.mkdir(parents=True, exist_ok=True)

    build_dir = BUILD_ROOT / f"{flavor}-{config}-{arch}"
    build_dir.mkdir(parents=True, exist_ok=True)

    return BuildEnv(
        root=ROOT,
        build_dir=build_dir,
        sdk=sdk,
        toolchain_bin=tc_bin,
        arch=arch,
        bootstrap=bootstrap,
        deployment_target=deployment,
        marketing_version=marketing,
        build_number=build_num,
        config=config,
        flavor=flavor,
        jobs=jobs,
        module_cache=module_cache,
    )


# --- Minimal SDK XPC Overlay (generated under .build/ondevice/overlay) ---

_XPC_HEADER = """#pragma once
#include <dispatch/dispatch.h>
#include <mach/message.h>
#include <os/object.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

#if OS_OBJECT_USE_OBJC
OS_OBJECT_DECL(xpc_object);
#define XPC_RETURNS_RETAINED OS_OBJECT_RETURNS_RETAINED
#else
typedef void *xpc_object_t;
#define XPC_RETURNS_RETAINED
#endif

typedef const struct _xpc_type_s *xpc_type_t;
typedef xpc_object_t xpc_connection_t;
typedef xpc_object_t xpc_endpoint_t;
typedef void (^xpc_handler_t)(xpc_object_t object);
typedef bool (^xpc_array_applier_t)(size_t index, xpc_object_t value);
typedef bool (^xpc_dictionary_applier_t)(const char *key, xpc_object_t value);

extern const struct _xpc_type_s _xpc_type_connection;
extern const struct _xpc_type_s _xpc_type_endpoint;
extern const struct _xpc_type_s _xpc_type_null;
extern const struct _xpc_type_s _xpc_type_bool;
extern const struct _xpc_type_s _xpc_type_int64;
extern const struct _xpc_type_s _xpc_type_uint64;
extern const struct _xpc_type_s _xpc_type_double;
extern const struct _xpc_type_s _xpc_type_date;
extern const struct _xpc_type_s _xpc_type_data;
extern const struct _xpc_type_s _xpc_type_string;
extern const struct _xpc_type_s _xpc_type_uuid;
extern const struct _xpc_type_s _xpc_type_fd;
extern const struct _xpc_type_s _xpc_type_shmem;
extern const struct _xpc_type_s _xpc_type_array;
extern const struct _xpc_type_s _xpc_type_dictionary;
extern const struct _xpc_type_s _xpc_type_error;

#define XPC_TYPE_CONNECTION (&_xpc_type_connection)
#define XPC_TYPE_ENDPOINT   (&_xpc_type_endpoint)
#define XPC_TYPE_NULL       (&_xpc_type_null)
#define XPC_TYPE_BOOL       (&_xpc_type_bool)
#define XPC_TYPE_INT64      (&_xpc_type_int64)
#define XPC_TYPE_UINT64     (&_xpc_type_uint64)
#define XPC_TYPE_DOUBLE     (&_xpc_type_double)
#define XPC_TYPE_DATE       (&_xpc_type_date)
#define XPC_TYPE_DATA       (&_xpc_type_data)
#define XPC_TYPE_STRING     (&_xpc_type_string)
#define XPC_TYPE_UUID       (&_xpc_type_uuid)
#define XPC_TYPE_FD         (&_xpc_type_fd)
#define XPC_TYPE_SHMEM      (&_xpc_type_shmem)
#define XPC_TYPE_ARRAY      (&_xpc_type_array)
#define XPC_TYPE_DICTIONARY (&_xpc_type_dictionary)
#define XPC_TYPE_ERROR      (&_xpc_type_error)

#define XPC_ARRAY_APPEND ((size_t)(-1))
#define XPC_CONNECTION_MACH_SERVICE_LISTENER (1ULL << 0)
#define XPC_CONNECTION_MACH_SERVICE_PRIVILEGED (1ULL << 1)

xpc_type_t xpc_get_type(xpc_object_t object);
const char *xpc_type_get_name(xpc_type_t type);
bool xpc_equal(xpc_object_t object1, xpc_object_t object2);
char *xpc_copy_description(xpc_object_t object);

XPC_RETURNS_RETAINED xpc_object_t xpc_null_create(void);
XPC_RETURNS_RETAINED xpc_object_t xpc_bool_create(bool value);
bool xpc_bool_get_value(xpc_object_t xbool);
XPC_RETURNS_RETAINED xpc_object_t xpc_int64_create(int64_t value);
int64_t xpc_int64_get_value(xpc_object_t xint);
XPC_RETURNS_RETAINED xpc_object_t xpc_uint64_create(uint64_t value);
uint64_t xpc_uint64_get_value(xpc_object_t xuint);
XPC_RETURNS_RETAINED xpc_object_t xpc_double_create(double value);
double xpc_double_get_value(xpc_object_t xdouble);
XPC_RETURNS_RETAINED xpc_object_t xpc_data_create(const void *_Nullable bytes, size_t length);
const void *_Nullable xpc_data_get_bytes_ptr(xpc_object_t xdata);
size_t xpc_data_get_length(xpc_object_t xdata);
XPC_RETURNS_RETAINED xpc_object_t xpc_string_create(const char *string);
const char *_Nullable xpc_string_get_string_ptr(xpc_object_t xstring);
size_t xpc_string_get_length(xpc_object_t xstring);
XPC_RETURNS_RETAINED xpc_object_t _Nullable xpc_fd_create(int fd);
int xpc_fd_dup(xpc_object_t xfd);
XPC_RETURNS_RETAINED xpc_object_t xpc_shmem_create(void *region, size_t length);

XPC_RETURNS_RETAINED xpc_object_t xpc_array_create(const xpc_object_t _Nonnull *_Nullable objects, size_t count);
void xpc_array_append_value(xpc_object_t xarray, xpc_object_t value);
void xpc_array_set_value(xpc_object_t xarray, size_t index, xpc_object_t value);
void xpc_array_set_string(xpc_object_t xarray, size_t index, const char *string);
size_t xpc_array_get_count(xpc_object_t xarray);
xpc_object_t xpc_array_get_value(xpc_object_t xarray, size_t index);
bool xpc_array_apply(xpc_object_t xarray, xpc_array_applier_t applier);

XPC_RETURNS_RETAINED xpc_object_t xpc_dictionary_create(const char *const _Nonnull *_Nullable keys, const xpc_object_t _Nonnull *_Nullable values, size_t count);
XPC_RETURNS_RETAINED xpc_object_t _Nullable xpc_dictionary_create_reply(xpc_object_t original);
size_t xpc_dictionary_get_count(xpc_object_t xdict);
void xpc_dictionary_set_value(xpc_object_t xdict, const char *key, xpc_object_t _Nullable value);
xpc_object_t _Nullable xpc_dictionary_get_value(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_bool(xpc_object_t xdict, const char *key, bool value);
bool xpc_dictionary_get_bool(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_int64(xpc_object_t xdict, const char *key, int64_t value);
int64_t xpc_dictionary_get_int64(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_uint64(xpc_object_t xdict, const char *key, uint64_t value);
uint64_t xpc_dictionary_get_uint64(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_double(xpc_object_t xdict, const char *key, double value);
double xpc_dictionary_get_double(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_string(xpc_object_t xdict, const char *key, const char *string);
const char *_Nullable xpc_dictionary_get_string(xpc_object_t xdict, const char *key);
void xpc_dictionary_set_data(xpc_object_t xdict, const char *key, const void *bytes, size_t length);
const void *_Nullable xpc_dictionary_get_data(xpc_object_t xdict, const char *key, size_t *_Nullable length);
bool xpc_dictionary_apply(xpc_object_t xdict, xpc_dictionary_applier_t applier);

XPC_RETURNS_RETAINED xpc_connection_t xpc_connection_create(const char *_Nullable name, dispatch_queue_t _Nullable targetq);
XPC_RETURNS_RETAINED xpc_connection_t xpc_connection_create_mach_service(const char *name, dispatch_queue_t _Nullable targetq, uint64_t flags);
XPC_RETURNS_RETAINED xpc_connection_t xpc_connection_create_from_endpoint(xpc_endpoint_t endpoint);
void xpc_connection_set_target_queue(xpc_connection_t connection, dispatch_queue_t _Nullable targetq);
void xpc_connection_set_event_handler(xpc_connection_t connection, xpc_handler_t handler);
void xpc_connection_activate(xpc_connection_t connection);
void xpc_connection_resume(xpc_connection_t connection);
void xpc_connection_suspend(xpc_connection_t connection);
void xpc_connection_cancel(xpc_connection_t connection);
void xpc_connection_send_message(xpc_connection_t connection, xpc_object_t message);
void xpc_connection_send_message_with_reply(xpc_connection_t connection, xpc_object_t message, dispatch_queue_t _Nullable replyq, xpc_handler_t handler);
XPC_RETURNS_RETAINED xpc_object_t xpc_connection_send_message_with_reply_sync(xpc_connection_t connection, xpc_object_t message);
pid_t xpc_connection_get_pid(xpc_connection_t connection);
uid_t xpc_connection_get_euid(xpc_connection_t connection);
gid_t xpc_connection_get_egid(xpc_connection_t connection);
void xpc_connection_get_audit_token(xpc_connection_t connection, audit_token_t *token);
XPC_RETURNS_RETAINED xpc_object_t _Nullable xpc_copy_entitlement_for_token(const char *entitlement, audit_token_t *token);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
"""

_XPC_CONNECTION_H = '#pragma once\n#include <xpc/xpc.h>\n'

_XPC_MODULEMAP = """module CXPC [system] {
    header "xpc/xpc.h"
    export *
}
"""

_XPC_SWIFT = """@_exported import CXPC
"""

_LIBXPC_TBD = """--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios ]
install-name:    '/usr/lib/system/libxpc.dylib'
current-version: 1.0
compatibility-version: 1.0
exports:
  - targets:     [ arm64-ios, arm64e-ios ]
    symbols:     [
      '__xpc_error_connection_interrupted',
      '__xpc_error_connection_invalid',
      '__xpc_error_termination_imminent',
      '__xpc_pipe_interface_routine',
      '__xpc_type_array',
      '__xpc_type_bool',
      '__xpc_type_connection',
      '__xpc_type_data',
      '__xpc_type_date',
      '__xpc_type_dictionary',
      '__xpc_type_double',
      '__xpc_type_endpoint',
      '__xpc_type_error',
      '__xpc_type_fd',
      '__xpc_type_int64',
      '__xpc_type_null',
      '__xpc_type_shmem',
      '__xpc_type_string',
      '__xpc_type_uint64',
      '__xpc_type_uuid',
      '_xpc_array_append_value',
      '_xpc_array_apply',
      '_xpc_array_create',
      '_xpc_array_get_count',
      '_xpc_array_get_value',
      '_xpc_array_set_string',
      '_xpc_array_set_value',
      '_xpc_bool_create',
      '_xpc_bool_get_value',
      '_xpc_connection_activate',
      '_xpc_connection_cancel',
      '_xpc_connection_create',
      '_xpc_connection_create_from_endpoint',
      '_xpc_connection_create_mach_service',
      '_xpc_connection_get_audit_token',
      '_xpc_connection_get_egid',
      '_xpc_connection_get_euid',
      '_xpc_connection_get_pid',
      '_xpc_connection_resume',
      '_xpc_connection_send_message',
      '_xpc_connection_send_message_with_reply',
      '_xpc_connection_send_message_with_reply_sync',
      '_xpc_connection_set_event_handler',
      '_xpc_connection_set_target_queue',
      '_xpc_connection_suspend',
      '_xpc_copy_description',
      '_xpc_copy_entitlement_for_token',
      '_xpc_data_create',
      '_xpc_data_get_bytes_ptr',
      '_xpc_data_get_length',
      '_xpc_dictionary_apply',
      '_xpc_dictionary_create',
      '_xpc_dictionary_create_reply',
      '_xpc_dictionary_get_bool',
      '_xpc_dictionary_get_count',
      '_xpc_dictionary_get_data',
      '_xpc_dictionary_get_double',
      '_xpc_dictionary_get_int64',
      '_xpc_dictionary_get_string',
      '_xpc_dictionary_get_uint64',
      '_xpc_dictionary_get_value',
      '_xpc_dictionary_set_bool',
      '_xpc_dictionary_set_data',
      '_xpc_dictionary_set_double',
      '_xpc_dictionary_set_int64',
      '_xpc_dictionary_set_string',
      '_xpc_dictionary_set_uint64',
      '_xpc_dictionary_set_value',
      '_xpc_double_create',
      '_xpc_double_get_value',
      '_xpc_equal',
      '_xpc_fd_create',
      '_xpc_fd_dup',
      '_xpc_get_type',
      '_xpc_int64_create',
      '_xpc_int64_get_value',
      '_xpc_null_create',
      '_xpc_release',
      '_xpc_retain',
      '_xpc_shmem_create',
      '_xpc_strerror',
      '_xpc_string_create',
      '_xpc_string_get_length',
      '_xpc_string_get_string_ptr',
      '_xpc_type_get_name',
      '_xpc_uint64_create',
      '_xpc_uint64_get_value'
    ]
...
"""


_LIBSYSTEM_OVERLAY_TBD = """--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios ]
install-name:    '/usr/lib/libSystem.B.dylib'
current-version: 1336.0.0
compatibility-version: 1.0
exports:
  - targets:     [ arm64-ios, arm64e-ios ]
    symbols:     [ '__availability_version_check', '_reboot3' ]
...
"""


def _write_if_changed(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_file() and path.read_text(encoding="utf-8") == content:
        return
    path.write_text(content, encoding="utf-8")


def _generate_libswiftuikit_tbd(sdk: str, dest: Path) -> None:
    """Synthesize libswiftUIKit.tbd from UIKit.tbd's `$ld$previous$` directives.

    iPhoneOS 17.4 SDK's libswiftUIKit.tbd omits arm64/arm64e exports because iOS 17
    merged the overlay into UIKit, yet deployment target 16.0 triggers UIKit.tbd's
    `$ld$previous$/usr/lib/swift/libswiftUIKit.dylib$...$` redirects.
    """
    uikit_tbd = Path(sdk) / "System" / "Library" / "Frameworks" / "UIKit.framework" / "UIKit.tbd"
    if not uikit_tbd.is_file():
        return
    if dest.is_file() and dest.stat().st_size > 1000:
        return
    text = uikit_tbd.read_text(encoding="utf-8", errors="ignore")
    syms = set(
        re.findall(
            r"\$ld\$previous\$/usr/lib/swift/libswiftUIKit\.dylib\$[^$']+\$[^$']+\$[^$']+\$[^$']+\$([^']+)\$'",
            text,
        )
    )
    # Also include iOS 17+ Swift UIKit symbols exported from the UIKitCore YAML doc inside UIKit.tbd
    syms.update(re.findall(r"'(_\$s[^']*5UIKit[^']*)'", text))
    syms = sorted(syms)
    if not syms:
        return
    quoted = ", ".join(f"'{s}'" for s in syms)
    tbd = (
        "--- !tapi-tbd\n"
        "tbd-version:     4\n"
        "targets:         [ arm64-ios, arm64e-ios ]\n"
        "install-name:    '/usr/lib/swift/libswiftUIKit.dylib'\n"
        "current-version: 7439.1.105\n"
        "compatibility-version: 1.0\n"
        "exports:\n"
        "  - targets:     [ arm64-ios, arm64e-ios ]\n"
        f"    symbols:     [ {quoted} ]\n"
        "...\n"
    )
    _write_if_changed(dest, tbd)


def ensure_sdk_overlay(env: BuildEnv) -> dict[str, Path]:
    """Generate the minimal XPC C headers, modulemap, Swift wrapper, and SDK tbds."""
    overlay = BUILD_ROOT / "overlay"
    include = overlay / "include"
    xpc_dir = include / "xpc"
    lib_dir = overlay / "lib"
    swift_dir = overlay / "swift"

    _write_if_changed(xpc_dir / "xpc.h", _XPC_HEADER)
    _write_if_changed(xpc_dir / "connection.h", _XPC_CONNECTION_H)
    _write_if_changed(include / "module.modulemap", _XPC_MODULEMAP)
    _write_if_changed(swift_dir / "XPC.swift", _XPC_SWIFT)
    _write_if_changed(lib_dir / "libxpc.tbd", _LIBXPC_TBD)
    _write_if_changed(lib_dir / "libSystemOverlay.tbd", _LIBSYSTEM_OVERLAY_TBD)
    _generate_libswiftuikit_tbd(env.sdk, lib_dir / "libswiftUIKit.tbd")

    return {
        "overlay": overlay,
        "include": include,
        "modulemap": include / "module.modulemap",
        "lib_dir": lib_dir,
        "libxpc_tbd": lib_dir / "libxpc.tbd",
        "libsystem_tbd": lib_dir / "libSystemOverlay.tbd",
        "libswiftuikit_tbd": lib_dir / "libswiftUIKit.tbd",
        "xpc_swift": swift_dir / "XPC.swift",
    }
