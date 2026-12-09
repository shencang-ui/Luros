#!/usr/bin/env python3
"""Run the native reverse-channel subset in a signed iOS test executable.

No Luros app, installation or production data. The socket listener and grant
store are fixtures; production JS native bindings, frame codec, host bridge,
app socket client and main-actor executor are compiled from this checkout.
"""
from pathlib import Path
from runpy import run_path

layer = run_path(str(Path(__file__).with_name("test-plugin-native-layer.py")))
REPO, run, flattened, entitlements = (layer[key] for key in ("REPO", "run", "flattened", "ENTITLEMENTS"))
OUT = ".build/plugin-native-socket"


def source(path):
    return (REPO / path).read_text()


def between(text, start, end):
    begin = text.index(start)
    return text[begin:text.index(end, begin)]


def main():
    (REPO / OUT).mkdir(parents=True, exist_ok=True)
    runtime = "Luros/Plugins/Runtime/"
    native = "Luros/Plugins/Native/"
    protocol = "Packages/LurosKit/Sources/LurosProtocol/"
    js = source(runtime + "PluginJSContext.swift")
    server = source(runtime + "PluginHostServer.swift")
    types = source(protocol + "Operations/Plugins.swift")
    error = source(protocol + "Envelope.swift")
    store = source(runtime + "PluginStore.swift")
    app = source(runtime + "PluginAppExecutorClient.swift").split("/// First-use grant prompt", 1)[0]
    bindings = between(js, "        // Native capability reverse channel", "        // Logging")
    conversion = js[js.index("    static func jsonValueToJSObject("):]
    notify = between(js, "    /// Executor callback", "    func activate()")
    native_js = between(js, "native: (function()", "            ui: {").rstrip().removesuffix(",")
    harness = source("Tests/PluginNativeSocket/main.swift")
    executor = source(native + "PluginNativeExecutor.swift")
    # The device SDK has no link stub for the UIKit Swift overlay UIAction
    # initializer. Omit only that untested branch; notification events are real.
    unavailable = between(executor, '        case "valueChanged":', '        case "kvo":')
    executor = executor.replace(unavailable, "", 1)
    generated = "\n".join(flattened(part) for part in (
        source("Packages/LurosKit/Sources/LurosCore/JSON.swift"),
        source("Packages/LurosKit/Sources/LurosCore/CanonicalPath.swift"),
        source("Packages/LurosKit/Sources/LurosCore/BootstrapRootPath.swift"),
        between(store, "extension JSONValue {", "enum PluginStoreError"),
        "public enum WorkerRole { public static let mobileUID: UInt32 = 501; public static let mobileGID: UInt32 = 501 }",
        source(protocol + "ControlDirectory.swift"),
        between(types, "public enum PluginPaths", "public enum PluginSettingType"),
        between(types, "public struct PluginRPCRequest", "// MARK: - Declarative Native UI Slots"),
        error[error.index("public struct LurosError:"):],
        "public enum AppOperation: String { case fixture }",
        "enum PluginHostServer {\n" + server[server.index("    static func readFrame("):],
        app, source(runtime + "PluginNativeBridge.swift"),
        source(native + "PluginNativeValues.swift"), executor,
        source(native + "PluginNativeSwizzle.swift"), harness,
    ))
    # Insert JS only after Swift 5 parser normalization so literal JS is unchanged.
    generated = generated.replace("// FIXTURE_NATIVE_BINDINGS", flattened(bindings))
    generated = generated.replace("// FIXTURE_NATIVE_HELPERS", flattened(notify + conversion.rsplit("\n}", 1)[0]))
    generated = generated.replace("FIXTURE_NATIVE_JS_OBJECT", native_js.replace("\n", "\n    "))
    (REPO / OUT / "main.swift").write_text(generated)
    run(["clang", "-arch", "arm64", "-fobjc-arc", "-c", native + "PluginNativeExceptionGuard.m", "-o", OUT + "/guard.o"])
    run(["swiftc", "-target", "arm64-apple-ios16.0", "-module-cache-path", OUT + "/cache",
         "-import-objc-header", native + "PluginNativeExceptionGuard.h", OUT + "/main.swift",
         OUT + "/guard.o", "-o", OUT + "/check"])
    run(["ldid", "-S" + entitlements, OUT + "/check"])
    print(run(["./check"], cwd=REPO / OUT), end="")


if __name__ == "__main__":
    main()
