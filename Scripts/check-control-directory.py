#!/usr/bin/env python3
"""Refuse a control directory that leaks outside the bootstrap or drifts across processes.

The app, `lurosd-session`, `luros-agent`, the plugin host and the desktop pet
HUD share one control directory for Unix domain sockets and single-instance
locks: `<mobile home>/.l.<uid>` (`<jbroot>/var/mobile/.l.<uid>` on roothide,
`/var/mobile/.l.<uid>` on rootless).

1.0.x kept those files in `/tmp/com.fluoxetine.luros.<uid>`, outside roothide's
`.jbroot-<16 hex>` where jailbreak checks scan `/tmp` and `/var/tmp`. Placing
the directory inside mobile's home keeps every runtime socket and lock inside
`.jbroot-*` on roothide and out of `/tmp` and `/var/tmp` everywhere, while
stripping a leading `/private` keeps the longest roothide socket path inside
`sockaddr_un.sun_path` (104 bytes).

`LurosControlDirectory` (`Packages/LurosKit/Sources/LurosProtocol/ControlDirectory.swift`)
is the Swift authority, and `Luros/PetHUD/LurosControlDirectory.h` mirrors the
token and entry names for the Objective-C pet HUD listener. This gate refuses
drift between the two, refuses a path that exceeds `sun_path`, refuses legacy
`/tmp` or `/var/tmp` control paths or hardcoded `TMPDIR=/tmp` in supervisors,
and requires legacy cleanup at app and daemon startup.

usage: check-control-directory.py <repository root>
"""
import os
import re
import sys

CONTROL_SWIFT = 'Packages/LurosKit/Sources/LurosProtocol/ControlDirectory.swift'
CONTROL_HEADER = 'Luros/PetHUD/LurosControlDirectory.h'
PET_HUD_LISTENER = 'Luros/PetHUD/LPSession.m'
PLUGIN_PATHS = 'Packages/LurosKit/Sources/LurosProtocol/Operations/Plugins.swift'
PET_HUD_SUPERVISOR = 'Lurosd/Session/Notice/PetHUDSupervisor.swift'
PLUGIN_HOST_SUPERVISOR = 'Lurosd/Session/Plugin/PluginHostSupervisor.swift'
WORKER_SUPERVISOR = 'Lurosd/Session/WorkerSupervisor.swift'
APP_MAIN = 'Luros/main.swift'
DAEMON_MAIN = 'Lurosd/main.swift'

# Any code literal naming legacy outside-bootstrap control paths in /tmp or /var/tmp.
LEGACY_PATH = re.compile(r'''["'](?:/tmp|/var/tmp)/(?:com\.fluoxetine\.luros|\.c1f4a7d3)''')

ENTRY_NAMES = ('pet-hud.sock', 'pet-hud.lock', 'plugin-host.sock', 'plugin-host.lock')
HEADER_ENTRY_MACROS = {
    'pet-hud.sock': 'LUROS_CONTROL_PET_HUD_SOCKET',
    'pet-hud.lock': 'LUROS_CONTROL_PET_HUD_LOCK',
    'plugin-host.sock': 'LUROS_CONTROL_PLUGIN_HOST_SOCKET',
    'plugin-host.lock': 'LUROS_CONTROL_PLUGIN_HOST_LOCK',
}

SUN_PATH_BYTES = 104
# Worst-case roothide mobile home (leading /private stripped via /var -> private/var)
# and a 5-digit UID.
WORST_ROOTHIDE_HOME = '/var/containers/Bundle/Application/.jbroot-0000000000000000/var/mobile'
LONGEST_UID = '00000'
LONGEST_SOCKET = 'plugin-host.sock'

SCANNED_DIRECTORIES = {'.git', 'build', 'Builds', '.build', 'DerivedData', 'Vendor', 'node_modules'}
SCANNED_SUFFIXES = ('.swift', '.m', '.mm', '.h', '.c', '.cc', '.py', '.sh', '.plist', '.json', '.js')
LARGEST_SCANNED_FILE = 2 * 1024 * 1024


def read(root, relative):
    with open(os.path.join(root, relative), encoding='utf-8') as handle:
        return handle.read()


def swift_constant(text, name):
    match = re.search(r'public static let %s = "([^"]*)"' % re.escape(name), text)
    return match.group(1) if match else None


def header_constant(text, name):
    match = re.search(r'#define %s "([^"]*)"' % re.escape(name), text)
    return match.group(1) if match else None


def legacy_paths(root):
    """(relative path, line number) for every code literal naming a legacy control path."""
    found = []
    for directory, subdirectories, names in os.walk(root):
        subdirectories[:] = [name for name in subdirectories if name not in SCANNED_DIRECTORIES]
        for name in names:
            if not name.endswith(SCANNED_SUFFIXES):
                continue
            path = os.path.join(directory, name)
            rel = os.path.relpath(path, root).replace('\\', '/')
            if rel == 'Scripts/check-control-directory.py':
                continue
            if os.path.getsize(path) > LARGEST_SCANNED_FILE:
                continue
            try:
                with open(path, encoding='utf-8') as handle:
                    lines = handle.readlines()
            except (UnicodeDecodeError, OSError):
                continue
            for number, line in enumerate(lines, 1):
                stripped = line.lstrip()
                if stripped.startswith('//') or stripped.startswith('#'):
                    continue
                if LEGACY_PATH.search(line):
                    found.append((rel, number))
    return found


