import LurosCore
import LurosProtocol
import Foundation
import GhosttyTerminal

/// One shell: the task the host owns, the socket the user types into, and the
/// numbered events that carry everything the shell wrote.
///
/// The session outlives the page that shows it. Closing the page detaches the
/// surface — the poll stops, the keyboard socket closes — and the shell keeps
/// running; opening the terminal again replays the task's own bounded history
/// into a fresh surface, so the screen comes back rather than a blank grid.
///
/// Output reaches the emulator from the event log and from nowhere else. The
/// host also copies live output to the socket, but `inputOnly` turns that off,
/// and even if it did not, feeding it would race the replay; the events are the
/// one ordered account of what the shell wrote. Keys stay closed until the
/// replay has drained — the log can be longer than one answer — because a
/// terminal answering a query out of replayed history must not reach the shell
/// as if the user had typed it.
///
/// A task the host no longer has — after a restart it is `interrupted` — is
/// never offered as something to resume, and never quietly replaced: the page
/// says it ended and leaves the next shell to the reader.
@MainActor
final class TerminalSession {
    enum Phase: Equatable {
        /// Opened for the first time, but not yet asked for a shell.
        case idle
        /// Waiting for `ptyOpen`.
        case opening
        /// A shell this session knows is being reattached to, or the attach is
        /// being retried after a failure that may pass.
        case reconnecting
        case live
        case ended(TerminalEnding)
        case failed(String)
    }

    enum TerminalEnding: Equatable {
        case exited(status: Int32?, signal: Int32?)
        /// Closed by the reader from this app.
        case stopped
        /// The host has no such task any more (restart, expiry).
        case noLongerAvailable
    }

    /// A replay the surface did not take: unparsed output waiting with no
    /// surface to take it, or a parser that stayed behind long enough that the
    /// page is better off with a fresh surface than with more queued bytes.
    private enum TerminalReplayError: Error {
        case surfaceNotParsed
        case backlogStuck
        /// The replay did not reach the end the host named within the page or
        /// time bound: a partial replay is not a screen, and the keys stay
        /// closed rather than answering history as live input.
        case catchUpTimedOut
    }

    /// How many unparsed bytes may queue during initial replay before the
    /// feeder waits for the parser.
    static let backlogHighWater = 256 * 1024
    /// Maximum tail bytes hydrated immediately when opening or reattaching to
    /// a session with large history (~1,500–2,000 lines), avoiding multi-second
    /// main-thread stalls and huge scrollback reflows.
    static let initialReplayByteBudget = 96 * 1024
    /// Chunk size for coalesced initial replay hydration.
    static let replayChunkBytes = 32 * 1024
    /// Per-frame live streaming slice when output bursts heavily; interactive
    /// bursts at or below this threshold feed immediately with zero delay.
    static let liveChunkBytes = 16 * 1024
    /// Unparsed parser queue cap during live streaming so scrolling, selection,
    /// and keyboard input stay responsive at 60/120 Hz under heavy output.
    static let liveBacklogHighWater = 64 * 1024
    /// Frame-pacing interval (~half a 60 Hz frame) between consecutive 16 KiB
    /// live slices during heavy output bursts.
    static let liveBurstPaceNanoseconds: UInt64 = 8_000_000
    /// Maximum TUI redraw payload fed atomically inside a DEC Mode 2026
    /// synchronized output frame so Ink/full-screen CLIs never flash blank.
    static let maxSyncFrameBytes = 64 * 1024

    let id: UUID
    let identity: TerminalIdentity
    let dataRoot: URL

    /// What a record may keep about this place (`TerminalTarget`), and the
    /// folder the shell starts in this run.
    var target: TerminalTarget { identity.target }
    var startDirectory: URL { identity.directory }

    private(set) var taskID: TaskID?
    private(set) var sessionID: String?
    private(set) var phase: Phase = .idle
    private(set) var title: String
    private(set) var startedDirectory: String?
    /// The host dropped older output for this session; what was drawn before
    /// is not the whole screen any more.
    private(set) var historyTrimmed = false

    /// Where the emulator's bytes go, and when they may.
    let input = TerminalInputRouter()
    /// `ptyResize` from the library's resize callback.
    let resize = TerminalResizeRelay()

    /// The page redraws from this.
    var onChange: (() -> Void)?
    /// The surface must be rebuilt: the log no longer holds what it drew.
    var onTruncation: (() -> Void)?
    /// A record to write, or nil to forget this session's.
    var onRecordChange: ((TerminalSessionRecord?) -> Void)?

