"""Assemble, sign, verify, and pack LurosDev / Luros into an installable .deb."""

from __future__ import annotations

import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import time
from pathlib import Path

from .env import BuildEnv, ROOT
from .manifests import BuildGraph

ALL_WORKERS = (
    "luros-environment",
    "luros-build",
    "luros-agent",
    "luros-diagnostics",
    "luros-log-reader",
)

INSTALLED_LUROS_APP = Path("/Applications/Luros.app")


def _run(cmd: list[str], cwd: Path = ROOT) -> str:
    res = subprocess.run(cmd, cwd=str(cwd), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        raise SystemExit(f"Command failed ({res.returncode}): {' '.join(cmd)}\n{res.stdout}")
    return res.stdout


def _compile_xcstrings(xcstrings_path: Path, app_dir: Path, cache_dir: Path) -> list[str]:
    """Compile Localizable.xcstrings into cached binary <lang>.lproj/Localizable.{strings,stringsdict}."""
    raw = xcstrings_path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    lproj_cache = cache_dir / f"xcstrings-{digest[:16]}"
    langs_file = lproj_cache / "langs.json"

    if langs_file.is_file():
        langs = json.loads(langs_file.read_text(encoding="utf-8"))
        for lang in langs:
            src = lproj_cache / f"{lang}.lproj"
            if src.is_dir():
                _safe_copytree(src, app_dir / f"{lang}.lproj")
        return langs

    data = json.loads(raw.decode("utf-8"))
    source_lang = data.get("sourceLanguage", "en")
    strings_entries = data.get("strings", {})

    per_lang_strings: dict[str, dict[str, str]] = {source_lang: {}}
    per_lang_plurals: dict[str, dict[str, dict]] = {}

    for key, entry in strings_entries.items():
        locs = entry.get("localizations") or {}
        if source_lang not in locs:
            per_lang_strings[source_lang][key] = key
        for lang, loc in locs.items():
            per_lang_strings.setdefault(lang, {})
            su = loc.get("stringUnit")
            if isinstance(su, dict) and "value" in su:
                per_lang_strings[lang][key] = su["value"]
                continue
            variations = loc.get("variations") or {}
            plural = variations.get("plural")
            if isinstance(plural, dict):
                spec: dict[str, object] = {
                    "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                    "NSStringFormatValueTypeKey": "lld",
                }
                for form, form_val in plural.items():
                    fsu = (form_val or {}).get("stringUnit") or {}
                    if "value" in fsu:
                        spec[form] = fsu["value"]
                per_lang_plurals.setdefault(lang, {})[key] = {
                    "NSStringLocalizedFormatKey": "%#@arg1@",
                    "arg1": spec,
                }
            else:
                per_lang_strings[lang].setdefault(key, key)

    lproj_cache.mkdir(parents=True, exist_ok=True)
    langs = sorted(per_lang_strings.keys())
    for lang in langs:
        lproj = lproj_cache / f"{lang}.lproj"
        lproj.mkdir(parents=True, exist_ok=True)
        with (lproj / "Localizable.strings").open("wb") as f:
            plistlib.dump(per_lang_strings[lang], f, fmt=plistlib.FMT_BINARY)
        if lang in per_lang_plurals:
            with (lproj / "Localizable.stringsdict").open("wb") as f:
                plistlib.dump(per_lang_plurals[lang], f, fmt=plistlib.FMT_BINARY)
        _safe_copytree(lproj, app_dir / f"{lang}.lproj")
    langs_file.write_text(json.dumps(langs), encoding="utf-8")
    return langs


def _write_info_plist(env: BuildEnv, app_dir: Path, languages: list[str]) -> None:
    src_plist = ROOT / "Luros" / "Resources" / "Info.plist"
    with src_plist.open("rb") as f:
        doc = plistlib.load(f)

    bundle_id = "com.fluoxetine.luros.dev" if env.is_dev else "com.fluoxetine.luros"
    display_name = "Luros Dev" if env.is_dev else "Luros"
    bundle_name = "LurosDev" if env.is_dev else "Luros"

    doc.update(
        {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleDisplayName": display_name,
            "CFBundleExecutable": "Luros",
            "CFBundleIdentifier": bundle_id,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleLocalizations": languages,
            "CFBundleName": bundle_name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": env.marketing_version,
            "CFBundleVersion": env.build_number,
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "LSRequiresIPhoneOS": True,
            "MinimumOSVersion": env.deployment_target,
            "UIApplicationSupportsIndirectInputEvents": True,
            "UIDeviceFamily": [1, 2],
            "UILaunchScreen": {},
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
            "UISupportedInterfaceOrientations~ipad": [
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationPortraitUpsideDown",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ],
            "CFBundleIcons": {
                "CFBundlePrimaryIcon": {
                    "CFBundleIconFiles": ["AppIcon60x60"],
                    "CFBundleIconName": "AppIcon",
                }
            },
            "CFBundleIcons~ipad": {
                "CFBundlePrimaryIcon": {
                    "CFBundleIconFiles": ["AppIcon60x60", "AppIcon76x76"],
                    "CFBundleIconName": "AppIcon",
                }
            },
        }
    )
    with (app_dir / "Info.plist").open("wb") as f:
        plistlib.dump(doc, f, fmt=plistlib.FMT_BINARY)
    (app_dir / "PkgInfo").write_bytes(b"APPL????")


_COPYTREE_IGNORE_NAMES = {".jbroot", ".DS_Store"}


def _sync_file(src: Path, dst: Path) -> bool:
    """Copy src -> dst only if missing or size/mtime differs. Returns True if copied."""
    src_st = src.stat()
    if dst.is_file() and not dst.is_symlink():
        dst_st = dst.stat()
        if dst_st.st_size == src_st.st_size and int(dst_st.st_mtime) == int(src_st.st_mtime):
            return False
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_symlink():
        dst.unlink()
    shutil.copy2(src, dst)
    return True


def _safe_copytree(src: Path, dst: Path) -> None:
    """Incrementally sync a directory tree without following or copying roothide `.jbroot` symlinks."""
    dst.mkdir(parents=True, exist_ok=True)
    expected: set[str] = set()
    for entry in os.scandir(src):
        if entry.name in _COPYTREE_IGNORE_NAMES:
            continue
        expected.add(entry.name)
        s = Path(entry.path)
        d = dst / entry.name
        if entry.is_symlink():
            target = os.readlink(entry.path)
            if d.is_symlink() and os.readlink(d) == target:
                continue
            if d.exists() or d.is_symlink():
                shutil.rmtree(d) if d.is_dir() and not d.is_symlink() else d.unlink()
            os.symlink(target, d)
        elif entry.is_dir():
            if d.is_symlink() or (d.exists() and not d.is_dir()):
                d.unlink()
            _safe_copytree(s, d)
        else:
            if d.is_dir() and not d.is_symlink():
                shutil.rmtree(d)
            _sync_file(s, d)
    for existing in os.scandir(dst):
        if existing.name not in expected:
            p = Path(existing.path)
            if p.is_dir() and not p.is_symlink():
                shutil.rmtree(p)
            else:
                p.unlink()


def _copy_resource_bundle(bundle_name: str, src_root: Path, resources: list[tuple[str, str]], dest_parent: Path) -> None:
    bundle_dir = dest_parent / bundle_name
    if bundle_dir.exists():
        shutil.rmtree(bundle_dir)
    bundle_dir.mkdir(parents=True, exist_ok=True)
    # Write Info.plist required by Bundle(url:)
    with (bundle_dir / "Info.plist").open("wb") as f:
        plistlib.dump(
            {
                "CFBundleDevelopmentRegion": "en",
                "CFBundleIdentifier": f"com.fluoxetine.luros.resource.{bundle_name.replace('_', '-').replace('.bundle', '')}",
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": bundle_name.replace(".bundle", ""),
                "CFBundlePackageType": "BNDL",
                "CFBundleVersion": "1",
            },
            f,
            fmt=plistlib.FMT_BINARY,
        )
    for rule, rel in resources:
        src = src_root / rel
        if not src.exists():
            continue
        if src.is_dir():
            _safe_copytree(src, bundle_dir / src.name)
        else:
            shutil.copy2(src, bundle_dir / src.name)


def _assemble_app_resources(env: BuildEnv, graph: BuildGraph, app_dir: Path) -> None:
    # 1. Localizable.xcstrings (content-cached so repeated builds skip 200k-line JSON parsing)
    langs = _compile_xcstrings(
        ROOT / "Luros" / "Resources" / "Localizable.xcstrings",
        app_dir,
        env.build_dir / "resource-cache",
    )
    _write_info_plist(env, app_dir, langs)

    # 2. Assets.car & AppIcon PNGs (prefer compiled Assets.car from installed Luros.app if available)
    if INSTALLED_LUROS_APP.is_dir():
        for name in ("Assets.car", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png"):
            src = INSTALLED_LUROS_APP / name
            if src.is_file():
                _sync_file(src, app_dir / name)
        # Copy prebuilt SwiftPM bundles (including compiled Theme.xcassets inside Runestone_Runestone.bundle)
        for b in INSTALLED_LUROS_APP.glob("*.bundle"):
            _safe_copytree(b, app_dir / b.name)
        # Copy AgentTools and Development templates if present
        for folder in ("AgentTools", "Development"):
            src = INSTALLED_LUROS_APP / folder
            if src.is_dir():
                _safe_copytree(src, app_dir / folder)

    # Ensure every target resource bundle in our graph also exists (updates anything changed locally)
    for spec in graph.topo_order(["Luros"]):
        if spec.resources:
            bname = f"{spec.package}_{spec.name}.bundle"
            if not (app_dir / bname).is_dir():
                _copy_resource_bundle(bname, spec.path, spec.resources, app_dir)

    # 3. Repository resources (fonts, models.dev.json, LICENSE, PromptOptimization.md, Vendor/bin/icli)
    font = ROOT / "Luros" / "Resources" / "Fonts" / "ark-pixel-12px-proportional-zh_hans.ttf"
    if font.is_file():
        _sync_file(font, app_dir / font.name)

    models_json = ROOT / "Luros" / "Resources" / "models.dev.json"
    if models_json.is_file():
        _sync_file(models_json, app_dir / "models.dev.json")

    if (ROOT / "LICENSE").is_file():
        _sync_file(ROOT / "LICENSE", app_dir / "LICENSE")

    prompt_opt = ROOT / "Packaging" / "PromptOptimization.md"
    if prompt_opt.is_file():
        _sync_file(prompt_opt, app_dir / "PromptOptimization.md")

    icli_bin = ROOT / "Vendor" / "bin" / "icli"
    if icli_bin.is_file():
        dst = app_dir / "Vendor" / "bin" / "icli"
        if _sync_file(icli_bin, dst):
            dst.chmod(0o755)

    # Licenses.json
    lic_dst = app_dir / "Licenses.json"
    if INSTALLED_LUROS_APP.is_dir() and (INSTALLED_LUROS_APP / "Licenses.json").is_file():
        _sync_file(INSTALLED_LUROS_APP / "Licenses.json", lic_dst)
    elif not lic_dst.is_file():
        lic_dst.write_text("[]\n", encoding="utf-8")


def _render_debian_scripts(env: BuildEnv, stage_dir: Path, payload_root: Path) -> None:
    debian_dir = stage_dir / "DEBIAN"
    debian_dir.mkdir(parents=True, exist_ok=True)

    pkg_id = "com.fluoxetine.luros.dev" if env.is_dev else "com.fluoxetine.luros"
    pkg_name = "Luros Dev" if env.is_dev else "Luros"
    app_name = "LurosDev.app" if env.is_dev else "Luros.app"
    daemon_label = "com.fluoxetine.lurosd.dev" if env.is_dev else "com.fluoxetine.lurosd"
    version = f"{env.marketing_version}+{env.build_number}" if env.is_dev else env.marketing_version

    # Compute installed size in KiB
    total_bytes = sum(
        p.stat().st_size for p in payload_root.rglob("*") if p.is_file() and not p.is_symlink()
    )
    installed_kib = max(1, (total_bytes + 1023) // 1024)

    control_tpl = (ROOT / "Packaging" / "DEBIAN" / "control").read_text(encoding="utf-8")
    control = (
        control_tpl.replace("Package: com.fluoxetine.luros", f"Package: {pkg_id}")
        .replace("Name: Luros", f"Name: {pkg_name}")
        .replace("@VERSION@", version)
        .replace("@ARCHITECTURE@", env.debian_arch)
        .replace("@FLAVOR@", env.bootstrap)
        .replace("@INSTALLED_SIZE@", str(installed_kib))
    )
    (debian_dir / "control").write_text(control, encoding="utf-8")

    for script_name in ("postinst", "prerm", "postrm"):
        src = ROOT / "Packaging" / "DEBIAN" / script_name
        if not src.is_file():
            continue
        text = src.read_text(encoding="utf-8")
        text = text.replace("@PREFIX@", env.install_prefix).replace("@ROOTFS@", env.rootfs_prefix)
        if env.is_dev:
            text = (
                text.replace("Luros.app", app_name)
                .replace("com.fluoxetine.lurosd", daemon_label)
            )
        dst = debian_dir / script_name
        dst.write_text(text, encoding="utf-8")
        dst.chmod(0o755)


def assemble_deb(env: BuildEnv, graph: BuildGraph, built_products: dict[str, Path]) -> Path:
    """Assemble full staging tree incrementally, verify signing, and pack .deb."""
    t_stage = time.monotonic()
    stage_dir = env.build_dir / "deb-stage"
    stage_dir.mkdir(parents=True, exist_ok=True)

    prefix_rel = env.install_prefix.lstrip("/")
    payload_root = (stage_dir / prefix_rel) if prefix_rel else stage_dir

    app_folder_name = "LurosDev.app" if env.is_dev else "Luros.app"
    app_dir = payload_root / "Applications" / app_folder_name
    app_dir.mkdir(parents=True, exist_ok=True)

    # 1. Sync Luros binary + resources (+ optional libwx_jit.dylib runtime shim)
    luros_dst = app_dir / "Luros"
    luros_updated = _sync_file(built_products["Luros"], luros_dst)
    if luros_updated:
        luros_dst.chmod(0o755)
    wx_shim = built_products.get("libwx_jit.dylib")
    if wx_shim and wx_shim.is_file():
        fw_dir = app_dir / "Frameworks"
        fw_dir.mkdir(parents=True, exist_ok=True)
        shim_dst = fw_dir / "libwx_jit.dylib"
        if _sync_file(wx_shim, shim_dst):
            shim_dst.chmod(0o755)
    _assemble_app_resources(env, graph, app_dir)

    # 2. Sync lurosd & all 5 workers
    libexec = payload_root / "usr" / "libexec"
    libexec.mkdir(parents=True, exist_ok=True)
    daemon_name = "lurosd-dev" if env.is_dev else "lurosd"
    daemon_dst = libexec / daemon_name
    daemon_updated = _sync_file(built_products["lurosd"], daemon_dst)
    if daemon_updated:
        daemon_dst.chmod(0o755)

    workers_dir = libexec / ("luros-dev" if env.is_dev else "luros")
    workers_dir.mkdir(parents=True, exist_ok=True)
    updated_workers: set[str] = set()
    for w in ALL_WORKERS:
        if w in built_products and built_products[w].is_file():
            dst = workers_dir / w
            if _sync_file(built_products[w], dst):
                dst.chmod(0o755)
                updated_workers.add(w)
        elif env.is_dev and w == "luros-agent":
            # Fallback only if explicitly skipped
            dst = workers_dir / w
            if not dst.is_symlink():
                if dst.exists():
                    dst.unlink()
                os.symlink("../luros/luros-agent", dst)

    # Sync kwwk_KWWKAI.bundle next to luros-agent
    kwwk_res = ROOT / "Vendor" / "packages" / "kwwk" / "Sources" / "KWWKAI" / "Resources"
    bdir = workers_dir / "kwwk_KWWKAI.bundle"
    if kwwk_res.is_dir():
        _safe_copytree(kwwk_res, bdir)
        info_p = bdir / "Info.plist"
        if not info_p.is_file():
            with info_p.open("wb") as f:
                plistlib.dump(
                    {
                        "CFBundleDevelopmentRegion": "en",
                        "CFBundleIdentifier": "com.fluoxetine.luros.resource.kwwk-KWWKAI",
                        "CFBundleInfoDictionaryVersion": "6.0",
                        "CFBundleName": "kwwk_KWWKAI",
                        "CFBundlePackageType": "BNDL",
                        "CFBundleVersion": "1",
                    },
                    f,
                    fmt=plistlib.FMT_BINARY,
                )

    # 3. LaunchDaemon plist
    ld_dir = payload_root / "Library" / "LaunchDaemons"
    ld_dir.mkdir(parents=True, exist_ok=True)
    plist_tpl = (ROOT / "Packaging" / "com.fluoxetine.lurosd.plist").read_text(encoding="utf-8")
    plist_text = plist_tpl.replace("@PREFIX@", env.install_prefix).replace("@ROOTFS@", env.rootfs_prefix)
    plist_name = "com.fluoxetine.lurosd.dev.plist" if env.is_dev else "com.fluoxetine.lurosd.plist"
    if env.is_dev:
        plist_text = (
            plist_text.replace("/usr/libexec/lurosd", "/usr/libexec/lurosd-dev")
            .replace("com.fluoxetine.luros.service", "com.fluoxetine.luros.service.dev")
            .replace("com.fluoxetine.lurosd", "com.fluoxetine.lurosd.dev")
        )
    (ld_dir / plist_name).write_text(plist_text, encoding="utf-8")

    # 4. profile.d (only in release flavor so dev doesn't conflict with installed Luros package!)
    if not env.is_dev:
        prof_src = ROOT / "Packaging" / "profile.d" / "com.fluoxetine.luros.sh"
        if prof_src.is_file():
            prof_dst = payload_root / "etc" / "profile.d" / "com.fluoxetine.luros.sh"
            if _sync_file(prof_src, prof_dst):
                prof_dst.chmod(0o644)

    # 5. Re-sign only newly updated executables (compiler.py already signed products/ with the same entitlements)
    ldid = env.tool("ldid")
    if luros_updated:
        _run([ldid, f"-S{env.rel(ROOT / 'Packaging' / 'Luros.entitlements')}", env.rel(luros_dst)])
    if daemon_updated:
        _run([ldid, f"-S{env.rel(ROOT / 'Packaging' / 'Lurosd.entitlements')}", env.rel(daemon_dst)])
    for w in updated_workers:
        wp = workers_dir / w
        if wp.is_file() and not wp.is_symlink():
            ent = ROOT / "Packaging" / "Workers" / f"{w}.entitlements"
            _run([ldid, f"-S{env.rel(ent)}", env.rel(wp)])

    # 6. Render DEBIAN control + maintainer scripts
    _render_debian_scripts(env, stage_dir, payload_root)
    stage_elapsed = time.monotonic() - t_stage

    # 7. Pack .deb
    t_deb = time.monotonic()
    pkg_out_dir = env.build_dir / "packages"
    pkg_out_dir.mkdir(parents=True, exist_ok=True)
    pkg_id = "com.fluoxetine.luros.dev" if env.is_dev else "com.fluoxetine.luros"
    ver = f"{env.marketing_version}+{env.build_number}" if env.is_dev else env.marketing_version
    deb_path = pkg_out_dir / f"{pkg_id}_{ver}_{env.debian_arch}.deb"
    if deb_path.is_file():
        deb_path.unlink()

    dpkg_deb = env.tool("dpkg-deb")
    _run([dpkg_deb, "-Zzstd", "-z3", "-b", "--root-owner-group", env.rel(stage_dir), env.rel(deb_path)])
    deb_elapsed = time.monotonic() - t_deb
    size_mb = deb_path.stat().st_size / 1_000_000
    print(f"  [Deb]   {deb_path.name} ({size_mb:.1f} MB, stage {stage_elapsed:.1f}s + pack {deb_elapsed:.1f}s) -> {deb_path}", flush=True)
    return deb_path


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _sudo_prefix() -> list[str]:
    if os.geteuid() == 0:
        return []
    sudo = shutil.which("sudo")
    if not sudo:
        raise SystemExit("Root privileges are required to install (sudo not found).")
    probe = subprocess.run([sudo, "-n", "true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return [sudo, "-n"] if probe.returncode == 0 else [sudo]


def install_deb(env: BuildEnv, deb_path: Path) -> None:
    """Install a built .deb using dpkg -i."""
    t0 = time.monotonic()
    dpkg = shutil.which("dpkg") or "/usr/bin/dpkg"
    cmd = _sudo_prefix() + [dpkg, "-i", str(deb_path)]
    _run(cmd)
    print(f"  [Install] dpkg -i {deb_path.name} ({time.monotonic() - t0:.1f}s)", flush=True)


def _find_matching_pids(substring: str) -> list[int]:
    res = subprocess.run(["ps", "-axo", "pid,args"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    if res.returncode != 0:
        return []
    pids: list[int] = []
    my_pid = os.getpid()
    for line in res.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        try:
            pid = int(parts[0])
        except ValueError:
            continue
        if pid == my_pid:
            continue
        if substring in parts[1]:
            pids.append(pid)
    return pids


def deploy_inplace(
    env: BuildEnv,
    graph: BuildGraph,
    built_products: dict[str, Path],
    sync_resources: bool = True,
) -> bool:
    """Fast in-place atomic deploy of changed binaries (and changed app resources) without packing a .deb.

    Returns True if in-place deploy succeeded, or False if the target package is not yet installed
    on the device (caller should fall back to full .deb assembly + dpkg -i).
    """
    t0 = time.monotonic()
    dest_root = Path(env.install_prefix) if env.install_prefix else Path("/")
    app_folder_name = "LurosDev.app" if env.is_dev else "Luros.app"
    app_dir = dest_root / "Applications" / app_folder_name
    libexec = dest_root / "usr" / "libexec"
    daemon_name = "lurosd-dev" if env.is_dev else "lurosd"
    daemon_dst = libexec / daemon_name
    workers_dir = libexec / ("luros-dev" if env.is_dev else "luros")

    if not (app_dir / "Info.plist").is_file():
        return False

    # Collect (src, dst, mode, label) pairs that actually differ by content
    updates: list[tuple[Path, Path, str, str]] = []
    updated_products: set[str] = set()

    def queue_if_changed(src: Path, dst: Path, mode: str, label: str, prod: str | None = None) -> None:
        if not src.is_file():
            return
        if dst.is_file() and not dst.is_symlink():
            if dst.stat().st_size == src.stat().st_size and _sha256_file(dst) == _sha256_file(src):
                return
        updates.append((src, dst, mode, label))
        if prod:
            updated_products.add(prod)

    if "Luros" in built_products:
        queue_if_changed(built_products["Luros"], app_dir / "Luros", "0755", f"{app_folder_name}/Luros", "Luros")
    if "libwx_jit.dylib" in built_products:
        queue_if_changed(
            built_products["libwx_jit.dylib"],
            app_dir / "Frameworks" / "libwx_jit.dylib",
            "0755",
            f"{app_folder_name}/Frameworks/libwx_jit.dylib",
        )
    if "lurosd" in built_products:
        queue_if_changed(built_products["lurosd"], daemon_dst, "0755", daemon_name, "lurosd")
    for w in ALL_WORKERS:
        if w in built_products:
            queue_if_changed(built_products[w], workers_dir / w, "0755", w, w)

    # Sync lightweight app resources only if Luros is part of this deploy and any file changed
    info_updated = False
    if "Luros" in built_products and sync_resources:
        res_stage = env.build_dir / "deploy-res-stage"
        res_stage.mkdir(parents=True, exist_ok=True)
        langs = _compile_xcstrings(
            ROOT / "Luros" / "Resources" / "Localizable.xcstrings",
            res_stage,
            env.build_dir / "resource-cache",
        )
        _write_info_plist(env, res_stage, langs)

        # Info.plist
        prev_len = len(updates)
        queue_if_changed(res_stage / "Info.plist", app_dir / "Info.plist", "0644", "Info.plist")
        info_updated = len(updates) > prev_len

        # Compiled localization tables
        for lang in langs:
            lproj_src = res_stage / f"{lang}.lproj"
            lproj_dst = app_dir / f"{lang}.lproj"
            for fn in ("Localizable.strings", "Localizable.stringsdict"):
                sf = lproj_src / fn
                if sf.is_file():
                    queue_if_changed(sf, lproj_dst / fn, "0644", f"{lang}.lproj/{fn}")

        # models.dev.json & PromptOptimization.md
        models_json = ROOT / "Luros" / "Resources" / "models.dev.json"
        if models_json.is_file():
            queue_if_changed(models_json, app_dir / "models.dev.json", "0644", "models.dev.json")
        prompt_opt = ROOT / "Packaging" / "PromptOptimization.md"
        if prompt_opt.is_file():
            queue_if_changed(prompt_opt, app_dir / "PromptOptimization.md", "0644", "PromptOptimization.md")

    if not updates:
        print(f"  [Deploy] Up to date on device (0 files changed, {time.monotonic() - t0:.1f}s)", flush=True)
        return True

    # Build a single atomic shell script executed via sudo so we only elevate once
    import shlex
    lines = ["set -eu"]
    for idx, (src, dst, mode, _label) in enumerate(updates):
        # Always stage temp file in dst.parent (same volume) and rename atomically
        q_dir = shlex.quote(str(dst.parent))
        q_src = shlex.quote(str(src))
        q_dst = shlex.quote(str(dst))
        q_tmp = shlex.quote(f"{dst}.luros-deploy.{os.getpid()}.{idx}")
        lines.append(f"mkdir -p {q_dir}")
        lines.append(f"cp -p {q_src} {q_tmp}")
        lines.append(f"chmod {mode} {q_tmp}")
        lines.append(f"chown 0:0 {q_tmp}")
        lines.append(f"mv -f {q_tmp} {q_dst}")

    script = "\n".join(lines)
    _run(_sudo_prefix() + ["sh", "-c", script])

    # Stop only the target app's running process(es) so next launch uses the new binary
    if "Luros" in updated_products:
        target_marker = f"/Applications/{app_folder_name}/Luros"
        pids = _find_matching_pids(target_marker)
        if pids:
            _run(_sudo_prefix() + ["kill", "-TERM", *[str(p) for p in pids]])

    # Re-register with LaunchServices only if Info.plist changed
    if info_updated:
        icli = app_dir / "Vendor" / "bin" / "icli"
        if icli.is_file():
            _run(_sudo_prefix() + [str(icli), "app", "register", str(app_dir)])

    # Restart only the target daemon when lurosd itself changed
    if "lurosd" in updated_products:
        label = "com.fluoxetine.lurosd.dev" if env.is_dev else "com.fluoxetine.lurosd"
        launchctl = shutil.which("launchctl") or "/usr/bin/launchctl"
        plist_path = dest_root / "Library" / "LaunchDaemons" / f"{label}.plist"
        restart_cmd = (
            f"{shlex.quote(launchctl)} bootout system {shlex.quote(str(plist_path))} 2>/dev/null || true; "
            f"{shlex.quote(launchctl)} bootout user/501/{label} 2>/dev/null || true; "
            f"sleep 1; "
            f"{shlex.quote(launchctl)} bootstrap system {shlex.quote(str(plist_path))} 2>/dev/null || "
            f"{shlex.quote(launchctl)} bootstrap user/501 {shlex.quote(str(plist_path))} 2>/dev/null || true"
        )
        _run(_sudo_prefix() + ["sh", "-c", restart_cmd])

    summary = ", ".join(label for _, _, _, label in updates)
    print(f"  [Deploy] Installed {len(updates)} file(s) in {time.monotonic() - t0:.1f}s: {summary}", flush=True)
    return True
