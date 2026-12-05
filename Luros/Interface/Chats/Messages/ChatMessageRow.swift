import ListViewKit
import Litext
import MarkdownView
import UIKit

/// User messages use FlowDown's trailing, accent-tinted bubble geometry.
/// Assistant text uses MarkdownView, with received images in an album below it.
/// Laid out left to right and mirrored right to left, where the bubble
/// and its attachments sit on the left.
final class ChatMessageRow: ListRowView {
    static let horizontalPadding: CGFloat = 20
    /// The widest a row's content gets: the composer's card at its widest
    /// (750 pt less its 10 pt gap each side), so text lines up with it. The
    /// list spans the page's safe area side to side, so the margins beside
    /// the content still scroll.
    static let readableWidth: CGFloat = 730

    /// A row's insets at `width`: the padding, or more to centre the content
    /// in the readable width.
    static func insets(for width: CGFloat) -> UIEdgeInsets {
        let side = max(horizontalPadding, ((width - readableWidth) / 2).rounded(.down))
        return UIEdgeInsets(
            top: ChatMarkdownView.blockSpacing / 2,
            left: side,
            bottom: ChatMarkdownView.blockSpacing / 2,
            right: side,
        )
    }

    private static let userContentPadding: CGFloat = 20
    private static let textPadding: CGFloat = 12
    /// Between the sender line and what it is over.
    private static let senderSpacing: CGFloat = 4

    private let bubble = MessageAccentGradientView()
    /// Over a message another conversation's agent sent: which one. A
    /// label, so VoiceOver reads it before the message.
    private let senderLabel = UILabel()
    /// The message this row shows: only a change to it animates, never the
    /// row taking another message out of the pool.
    private var shownID: UUID?
    /// The text and text size it last drew. A row is shown again on every
    /// event of the turn it belongs to, and giving a label an attributed
    /// string it already holds costs the layout of it.
    private var shownText: String?
    private var shownTextSize: CGFloat?
    private let label = TextLabelView()
    /// The element VoiceOver reads a message by: where the chat's "Your
    /// Messages" rotor puts the cursor.
    var spokenElement: UIView { label }
    private let markdownView = ChatMarkdownView()
    private var markdownText: String?
    private var requestedMarkdown: MarkdownContent?
    /// The height of the last applied document at its layout width.
    private var publishedDocumentHeight: CGSize?
    /// The list used the last drawn height while the next document was pending.
    private var estimatedDocumentHeight: CGSize?
    /// A streaming reply was laid out at a new height: the list measures this
    /// row again instead of laying the whole document out itself.
    var onDocumentHeightChange: (() -> Void)?
    /// The reply has finished, but its last text is still fading in.
    private var finishesStreamWhenStill = false
    private var revealObservation: NSKeyValueObservation?
    private let attachmentsView = MessageAttachmentsView()
    /// The line under the message (`MessageFooterView`).
    private let footer = MessageFooterView()
    private var showsFooter = false
    /// Between what the message shows and the line under it.
    private static let footerSpacing: CGFloat = 4
    var onCopy: (() -> Void)? {
        get { footer.onCopy }
        set { footer.onCopy = newValue }
    }

    var onRewind: (() -> Void)? {
        get { footer.onRewind }
        set { footer.onRewind = newValue }
    }

    var onMore: (() -> Void)? {
        get { footer.onMore }
        set { footer.onMore = newValue }
    }