    private let openedAt: Date
    private var attachment = TerminalAttachment()
    private var openTask: Task<Void, Error>?
    private var attachTask: Task<Void, Never>?
    private var attachToken = 0
    private var emulator: InMemoryTerminalSession?
    /// Live surface retained across page closes and background transitions so
    /// re-entering resumes incrementally instead of rebuilding and replaying.
    var retainedSurface: TerminalSurfaceHost?
    private var exitStatus: Int32?
    private var exitSignal: Int32?
    private var ending: TerminalEnding?
    private var failureMessage: String?
    /// A terminal state seen inside a batch, with the attachment generation it
    /// was seen in: acted on only once the batch call has returned, and only if
    /// that generation still owns the session.
    private var pendingTerminalState: (state: TaskState, token: Int)?
    /// Output decoded from the batch being applied, fed to the emulator only
    /// after the whole batch's numbering has been settled — a truncation in the
    /// middle of a batch means the bytes after it never belong to this surface.
    private var pendingFeeds: [Data] = []
    /// Non-nil while draining initial replay pages: retains only the newest
    /// `initialReplayByteBudget` bytes so the surface hydrates lazily from the
    /// recent tail rather than parsing megabytes of stale scrollback.
    private var activeReplayBuffer: ReplayTailBuffer?
    /// Holds a bare screen/line-erase fragment (e.g. `\x1b[2J` or Ink's
    /// `\x1b[2K\x1b[1A` prefix) for up to 16 ms so it coalesces with the
    /// immediately following redraw bytes inside one atomic Mode 2026 frame.
    private var pendingClearPrefix: Data?
    /// Whether this attachment's surface has been seen attached: ghostty
    /// buffers output before then, and drops the oldest past 1 MiB. The latch
    /// records it only for the generation that saw it.
    private var surfaceLatch = TerminalSurfaceLatch()
    /// How many events of one batch are fed before the parser is allowed to
    /// catch up: `receive` only enqueues.
    static let eventsPerSlice = 64

    init(
        identity: TerminalIdentity,
        dataRoot: URL,
        record: TerminalSessionRecord? = nil
    ) {
        id = record?.id ?? UUID()
        self.identity = identity
        self.dataRoot = dataRoot
        taskID = record.map { TaskID(rawValue: $0.taskID) }
        sessionID = record?.sessionID
        title = record?.title ?? identity.displayName
        openedAt = record?.openedAt ?? Date()
        if record != nil {
            // A record says the host had this task when it was written; whether
            // it still does is the attach's to say, so nothing here claims it.
            phase = .reconnecting
        }
    }

    /// What this session would write down now, or nil when nothing about it can
    /// be reopened — a folder outside Luros's own storage is kept by this run
    /// alone.
    var record: TerminalSessionRecord? {
        guard target.isRestorable, let taskID else { return nil }
        return TerminalSessionRecord(
            id: id,
            target: target,
            taskID: taskID.rawValue,
            sessionID: sessionID,
            title: title,
            openedAt: openedAt
        )
    }

    var isLive: Bool {
        phase == .live
    }

    var isFinished: Bool {
        if case .ended = phase { return true }
        return false
    }

    /// Whether the reader may forget this session from the list: only a
    /// terminal that ended. A session that is running, still connecting or
    /// failed keeps its place — the host may still have a shell for it.
    var isRemovable: Bool {
        isFinished
    }

    /// The list's one-word state, which `TerminalSessionsListController` draws
    /// as the row's subtitle.
    var listStatus: TerminalSessionListEntry.Status {
        switch phase {
        case .live:
            return .running
        case .idle, .opening, .reconnecting:
            return .connecting
        case .ended:
            return .ended
        case .failed:
            return .unavailable
        }
    }

    // MARK: - Attaching

    /// Shows this session on a surface: opens the shell when there is none,
    /// then replays (or incrementally resumes, when `preserveCursor` is true)
    /// the task's history into `emulator` and follows it.
    func attach(
        emulator newEmulator: InMemoryTerminalSession,
        columns: Int,
        rows: Int,
        preserveCursor: Bool = false
    ) {
        attachToken += 1
        let token = attachToken
        attachTask?.cancel()
        attachTask = nil
        emulator = newEmulator
        attachment.begin(openShell: taskID == nil, preserveCursor: preserveCursor && taskID != nil)
        input.setAccepting(false)
        input.beginReplay()
        refreshPhase()
        onChange?()
        attachTask = Task { [weak self] in
            await self?.start(token: token, columns: columns, rows: rows)
        }
    }

    /// Pauses live polling and closes the keyboard socket while keeping the
    /// rendered surface and cursor in memory for instant incremental resume.
    func suspendSurface() {
        attachment.detach()
        attachToken += 1
        attachTask?.cancel()
        attachTask = nil
        pendingClearPrefix = nil
        input.setAccepting(false)
        input.endReplay()
        input.attach(nil)
        refreshPhase()
        onChange?()
    }

    /// The page went away permanently or the surface is being discarded. The
    /// shell stays running on the host; a later attach replays from history.
    func detach() {
        retainedSurface = nil
        emulator = nil
        resize.reset()
        suspendSurface()
    }

    /// Asks the host to end the shell. The session is finished here at once;
    /// the close itself needs no answer. A shell still being opened is closed
    /// the moment it exists rather than left behind.
    func terminate() {
        attachment.terminate()
        attachToken += 1
        attachTask?.cancel()
        attachTask = nil
        let closing = sessionID
        finish(ending: .stopped)
        if let closing {
            Task.detached {
                try? await LurosService.app.ptyClose(sessionID: closing)
            }
        }
    }

