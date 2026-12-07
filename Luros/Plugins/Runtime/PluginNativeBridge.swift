import Darwin
import Foundation
import LurosCore
import LurosProtocol

/// Host-side reverse channel. The app upgrades one socket connection with
/// `registerAppExecutor`; this bridge keeps that fd, sends `native.exec` /
/// `native.requestGrant` requests down it, matches response frames to pending
/// continuations, and receives `native.event` pushes from the app.
final class PluginNativeBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]

    /// (pluginID, subscriptionOrHookID, payload) from the app executor.
    var onEvent: ((String, String, JSONValue) -> Void)?

    @objc dynamic var isAttached: Bool {
        lock.lock(); defer { lock.unlock() }
        return fd >= 0
    }

    @objc dynamic func attach(fd: Int32) {
        lock.lock()
        let previous = self.fd
        self.fd = fd
        let waiters = previous >= 0 ? pending : [:]
        if previous >= 0 { pending.removeAll() }
        lock.unlock()
        if previous >= 0, previous != fd { close(previous) }
        for (_, continuation) in waiters {
            continuation.resume(throwing: LurosError(.unavailable, "App executor reconnected"))
        }
        Thread.detachNewThread { [weak self] in self?.readLoop(for: fd) }
    }

    @objc dynamic func detach() {
        detach(expectedFD: nil)
    }

    private func detach(expectedFD: Int32?) {
        lock.lock()
        if let expectedFD, fd != expectedFD {
            lock.unlock()
            return
        }
        let old = fd
        fd = -1
        let waiters = pending
        pending.removeAll()
        lock.unlock()
        if old >= 0 { close(old) }
        for (_, continuation) in waiters {
            continuation.resume(throwing: LurosError(.unavailable, "App executor disconnected"))
        }
    }

    func call(method: String, params: JSONValue, timeout: TimeInterval = 10) async throws -> JSONValue {
        lock.lock()
        let target = fd
        lock.unlock()
        guard target >= 0 else { throw LurosError(.unavailable, "No app executor connected") }
        let id = UUID().uuidString.lowercased()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending[id] = continuation
            lock.unlock()
            let request = PluginRPCRequest(id: id, method: method, params: params)
            guard let data = try? JSONEncoder().encode(request), write(target, data) else {
                lock.lock()
                let waiter = pending.removeValue(forKey: id)
                lock.unlock()
                waiter?.resume(throwing: LurosError(.unavailable, "Unable to reach app executor"))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self else { return }
                self.lock.lock()
                let waiter = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                waiter?.resume(throwing: LurosError(.unavailable, "Native op timed out"))
            }
        }
    }

    private func write(_ fd: Int32, _ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return PluginHostServer.writeFrame(fd: fd, payload: data)
    }

    private func readLoop(for target: Int32) {
        while true {
            lock.lock()
            let stillCurrent = (fd == target)
            lock.unlock()
            guard stillCurrent else { return }
            guard let data = PluginHostServer.readFrame(fd: target) else {
                detach(expectedFD: target)
                return
            }
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = json.objectValue
            else { continue }
            if let method = obj["method"]?.stringValue {
                guard method == PluginNativeRPC.event else { continue }
                let params = obj["params"]?.objectValue ?? [:]
                let pluginID = params["pluginID"]?.stringValue ?? ""
                let subID = params["id"]?.stringValue ?? ""
                let payload = params["payload"] ?? .null
                onEvent?(pluginID, subID, payload)
                if let id = obj["id"]?.stringValue,
                   let ack = try? JSONEncoder().encode(PluginRPCResponse(id: id, result: .object(["ok": .bool(true)])))
                {
                    _ = write(target, ack)
                }
            } else {
                guard let response = try? JSONDecoder().decode(PluginRPCResponse.self, from: data) else { continue }
                lock.lock()
                let waiter = pending.removeValue(forKey: response.id)
                lock.unlock()
                if let error = response.error {
                    waiter?.resume(throwing: LurosError(.internal, error))
                } else {
                    waiter?.resume(returning: response.result ?? .null)
                }
            }
        }
    }
}