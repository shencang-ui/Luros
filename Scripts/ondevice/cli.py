"""CLI entry point for the on-device Luros build & packaging engine."""

from __future__ import annotations

import argparse
import shutil
import sys
import time

from .compiler import BuildEngine, CompileError
from .env import BUILD_ROOT, detect_env, ensure_sdk_overlay
from .manifests import build_graph
from .packager import ALL_WORKERS, assemble_deb, deploy_inplace, install_deb
from .vendor import report_status, sync_packages

ALL_PRODUCTS = ("lurosd", *ALL_WORKERS, "Luros")


def cmd_graph(args: argparse.Namespace) -> int:
    env = detect_env(config=args.config, flavor=args.flavor)
    overlay = ensure_sdk_overlay(env)
    graph = build_graph(config=env.config, overlay=overlay)
    roots = args.products or list(ALL_PRODUCTS)
    ordered = graph.topo_order(roots)
    print(f"Target triple : {env.target_triple} ({env.bootstrap}, {env.flavor}/{env.config})")
    print(f"SDK           : {env.sdk}")
    print(f"Toolchain     : {env.toolchain_bin}")
    print(f"Nodes ({len(ordered)}):")
    for idx, t in enumerate(ordered, 1):
        deps = ", ".join(t.deps) if t.deps else "-"
        print(f"  {idx:3d}. [{t.kind:<10}] {t.name:<30} ({t.package})  deps: {deps}")
    return 0


def cmd_vendor(args: argparse.Namespace) -> int:
    if args.sync:
        force = set(args.force) if args.force else None
        sync_packages(force_update=force)
    rows = report_status()
    for ident, status, cur, wanted in rows:
        print(f"  {ident:<26} {status:<12} local={cur or '-':<10} pinned={wanted}")
    return 0


def cmd_build(args: argparse.Namespace) -> int:
    env = detect_env(config=args.config, flavor=args.flavor, jobs=args.jobs)
    if args.clean and env.build_dir.is_dir():
        shutil.rmtree(env.build_dir)
        env.build_dir.mkdir(parents=True, exist_ok=True)
    overlay = ensure_sdk_overlay(env)
    graph = build_graph(config=env.config, overlay=overlay)
    engine = BuildEngine(env, graph, overlay)

    t0 = time.monotonic()
    try:
        if args.targets:
            engine.build_targets(args.targets)
        else:
            products = args.products or list(ALL_PRODUCTS)
            if args.skip_agent:
                products = [p for p in products if p != "luros-agent"]
            for p in products:
                print(f"\n=== Building product: {p} ({env.flavor}/{env.config}) ===", flush=True)
                engine.link_product(p)
    except CompileError as err:
        print(f"\nERROR: {err}", file=sys.stderr)
        return 1

    print(f"\nDone in {time.monotonic() - t0:.1f}s.", flush=True)
    return 0


def cmd_package(args: argparse.Namespace) -> int:
    env = detect_env(config=args.config, flavor=args.flavor, jobs=args.jobs)
    if args.clean and env.build_dir.is_dir():
        shutil.rmtree(env.build_dir)
        env.build_dir.mkdir(parents=True, exist_ok=True)
    overlay = ensure_sdk_overlay(env)
    graph = build_graph(config=env.config, overlay=overlay)
    engine = BuildEngine(env, graph, overlay)

    products = list(ALL_PRODUCTS)
    if args.skip_agent:
        products = [p for p in products if p != "luros-agent"]

    t0 = time.monotonic()
    built = {}
    try:
        for p in products:
            print(f"\n=== Building product: {p} ({env.flavor}/{env.config}) ===", flush=True)
            built[p] = engine.link_product(p)
        wx_shim = engine.build_android_wx_shim()
        if wx_shim:
            built["libwx_jit.dylib"] = wx_shim
    except CompileError as err:
        print(f"\nERROR: {err}", file=sys.stderr)
        return 1

    print(f"\n=== Packaging {env.flavor} .deb ===", flush=True)
    deb = assemble_deb(env, graph, built)
    if args.output_dir:
        import os
        os.makedirs(args.output_dir, exist_ok=True)
        shutil.copy2(deb, os.path.join(args.output_dir, deb.name))
    if args.install:
        print(f"\n=== Installing {deb.name} ===", flush=True)
        install_deb(env, deb)
    print(f"\nFinished in {time.monotonic() - t0:.1f}s: {deb}", flush=True)
    return 0


