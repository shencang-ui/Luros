"""Automatic build graph discovery from Package.swift manifests and Luros.xcodeproj."""

from __future__ import annotations

import json
import os
import plistlib
import re
from dataclasses import dataclass, field
from pathlib import Path

from .env import BUILD_ROOT, ROOT

# --- Data model --------------------------------------------------------------


@dataclass
class TargetSpec:
    name: str
    package: str
    path: Path  # source root directory (or xcframework path for binary)
    kind: str  # "swift", "c", "mixed", "binary", "executable"
    deps: list[str] = field(default_factory=list)
    extra_source_dirs: list[Path] = field(default_factory=list)
    sources: list[str] = field(default_factory=list)
    exclude: list[str] = field(default_factory=list)
    public_headers_path: str | None = None
    header_search_paths: list[str] = field(default_factory=list)
    c_defines: list[str] = field(default_factory=list)
    cxx_defines: list[str] = field(default_factory=list)
    c_flags: list[str] = field(default_factory=list)
    cxx_flags: list[str] = field(default_factory=list)
    swift_defines: list[str] = field(default_factory=list)
    swift_flags: list[str] = field(default_factory=list)
    frameworks: list[str] = field(default_factory=list)
    weak_frameworks: list[str] = field(default_factory=list)
    libraries: list[str] = field(default_factory=list)
    resources: list[tuple[str, str]] = field(default_factory=list)  # (rule, rel_path)
    bridging_header: Path | None = None
    # Binary target (.xcframework) resolved fields
    xcframework_lib: Path | None = None
    xcframework_headers: Path | None = None
    xcframework_modulemap: Path | None = None
    xcframework_framework_dir: Path | None = None
    # Product fields (for executables)
    product_name: str | None = None
    entitlements: Path | None = None
    # SwiftPM `-package-name` (auto-enabled when a package uses `package` access level)
    package_name_flag: str | None = None
    is_vendored: bool = False


# --- Swift manifest lexer / lightweight AST parser ---------------------------

_TOKEN_RE = re.compile(
    r"""
    (?P<mlcomment>/\*[\s\S]*?\*/) |
    (?P<slcomment>//[^\n]*) |
    (?P<string>"(?:\\.|[^"\\])*") |
    (?P<punct>[()\[\]{},:=]) |
    (?P<dot>\.) |
    (?P<ident>[A-Za-z_][A-Za-z0-9_]*) |
    (?P<ws>\s+) |
    (?P<other>.)
    """,
    re.VERBOSE,
)


def _tokenize_swift(text: str) -> list[tuple[str, str]]:
    tokens: list[tuple[str, str]] = []
    for m in _TOKEN_RE.finditer(text):
        kind = m.lastgroup
        if kind in ("mlcomment", "slcomment", "ws"):
            continue
        tokens.append((kind, m.group(0)))
    return tokens


def _unquote(s: str) -> str:
    return bytes(s[1:-1], "utf-8").decode("unicode_escape")


