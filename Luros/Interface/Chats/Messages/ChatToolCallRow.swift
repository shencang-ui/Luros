import LurosProtocol
import SnapKit
import UIKit

/// One call inside a summary's steps: a line naming it — the tool's symbol,
/// what the call is called, the reason the agent gave it — and, once the
/// reader opens it, what the call was told and what it answered
/// (`ToolCallDetail`, drawn as the trace's own page draws it). aimini's chat
/// lists a run this way: every call on one line, its instruction and its
/// result folded under it, one call at a time.
final class ChatToolCallRow: UIView {
    /// The call was folded or unfolded: the row holding this has to measure
    /// itself again.
    @objc dynamic var onToggle: (() -> Void)?
    let stepID: UUID

    private var step: ChatMessage
    private struct SectionID: Hashable {
        let name: String?
        let isResult: Bool
        var occurrence = 0
        let maximumHeight: CGFloat
    }

    private struct BlockID: Hashable {
        let call: UUID
        let section: SectionID
    }

    /// Remember a block only across unmount/reopen. While it is mounted its
    /// scroll view owns the position and the active gesture.
    private static var blockOffsets: [BlockID: CGFloat] = [:]
    private static var blockOffsetOrder: [BlockID] = []
    private let measuring: Bool
    private var sectionOrder: [SectionID] = []
    private var sectionViews: [SectionID: ToolCallSectionView] = [:]
    private let line = UIControl()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let reasonLabel = UILabel()
    private let chevron = UIImageView()
    private let body = UIStackView()
    private var showsBody = false
    /// What this row was last given, without its strings.
    private var shownShape: ChatMessageShape?

    /// What the line and the folded sections are drawn with.
    private enum Style {
        /// The line is never shorter than a touch target's worth of room.
        static let lineHeight: CGFloat = 28
        static let iconSize: CGFloat = 15
        static let chevronSize: CGFloat = 11
        /// Between the symbol, the name, the reason and the arrow.
        static let spacing: CGFloat = 6
        /// Between the line and the sections under it.
        static let bodySpacing: CGFloat = 8
        static let sectionSpacing: CGFloat = 12
        /// The tallest a call's instruction is drawn: a command is a line or
        /// two, and a box the size of a result's would take the page.
        static let commandHeightLimit: CGFloat = 120
        /// The tallest a call's result is drawn: past it the text scrolls
        /// inside its panel, as aimini's do.
        static let blockHeightLimit: CGFloat = 180