    // MARK: - Attach loop

    /// One attachment, retried while the failures may pass. Each attempt starts
    /// from the cursor the last one reached, so a reattach after a dropped
    /// connection neither repeats nor skips an event.
    private func start(token: Int, columns: Int, rows: Int) async {
        var pause: UInt64 = 1_000_000_000
        while !Task.isCancelled, token == attachToken, !isFinished {
            // Every attempt starts with the keyboard closed and the replay gate
            // down: a reconnect must not leave the router open while the page
            // says Reconnecting.
            TerminalAttemptGate.reopen(input)
            surfaceLatch = TerminalSurfaceLatch()
            do {
                try await attachOnce(token: token, columns: columns, rows: rows)
                return
            } catch {
                guard token == attachToken, !Task.isCancelled else { return }
                if error is CancellationError {
                    return
                }
                // A failure is a reconnect the reader will see: the gate closes
                // here, before the notification and before any backoff sleep,
                // so no keystroke or engine writeback goes out while the page
                // says Reconnecting.
                TerminalAttemptGate.reopen(input)
                if isHostLost(error) {
                    attachment.hostLost()
                    finish(ending: .noLongerAvailable)
                    return
                }
                if error is TerminalReplayError {
                    // Output this surface did not take: whoever is ahead — the
                    // page, or a live connection that failed mid-feed — another
                    // replay into the same surface would either duplicate what
                    // it took or skip what it did not. A fresh surface replays
                    // from the resume point instead, a bounded number of times;
                    // past that the page is told, with the keys still closed.
                    if !attachment.replayRecoveryAllowed() {
                        failureMessage = String(localized: "The terminal could not replay this session.")
                        refreshPhase()
                        releaseSurface()
                        onChange?()
                        return
                    }
                    readyForRebuild()
                    return
                }
                failureMessage = error.readableMessage
                if !attachment.transientFailure() {
                    // Too many failures in a row: the page says so and offers
                    // Try Again, and the shell is left as it is.
                    refreshPhase()
                    releaseSurface()
                    onChange?()
                    return
                }
                refreshPhase()
                onChange?()
                try? await Task.sleep(nanoseconds: pause)
                pause = min(pause * 2, 8_000_000_000)
            }
        }
    }

    private func attachOnce(token: Int, columns: Int, rows: Int) async throws {
        try await ensureOpen(columns: columns, rows: rows)
        guard token == attachToken else { return }
        if isFinished {
            return
        }
        if !attachment.wantsSurface {
            // The page went while the shell was starting. The shell is kept —
            // and its record with it — and nothing is polled until a page asks
            // again.
            releaseSurface()
            return
        }
        guard let taskID else { return }
        if let sessionID {
            resize.configure(service: .app, sessionID: sessionID)
        }
        // A task that has already finished may refuse a descriptor; its events
        // are still readable, and the exit reason is worth showing. So the
        // read-only attach is a fallback, never a lost batch.
        var batch: TaskEventBatch
        var descriptors: [OwnedDescriptor] = []
        do {
            (batch, descriptors) = try await LurosService.app.sendReturningDescriptors(
                PtyAttachRequest(
                    taskID: taskID,
                    afterSeq: EventSeq(attachment.cursor),
                    waitMilliseconds: 0,
                    wantsDescriptor: true,
                    inputOnly: true
                )
            )
        } catch {
            guard token == attachToken else { return }
            batch = try await LurosService.app.ptyAttach(
                taskID: taskID,
                afterSeq: EventSeq(attachment.cursor),
                waitMilliseconds: 0
            )
        }
        guard token == attachToken else {
            descriptors.forEach { $0.close() }
            return
        }
        if let descriptor = descriptors.first {
            let socket = TerminalInputSocket()
            socket.adopt(descriptor.take())
            input.attach { data in socket.write(data) }
        }
        attachment.replaying()
        // The history's end when the host took this batch: a fixed number a
        // shell that keeps writing can still reach.
        attachment.replayEnding(at: batch.snapshotLastSeq?.rawValue)
        refreshPhase()

        activeReplayBuffer = ReplayTailBuffer(maxBytes: Self.initialReplayByteBudget)
        defer { activeReplayBuffer = nil }

        let first = try await ingest(batch, token: token)
        guard token == attachToken else { return }
        handle(first, batch: batch, token: token)
        guard token == attachToken else { return }
        if isFinished || attachment.phase == .reconnecting {
            // A rebuild was asked for, or the task is done; either way this
            // surface sees nothing more.
            return
        }
        // The history may be longer than one answer. Drain it before keys are
        // accepted: a query answered out of replayed output must not reach the
        // shell as live input.
        try await drainHistory(token: token, taskID: taskID)
        guard token == attachToken else { return }
        if isFinished || attachment.phase == .reconnecting {
            return
        }
        if !attachment.wantsSurface {
            releaseSurface()
            return
        }
        if let tailBuffer = activeReplayBuffer {
            activeReplayBuffer = nil
            let tailData = tailBuffer.coalesced()
            if !tailData.isEmpty {
                try await feedReplayTail(tailData, token: token)
            }
        }
        guard token == attachToken else { return }
        if !attachment.wantsSurface {
            releaseSurface()
            return
        }
        if let emulator {
            try await waitForParsedReplay(emulator, token: token)
        }
        guard token == attachToken else { return }
        if !attachment.wantsSurface {
            releaseSurface()
            return
        }
        attachment.recovered()
        attachment.caughtUp()
        // The replay window closes before the keys open: without this the
        // router still believes the history is being replayed and drops every
        // keystroke while the page looks live.
        input.endReplay()
        input.setAccepting(true)
        refreshPhase()
        onChange?()
        try await follow(token: token, taskID: taskID)
    }