def _find_matching(tokens: list[tuple[str, str]], start: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    i = start
    n = len(tokens)
    while i < n:
        tok = tokens[i][1]
        if tok == open_ch:
            depth += 1
        elif tok == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return n - 1


def _split_top_level(tokens: list[tuple[str, str]], start: int, end: int) -> list[list[tuple[str, str]]]:
    """Split tokens[start:end] on top-level commas."""
    parts: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    depth = 0
    for tok in tokens[start:end]:
        v = tok[1]
        if v in ("(", "[", "{"):
            depth += 1
        elif v in (")", "]", "}"):
            depth -= 1
        if v == "," and depth == 0:
            if cur:
                parts.append(cur)
                cur = []
        else:
            cur.append(tok)
    if cur:
        parts.append(cur)
    return parts


def _parse_call_args(tokens: list[tuple[str, str]], open_paren: int) -> tuple[dict[str, list[tuple[str, str]]], list[list[tuple[str, str]]], int]:
    close_paren = _find_matching(tokens, open_paren, "(", ")")
    items = _split_top_level(tokens, open_paren + 1, close_paren)
    kwargs: dict[str, list[tuple[str, str]]] = {}
    positional: list[list[tuple[str, str]]] = []
    for item in items:
        if len(item) >= 2 and item[0][0] == "ident" and item[1][1] == ":":
            kwargs[item[0][1]] = item[2:]
        else:
            positional.append(item)
    return kwargs, positional, close_paren


def _extract_string(toks: list[tuple[str, str]]) -> str | None:
    for kind, val in toks:
        if kind == "string":
            return _unquote(val)
    return None


def _extract_string_list(toks: list[tuple[str, str]]) -> list[str]:
    result: list[str] = []
    i = 0
    n = len(toks)
    while i < n:
        if toks[i][1] == "[":
            end = _find_matching(toks, i, "[", "]")
            for item in _split_top_level(toks, i + 1, end):
                s = _extract_string(item)
                if s is not None:
                    result.append(s)
            i = end + 1
        else:
            i += 1
    return result


def _condition_applies_to_ios(toks: list[tuple[str, str]], config: str) -> bool:
    """Evaluate `.when(platforms: [...], configuration: .debug/.release)` for iOS."""
    for i, (kind, val) in enumerate(toks):
        if kind == "ident" and val == "when" and i + 1 < len(toks) and toks[i + 1][1] == "(":
            kwargs, _, _ = _parse_call_args(toks, i + 1)
            if "platforms" in kwargs:
                ptoks = kwargs["platforms"]
                # Extract platform identifiers like .iOS, .macOS, .linux
                plats = {
                    ptoks[j + 1][1]
                    for j in range(len(ptoks) - 1)
                    if ptoks[j][1] == "." and ptoks[j + 1][0] == "ident"
                }
                if plats and "iOS" not in plats:
                    return False
                # If a variable name (e.g. `platforms` in swift-crypto) was passed
                # and no literal platform dot-names appeared, check known variable names.
                if not plats:
                    names = {v for k, v in ptoks if k == "ident"}
                    if names & {"platforms", "nonApplePlatforms", "linuxPlatforms"}:
                        return False
            if "configuration" in kwargs:
                ctoks = kwargs["configuration"]
                cfg_names = {
                    ctoks[j + 1][1]
                    for j in range(len(ctoks) - 1)
                    if ctoks[j][1] == "." and ctoks[j + 1][0] == "ident"
                }
                if cfg_names and config not in cfg_names:
                    return False
    return True


def _parse_dependencies(toks: list[tuple[str, str]], config: str, dep_vars: dict[str, str] | None = None) -> list[str]:
    deps: list[str] = []
    i = 0
    n = len(toks)
    # Find array literal `[...]`
    while i < n:
        if toks[i][1] == "[":
            end = _find_matching(toks, i, "[", "]")
            for item in _split_top_level(toks, i + 1, end):
                if not item:
                    continue
                if not _condition_applies_to_ios(item, config):
                    continue
                # Simple string literal `"TargetName"`
                if len(item) == 1 and item[0][0] == "string":
                    deps.append(_unquote(item[0][1]))
                    continue
                # Variable reference e.g. `swiftAtomics` -> resolved from top-level `let`
                if len(item) == 1 and item[0][0] == "ident" and dep_vars and item[0][1] in dep_vars:
                    deps.append(dep_vars[item[0][1]])
                    continue
                # `.target(name: "...")`, `.product(name: "...", package: "...")`, `.byName(name: "...")`
                if len(item) >= 3 and item[0][1] == "." and item[1][0] == "ident" and item[2][1] == "(":
                    call_name = item[1][1]
                    if call_name in ("target", "product", "byName"):
                        kwargs, pos, _ = _parse_call_args(item, 2)
                        name_toks = kwargs.get("name") or (pos[0] if pos else [])
                        dep_name = _extract_string(name_toks)
                        if dep_name:
                            deps.append(dep_name)
            i = end + 1
        else:
            i += 1
    return deps


def _parse_settings(toks: list[tuple[str, str]], config: str) -> list[tuple[str, list[str]]]:
    """Parse cSettings/cxxSettings/swiftSettings/linkerSettings into [(kind, args)]."""
    out: list[tuple[str, list[str]]] = []
    i = 0
    n = len(toks)
    while i < n:
        if toks[i][1] == "[":
            end = _find_matching(toks, i, "[", "]")
            for item in _split_top_level(toks, i + 1, end):
                if not item or not _condition_applies_to_ios(item, config):
                    continue
                if len(item) >= 3 and item[0][1] == "." and item[1][0] == "ident" and item[2][1] == "(":
                    call = item[1][1]
                    kwargs, pos, _ = _parse_call_args(item, 2)
                    if call == "define":
                        key = _extract_string(pos[0]) if pos else None
                        val = _extract_string(kwargs["to"]) if "to" in kwargs else None
                        if key:
                            out.append(("define", [f"{key}={val}" if val is not None else key]))
                    elif call == "headerSearchPath":
                        p = _extract_string(pos[0]) if pos else None
                        if p:
                            out.append(("headerSearchPath", [p]))
                    elif call == "unsafeFlags":
                        flags = _extract_string_list(pos[0]) if pos else []
                        if flags:
                            out.append(("unsafeFlags", flags))
                    elif call in ("enableUpcomingFeature", "enableExperimentalFeature"):
                        feat = _extract_string(pos[0]) if pos else None
                        if feat:
                            out.append((call, [feat]))
                    elif call in ("linkedFramework", "linkedLibrary"):
                        lib = _extract_string(pos[0]) if pos else None
                        if lib:
                            out.append((call, [lib]))
                    elif call == "interoperabilityMode":
                        if any(v == "Cxx" for _, v in item):
                            out.append(("cxxInterop", []))
            i = end + 1
        else:
            i += 1
    return out


def _parse_resources(toks: list[tuple[str, str]]) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    i = 0
    n = len(toks)
    while i < n:
        if toks[i][1] == "[":
            end = _find_matching(toks, i, "[", "]")
            for item in _split_top_level(toks, i + 1, end):
                if len(item) >= 3 and item[0][1] == "." and item[1][0] == "ident" and item[2][1] == "(":
                    rule = item[1][1]
                    if rule in ("copy", "process"):
                        _, pos, _ = _parse_call_args(item, 2)
                        p = _extract_string(pos[0]) if pos else None
                        if p:
                            out.append((rule, p))
            i = end + 1
        else:
            i += 1
    return out


def _resolve_xcframework(xcfw_path: Path) -> tuple[Path | None, Path | None, Path | None, Path | None]:
    """Return (static_lib, headers_dir, modulemap, framework_dir) for iOS device slice."""
    info_plist = xcfw_path / "Info.plist"
    if not info_plist.is_file():
        return None, None, None, None
    with info_plist.open("rb") as f:
        info = plistlib.load(f)
    chosen = None
    for lib in info.get("AvailableLibraries", []):
        if lib.get("SupportedPlatform") == "ios" and not lib.get("SupportedPlatformVariant"):
            chosen = lib
            break
    if not chosen:
        return None, None, None, None
    slice_dir = xcfw_path / chosen["LibraryIdentifier"]
    lib_rel = chosen["LibraryPath"]
    lib_path = slice_dir / lib_rel
    if lib_rel.endswith(".framework"):
        fw_name = Path(lib_rel).stem
        bin_path = lib_path / fw_name
        headers = lib_path / "Headers"
        modmap = lib_path / "Modules" / "module.modulemap"
        return (
            bin_path if bin_path.is_file() else None,
            headers if headers.is_dir() else None,
            modmap if modmap.is_file() else None,
            slice_dir,
        )
    headers_rel = chosen.get("HeadersPath")
    headers = (slice_dir / headers_rel) if headers_rel else None
    modmap = (headers / "module.modulemap") if (headers and (headers / "module.modulemap").is_file()) else None
    return (
        lib_path if lib_path.is_file() else None,
        headers if (headers and headers.is_dir()) else None,
        modmap,
        None,
    )


def _detect_target_kind(target_dir: Path, sources: list[str], exclude: list[str]) -> str:
    """Inspect files inside a target folder to classify it as swift, c, or mixed (fast short-circuit)."""
    if not target_dir.is_dir():
        return "c"
    has_swift = False
    has_c = False
    excluded_norm = {os.path.normpath(str(target_dir / e)) for e in exclude}
    if sources:
        for s in sources:
            p = target_dir / s
            if p.is_dir():
                for root, _, files in os.walk(p):
                    for fn in files:
                        if fn.endswith(".swift"):
                            has_swift = True
                        elif fn.endswith((".c", ".cc", ".cpp", ".cxx", ".m", ".mm", ".S", ".s")):
                            has_c = True
                        if has_swift and has_c:
                            return "mixed"
            elif p.is_file():
                if p.suffix == ".swift":
                    has_swift = True
                elif p.suffix in (".c", ".cc", ".cpp", ".cxx", ".m", ".mm", ".S", ".s"):
                    has_c = True
    else:
        checked = 0
        for root, dirs, files in os.walk(target_dir):
            rp = os.path.normpath(root)
            if excluded_norm and rp in excluded_norm:
                dirs[:] = []
                continue
            if excluded_norm:
                dirs[:] = [d for d in dirs if not d.startswith(".") and os.path.join(rp, d) not in excluded_norm]
            else:
                dirs[:] = [d for d in dirs if not d.startswith(".")]
            for fn in files:
                if fn.endswith(".swift"):
                    if not excluded_norm or os.path.join(rp, fn) not in excluded_norm:
                        has_swift = True
                elif fn.endswith((".c", ".cc", ".cpp", ".cxx", ".m", ".mm", ".S", ".s")):
                    if not excluded_norm or os.path.join(rp, fn) not in excluded_norm:
                        has_c = True
                checked += 1
                if has_swift and has_c:
                    return "mixed"
                if checked > 400 and (has_swift or has_c):
                    return "swift" if has_swift else "c"
    if has_swift and has_c:
        return "mixed"
    if has_swift:
        return "swift"
    return "c"


def _parse_binary_target(pkg_dir: Path, pkg_name: str, kw: dict[str, list[tuple[str, str]]]) -> TargetSpec | None:
    tname = _extract_string(kw.get("name", []))
    if not tname:
        return None
    bpath = _extract_string(kw.get("path", []))
    xcfw: Path | None = None
    if bpath and (pkg_dir / bpath).is_dir():
        xcfw = pkg_dir / bpath
    if xcfw is None:
        # Check common locations first to avoid walking `.git/`
        for cand in (
            pkg_dir / "BinaryTarget" / f"{tname}.xcframework",
            pkg_dir / f"{tname}.xcframework",
        ):
            if cand.is_dir():
                xcfw = cand
                break
        if xcfw is None and (pkg_dir / "BinaryTarget").is_dir():
            cands = list((pkg_dir / "BinaryTarget").glob("*.xcframework"))
            if cands:
                xcfw = cands[0]
        if xcfw is None:
            for r, dirs, _ in os.walk(pkg_dir):
                dirs[:] = [d for d in dirs if not d.startswith(".")]
                if f"{tname}.xcframework" in dirs:
                    xcfw = Path(r) / f"{tname}.xcframework"
                    break
        if xcfw is None:
            xcfw = pkg_dir / "BinaryTarget" / f"{tname}.xcframework"
    lib, hdrs, mmap, fw_dir = _resolve_xcframework(xcfw)
    return TargetSpec(
        name=tname,
        package=pkg_name,
        path=xcfw,
        kind="binary",
        xcframework_lib=lib,
        xcframework_headers=hdrs,
        xcframework_modulemap=mmap,
        xcframework_framework_dir=fw_dir,
    )


# Upcoming/experimental features recognized by Swift 5.10 (ignore Swift 6.0+ features)
_SWIFT510_UPCOMING_FEATURES = {
    "ConciseMagicFile",
    "ForwardTrailingClosures",
    "BareSlashRegexLiterals",
    "DeprecateApplicationMain",
    "ImportObjcForwardDeclarations",
    "DisableOutwardActorInference",
    "IsolatedDefaultValues",
    "GlobalConcurrency",
}


def parse_package_manifest(pkg_dir: Path, config: str) -> tuple[str, dict[str, list[str]], list[TargetSpec]]:
    """Parse one Package.swift -> (package_name, product_to_targets, targets)."""
    manifest = pkg_dir / "Package.swift"
    text = manifest.read_text(encoding="utf-8")
    tokens = _tokenize_swift(text)

    pkg_name = pkg_dir.name
    products: dict[str, list[str]] = {}
    targets: list[TargetSpec] = []
    seen_target_names: set[str] = set()

    # Pre-scan top-level `.binaryTarget(...)` declarations (e.g. `let libarchiveTarget = ... ? .binaryTarget(...) : ...`)
    n = len(tokens)
    pkg_call_idx = -1
    for i in range(n - 1):
        if tokens[i] == ("ident", "Package") and tokens[i + 1][1] == "(":
            pkg_call_idx = i + 1
            break
    if pkg_call_idx < 0:
        return pkg_name, products, targets

    # Collect top-level `let <var> [: Target.Dependency] = .product(name: "...")` bindings
    dep_vars: dict[str, str] = {}
    for m in re.finditer(
        r'\blet\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=]+)?=\s*\.(?:product|target|byName)\s*\(\s*name\s*:\s*"([^"]+)"',
        text,
    ):
        dep_vars[m.group(1)] = m.group(2)

    for i in range(pkg_call_idx - 2):
        if tokens[i][1] == "." and tokens[i + 1][1] == "binaryTarget" and tokens[i + 2][1] == "(":
            kw, _, _ = _parse_call_args(tokens, i + 2)
            bt = _parse_binary_target(pkg_dir, pkg_name, kw)
            if bt and bt.name not in seen_target_names:
                seen_target_names.add(bt.name)
                targets.append(bt)

    pkg_kwargs, _, _ = _parse_call_args(tokens, pkg_call_idx)
    if "name" in pkg_kwargs:
        parsed_name = _extract_string(pkg_kwargs["name"])
        if parsed_name:
            pkg_name = parsed_name

    # Parse products
    if "products" in pkg_kwargs:
        ptoks = pkg_kwargs["products"]
        for i in range(len(ptoks) - 2):
            if ptoks[i][1] == "." and ptoks[i + 1][1] == "library" and ptoks[i + 2][1] == "(":
                kw, _, _ = _parse_call_args(ptoks, i + 2)
                pname = _extract_string(kw.get("name", []))
                ptargets = _extract_string_list(kw.get("targets", []))
                if pname and ptargets:
                    products[pname] = ptargets

    # Parse targets inside `targets: [...]` (or fallback to scanning top-level `.target(...)` if targets is a variable like swift-collections)
    if "targets" in pkg_kwargs:
        ttoks = pkg_kwargs["targets"]
        has_array = any(tok[1] == "[" for tok in ttoks)
        if not has_array:
            # Handle helper-built manifests such as swift-collections (`targets: _targets`)
            for i in range(pkg_call_idx - 2):
                if tokens[i][1] == "." and tokens[i + 1][1] == "target" and tokens[i + 2][1] == "(":
                    kw, _, _ = _parse_call_args(tokens, i + 2)
                    tname = _extract_string(kw.get("name", []))
                    if not tname or tname in seen_target_names:
                        continue
                    kind_toks = kw.get("kind", [])
                    if any(v == "test" for _, v in kind_toks):
                        continue
                    directory = _extract_string(kw.get("directory", []))
                    rel_path = _extract_string(kw.get("path", []))
                    if rel_path:
                        src_dir = pkg_dir / rel_path
                    elif directory:
                        src_dir = pkg_dir / "Sources" / directory
                    else:
                        src_dir = pkg_dir / "Sources" / tname
                    if not src_dir.is_dir():
                        continue
                    seen_target_names.add(tname)
                    deps = _parse_dependencies(kw.get("dependencies", []), config, dep_vars)
                    exclude = _extract_string_list(kw.get("exclude", []))
                    kind = _detect_target_kind(src_dir, [], exclude)
                    targets.append(
                        TargetSpec(
                            name=tname,
                            package=pkg_name,
                            path=src_dir,
                            kind=kind,
                            deps=deps,
                            exclude=exclude,
                        )
                    )
                    if any(v == "exported" for _, v in kind_toks):
                        products[tname] = [tname]
        # Scan top-level array(s) for `.target(...)`, `.executableTarget(...)`, `.binaryTarget(...)`
        i = 0
        while has_array and i < len(ttoks):
            if ttoks[i][1] == "[":
                end = _find_matching(ttoks, i, "[", "]")
                for item in _split_top_level(ttoks, i + 1, end):
                    if len(item) < 3 or item[0][1] != "." or item[1][0] != "ident" or item[2][1] != "(":
                        continue
                    tcall = item[1][1]
                    if tcall not in ("target", "executableTarget", "binaryTarget", "systemLibrary"):
                        continue
                    kw, _, _ = _parse_call_args(item, 2)
                    tname = _extract_string(kw.get("name", []))
                    if not tname:
                        continue
                    if tcall == "systemLibrary":
                        rel_path = _extract_string(kw.get("path", []))
                        src_dir = (pkg_dir / rel_path) if rel_path else (pkg_dir / "Sources" / tname)
                        targets.append(
                            TargetSpec(
                                name=tname,
                                package=pkg_name,
                                path=src_dir,
                                kind="c",
                                public_headers_path=".",
                            )
                        )
                        continue
                    if tcall == "binaryTarget":
                        bt = _parse_binary_target(pkg_dir, pkg_name, kw)
                        if bt and bt.name not in seen_target_names:
                            seen_target_names.add(bt.name)
                            targets.append(bt)
                        continue

                    rel_path = _extract_string(kw.get("path", []))
                    if rel_path:
                        src_dir = pkg_dir / rel_path
                    else:
                        # SwiftPM default: Sources/<name> or Source/<name>
                        src_dir = pkg_dir / "Sources" / tname
                        if not src_dir.is_dir() and (pkg_dir / "Source" / tname).is_dir():
                            src_dir = pkg_dir / "Source" / tname
                        elif not src_dir.is_dir() and (pkg_dir / "Sources").is_dir():
                            src_dir = pkg_dir / "Sources"

                    deps = _parse_dependencies(kw.get("dependencies", []), config, dep_vars)
                    exclude = _extract_string_list(kw.get("exclude", []))
                    sources = _extract_string_list(kw.get("sources", []))
                    pub_hdrs = _extract_string(kw.get("publicHeadersPath", []))
                    resources = _parse_resources(kw.get("resources", []))

                    c_settings = _parse_settings(kw.get("cSettings", []), config)
                    cxx_settings = _parse_settings(kw.get("cxxSettings", []), config)
                    swift_settings = _parse_settings(kw.get("swiftSettings", []), config)
                    linker_settings = _parse_settings(kw.get("linkerSettings", []), config)

                    kind = _detect_target_kind(src_dir, sources, exclude)
                    if tcall == "executableTarget":
                        kind = "executable"

                    spec = TargetSpec(
                        name=tname,
                        package=pkg_name,
                        path=src_dir,
                        kind=kind,
                        deps=deps,
                        sources=sources,
                        exclude=exclude,
                        public_headers_path=pub_hdrs,
                        resources=resources,
                    )
                    for sk, sargs in c_settings:
                        if sk == "define":
                            spec.c_defines.extend(sargs)
                        elif sk == "headerSearchPath":
                            spec.header_search_paths.extend(sargs)
                        elif sk == "unsafeFlags":
                            spec.c_flags.extend(sargs)
                    for sk, sargs in cxx_settings:
                        if sk == "define":
                            spec.cxx_defines.extend(sargs)
                        elif sk == "headerSearchPath":
                            spec.header_search_paths.extend(sargs)
                        elif sk == "unsafeFlags":
                            spec.cxx_flags.extend(sargs)
                    for sk, sargs in swift_settings:
                        if sk == "define":
                            spec.swift_defines.extend(sargs)
                        elif sk == "enableUpcomingFeature":
                            for f in sargs:
                                if f in _SWIFT510_UPCOMING_FEATURES:
                                    spec.swift_flags.extend(["-enable-upcoming-feature", f])
                        elif sk == "enableExperimentalFeature":
                            # Skip Swift 6 experimental features not supported in 5.10
                            pass
                        elif sk == "unsafeFlags":
                            spec.swift_flags.extend(sargs)
                        elif sk == "cxxInterop":
                            spec.swift_flags.extend(["-cxx-interoperability-mode=default"])
                    for sk, sargs in linker_settings:
                        if sk == "linkedFramework":
                            spec.frameworks.extend(sargs)
                        elif sk == "linkedLibrary":
                            spec.libraries.extend(sargs)

                    targets.append(spec)
                i = end + 1
            else:
                i += 1

    return pkg_name, products, targets


# --- Xcode project.pbxproj parser for the 7 native products -----------------


def parse_xcodeproj_targets(pbxproj_path: Path) -> list[TargetSpec]:
    """Parse native targets, synchronized folders, exceptions, bridging headers, and deps from project.pbxproj."""
    text = pbxproj_path.read_text(encoding="utf-8")

    # 1. Parse PBXFileSystemSynchronizedRootGroup: id -> path
    sync_groups: dict[str, str] = {}
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*PBXFileSystemSynchronizedRootGroup;([^}]+)\};",
        text,
    ):
        gid, body = m.group(1), m.group(2)
        pm = re.search(r"path\s*=\s*\"?([^;\"]+)\"?;", body)
        if pm:
            sync_groups[gid] = pm.group(1).strip()

    # 2. Parse PBXFileSystemSynchronizedBuildFileExceptionSet: target_id -> excluded paths
    target_exceptions: dict[str, list[str]] = {}
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*PBXFileSystemSynchronizedBuildFileExceptionSet;([\s\S]*?)\n\t\t\};",
        text,
    ):
        body = m.group(2)
        tm = re.search(r"target\s*=\s*([0-9A-F]{24})", body)
        mm = re.search(r"membershipExceptions\s*=\s*\(([\s\S]*?)\);", body)
        if tm and mm:
            ex = [
                line.strip().rstrip(",").strip('"')
                for line in mm.group(1).splitlines()
                if line.strip()
            ]
            target_exceptions.setdefault(tm.group(1), []).extend(ex)

    # 3. Parse XCSwiftPackageProductDependency: id -> productName
    pkg_prod_deps: dict[str, str] = {}
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*XCSwiftPackageProductDependency;([^}]+)\};",
        text,
    ):
        pid, body = m.group(1), m.group(2)
        nm = re.search(r"productName\s*=\s*\"?([^;\"]+)\"?;", body)
        if nm:
            pkg_prod_deps[pid] = nm.group(1).strip()

    # 4. Parse XCConfigurationList -> Release XCBuildConfiguration settings per target
    cfg_lists: dict[str, list[str]] = {}
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*XCConfigurationList;[\s\S]*?buildConfigurations\s*=\s*\(([\s\S]*?)\);",
        text,
    ):
        cid = m.group(1)
        cfgs = re.findall(r"([0-9A-F]{24})", m.group(2))
        cfg_lists[cid] = cfgs

    build_cfgs: dict[str, str] = {}
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*XCBuildConfiguration;([\s\S]*?)\n\t\t\};",
        text,
    ):
        build_cfgs[m.group(1)] = m.group(2)

    entitlements_map = {
        "Luros": ROOT / "Packaging" / "Luros.entitlements",
        "lurosd": ROOT / "Packaging" / "Lurosd.entitlements",
        "luros-environment": ROOT / "Packaging" / "Workers" / "luros-environment.entitlements",
        "luros-build": ROOT / "Packaging" / "Workers" / "luros-build.entitlements",
        "luros-agent": ROOT / "Packaging" / "Workers" / "luros-agent.entitlements",
        "luros-diagnostics": ROOT / "Packaging" / "Workers" / "luros-diagnostics.entitlements",
        "luros-log-reader": ROOT / "Packaging" / "Workers" / "luros-log-reader.entitlements",
    }

    native_targets: list[TargetSpec] = []
    for m in re.finditer(
        r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa\s*=\s*PBXNativeTarget;([\s\S]*?)\n\t\t\};",
        text,
    ):
        tid, body = m.group(1), m.group(2)
        nm = re.search(r"\bname\s*=\s*\"?([^;\"]+)\"?;", body)
        pm = re.search(r"\bproductName\s*=\s*\"?([^;\"]+)\"?;", body)
        if not nm:
            continue
        tname = nm.group(1).strip()
        if tname == "LurosWidgets":
            continue
        prod_name = pm.group(1).strip() if pm else tname

        # Synchronized source folders
        g_match = re.search(r"fileSystemSynchronizedGroups\s*=\s*\(([\s\S]*?)\);", body)
        folders: list[Path] = []
        if g_match:
            for gid in re.findall(r"([0-9A-F]{24})", g_match.group(1)):
                if gid in sync_groups:
                    folders.append(ROOT / sync_groups[gid])

        # Package product deps
        d_match = re.search(r"packageProductDependencies\s*=\s*\(([\s\S]*?)\);", body)
        deps: list[str] = []
        if d_match:
            for pid in re.findall(r"([0-9A-F]{24})", d_match.group(1)):
                if pid in pkg_prod_deps:
                    deps.append(pkg_prod_deps[pid])

        # Bridging header & weak frameworks from buildConfigurationList
        bridging: Path | None = None
        weak_fws: list[str] = []
        cl_match = re.search(r"buildConfigurationList\s*=\s*([0-9A-F]{24})", body)
        if cl_match and cl_match.group(1) in cfg_lists:
            for cfg_id in cfg_lists[cl_match.group(1)]:
                cbody = build_cfgs.get(cfg_id, "")
                bm = re.search(r"SWIFT_OBJC_BRIDGING_HEADER\s*=\s*\"?([^;\"]+)\"?;", cbody)
                if bm:
                    bridging = ROOT / bm.group(1).strip()
                lm = re.search(r"\"OTHER_LDFLAGS\[sdk=iphone\*\]\"\s*=\s*\(([\s\S]*?)\);", cbody)
                if lm:
                    litems = [
                        x.strip().rstrip(",").strip('"')
                        for x in lm.group(1).splitlines()
                        if x.strip()
                    ]
                    for idx, tok in enumerate(litems):
                        if tok == "-weak_framework" and idx + 1 < len(litems):
                            if litems[idx + 1] not in weak_fws:
                                weak_fws.append(litems[idx + 1])

        primary_dir = folders[0] if folders else ROOT
        extra_dirs = folders[1:] if len(folders) > 1 else []
        excludes = target_exceptions.get(tid, [])

        spec = TargetSpec(
            name=prod_name,
            package="LurosApp",
            path=primary_dir,
            extra_source_dirs=extra_dirs,
            kind="executable",
            deps=deps,
            exclude=excludes,
            bridging_header=bridging,
            weak_frameworks=weak_fws,
            product_name=prod_name,
            entitlements=entitlements_map.get(prod_name),
        )
        # Shared/XPCShim + XPC overlay for Luros and lurosd
        if prod_name in ("Luros", "lurosd"):
            spec.deps.append("XPC")
            spec.swift_flags.extend(["-I", "Shared/XPCShim"])
            # Shared/AndroidRuntimeShim/wx_jit.c is a standalone DYLD_INSERT_LIBRARIES dylib,
            # never compiled statically into Luros or lurosd.
            if "AndroidRuntimeShim" not in spec.exclude:
                spec.exclude.append("AndroidRuntimeShim")
        if prod_name == "Luros":
            spec.frameworks.extend([
                "UIKit", "Foundation", "SwiftUI", "WidgetKit", "CoreGraphics",
                "CoreText", "QuartzCore", "WebKit", "JavaScriptCore", "PhotosUI",
                "UniformTypeIdentifiers", "AuthenticationServices", "UserNotifications",
                "Security", "SafariServices", "LocalAuthentication", "AVFoundation",
                "CoreFoundation", "Metal", "MetalKit", "IOSurface", "CoreImage",
                "ImageIO", "MobileCoreServices", "SystemConfiguration", "Network",
                "CoreMotion",
            ])
            spec.weak_frameworks.extend(["TipKit", "WidgetKit", "ActivityKit", "AppIntents"])
        elif prod_name == "lurosd":
            spec.frameworks.extend(["Foundation", "Security", "UserNotifications"])
        native_targets.append(spec)

    return native_targets