    /// Copy said Copied, under this message.
    func showCopied() {
        footer.showCopied()
    }
    var attachmentHeightLimit: CGFloat = 0 {
        didSet {
            if attachmentHeightLimit != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// The screen's, the one `height(for:…)` was given, rather than the
    /// row's own traits, which a row not yet in its window may not have:
    /// the row lays its images out at the height it was measured at.
    var displayScale: CGFloat = 0 {
        didSet {
            if displayScale != oldValue {
                setNeedsLayout()
            }
        }
    }

    private var attachments: [ComposerAttachment] = []
    private var isUser = false
    private static let sizingMarkdown = ChatMarkdownView()
    private static let sizingLabel = TextLabelView()
    var onAttachmentLayoutChanged: (() -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    var onPreviewImages: (([ComposerAttachment], UUID) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Selection handles extend beyond a transcript row.
        clipsToBounds = false
        bubble.layer.cornerRadius = 12
        bubble.layer.cornerCurve = .continuous
        bubble.clipsToBounds = true
        bubble.isHidden = true
        addSubview(bubble)
        senderLabel.font = Self.senderFont
        senderLabel.adjustsFontForContentSizeCategory = true
        senderLabel.textColor = .secondaryLabel
        senderLabel.textAlignment = .right
        senderLabel.lineBreakMode = .byTruncatingTail
        senderLabel.isHidden = true
        addSubview(senderLabel)
        label.isSelectable = true
        label.delegate = self
        label.isAccessibilityElement = true
        addSubview(label)
        addSubview(markdownView)
        markdownView.onDocumentApplied = { [weak self] in self?.setNeedsLayout() }
        markdownView.linkHandler = { [weak self] link, _, _ in
            let url: URL? = switch link {
            case let .url(value): value
            case let .string(value): URL(string: value)
            }
            guard let url else { return }
            // an lurosdev:// link opens its conversation in place
            if LurosLinkRouter.open(url, in: self?.window?.windowScene) {
                return
            }
            if ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                UIApplication.shared.open(url)
            }
        }
        attachmentsView.onPreview = { [weak self] item in self?.onPreview?(item) }
        attachmentsView.onPreviewImages = { [weak self] items, selectedID in self?.onPreviewImages?(items, selectedID) }
        attachmentsView.onSizeChange = { [weak self] in self?.onAttachmentLayoutChanged?() }
        addSubview(attachmentsView)
        footer.isHidden = true
        addSubview(footer)
        revealObservation = markdownView.streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            // Called while the label is still taking its animation down.
            DispatchQueue.main.async { [weak self] in
                guard let self, finishesStreamWhenStill, !markdownView.streamLabel.isAnimating else { return }
                finishStream()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        label.clearSelection()
        label.attributedText = NSAttributedString()
        label.accessibilityLabel = nil
        bubble.isHidden = true
        bubble.showsConversationBorder = false
        senderLabel.text = nil
        senderLabel.isHidden = true
        shownID = nil
        shownText = nil
        shownTextSize = nil
        finishesStreamWhenStill = false
        markdownView.reset()
        markdownView.isStreaming = false
        markdownView.streamIdentity = nil
        markdownText = nil
        requestedMarkdown = nil
        publishedDocumentHeight = nil
        estimatedDocumentHeight = nil
        onDocumentHeightChange = nil
        attachments = []
        attachmentsView.show([], trailing: false, animated: false)
        onAttachmentLayoutChanged = nil
        onPreview = nil
        onPreviewImages = nil
        footer.reset()
        footer.isHidden = true
        showsFooter = false
    }

    func show(_ message: ChatMessage, isStreaming: Bool = false) {
        let isSameMessage = shownID == message.id
        if !isSameMessage || message.text.isEmpty {
            publishedDocumentHeight = nil
            estimatedDocumentHeight = nil
        }
        isUser = message.role == .user
        if isUser {
            let textSize = Self.font.pointSize
            if shownText != message.text || shownTextSize != textSize {
                shownText = message.text
                shownTextSize = textSize
                label.attributedText = Self.attributedText(message.text)
            }
            label.accessibilityLabel = message.text
        }
        // A message the run has not taken yet waits faded, and settles in
        // place once it does.
        let waiting = isUser && message.isQueued
        let alpha: CGFloat = waiting ? 0.5 : 1
        if bubble.alpha != alpha {
            let fade = { [self] in
                bubble.alpha = alpha
                label.alpha = alpha
            }
            if isSameMessage, window != nil, !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.25, animations: fade)
            } else {
                fade()
            }
        }
        shownID = message.id
        label.accessibilityValue = waiting ? String(localized: "Waiting to Send") : nil
        bubble.isHidden = !isUser || message.text.isEmpty
        bubble.showsConversationBorder = isUser && message.sender != nil
        senderLabel.text = isUser ? message.sender : nil
        senderLabel.isHidden = senderLabel.text == nil
        senderLabel.alpha = alpha
        label.isHidden = message.role != .user
        markdownView.isHidden = message.role == .user
        if message.role == .assistant {
            let firstFill = markdownView.streamIdentity != AnyHashable(message.id)
            if firstFill {
                finishesStreamWhenStill = false
            }
            markdownView.streamIdentity = message.id
            let animates = !UIAccessibility.isReduceMotionEnabled
            // The update that ends a reply often brings its last chunk too.
            // Turning streaming off now would show that chunk and the text
            // still fading at once, so it stays on until the label is still.
            if !isStreaming, animates, !firstFill, markdownView.isStreaming {
                finishesStreamWhenStill = true
            } else {
                finishesStreamWhenStill = false
                markdownView.isStreaming = isStreaming && animates
            }
            if firstFill || markdownText != message.text {
                ChatPerformance.measure("markdown") {
                    let content = ChatRowHeights.document(id: message.id, text: message.text, theme: markdownView.theme)
                    requestedMarkdown = content
                    markdownText = message.text
                    if firstFill || !markdownView.isStreaming {
                        markdownView.setContentImmediately(content)
                    } else {
                        markdownView.setContent(content)
                    }
                }
            }
            if finishesStreamWhenStill, !markdownView.streamLabel.isAnimating {
                finishStream()
            }
        }
        attachments = message.attachments
        attachmentsView.show(attachments, trailing: isUser, animated: isSameMessage)
        showsFooter = MessageFooterView.shows(message)
        footer.isHidden = !showsFooter
        if showsFooter {
            footer.show(message)
        }
        setNeedsLayout()
    }

    private func finishStream() {
        finishesStreamWhenStill = false
        markdownView.isStreaming = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = bounds.inset(by: Self.insets(for: bounds.width))
        let hasText = isUser ? label.attributedText.length > 0 : markdownText?.isEmpty == false
        let available = Self.textWidth(for: bounds.width, user: true)
        // The label measures itself as `height(for:)` measures it.
        let textSize = isUser && hasText ? label.sizeThatFits(CGSize(width: available, height: 0)) : nil
        let documentWidth = isUser ? Self.bubbleWidth(textSize: textSize, available: available) : 350
        let attachmentWidth = isUser ? available + Self.textPadding * 2 : content.width
        attachmentsView.documentWidthLimit = documentWidth
        attachmentsView.previewHeightLimit = attachmentHeightLimit
        attachmentsView.displayScale = displayScale
        let attachmentHeight = MessageAttachmentsView.height(
            for: attachments,
            width: attachmentWidth,
            documentWidthLimit: documentWidth,
            maximumPreviewHeight: attachmentHeightLimit,
            displayScale: displayScale,
        )
        let gap = hasText && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let footerHeight = showsFooter ? MessageFooterView.height + Self.footerSpacing : 0
        if isUser {
            let textHeight = textSize.map { ceil($0.height) + Self.textPadding * 2 } ?? 0
            let width = documentWidth
            let senderHeight = senderLabel.isHidden ? 0 : Self.senderHeight
            // over the bubble, at its trailing edge
            senderLabel.textAlignment = laysOutRightToLeft ? .left : .right
            senderLabel.frame = CGRect(
                x: content.minX,
                y: content.minY,
                width: content.width,
                height: ceil(Self.senderFont.lineHeight),
            )
            let top = content.minY + senderHeight
            attachmentsView.frame = directionalFrame(CGRect(
                x: content.maxX - attachmentWidth,
                y: top,
                width: attachmentWidth,
                height: attachmentHeight,
            ))
            bubble.frame = directionalFrame(CGRect(
                x: content.maxX - width,
                y: top + attachmentHeight + gap,
                width: width,
                height: textHeight,
            ))
            label.frame = bubble.frame.insetBy(dx: Self.textPadding, dy: Self.textPadding)
            if showsFooter {
                // under the bubble, at its trailing edge
                let footerWidth = min(footer.contentWidth, content.width)
                footer.frame = directionalFrame(CGRect(
                    x: content.maxX - footerWidth,
                    y: top + attachmentHeight + gap + textHeight + Self.footerSpacing,
                    width: footerWidth,
                    height: MessageFooterView.height,
                ))
            }
        } else {
            let textHeight = hasText ? max(0, content.height - attachmentHeight - gap - footerHeight) : 0
            markdownView.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: textHeight)
            markdownView.trackedScrollView = superview as? UIScrollView
            publishDocumentHeight()
            attachmentsView.frame = CGRect(
                x: content.minX,
                y: content.minY + textHeight + gap,
                width: content.width,
                height: attachmentHeight,
            )
            if showsFooter {
                // under the reply, at its leading edge
                let footerWidth = min(footer.contentWidth, content.width)
                footer.frame = directionalFrame(CGRect(
                    x: content.minX,
                    y: content.minY + textHeight + gap + attachmentHeight + Self.footerSpacing,
                    width: footerWidth,
                    height: MessageFooterView.height,
                ))
            }
        }
    }

