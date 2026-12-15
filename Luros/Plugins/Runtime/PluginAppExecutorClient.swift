import Darwin
import Dispatch
import Foundation
import LurosCore
import LurosProtocol
import UIKit

/// App-side persistent reverse-channel client. Keeps one socket connection to
/// the plugin host registered as the app executor, answers `native.exec` and
/// `native.requestGrant` on the main actor, and pushes executor events up.
/// Reconnects with backoff when the host restarts.
final class PluginAppExecutorClient: @unchecked Sendable {
    static let shared = PluginAppExecutorClient()

    private let lock = NSLock()
    private let writeLock = NSLock()
    private let eventQueue = DispatchQueue(label: "com.fluoxetine.luros.plugin-app-executor.events")
    private let socketPath: String
    private var fd: Int32 = -1
    private var running = false

    @objc dynamic var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    init(socketPath: String = PluginPaths.socketPath(uid: geteuid())) {
        self.socketPath = socketPath
    }

    @objc dynamic func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()
        Thread.detachNewThread { [weak self] in self?.loop() }
    }

    @objc dynamic func stop() {
        lock.lock()
        running = false
        let old = fd
        fd = -1
        lock.unlock()
        if old >= 0 { close(old) }
    }

    func pushEvent(pluginID: String, subID: String, payload: JSONValue) {
        eventQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let target = self.fd
            self.lock.unlock()
            guard target >= 0 else { return }
            let request = PluginRPCRequest(
                method: PluginNativeRPC.event,
                params: .object(["pluginID": .string(pluginID), "id": .string(subID), "payload": payload])
            )
            guard let data = try? JSONEncoder().encode(request) else { return }
            if !self.writeFrame(target, data) {
                shutdown(target, SHUT_RDWR)
            }
        }
    }

    private func writeFrame(_ fd: Int32, _ data: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return PluginHostServer.writeFrame(fd: fd, payload: data)
    }

    private func loop() {
        while true {
            lock.lock()
            let alive = running
            lock.unlock()
            guard alive else { return }
            guard let connected = openSocket() else {
                sleep(2)
                continue
            }
            lock.lock()
            fd = connected
            lock.unlock()
            let register = PluginRPCRequest(method: PluginNativeRPC.registerAppExecutor)
            if let data = try? JSONEncoder().encode(register),
               writeFrame(connected, data),
               PluginHostServer.readFrame(fd: connected) != nil
            {
                readLoop(connected)
            }
            lock.lock()
            fd = -1
            lock.unlock()
            close(connected)
            sleep(1)
        }
    }

    private func openSocket() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0 ..< utf8.count { raw[i] = utf8[i] }
            raw[utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { close(fd); return nil }
        return fd
    }

    private func readLoop(_ fd: Int32) {
        while true {
            lock.lock()
            let alive = running
            lock.unlock()
            guard alive else { return }
            guard let data = PluginHostServer.readFrame(fd: fd) else { return }
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = json.objectValue,
                  let method = obj["method"]?.stringValue,
                  let id = obj["id"]?.stringValue
            else { continue }
            let params = obj["params"]?.objectValue ?? [:]
            if method == PluginNativeRPC.exec {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                let op = params["op"]?.stringValue ?? ""
                let inner = params["params"] ?? .object([:])
                Task { @MainActor in
                    let response: PluginRPCResponse
                    do {
                        let result = try await PluginNativeExecutor.shared.execute(pluginID: pluginID, op: op, params: inner)
                        response = PluginRPCResponse(id: id, result: result)
                    } catch {
                        response = PluginRPCResponse(id: id, error: error.localizedDescription)
                    }
                    self.reply(fd, response)
                }
            } else if method == PluginNativeRPC.requestGrant {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                Task { @MainActor in
                    let granted = await PluginNativeGrantPrompt.request(pluginID: pluginID)
                    self.reply(fd, PluginRPCResponse(id: id, result: .object(["granted": .bool(granted)])))
                }
            }
        }
    }

    private func reply(_ fd: Int32, _ response: PluginRPCResponse) {
        guard let data = try? response.encodedReply() else { return }
        // Never block the main actor on Unix socket I/O: if the plugin host stalls
        // or drops the connection, a synchronous write here freezes the UI until
        // the iOS watchdog (0x8badf00d) terminates the app.
        eventQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.fd
            self.lock.unlock()
            guard current == fd else { return }
            if !self.writeFrame(fd, data) {
                shutdown(fd, SHUT_RDWR)
            }
        }
    }
}

/// First-use grant prompt for the `native` capability. Lists what the plugin
/// asks for; the answer is persisted and reversible from Settings.
@MainActor
enum PluginNativeGrantPrompt {
    static func request(pluginID: String) async -> Bool {
        let store = PluginStore.shared
        // A persisted grant answers without a prompt: plugins ask again every
        // time they activate, and re-presenting the alert on each launch makes
        // an already-allowed plugin look ungranted.
        if store.nativeGranted(pluginID: pluginID) {
            return store.nativeMasterEnabled
        }
        // With the master switch off the plugin cannot use native ops whatever
        // the answer, so there is nothing to ask.
        guard store.nativeMasterEnabled else { return false }
        let name = PluginStore.shared.pluginRecord(id: pluginID)?.manifest.localizedName() ?? pluginID
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(
                title: String(localized: "Allow Native Access?"),
                message: String(localized: "\(name) asks to inspect and modify Luros's interface, run animations and hook methods. You can revoke this any time in Settings ▸ Plugins."),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "Allow"), style: .default) { _ in
                try? PluginStore.shared.setNativeGranted(true, pluginID: pluginID)
                continuation.resume(returning: true)
            })
            alert.addAction(UIAlertAction(title: String(localized: "Deny"), style: .cancel) { _ in
                try? PluginStore.shared.setNativeGranted(false, pluginID: pluginID)
                continuation.resume(returning: false)
            })
            topController()?.present(alert, animated: true)
        }
    }

    private static func topController() -> UIViewController? {
        var controller = UIApplication.shared.windows.first?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
}