def problems(root):
    found = []
    try:
        swift = read(root, CONTROL_SWIFT)
        header = read(root, CONTROL_HEADER)
        listener = read(root, PET_HUD_LISTENER)
        plugin_paths = read(root, PLUGIN_PATHS)
        pet_supervisor = read(root, PET_HUD_SUPERVISOR)
        plugin_supervisor = read(root, PLUGIN_HOST_SUPERVISOR)
        worker_supervisor = read(root, WORKER_SUPERVISOR)
        app_main = read(root, APP_MAIN)
        daemon_main = read(root, DAEMON_MAIN)
    except OSError as error:
        return [f'{error.filename}: {error.strerror}']

    token = swift_constant(swift, 'token')
    if not token:
        found.append(f'{CONTROL_SWIFT}: has no token constant')
    else:
        if not re.fullmatch(r'\.[0-9a-zA-Z_-]{1,8}', token):
            found.append(f'{CONTROL_SWIFT}: token {token!r} must be a short hidden directory prefix')
        for word in ('luros', 'fluoxetine'):
            if word in token.lower():
                found.append(f'{CONTROL_SWIFT}: token {token!r} still names the app')

    mirrored_token = header_constant(header, 'LUROS_CONTROL_DIRECTORY_TOKEN')
    if mirrored_token is None:
        found.append(f'{CONTROL_HEADER}: missing LUROS_CONTROL_DIRECTORY_TOKEN macro')
    elif token and mirrored_token != token:
        found.append(f'{CONTROL_HEADER}: mirrors {mirrored_token!r}, but {CONTROL_SWIFT} spells {token!r}')

    if token:
        longest = '%s/%s.%s/%s' % (WORST_ROOTHIDE_HOME, token, LONGEST_UID, LONGEST_SOCKET)
        if len(longest.encode()) >= SUN_PATH_BYTES:
            found.append(
                f'{CONTROL_SWIFT}: {len(longest.encode()) + 1} bytes of sun_path needed for roothide '
                f'({longest}), exceeding sun_path ({SUN_PATH_BYTES})'
            )

    for name in ENTRY_NAMES:
        attribute = (
            'petHUDSocketName' if name == 'pet-hud.sock' else
            'petHUDLockName' if name == 'pet-hud.lock' else
            'pluginHostSocketName' if name == 'plugin-host.sock' else
            'pluginHostLockName'
        )
        if swift_constant(swift, attribute) != name:
            found.append(f'{CONTROL_SWIFT}: {attribute} is not {name!r}')
        macro = HEADER_ENTRY_MACROS[name]
        if header_constant(header, macro) != name:
            found.append(f'{CONTROL_HEADER}: {macro} is not {name!r}')

    if '#import "LurosControlDirectory.h"' not in listener:
        found.append(f'{PET_HUD_LISTENER}: does not import {CONTROL_HEADER}')
    for required in ('LUROS_CONTROL_DIRECTORY_TOKEN', 'LUROS_CONTROL_PET_HUD_SOCKET', 'LUROS_CONTROL_PET_HUD_LOCK', 'LPIsRoothideRootName'):
        if required not in listener:
            found.append(f'{PET_HUD_LISTENER}: missing required symbol {required}')

    if 'LurosControlDirectory.entry' not in plugin_paths or 'LurosControlDirectory.path' not in plugin_paths:
        found.append(f'{PLUGIN_PATHS}: spells plugin host paths itself instead of delegating to LurosControlDirectory')
    if 'LurosControlDirectory.entry' not in pet_supervisor:
        found.append(f'{PET_HUD_SUPERVISOR}: spells pet HUD lock path itself instead of LurosControlDirectory')

    for text, where in (
        (pet_supervisor, PET_HUD_SUPERVISOR),
        (plugin_supervisor, PLUGIN_HOST_SUPERVISOR),
        (worker_supervisor, WORKER_SUPERVISOR),
    ):
        if '"TMPDIR=/tmp"' in text:
            found.append(f'{where}: hardcodes TMPDIR=/tmp outside the bootstrap')

    for text, where in ((app_main, APP_MAIN), (daemon_main, DAEMON_MAIN)):
        if 'LurosControlDirectory.removeLegacyDirectories(' not in text:
            found.append(f'{where}: does not call LurosControlDirectory.removeLegacyDirectories at startup')

    for path, number in legacy_paths(root):
        found.append(
            f'{path}:{number}: references a legacy outside-bootstrap control path in /tmp or /var/tmp; '
            'use LurosControlDirectory instead'
        )
    return found


def main(arguments):
    if len(arguments) != 1:
        print(__doc__.split('usage: ')[1].strip(), file=sys.stderr)
        return 2
    found = problems(arguments[0])
    for problem in found:
        print(f'error: {problem}', file=sys.stderr)
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