    /// Publish the exact version the renderer applied. The next chunk can be
    /// waiting in the renderer even after the list receives its new text.
    private func publishDocumentHeight() {
        let width = markdownView.bounds.width
        guard width > 1, let text = markdownText, !text.isEmpty, let id = shownID,
              markdownView.content === requestedMarkdown
        else { return }
        let height: CGFloat
        if let cached = ChatRowHeights.height(id: id, text: text, width: width) {
            height = cached
        } else {
            height = ChatPerformance.measure("document") {
                markdownView.boundingSize(for: width).height
            }
            guard height.isFinite, height >= 0 else { return }
            ChatRowHeights.store(height, id: id, text: text, width: width)
        }
        publishedDocumentHeight = CGSize(width: width, height: height)
        if let estimate = estimatedDocumentHeight {
            estimatedDocumentHeight = nil
            if estimate.width == width, ceil(estimate.height) != ceil(height) {
                onDocumentHeightChange?()
            }
        }
    }

    /// A row recycled before its pending document arrives must not leave an
    /// estimated height behind in the list's layout cache.
    @objc dynamic func discardEstimatedHeight() {
        guard estimatedDocumentHeight != nil else { return }
        estimatedDocumentHeight = nil
        onDocumentHeightChange?()
    }

    /// While the reader scrolls, reuse the displayed height until the latest
    /// document is applied. Cold rows and new widths still measure exactly.
    private func liveDocumentHeight(for message: ChatMessage, width: CGFloat) -> CGFloat? {
        guard shownID == message.id, markdownView.isStreaming,
              let measurement = publishedDocumentHeight, measurement.width == width
        else { return nil }
        estimatedDocumentHeight = measurement
        return measurement.height
    }