        static var titleFont: UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14, weight: .medium),
            )
        }

        static var reasonFont: UIFont {
            UIFont.preferredFont(forTextStyle: .footnote)
        }
    }

    init(step: ChatMessage, measuring: Bool = false) {
        stepID = step.id
        self.step = step
        self.measuring = measuring
        super.init(frame: .zero)

        line.isAccessibilityElement = false
        line.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        addSubview(line)

        icon.contentMode = .scaleAspectFit
        icon.tintColor = .secondaryLabel
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(icon)

        titleLabel.font = Style.titleFont
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(titleLabel)

        reasonLabel.font = Style.reasonFont
        reasonLabel.adjustsFontForContentSizeCategory = true
        reasonLabel.textColor = .secondaryLabel
        reasonLabel.numberOfLines = 1
        reasonLabel.lineBreakMode = .byTruncatingTail
        reasonLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        line.addSubview(reasonLabel)

        chevron.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Style.chevronSize, weight: .semibold),
        )
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.isAccessibilityElement = false
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.addSubview(chevron)

        body.axis = .vertical
        body.spacing = Style.sectionSpacing
        body.isHidden = true
        addSubview(body)

        line.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.greaterThanOrEqualTo(Style.lineHeight).priority(999)
        }
        body.snp.makeConstraints { make in
            make.top.equalTo(line.snp.bottom)
            make.leading.trailing.bottom.equalToSuperview()
        }
        icon.snp.makeConstraints { make in
            make.leading.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.iconSize)
        }
        chevron.snp.makeConstraints { make in
            make.trailing.equalToSuperview()
            make.centerY.equalToSuperview()
            make.size.equalTo(Style.chevronSize + 4)
        }
        titleLabel.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(Style.spacing)
            make.centerY.equalToSuperview()
        }
        reasonLabel.snp.makeConstraints { make in
            make.leading.equalTo(titleLabel.snp.trailing).offset(Style.spacing)
            make.trailing.equalTo(chevron.snp.leading).offset(-Style.spacing)
            make.centerY.equalToSuperview()
        }

        configure(step)
        updateChevron(animated: false)
        shownShape = ChatMessageShape(step)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:)")
    }

    /// The same call with more of its result, or a new one: what the line
    /// says changes in place, and a call the reader opened stays open.
    func show(_ step: ChatMessage) {
        let shape = ChatMessageShape(step)
        guard shape != shownShape else {
            if measuring, showsBody {
                // A width or Dynamic Type change can trigger a new measurement
                // without changing the message's content.
                updateBody(Self.sections(for: step))
            }
            return
        }
        shownShape = shape
        self.step = step
        configure(step)
        updateChevron(animated: false)
    }

    /// The reader folded or unfolded this call since its step last changed:
    /// the row follows that, leaving a step that has not changed alone.
    /// Answers whether anything changed.
    @discardableResult
    func applyExpansion() -> Bool {
        // The step, not the id this row was made with: the list measures a
        // step in a row it reuses for the next one.
        guard ChatTraceExpansion.isExpanded(call: step.id) != showsBody else { return false }
        configure(step)
        updateChevron(animated: false)
        return true
    }

    private func configure(_ step: ChatMessage, animated: Bool = false) {
        icon.image = UIImage(systemName: ToolSymbol.name(for: step.tool))
            ?? UIImage(systemName: "wrench.and.screwdriver")
        titleLabel.text = step.text
        let reason = (step.banner?.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let showsReason = !reason.isEmpty && reason != step.text
        reasonLabel.text = showsReason ? reason : nil
        reasonLabel.isHidden = !showsReason
        showsBody = ChatTraceExpansion.isExpanded(call: step.id)
        updateBody(showsBody ? Self.sections(for: step) : [])
        if animated {
            animateBody()
        }
        updateAccessibility()
    }

    /// Sizing and display share decoded sections. Key by call ID without
    /// hashing the potentially large arguments and output on every lookup.
    private struct DecodedSections {
        let title: String
        let detail: String
        let tool: String?
        let values: [ToolCallDetail.Section]
    }

    private static var decoded: [UUID: DecodedSections] = [:]
    private static var decodedOrder: [UUID] = []

    private static func sections(for step: ChatMessage) -> [ToolCallDetail.Section] {
        if let entry = decoded[step.id], entry.detail == step.detail,
           entry.title == step.text, entry.tool == step.tool {
            return entry.values
        }
        let values = ToolCallSections.sections(of: step)
        if decoded[step.id] == nil {
            if decodedOrder.count >= 8 { decoded[decodedOrder.removeFirst()] = nil }
            decodedOrder.append(step.id)
        }
        decoded[step.id] = DecodedSections(title: step.text, detail: step.detail, tool: step.tool, values: values)
        return values
    }

    private func updateBody(_ sections: [ToolCallDetail.Section]) {
        var counts: [SectionID: Int] = [:]
        let nextOrder = sections.map { section in
            let key = SectionID(
                name: section.name,
                isResult: section.isResult,
                maximumHeight: section.kind == .command ? Style.commandHeightLimit : Style.blockHeightLimit,
            )
            let occurrence = counts[key, default: 0]
            counts[key] = occurrence + 1
            var id = key
            id.occurrence = occurrence
            return id
        }
        if sectionOrder != nextOrder {
            let edits = nextOrder.difference(from: sectionOrder).inferringMoves()
            for edit in edits.removals {
                guard case let .remove(_, id, movedTo) = edit, let view = sectionViews[id] else { continue }
                body.removeArrangedSubview(view)
                if movedTo == nil {
                    view.removeFromSuperview()
                    sectionViews[id] = nil
                }
            }
            for edit in edits.insertions {
                guard case let .insert(index, id, _) = edit else { continue }
                let view = sectionViews[id] ?? makeSectionView(sections[index], id: id)
                body.insertArrangedSubview(view, at: index)
                sectionViews[id] = view
            }
            sectionOrder = nextOrder
        }
        for (id, section) in zip(nextOrder, sections) {
            sectionViews[id]?.configure(section)
        }

        let hidesBody = sections.isEmpty
        if body.isHidden != hidesBody {
            body.isHidden = hidesBody
            body.snp.updateConstraints { make in
                make.top.equalTo(line.snp.bottom).offset(hidesBody ? 0 : Style.bodySpacing)
            }
            if hidesBody {
                body.layer.removeAllAnimations()
                body.alpha = 1
                body.transform = .identity
            }
        }
    }

    private func makeSectionView(_ section: ToolCallDetail.Section, id: SectionID) -> ToolCallSectionView {
        let view = ToolCallSectionView(section: section, maximumBlockHeight: id.maximumHeight, measuring: measuring)
        if !measuring {
            let key = BlockID(call: step.id, section: id)
            if let offset = Self.blockOffsets[key] { view.restoreBlockScroll(to: offset) }
            view.onBlockScroll = { offset in Self.rememberBlockOffset(offset, key: key) }
        }
        return view
    }

    /// The sections arriving, as aimini unfolds them: they fade in and
    /// settle down into place. The list gives the row its new height in one
    /// step, so growing it here is not ours to animate.
    private func animateBody() {
        guard showsBody, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        body.alpha = 0
        body.transform = CGAffineTransform(translationX: 0, y: -6)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.body.alpha = 1
            self.body.transform = .identity
        }
    }

    private func updateChevron(animated: Bool) {
        let turn = CGAffineTransform(rotationAngle: showsBody ? .pi / 2 : 0)
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            chevron.transform = turn
            return
        }
        UIView.animate(withDuration: 0.2) { self.chevron.transform = turn }
    }

    /// Folded, the row is one stop that opens the call; open, the row is a
    /// container so every section under it is read on its own.
    private func updateAccessibility() {
        let value = reasonLabel.isHidden ? nil : reasonLabel.text
        if showsBody {
            isAccessibilityElement = false
            line.isAccessibilityElement = true
            line.accessibilityLabel = step.text
            line.accessibilityValue = value
            line.accessibilityTraits = .button
            line.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Collapse")) { [weak self] _ in
                    self?.toggle()
                    return true
                },
            ]
        } else {
            isAccessibilityElement = true
            accessibilityLabel = step.text
            accessibilityValue = value
            accessibilityTraits = .button
            accessibilityCustomActions = nil
            line.isAccessibilityElement = false
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !showsBody else { return false }
        toggle()
        return true
    }

    @objc dynamic private func toggle() {
        ChatTraceExpansion.setExpanded(call: step.id, !showsBody)
        configure(step, animated: true)
        updateChevron(animated: true)
        onToggle?()
    }

    /// Keeps the newest place per block, bounded so a session's every call
    /// cannot grow this without end.
    private static func rememberBlockOffset(_ offset: CGFloat, key: BlockID) {
        if blockOffsets[key] == nil {
            blockOffsetOrder.append(key)
        }
        blockOffsets[key] = offset
        while blockOffsetOrder.count > 128 {
            blockOffsets[blockOffsetOrder.removeFirst()] = nil
        }
    }
}

