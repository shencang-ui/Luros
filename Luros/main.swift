import Darwin
import Foundation
import LurosCore
import LurosProtocol
import UIKit

// 1.0.x kept control sockets and locks in `/tmp/com.fluoxetine.luros.<uid>`,
// outside the roothide bootstrap where jailbreak checks scan `/tmp` and
// `/var/tmp`. The control directory now lives inside mobile's home
// (`LurosControlDirectory`). Clean up any legacy outside-bootstrap directory
// best effort at startup; `lurosd` does the same.
LurosControlDirectory.removeLegacyDirectories(uid: geteuid())

// On roothide, keep temporary files inside `<jbroot>/var/mobile/tmp` whenever
// TMPDIR is unset or points to world-visible `/tmp` or `/var/tmp`.
if BootstrapRootPath.containing(Bundle.main.bundlePath) != nil {
    let currentTmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
    let trimmedTmp = currentTmp.hasSuffix("/") && currentTmp.count > 1
        ? String(currentTmp.dropLast())
        : currentTmp
    if trimmedTmp.isEmpty
        || trimmedTmp == "/tmp" || trimmedTmp == "/private/tmp"
        || trimmedTmp == "/var/tmp" || trimmedTmp == "/private/var/tmp"
    {
        let home = RoothideRoot.mobileHome(for: Bundle.main.bundlePath)
        if let safeTmp = LurosControlDirectory.ensureTemporaryDirectory(
            home: home,
            uid: geteuid(),
            gid: getegid()
        ) {
            setenv("TMPDIR", LurosControlDirectory.temporaryDirectoryEnvironmentValue(safeTmp), 1)
        }
    }
}

if CommandLine.arguments.contains("--plugin-host") {
    PluginHostServer().runForever()
} else if CommandLine.arguments.contains("--pet-hud-touch") {
    PetHUDHost.run(interactive: true)
} else if CommandLine.arguments.contains("--pet-hud") {
    PetHUDHost.run(interactive: false)
} else {
    // Manual entry rather than `@main` on the app delegate: work that must finish
    // before UIKit reads saved sessions has to run here. Background resumes do
    // not enter `main`, so a live scene is left alone. Not on Mac Catalyst, where
    // the same folder is AppKit's and holds the window frames.
    #if !targetEnvironment(macCatalyst)
        do {
            if let bundleIdentifier = Bundle.main.bundleIdentifier {
                let library = try FileManager.default.url(
                    for: .libraryDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: false,
                )
                try SceneRestorationReset.removeSavedState(
                    in: library,
                    bundleIdentifier: bundleIdentifier,
                )
            }
        } catch {
            NSLog("Could not clear saved scene state: %@", String(describing: error))
        }
    #endif

    UIApplicationMain(
        CommandLine.argc,
        CommandLine.unsafeArgv,
        nil,
        NSStringFromClass(AppDelegate.self),
    )
}