    static func height(
        for message: ChatMessage,
        width: CGFloat,
        maximumAttachmentHeight: CGFloat,
        displayScale: CGFloat,
        mountedRow: ChatMessageRow?,
    ) -> CGFloat {
        let user = message.role == .user
        let available = textWidth(for: width, user: user)
        let userTextSize = user && !message.text.isEmpty ? textSize(message.text, width: available) : nil
        let textHeight: CGFloat
        if message.text.isEmpty {
            textHeight = 0
        } else if let userTextSize {
            textHeight = ceil(userTextSize.height) + textPadding * 2
        } else if let document = ChatRowHeights.height(id: message.id, text: message.text, width: available) {
            textHeight = ceil(document)
        } else if let current = mountedRow?.liveDocumentHeight(for: message, width: available) {
            textHeight = ceil(current)
        } else {
            let document = ChatPerformance.measure("height") { () -> CGFloat in
                let content = ChatRowHeights.document(id: message.id, text: message.text, theme: sizingMarkdown.theme)
                if sizingMarkdown.content !== content {
                    sizingMarkdown.setContentImmediately(content)
                }
                return sizingMarkdown.boundingSize(for: available).height
            }
            ChatRowHeights.store(document, id: message.id, text: message.text, width: available)
            textHeight = ceil(document)
        }
        let insets = Self.insets(for: width)
        let contentWidth = max(1, width - insets.left - insets.right)
        let attachmentWidth = user ? available + textPadding * 2 : contentWidth
        let documentWidth = user ? bubbleWidth(textSize: userTextSize, available: available) : 350
        let attachmentHeight = MessageAttachmentsView.height(
            for: message.attachments,
            width: attachmentWidth,
            documentWidthLimit: documentWidth,
            maximumPreviewHeight: maximumAttachmentHeight,
            displayScale: displayScale,
        )
        let gap = textHeight > 0 && attachmentHeight > 0 ? ChatMarkdownView.blockSpacing : 0
        let senderHeight = user && message.sender != nil ? Self.senderHeight : 0
        let footerHeight = MessageFooterView.shows(message) ? MessageFooterView.height + footerSpacing : 0
        return senderHeight + textHeight + attachmentHeight + gap + footerHeight + insets.top + insets.bottom
    }

