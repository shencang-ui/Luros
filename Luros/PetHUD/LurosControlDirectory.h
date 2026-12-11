// SPDX-License-Identifier: MIT
#pragma once

// The hidden control directory token and entry names mirrored from
// `LurosControlDirectory` in `Packages/LurosKit/Sources/LurosProtocol`:
// the pet HUD listener is Objective-C and cannot import the Swift type.
// `Scripts/check-control-directory.py` refuses the two copies drifting apart.

#define LUROS_CONTROL_DIRECTORY_TOKEN ".l"
#define LUROS_CONTROL_PET_HUD_SOCKET "pet-hud.sock"
#define LUROS_CONTROL_PET_HUD_LOCK "pet-hud.lock"
#define LUROS_CONTROL_PLUGIN_HOST_SOCKET "plugin-host.sock"
#define LUROS_CONTROL_PLUGIN_HOST_LOCK "plugin-host.lock"

// `sun_path` holds 104 bytes including the trailing NUL. Even on roothide with
// a 16-hex-digit `.jbroot-*` prefix (leading `/private` stripped via the
// immutable `/var -> private/var` root symlink) and a 5-digit uid, the longest
// socket path fits with margin (96 chars + NUL = 97 <= 104).
_Static_assert(
    sizeof("/var/containers/Bundle/Application/.jbroot-0000000000000000/var/mobile/"
           LUROS_CONTROL_DIRECTORY_TOKEN ".00000/" LUROS_CONTROL_PLUGIN_HOST_SOCKET) <= 104,
    "the roothide control directory no longer fits sun_path"
);
