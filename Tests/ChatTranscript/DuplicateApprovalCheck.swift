import LurosCore
import LurosProtocol
import Foundation

/// A handshake that reads a task's log again — a reconnect, or a batch that
/// overlapped what was already taken — asks the same approval a second time,
/// under the same `approvalID`. One request is one row: a second would wait
/// past the `approvalResolved` that ended the first, and the composer would
/// offer a decision nothing takes ("no longer waiting for a decision") on
/// every message after it.
func checkDuplicateApproval() {
    let asked: [String: JSONValue] = [
        "approvalID": .string("a1"), "toolCallID": .string("t1"),
        "tool": .string("shell_run"), "arguments": .string("{}"),
    ]
    let resolved: [String: JSONValue] = ["approvalID": .string("a1"), "decision": .string("approve")]

    // Read once, then again from the start of the log it came from: the
    // second read numbers it afresh, after the resolution it repeats.
    let read = [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Run it")]),
        event(2, "toolCall", ["id": .string("t1"), "tool": .string("shell_run"), "arguments": .string("{}")]),
        event(3, "approvalRequested", asked),
        event(4, "approvalResolved", resolved),
        event(3, "approvalRequested", asked),
        event(4, "approvalResolved", resolved),
    ]
    let transcript = ChatTranscript(events: read) { _ in nil }
    let approvals = transcript.messages.filter(\.role.isApproval)
    precondition(approvals.count == 1, "one request is one row, read twice: \(approvals.count)")
    precondition(!transcript.messages.contains { $0.role.needsApproval }, "a resolved request waits for no decision")
    precondition(transcript.messages.first { $0.role.isApproval }?.role == .approval(.approve))

    // Asked twice and never answered, it is still one row, still waiting.
    let waiting = ChatTranscript(events: [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Run it")]),
        event(2, "approvalRequested", asked),
        event(3, "approvalRequested", asked),
    ]) { _ in nil }
    precondition(waiting.messages.filter(\.role.needsApproval).count == 1, "one row waits, not two")
    precondition(waiting.approvalIDs.count == 1)

    // Two requests are two rows: the name they are known by is what makes one.
    let twice = ChatTranscript(events: [
        event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Run it")]),
        event(2, "approvalRequested", asked),
        event(3, "approvalRequested", ["approvalID": .string("a2"), "tool": .string("git_push"), "arguments": .string("{}")]),
    ]) { _ in nil }
    precondition(twice.messages.filter(\.role.needsApproval).count == 2, "two requests wait as two rows")

    print("ok: one approval read twice is one row, resolved by the one decision that names it")
}