    private static var senderFont: UIFont {
        .preferredFont(forTextStyle: .footnote)
    }

    /// The sender line and the space under it.
    private static var senderHeight: CGFloat {
        ceil(senderFont.lineHeight) + senderSpacing
    }

    /// A bubble fits its text; one with no text leaves its attachments the full width.
    private static func bubbleWidth(textSize: CGSize?, available: CGFloat) -> CGFloat {
        (textSize.map { ceil($0.width) } ?? available) + textPadding * 2
    }

    private static func textWidth(for width: CGFloat, user: Bool) -> CGFloat {
        let insets = Self.insets(for: width)
        let available = width - insets.left - insets.right
        return max(user ? min(800, available - userContentPadding * 2) - textPadding * 2 : available, 1)
    }

    /// Measured by Litext, which draws the text with CoreText and pins its first
    /// line to the top of the label. TextKit's `boundingRect` gives shorter
    /// lines wherever a fallback font brings a taller ascent and descent, as
    /// PingFang does for Chinese, and the text then sat low in its bubble.
    private static func textSize(_ text: String, width: CGFloat) -> CGSize {
        sizingLabel.attributedText = attributedText(text)
        return sizingLabel.sizeThatFits(CGSize(width: width, height: 0))
    }

    private static func attributedText(_ text: String) -> NSAttributedString {
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
        // A message that names a command says so, in the colour the box it was
        // written in used: the `/name` only, and only when the name is one the
        // app knows — a message about `/private/var` is an ordinary message.
        guard let command = ComposerCommandTable.shared.leading(in: text),
              command.nameRange.location + command.nameRange.length <= string.length
        else { return string }
        let styled = NSMutableAttributedString(attributedString: string)
        styled.addAttributes(ComposerCommandStyle.attributes(font: font), range: command.nameRange)
        return styled
    }

    private static var font: UIFont {
        .preferredFont(forTextStyle: .body)
    }
}

extension ChatMessageRow: TextLabelViewDelegate {
    func textLabelView(
        _ label: TextLabelView,
        editMenuForSelection selection: NSRange,
        suggestedActions: [UIMenuElement],
    ) -> UIMenu? {
        ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
    }
}