/// The symbol a call is drawn with, by the tool it names: one per family, so
/// a run reads as what it did rather than as a list of names, as aimini's
/// call rows do.
enum ToolSymbol {
    /// The SF Symbol a call is drawn with: a branch for the operations that
    /// move refs, and the bin for the one that deletes one.
    static func name(for tool: String?) -> String {
        guard let tool, let name = AgentToolName.canonical(tool) else { return fallback }
        return switch name {
        case .gitBranchDelete:
            "trash"
        case .gitTag:
            "tag"
        case .gitStash:
            "archivebox"
        case .gitRestore:
            "arrow.uturn.backward"
        case .gitClean:
            "trash.slash"
        case .fileRead, .fileList, .fileGrep, .fileFind, .fileShow:
            "doc.text.magnifyingglass"
        case .fileWrite, .fileEdit, .fileCreate:
            "square.and.pencil"
        case .shellRun:
            "terminal"
        case .gitStatus, .gitDiff, .gitLog, .gitCommitDetail, .gitBranches, .gitRemoteList,
             .gitStage, .gitUnstage, .gitCommit, .gitInit, .gitBranchCreate, .gitBranchCheckout,
             .gitBranchRename, .gitMerge, .gitMergeAbort, .gitFetch, .gitPull, .gitPush, .gitClone,
             .gitSquash, .gitRemoteSet, .gitRemoteRemove, .gitResetToRemote, .gitReadSettings,
             .gitSetAuthor, .gitSaveCredential, .gitRemoveCredential, .gitCreateRepository,
             .gitCreateIssue, .gitIssue, .gitPullRequest:
            "arrow.triangle.branch"
        case .projectBuild, .toolchainSelfTest:
            "hammer"
        case .packageInstall, .packageRemove, .packageList, .packagePublish, .packageRelease, .packageConfirmLoaded,
             .androidInstallAPK:
            "shippingbox"
        case .conversationCompact:
            "arrow.down.right.and.arrow.up.left"
        case .screenCapture, .screenReadTree, .screenInteract, .deviceRespring,
             .androidDevices, .androidPair, .androidConnect:
            "iphone"
        case .logRead, .androidLogcat:
            "text.alignleft"
        case .crashList, .crashRead, .crashSymbolicate:
            "exclamationmark.triangle"
        case .memoryList, .memorySave, .memoryDelete:
            "externaldrive"
        case .skillList, .skillRead, .skillSave, .skillRemove:
            "book"
        case .conversationCreate, .conversationSend, .conversationList, .conversationRead,
             .conversationStop:
            "bubble.left.and.bubble.right"
        case .webSearch, .webFetch:
            "globe"
        case .todoList, .todoWrite, .conversationPlan:
            "checklist"
        case .notificationSend:
            "bell"
        case .questionAsk:
            "questionmark.bubble"
        case .runMode:
            "slider.horizontal.3"
        case .feedbackSend, .feedbackRead, .feedbackEdit:
            "exclamationmark.bubble"
        case .templateList, .projectList, .projectCreate, .projectRename, .projectDelete,
             .projectCheckDistribution, .projectSetEnvironment:
            "square.grid.2x2"
        case .toolchainList, .sdkList, .toolchainSetup, .sdkImport, .sdkAnalyzeFramework,
             .androidStatus,
             .sdkReadHeader:
            "gearshape.2"
        }
    }

    /// A tool this build does not know, such as an MCP server's.
    private static let fallback = "wrench.and.screwdriver"
}