# --- Build graph assembly + minimal manifest overrides -----------------------


@dataclass
class BuildGraph:
    targets: dict[str, TargetSpec]
    products: dict[str, list[str]]  # SwiftPM product name -> [target names]
    executables: dict[str, TargetSpec]

    def resolve_dep(self, name: str) -> list[str]:
        if name in self.targets:
            return [name]
        if name in self.products:
            return [t for t in self.products[name] if t in self.targets]
        raise KeyError(f"Unknown target or product dependency: {name!r}")

    def topo_order(self, roots: list[str]) -> list[TargetSpec]:
        ordered: list[TargetSpec] = []
        seen: set[str] = set()
        visiting: list[str] = []

        def visit(name: str) -> None:
            if name in seen:
                return
            if name in visiting:
                cycle = visiting[visiting.index(name):] + [name]
                raise SystemExit("Dependency cycle: " + " -> ".join(cycle))
            spec = self.targets[name]
            visiting.append(name)
            for dep in spec.deps:
                for resolved in self.resolve_dep(dep):
                    visit(resolved)
            visiting.pop()
            seen.add(name)
            ordered.append(spec)

        for r in roots:
            for resolved in self.resolve_dep(r):
                visit(resolved)
        return ordered


def _apply_minimal_overrides(graph: BuildGraph, config: str) -> None:
    """Handle the small number of Package.swift manifests whose Swift control flow isn't static literals."""
    t = graph.targets

    # 1. swift-crypto: on iOS, Crypto uses Apple's CryptoKit directly (no BoringSSL),
    #    just needs CRYPTO_IN_SWIFTPM + CryptoKit framework.
    if "Crypto" in t:
        t["Crypto"].deps = [d for d in t["Crypto"].deps if d not in (
            "CCryptoBoringSSL", "CCryptoBoringSSLShims", "CryptoBoringWrapper", "CXKCP", "CXKCPShims"
        )]
        if "CRYPTO_IN_SWIFTPM" not in t["Crypto"].swift_defines:
            t["Crypto"].swift_defines.append("CRYPTO_IN_SWIFTPM")
        if "CryptoKit" not in t["Crypto"].frameworks:
            t["Crypto"].frameworks.append("CryptoKit")

    # 2. On Apple platforms, KWWKAI skips Linux-only ZLibC (already handled by `.when(platforms: [.linux])`)
    if "KWWKAI" in t:
        t["KWWKAI"].deps = [d for d in t["KWWKAI"].deps if d != "ZLibC"]

    # 3. swift-collections: InternalCollectionsUtilities is in Sources/InternalCollectionsUtilities
    #    and DequeModule/OrderedCollections use `COLLECTIONS_SINGLE_MODULE` or `InternalCollectionsUtilities`.
    for coll in ("DequeModule", "OrderedCollections", "BitCollections", "HashTreeCollections", "HeapModule", "RopeModule"):
        if coll in t and "InternalCollectionsUtilities" in t:
            if "InternalCollectionsUtilities" not in t[coll].deps:
                t[coll].deps.append("InternalCollectionsUtilities")

    # 4. swift-atomics enables BuiltinModule via `_swiftSettings`
    if "Atomics" in t:
        t["Atomics"].swift_flags.extend(["-enable-experimental-feature", "BuiltinModule"])
    # 5. LurosGitOptions needs `-I.` or libgit2 headers
    if "LurosGitOptions" in t and "libgit2" in t:
        if "libgit2" not in t["LurosGitOptions"].deps:
            t["LurosGitOptions"].deps.append("libgit2")

    # 6. Runestone grammars are generated via `grammars.map { .target(...) }` in Packages/Runestone/Package.swift.
    runestone_sources = ROOT / "Packages" / "Runestone" / "Sources"
    if runestone_sources.is_dir() and "RunestoneLanguageSupport" in t:
        for entry in sorted(runestone_sources.iterdir()):
            if entry.is_dir() and entry.name.startswith("TreeSitter") and entry.name != "TreeSitter":
                gname = entry.name
                if gname not in t:
                    ex = ["LICENSE"]
                    if gname == "TreeSitterYAML":
                        ex.append("src/schema.generated.cc")
                    t[gname] = TargetSpec(
                        name=gname,
                        package="Runestone",
                        path=entry,
                        kind="c",
                        deps=["TreeSitter"],
                        exclude=ex,
                        public_headers_path="include",
                        header_search_paths=["src"],
                        libraries=["c++"] if any(entry.rglob("*.cc")) or any(entry.rglob("*.cpp")) else [],
                    )
                if gname not in t["RunestoneLanguageSupport"].deps:
                    t["RunestoneLanguageSupport"].deps.append(gname)

    # 7. libarchive & libgit2 binary frameworks link system libs (z, bz2, iconv, c++)
    if "libarchive" in t:
        for lib in ("z", "bz2", "iconv"):
            if lib not in t["libarchive"].libraries:
                t["libarchive"].libraries.append(lib)
    if "libgit2" in t:
        for lib in ("z", "iconv"):
            if lib not in t["libgit2"].libraries:
                t["libgit2"].libraries.append(lib)
        for fw in ("Security", "CoreFoundation"):
            if fw not in t["libgit2"].frameworks:
                t["libgit2"].frameworks.append(fw)
    if "GhosttyKit" in t:
        for lib in ("c++", "z"):
            if lib not in t["GhosttyKit"].libraries:
                t["GhosttyKit"].libraries.append(lib)
        for fw in ("Metal", "QuartzCore", "CoreText", "CoreGraphics", "UIKit", "Foundation", "IOSurface", "UniformTypeIdentifiers"):
            if fw not in t["GhosttyKit"].frameworks:
                t["GhosttyKit"].frameworks.append(fw)

    # 8. LurosDiagnostics / IcliKit frameworks
    if "IcliPrivate" in t:
        for fw in ("Foundation", "CoreFoundation", "UIKit"):
            if fw not in t["IcliPrivate"].frameworks:
                t["IcliPrivate"].frameworks.append(fw)
    if "IcliProbe" in t:
        for fw in ("Foundation", "JavaScriptCore"):
            if fw not in t["IcliProbe"].frameworks:
                t["IcliProbe"].frameworks.append(fw)

    # 9. CNIOBoringSSL (inside swift-nio-ssl): needs C++17 for .cc files and -Wno-unused-command-line-argument
    if "CNIOBoringSSL" in t:
        t["CNIOBoringSSL"].c_flags.extend(["-Wno-everything"])
        t["CNIOBoringSSL"].cxx_flags.extend(["-Wno-everything"])
        if "c++" not in t["CNIOBoringSSL"].libraries:
            t["CNIOBoringSSL"].libraries.append("c++")

    # 10. swift-cmark: cmark-gfm / cmark-gfm-extensions header search paths
    if "cmark-gfm" in t:
        t["cmark-gfm"].c_flags.append("-Wno-everything")
    if "cmark-gfm-extensions" in t:
        t["cmark-gfm-extensions"].c_flags.append("-Wno-everything")

    # 11. IrisinKit: C targets need libarchive / sqlite3 / etc.
    if "CIrisinDB" in t:
        if "sqlite3" not in t["CIrisinDB"].libraries:
            t["CIrisinDB"].libraries.append("sqlite3")

    # 12. KWWKAI: on iOS uses SDK zlib (not vendored ZLibC), links CoreGraphics/ImageIO/UniformTypeIdentifiers
    if "KWWKAI" in t:
        for fw in ("Foundation", "CoreGraphics", "ImageIO", "UniformTypeIdentifiers"):
            if fw not in t["KWWKAI"].frameworks:
                t["KWWKAI"].frameworks.append(fw)
    if "LurosAgent" in t:
        for fw in ("Foundation", "Security"):
            if fw not in t["LurosAgent"].frameworks:
                t["LurosAgent"].frameworks.append(fw)
    if "MarkdownView" in t:
        t["MarkdownView"].swift_flags.extend(["-enable-upcoming-feature", "IsolatedDefaultValues"])