def cmd_deploy(args: argparse.Namespace) -> int:
    env = detect_env(config=args.config, flavor=args.flavor, jobs=args.jobs)
    if args.clean and env.build_dir.is_dir():
        shutil.rmtree(env.build_dir)
        env.build_dir.mkdir(parents=True, exist_ok=True)
    overlay = ensure_sdk_overlay(env)
    graph = build_graph(config=env.config, overlay=overlay)
    engine = BuildEngine(env, graph, overlay)

    products = list(args.products) if args.products else list(ALL_PRODUCTS)
    if args.skip_agent:
        products = [p for p in products if p != "luros-agent"]

    t0 = time.monotonic()
    built = {}
    try:
        for p in products:
            print(f"\n=== Building product: {p} ({env.flavor}/{env.config}) ===", flush=True)
            built[p] = engine.link_product(p)
        wx_shim = engine.build_android_wx_shim()
        if wx_shim:
            built["libwx_jit.dylib"] = wx_shim
    except CompileError as err:
        print(f"\nERROR: {err}", file=sys.stderr)
        return 1

    if args.deb:
        # User explicitly requested full .deb pack + dpkg -i; ensure all 7 products exist
        missing = [p for p in ALL_PRODUCTS if p not in built]
        for p in missing:
            print(f"\n=== Building product: {p} ({env.flavor}/{env.config}) ===", flush=True)
            built[p] = engine.link_product(p)
        print(f"\n=== Packaging & installing {env.flavor} .deb ===", flush=True)
        deb = assemble_deb(env, graph, built)
        install_deb(env, deb)
        print(f"\nFinished in {time.monotonic() - t0:.1f}s.", flush=True)
        return 0

    print(f"\n=== Fast in-place deploy ({env.flavor}/{env.config}) ===", flush=True)
    ok = deploy_inplace(env, graph, built, sync_resources=not args.no_resources)
    if not ok:
        print("  Target package is not installed yet; falling back to full .deb install...", flush=True)
        for p in ALL_PRODUCTS:
            if p not in built:
                print(f"\n=== Building product: {p} ({env.flavor}/{env.config}) ===", flush=True)
                built[p] = engine.link_product(p)
        deb = assemble_deb(env, graph, built)
        install_deb(env, deb)
    print(f"\nFinished in {time.monotonic() - t0:.1f}s.", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="ondevice", description="Luros on-device build & package engine")
    sub = parser.add_subparsers(dest="command", required=True)

    p_graph = sub.add_parser("graph", help="Print resolved dependency DAG")
    p_graph.add_argument("--products", nargs="+", default=None)
    p_graph.add_argument("--flavor", choices=("dev", "release"), default="dev")
    p_graph.add_argument("--config", choices=("debug", "release"), default="release")
    p_graph.set_defaults(func=cmd_graph)

    p_vendor = sub.add_parser("vendor", help="Inspect or sync Vendor/packages/ against Package.resolved")
    p_vendor.add_argument("--sync", action="store_true", help="Clone/fetch missing packages")
    p_vendor.add_argument("--force", nargs="+", default=None, help="Force-update mismatched packages to pinned rev")
    p_vendor.set_defaults(func=cmd_vendor)

    p_build = sub.add_parser("build", help="Compile targets or link executable products")
    p_build.add_argument("--products", nargs="+", default=None)
    p_build.add_argument("--targets", nargs="+", default=None, help="Compile specific library/module targets only")
    p_build.add_argument("--skip-agent", action="store_true")
    p_build.add_argument("--flavor", choices=("dev", "release"), default="dev")
    p_build.add_argument("--config", choices=("debug", "release"), default="release")
    p_build.add_argument("-j", "--jobs", type=int, default=None)
    p_build.add_argument("--clean", action="store_true")
    p_build.set_defaults(func=cmd_build)

    p_pkg = sub.add_parser("package", help="Build all products and assemble a signed .deb")
    p_pkg.add_argument("--flavor", choices=("dev", "release"), default="dev")
    p_pkg.add_argument("--config", choices=("debug", "release"), default="release")
    p_pkg.add_argument("--skip-agent", action="store_true")
    p_pkg.add_argument("--output-dir", default=None)
    p_pkg.add_argument("--install", action="store_true", help="Install the built .deb with dpkg -i")
    p_pkg.add_argument("-j", "--jobs", type=int, default=None)
    p_pkg.add_argument("--clean", action="store_true")
    p_pkg.set_defaults(func=cmd_package)

    p_dep = sub.add_parser("deploy", help="Incremental build & fast in-place install of changed products")
    p_dep.add_argument("products", nargs="*", help="Optional products to build & deploy (default: all 7, only rebuilding/deploying changed ones)")
    p_dep.add_argument("--flavor", choices=("dev", "release"), default="dev")
    p_dep.add_argument("--config", choices=("debug", "release"), default="release")
    p_dep.add_argument("--skip-agent", action="store_true")
    p_dep.add_argument("--no-resources", action="store_true", help="Skip syncing app resources (binary only)")
    p_dep.add_argument("--deb", action="store_true", help="Force full .deb packaging + dpkg -i")
    p_dep.add_argument("-j", "--jobs", type=int, default=None)
    p_dep.add_argument("--clean", action="store_true")
    p_dep.set_defaults(func=cmd_deploy)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