    /// Zero-wait attaches until the replay has reached the end the host named
    /// in the first batch — or, for a host that names none, until it answers
    /// nothing at all. Only then may the surface take keys: a query answered
    /// out of replayed output must not reach the shell as live input.
    ///
    /// A shell that never stops writing never gives an empty answer, which is
    /// why the fixed end matters; the page and time bounds are the last resort
    /// for a host that cannot name one, and they mark the history trimmed
    /// rather than presenting a partial replay as the whole screen.
    private func drainHistory(token: Int, taskID: TaskID) async throws {
        var pages = 0
        let started = Date()
        while !Task.isCancelled, token == attachToken {
            if attachment.hasReachedReplayEnd {
                return
            }
            pages += 1
            if pages > 512 || Date().timeIntervalSince(started) > 10 {
                // A replay that cannot reach the end the host named is not a
                // screen: unlocking the keys here would answer replayed history
                // as live input. The attempt fails, and the page may rebuild.
                throw TerminalReplayError.catchUpTimedOut
            }
            let more = try await LurosService.app.ptyAttach(
                taskID: taskID,
                afterSeq: EventSeq(attachment.cursor),
                waitMilliseconds: 0
            )
            guard token == attachToken else { return }
            if more.events.isEmpty {
                if more.finished {
                    finish(ending: ending(for: more.state))
                    return
                }
                guard attachment.catchUpEnd != nil else {
                    // No end was named: nothing waiting is the only boundary
                    // this host offers.
                    return
                }
                // The batch was taken before the host had read up to its own
                // snapshot; give it a turn rather than spinning.
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            let outcome = try await ingest(more, token: token)
            guard token == attachToken else { return }
            handle(outcome, batch: more, token: token)
            if isFinished || attachment.phase == .reconnecting {
                return
            }
        }
    }

    /// The long poll: the numbered events after the last one applied, in order,
    /// until the task is finished or the page moves on. A failure is thrown to
    /// the attach loop, which retries from the same cursor.
    private func follow(token: Int, taskID: TaskID) async throws {
        defer { pendingClearPrefix = nil }
        while !Task.isCancelled, token == attachToken, !isFinished {
            let batch: TaskEventBatch
            if pendingClearPrefix != nil {
                batch = try await LurosService.app.ptyAttach(
                    taskID: taskID,
                    afterSeq: EventSeq(attachment.cursor),
                    waitMilliseconds: 16
                )
            } else {
                batch = try await LurosService.app.ptyAttach(
                    taskID: taskID,
                    afterSeq: EventSeq(attachment.cursor)
                )
            }
            guard token == attachToken else { return }
            if batch.events.isEmpty, let prefix = pendingClearPrefix {
                pendingClearPrefix = nil
                try await feed(prefix, token: token, highWater: Self.liveBacklogHighWater)
            }
            let previousPhase = phase
            let previousTitle = title
            let previousFinished = isFinished
            attachment.recovered()
            let outcome = try await ingest(batch, token: token)
            guard token == attachToken else { return }
            handle(outcome, batch: batch, token: token)
            if isFinished || attachment.phase == .reconnecting {
                if let prefix = pendingClearPrefix {
                    pendingClearPrefix = nil
                    if !isFinished {
                        try? await feed(prefix, token: token, highWater: Self.liveBacklogHighWater)
                    }
                }
                return
            }
            if let emulator {
                try await relieveBacklog(emulator, token: token, highWater: Self.liveBacklogHighWater)
            }
            if phase != previousPhase || title != previousTitle || isFinished != previousFinished {
                onChange?()
            }
        }
    }

    /// The reader asked to try again after a failure: a fresh budget and a
    /// replay from the log's beginning, then a fresh surface. The budget is
    /// never reset by an automatic rebuild, so a surface that will not take a
    /// replay cannot loop for ever.
    func allowRetry() {
        attachment.restart()
        refreshPhase()
        onChange?()
    }

    // MARK: - Events

    /// Feeds one batch into the surface in bounded slices of events and of
    /// bytes, letting the parser catch up between them: `receive` only enqueues,
    /// and before the surface attaches ghostty keeps at most 1 MiB. The
    /// attachment owns the numbering and the truncation; this only decides what
    /// reaches the emulator and when.
    ///
    /// Every await is followed by a generation check: a page that left, or a
    /// rebuild that replaced this attachment, must not have old bytes fed or an
    /// old task's end acted on.
    private func ingest(_ batch: TaskEventBatch, token: Int) async throws -> TerminalAttachment.BatchOutcome {
        let decoded = await decodeBatch(batch.events)
        guard token == attachToken, !Task.isCancelled else { return .superseded }
        let items = decoded.items
        let actionsByEvent = decoded.actions
        let slices = (items.count + Self.eventsPerSlice - 1) / Self.eventsPerSlice
        return try await TerminalIngestLoop.run(
            slices: slices,
            isCurrent: { token == attachToken && !Task.isCancelled },
            applySlice: { slice in
                let start = slice * Self.eventsPerSlice
                let end = min(start + Self.eventsPerSlice, items.count)
                let chunk = Array(items[start ..< end])
                self.pendingFeeds.removeAll(keepingCapacity: true)
                let outcome = self.attachment.runBatch(
                    items: chunk,
                    isCurrent: { token == attachToken },
                    applyAtIndex: { offset in
                        self.apply(actionsByEvent[start + offset], token: token)
                    }
                )
                if outcome != .completed {
                    self.pendingFeeds.removeAll()
                }
                return outcome
            },
            feedSlice: {
                try await self.feedPending(token: token)
            },
            breathe: {
                if self.activeReplayBuffer == nil, let emulator = self.emulator {
                    try await self.relieveBacklog(emulator, token: token, highWater: Self.liveBacklogHighWater)
                }
                // Yield between slices so UIKit keeps processing scroll, touch,
                // and keyboard events even under heavy shell output.
                await Task.yield()
            }
        )
    }

    /// Feeds the bytes the slice decoded. During initial replay, appends into
    /// the bounded tail buffer; during live streaming, coalesces and paces
    /// bursts above `liveChunkBytes` so the UI stays smooth.
    private func feedPending(token: Int) async throws {
        let feeds = pendingFeeds
        pendingFeeds.removeAll(keepingCapacity: true)
        guard !feeds.isEmpty else { return }

        if activeReplayBuffer != nil {
            for data in feeds {
                activeReplayBuffer?.append(data)
            }
            return
        }

        let hadPrefix = pendingClearPrefix != nil
        let prefix = pendingClearPrefix
        pendingClearPrefix = nil

        let combined: Data
        if prefix == nil, feeds.count == 1 {
            combined = feeds[0]
        } else {
            let total = (prefix?.count ?? 0) + feeds.reduce(0) { $0 + $1.count }
            var merged = Data(capacity: total)
            if let prefix {
                merged.append(prefix)
            }
            for data in feeds {
                merged.append(data)
            }
            combined = merged
        }
        guard !combined.isEmpty else { return }

        if combined.count <= Self.maxSyncFrameBytes {
            let analysis = TerminalSyncFrame.analyze(combined)
            if !hadPrefix, analysis.isBareErasePrefix {
                // Hold a bare erase-only chunk briefly (<= 16 ms) so the
                // following redraw chunk lands in the same atomic Mode 2026
                // frame instead of painting a blank frame between them.
                pendingClearPrefix = combined
                return
            }
            if analysis.hasSyncSequence {
                // Respect caller-managed DEC Mode 2026 frames atomically
                // without injecting mid-frame pacing pauses.
                try await feed(combined, token: token, highWater: Self.backlogHighWater)
                return
            }
            if analysis.hasScreenRedraw {
                // Wrap unguarded TUI erase+redraw frames (e.g. Ink / full-screen
                // CLIs) in DEC Mode 2026 so Ghostty swaps the completed GPU
                // frame atomically without flashing the cleared intermediate grid.
                let wrapped = TerminalSyncFrame.wrap(combined)
                try await feed(wrapped, token: token, highWater: Self.backlogHighWater)
                return
            }
        }

        if combined.count <= Self.liveChunkBytes {
            try await feed(combined, token: token, highWater: Self.liveBacklogHighWater)
            return
        }

        let ranges = TerminalFeedPlan.chunks(of: combined, size: Self.liveChunkBytes)
        for (index, range) in ranges.enumerated() {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            try await feed(combined.subdata(in: range), token: token, highWater: Self.liveBacklogHighWater)
            if index + 1 < ranges.count {
                try await Task.sleep(nanoseconds: Self.liveBurstPaceNanoseconds)
            }
        }
    }

    private func feedReplayTail(_ tail: Data, token: Int) async throws {
        let ranges = TerminalFeedPlan.chunks(of: tail, size: Self.replayChunkBytes)
        for (index, range) in ranges.enumerated() {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            try await feed(tail.subdata(in: range), token: token, highWater: Self.backlogHighWater)
            if index + 1 < ranges.count {
                await Task.yield()
            }
        }
    }

    /// One chunk into the emulator, once the surface exists and its queue has
    /// room: ghostty buffers before the surface attaches (dropping the oldest
    /// past 1 MiB), and with a surface the queue has no bound of its own.
    private func feed(_ chunk: Data, token: Int, highWater: Int = TerminalSession.backlogHighWater) async throws {
        guard token == attachToken, let emulator else { return }
        if !surfaceLatch.ready {
            try await waitForSurface(emulator, token: token)
            // A wait for the surface is a suspension like any other: if another
            // attachment took over while this one slept, the surface that just
            // answered is not this generation's, and marking it ready here
            // would let the next generation skip its own check.
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            guard surfaceLatch.markReady(token: token, current: attachToken) else {
                throw CancellationError()
            }
        }
        var waited = 0
        while emulator.pendingOutputByteCount + chunk.count > highWater {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            if waited >= 500 {
                throw TerminalReplayError.backlogStuck
            }
            try await Task.sleep(nanoseconds: 16_000_000)
            waited += 1
        }
        guard token == attachToken else { throw CancellationError() }
        emulator.receive(chunk)
    }

    /// The view is added before the attach, but the library builds the surface
    /// on its own turn. Nothing is fed before it exists, because bytes sent
    /// earlier are buffered by ghostty and the oldest are dropped past 1 MiB —
    /// a loss that no later `waitForPendingOutput` can undo.
    private func waitForSurface(_ emulator: InMemoryTerminalSession, token: Int) async throws {
        var waited = 0
        while emulator.readViewportText() == nil {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            if waited >= 200 {
                throw TerminalReplayError.surfaceNotParsed
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
    }

    private func handle(
        _ outcome: TerminalAttachment.BatchOutcome,
        batch: TaskEventBatch,
        token: Int
    ) {
        guard token == attachToken else { return }
        switch outcome {
        case .rebuildRequested:
            // A rebuild replaces the surface and the cursor; the rest of this
            // batch belongs to a generation that no longer exists, so it is
            // neither fed nor allowed to move the new cursor.
            historyTrimmed = true
            readyForRebuild()
        case .superseded:
            return
        case .completed:
            if let pending = pendingTerminalState, pending.token == token {
                pendingTerminalState = nil
                finish(ending: ending(for: pending.state))
                return
            }
            if batch.finished, !isFinished {
                finish(ending: ending(for: batch.state))
            }
        }
    }

    /// Asks the page for a fresh surface: this one can take nothing more, and
    /// the keys stay closed until a replay has been parsed into its successor.
    private func readyForRebuild() {
        retainedSurface = nil
        emulator = nil
        pendingFeeds.removeAll()
        activeReplayBuffer = nil
        pendingClearPrefix = nil
        input.setAccepting(false)
        refreshPhase()
        onTruncation?()
    }

    private func decodeBatch(_ events: [TaskEvent]) async -> DecodedTerminalBatch {
        if events.count <= 4 {
            return TerminalBatchDecoder.decode(events)
        }
        return await Task.detached(priority: .userInitiated) {
            TerminalBatchDecoder.decode(events)
        }.value
    }

    /// One event's pre-decoded actions. It queues bytes for the emulator and
    /// records what the page draws; it never touches the attachment, which
    /// `runBatch` is modifying while this runs, and never ends the session
    /// directly — a terminal state is acted on once the batch call has returned.
    private func apply(_ actions: [TerminalWireAction], token: Int) {
        for action in actions {
            switch action {
            case let .started(directory, shell):
                if let directory {
                    startedDirectory = directory
                    title = Self.title(for: directory, shell: shell, fallback: identity.displayName)
                    remember()
                }
            case let .output(data):
                // Feeds wait for the whole slice's numbering: a truncation
                // later in the slice means these bytes never reach this surface.
                pendingFeeds.append(data)
            case .outputTruncated:
                // The rebuild decision is the attachment's; this only records
                // that what is on screen is a tail.
                historyTrimmed = true
            case let .exited(status, signal):
                exitStatus = status
                exitSignal = signal
            case let .state(raw):
                guard let state = TaskState(rawValue: raw), state.isTerminal else { continue }
                pendingTerminalState = (state: state, token: token)
            }
        }
    }

    /// The replay is over only when ghostty says it has parsed everything fed
    /// so far — `waitForPendingOutput` true covers the replies that parsing
    /// produced — and the queue behind it has drained. False means the surface
    /// has not attached yet, which is a reason to wait, not to open the keys.
    private func waitForParsedReplay(_ emulator: InMemoryTerminalSession, token: Int) async throws {
        var spins = 0
        while !emulator.waitForPendingOutput() {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            if spins >= 200 {
                throw TerminalReplayError.surfaceNotParsed
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            spins += 1
        }
        try await relieveBacklog(emulator, token: token)
    }

    /// Lets the parser catch up before more bytes are queued: `receive` only
    /// enqueues, and a queue with no bound is memory the app does not get back.
    private func relieveBacklog(
        _ emulator: InMemoryTerminalSession,
        token: Int,
        highWater: Int = TerminalSession.backlogHighWater
    ) async throws {
        var waited = 0
        while emulator.pendingOutputByteCount > highWater {
            guard token == attachToken, !Task.isCancelled else { throw CancellationError() }
            if waited >= 500 {
                throw TerminalReplayError.backlogStuck
            }
            try await Task.sleep(nanoseconds: 16_000_000)
            waited += 1
        }
    }

    // MARK: - Opening

    private func ensureOpen(columns: Int, rows: Int) async throws {
        if taskID != nil {
            return
        }
        if let openTask {
            // One open, however many attaches ask for it: a second shell would
            // be a shell nobody asked for.
            try await openTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { openTask = nil }
            try await performOpen(columns: columns, rows: rows)
        }
        openTask = task
        try await task.value
    }

    private func performOpen(columns: Int, rows: Int) async throws {
        phase = .opening
        onChange?()
        let opened = try await LurosService.app.ptyOpen(openRequest(columns: columns, rows: rows))
        sessionID = opened.sessionID
        taskID = opened.task.taskID
        resize.configure(service: .app, sessionID: opened.sessionID)
        if attachment.shellOpened() == .close {
            // The reader ended the terminal while its shell was starting: the
            // shell exists now, so it is closed here rather than left behind.
            try? await LurosService.app.ptyClose(sessionID: opened.sessionID)
            sessionID = nil
            taskID = nil
            finish(ending: .stopped)
            return
        }
        remember()
        refreshPhase()
        onChange?()
    }

    // MARK: - Ending

    private func isHostLost(_ error: Error) -> Bool {
        guard let luros = error as? LurosError else { return false }
        return luros.code == .notFound
    }

    private func finish(ending: TerminalEnding) {
        self.ending = ending
        switch ending {
        case .noLongerAvailable:
            attachment.hostLost()
        case .exited, .stopped:
            attachment.ended()
        }
        input.setAccepting(false)
        input.endReplay()
        input.attach(nil)
        resize.reset()
        if let emulator {
            let runtime = UInt64(max(0, Date().timeIntervalSince(openedAt)) * 1000)
            emulator.finish(
                exitCode: exitCode(for: ending),
                runtimeMilliseconds: runtime
            )
        }
        retainedSurface = nil
        emulator = nil
        attachTask = nil
        // A finished task is not something to attach to again, so its record
        // goes; the shell that replaces it writes its own.
        onRecordChange?(nil)
        refreshPhase()
        onChange?()
    }

    /// The surface is let go without touching the shell.
    private func releaseSurface() {
        retainedSurface = nil
        emulator = nil
        pendingFeeds.removeAll()
        activeReplayBuffer = nil
        pendingClearPrefix = nil
        input.setAccepting(false)
        input.endReplay()
        input.attach(nil)
        resize.reset()
        if attachment.phase != .failed, attachment.phase != .ended {
            attachment.detach()
        }
        refreshPhase()
        onChange?()
    }

    private func ending(for state: TaskState) -> TerminalEnding {
        switch state {
        case .interrupted:
            return .noLongerAvailable
        case .cancelled:
            return .stopped
        case .succeeded, .failed:
            return .exited(status: exitStatus, signal: exitSignal)
        case .queued, .running, .waitingForApproval:
            return .stopped
        }
    }

    private func exitCode(for ending: TerminalEnding) -> UInt32 {
        switch ending {
        case let .exited(status, signal):
            if let signal {
                return UInt32(128 + max(0, signal))
            }
            return UInt32(max(0, status ?? 0))
        case .stopped:
            return 129
        case .noLongerAvailable:
            return 0
        }
    }

    // MARK: - Phases

    private func refreshPhase() {
        switch attachment.phase {
        case .idle:
            phase = .idle
        case .opening:
            phase = .opening
        case .reconnecting, .catchingUp:
            phase = .reconnecting
        case .live:
            phase = .live
        case .ended:
            phase = .ended(ending ?? .stopped)
        case .failed:
            phase = .failed(failureMessage ?? String(localized: "The terminal is not available."))
        }
    }

    // MARK: - Helpers

    private func openRequest(columns: Int, rows: Int) -> PtyOpenRequest {
        // A project folder is named by the scope and a relative path; anything
        // else is an absolute folder for this run, which the host resolves.
        var workingDirectory: String?
        if target.projectID == nil {
            workingDirectory = startDirectory.path
        }
        return PtyOpenRequest(
            columns: columns,
            rows: rows,
            projectID: target.projectID,
            initialInput: nil,
            relativePath: target.relativePath,
            workingDirectory: workingDirectory
        )
    }

    private func remember() {
        onRecordChange?(record)
    }

    private static func title(for directory: String, shell: String?, fallback: String) -> String {
        let name = (directory as NSString).lastPathComponent
        let folder = name.isEmpty ? fallback : name
        guard let shell, !shell.isEmpty else { return folder }
        return folder + " · " + (shell as NSString).lastPathComponent
    }
}

private struct DecodedTerminalBatch: Sendable {
    var items: [TerminalAttachment.BatchItem]
    var actions: [[TerminalWireAction]]
}

private enum TerminalBatchDecoder {
    static func decode(_ events: [TaskEvent]) -> DecodedTerminalBatch {
        var items: [TerminalAttachment.BatchItem] = []
        var allActions: [[TerminalWireAction]] = []
        items.reserveCapacity(events.count)
        allActions.reserveCapacity(events.count)
        for event in events {
            let parsed = TerminalWireEvent.actions(kind: event.kind, payload: event.payload)
            allActions.append(parsed)
            if event.kind == "outputTruncated" {
                var throughSeq: UInt64?
                if case let .outputTruncated(value)? = parsed.first {
                    throughSeq = value
                }
                items.append(TerminalAttachment.BatchItem(
                    seq: event.seq.rawValue,
                    truncation: true,
                    throughSeq: throughSeq
                ))
            } else {
                items.append(TerminalAttachment.BatchItem(seq: event.seq.rawValue))
            }
        }
        return DecodedTerminalBatch(items: items, actions: allActions)
    }
}

/// Bounded rolling tail buffer used during initial replay so reopening a
/// session with megabytes of history hydrates only the newest lines without
/// blocking the UI or bloating scrollback reflows.
private struct ReplayTailBuffer {
    let maxBytes: Int
    private(set) var chunks: [Data] = []
    private(set) var totalBytes = 0
    private(set) var droppedOlder = false

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append(data)
        totalBytes += data.count
        while totalBytes > maxBytes, chunks.count > 1 {
            let removed = chunks.removeFirst()
            totalBytes -= removed.count
            droppedOlder = true
        }
        if totalBytes > maxBytes, let only = chunks.first {
            let cutIndex = only.index(only.endIndex, offsetBy: -maxBytes)
            let alignedStart: Data.Index
            if let nl = only[cutIndex...].firstIndex(of: 0x0A) {
                alignedStart = only.index(after: nl)
            } else {
                alignedStart = cutIndex
            }
            let tail = alignedStart < only.endIndex ? Data(only[alignedStart...]) : Data()
            chunks = tail.isEmpty ? [] : [tail]
            totalBytes = tail.count
            droppedOlder = true
        }
    }

    func coalesced() -> Data {
        guard !chunks.isEmpty else { return Data() }
        let prefix = droppedOlder ? Data("\u{1B}[0m".utf8) : Data()
        var combined = Data(capacity: prefix.count + totalBytes)
        combined.append(prefix)
        for chunk in chunks {
            combined.append(chunk)
        }
        return combined
    }
}

/// Detects TUI clear/erase-and-redraw frames and wraps unguarded ones in DEC
/// Synchronized Output (`\x1b[?2026h` ... `\x1b[?2026l`), which Ghostty handles
/// natively by holding the previous GPU frame until the redraw finishes.
private enum TerminalSyncFrame {
    struct Analysis {
        var hasSyncSequence = false
        var hasScreenRedraw = false
        var isBareErasePrefix = false
    }

    private static let beginSync = Data([0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x68]) // ESC[?2026h
    private static let endSync = Data([0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C])   // ESC[?2026l

    static func wrap(_ data: Data) -> Data {
        var out = Data(capacity: beginSync.count + data.count + endSync.count)
        out.append(beginSync)
        out.append(data)
        out.append(endSync)
        return out
    }

    static func analyze(_ data: Data) -> Analysis {
        var result = Analysis()
        guard data.count >= 3 else { return result }
        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            var hasDisplayErase = false
            var eraseLineCount = 0
            var lastEraseEnd = -1

            while i + 2 < count {
                guard bytes[i] == 0x1B, bytes[i + 1] == 0x5B else {
                    i += 1
                    continue
                }
                let b2 = bytes[i + 2]
                // ESC[?2026h / ESC[?2026l
                if b2 == 0x3F, i + 7 < count,
                   bytes[i + 3] == 0x32, bytes[i + 4] == 0x30,
                   bytes[i + 5] == 0x32, bytes[i + 6] == 0x36,
                   (bytes[i + 7] == 0x68 || bytes[i + 7] == 0x6C)
                {
                    result.hasSyncSequence = true
                    i += 8
                    continue
                }
                // ESC[J (erase display from cursor)
                if b2 == 0x4A {
                    hasDisplayErase = true
                    lastEraseEnd = i + 3
                    i += 3
                    continue
                }
                // ESC[0J / ESC[2J / ESC[3J
                if i + 3 < count, bytes[i + 3] == 0x4A,
                   (b2 == 0x30 || b2 == 0x32 || b2 == 0x33)
                {
                    hasDisplayErase = true
                    lastEraseEnd = i + 4
                    i += 4
                    continue
                }
                // ESC[2K (Ink-style multi-line eraseLines)
                if i + 3 < count, b2 == 0x32, bytes[i + 3] == 0x4B {
                    eraseLineCount += 1
                    lastEraseEnd = i + 4
                    i += 4
                    continue
                }
                i += 2
            }

            let hasRedraw = hasDisplayErase || eraseLineCount >= 2
            result.hasScreenRedraw = hasRedraw
            if hasRedraw, !result.hasSyncSequence, lastEraseEnd >= 0 {
                result.isBareErasePrefix = (count - lastEraseEnd) <= 32
            }
        }
        return result
    }
}