def build_graph(config: str = "release", overlay: dict[str, Path] | None = None) -> BuildGraph:
    targets: dict[str, TargetSpec] = {}
    products: dict[str, list[str]] = {}

    pkg_access_cache_path = BUILD_ROOT / "pkg-access-cache.json"
    pkg_access_cache: dict[str, dict] = {}
    if pkg_access_cache_path.is_file():
        try:
            pkg_access_cache = json.loads(pkg_access_cache_path.read_text(encoding="utf-8"))
        except Exception:
            pkg_access_cache = {}
    pkg_access_dirty = False

    # 1. Scan all local Packages/* and vendored Vendor/packages/*
    for parent in (ROOT / "Packages", ROOT / "Vendor" / "packages"):
        if not parent.is_dir():
            continue
        for entry in sorted(parent.iterdir()):
            manifest_path = entry / "Package.swift"
            if not entry.is_dir() or not manifest_path.is_file():
                continue
            pkg_name, pkg_products, pkg_targets = parse_package_manifest(entry, config)
            # Detect whether any Swift source in this package uses SE-0386 `package` access (cached)
            cache_key = os.path.relpath(str(entry), str(ROOT))
            mst = manifest_path.stat()
            cached = pkg_access_cache.get(cache_key)
            if (
                isinstance(cached, dict)
                and cached.get("mtime_ns") == mst.st_mtime_ns
                and cached.get("size") == mst.st_size
            ):
                uses_pkg_access = bool(cached.get("uses_pkg_access", False))
            else:
                uses_pkg_access = False
                sources_root = entry / "Sources"
                if sources_root.is_dir():
                    for sf in sources_root.rglob("*.swift"):
                        try:
                            txt = sf.read_text(encoding="utf-8", errors="ignore")
                        except OSError:
                            continue
                        if re.search(r"(?m)^[ \t]*package\s+(?:final\s+)?(?:struct|class|enum|actor|protocol|func|var|let|typealias|extension|init)\b", txt):
                            uses_pkg_access = True
                            break
                pkg_access_cache[cache_key] = {
                    "mtime_ns": mst.st_mtime_ns,
                    "size": mst.st_size,
                    "uses_pkg_access": uses_pkg_access,
                }
                pkg_access_dirty = True
            pkg_ident = re.sub(r"[^A-Za-z0-9_]", "_", pkg_name)
            for pname, ptargets in pkg_products.items():
                products[pname] = ptargets
            for spec in pkg_targets:
                spec.is_vendored = (parent.name == "packages")
                if uses_pkg_access:
                    spec.package_name_flag = pkg_ident
                # Prefer local Packages/ over Vendor/packages/ on name collision
                if spec.name not in targets or parent.name == "Packages":
                    targets[spec.name] = spec

    if pkg_access_dirty:
        pkg_access_cache_path.parent.mkdir(parents=True, exist_ok=True)
        pkg_access_cache_path.write_text(json.dumps(pkg_access_cache, indent=2, sort_keys=True), encoding="utf-8")

    # 2. Register synthetic XPC overlay module
    if overlay is not None:
        targets["XPC"] = TargetSpec(
            name="XPC",
            package="SDKOverlay",
            path=overlay["xpc_swift"].parent,
            kind="swift",
            sources=["XPC.swift"],
            swift_flags=[
                "-Xcc", f"-fmodule-map-file={os.path.relpath(overlay['modulemap'], ROOT)}",
                "-Xcc", f"-I{os.path.relpath(overlay['include'], ROOT)}",
            ],
        )

    # 3. Parse Luros.xcodeproj for the 7 native executables
    executables: dict[str, TargetSpec] = {}
    for spec in parse_xcodeproj_targets(ROOT / "Luros.xcodeproj" / "project.pbxproj"):
        targets[spec.name] = spec
        executables[spec.name] = spec

    graph = BuildGraph(targets=targets, products=products, executables=executables)
    _apply_minimal_overrides(graph, config)
    return graph
