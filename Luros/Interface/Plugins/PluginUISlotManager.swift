import CAppXPC
import Foundation
import LurosCore
import LurosProtocol
import SPIndicator
import UIKit

extension Notification.Name {
    static let lurosPluginUISlotsDidChange = Notification.Name("com.fluoxetine.luros.plugins.ui-slots-changed")
}

/// Safe iOS 16+ SF Symbol lookup using literal names so `check-symbol-availability.py`
/// validates every icon at build time and unknown names gracefully fall back.
enum PluginSafeSymbol {
    static func image(named raw: String?, configuration: UIImage.SymbolConfiguration? = nil) -> UIImage? {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "waveform.path.ecg": return UIImage(systemName: "waveform.path.ecg", withConfiguration: configuration)
        case "gauge": return UIImage(systemName: "gauge", withConfiguration: configuration)
        case "flame": return UIImage(systemName: "flame", withConfiguration: configuration)
        case "bolt": return UIImage(systemName: "bolt", withConfiguration: configuration)
        case "bolt.fill": return UIImage(systemName: "bolt.fill", withConfiguration: configuration)
        case "cpu": return UIImage(systemName: "cpu", withConfiguration: configuration)
        case "memorychip": return UIImage(systemName: "memorychip", withConfiguration: configuration)
        case "shield": return UIImage(systemName: "shield", withConfiguration: configuration)
        case "shield.lefthalf.filled": return UIImage(systemName: "shield.lefthalf.filled", withConfiguration: configuration)
        case "sparkles": return UIImage(systemName: "sparkles", withConfiguration: configuration)
        case "star": return UIImage(systemName: "star", withConfiguration: configuration)
        case "bell": return UIImage(systemName: "bell", withConfiguration: configuration)
        case "hammer": return UIImage(systemName: "hammer", withConfiguration: configuration)
        case "hammer.circle": return UIImage(systemName: "hammer.circle", withConfiguration: configuration)
        case "gearshape": return UIImage(systemName: "gearshape", withConfiguration: configuration)
        case "globe": return UIImage(systemName: "globe", withConfiguration: configuration)
        case "doc.text": return UIImage(systemName: "doc.text", withConfiguration: configuration)
        case "terminal": return UIImage(systemName: "terminal", withConfiguration: configuration)
        case "wand.and.stars": return UIImage(systemName: "wand.and.stars", withConfiguration: configuration)
        case "chart.bar": return UIImage(systemName: "chart.bar", withConfiguration: configuration)
        case "slider.horizontal.3": return UIImage(systemName: "slider.horizontal.3", withConfiguration: configuration)
        case "eye": return UIImage(systemName: "eye", withConfiguration: configuration)
        case "trash": return UIImage(systemName: "trash", withConfiguration: configuration)
        case "arrow.clockwise": return UIImage(systemName: "arrow.clockwise", withConfiguration: configuration)
        case "link": return UIImage(systemName: "link", withConfiguration: configuration)
        case "dot.radiowaves.left.and.right": return UIImage(systemName: "dot.radiowaves.left.and.right", withConfiguration: configuration)
        case "puzzlepiece.extension": return UIImage(systemName: "puzzlepiece.extension", withConfiguration: configuration)
        case "info.circle": return UIImage(systemName: "info.circle", withConfiguration: configuration)
        case "checkmark.circle": return UIImage(systemName: "checkmark.circle", withConfiguration: configuration)
        case "exclamationmark.triangle": return UIImage(systemName: "exclamationmark.triangle", withConfiguration: configuration)
        default: return UIImage(systemName: "cube.transparent", withConfiguration: configuration)
        }
    }

    static func symbolName(for raw: String?) -> String {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed: Set<String> = [
            "waveform.path.ecg", "gauge", "flame", "bolt", "bolt.fill", "cpu", "memorychip",
            "shield", "shield.lefthalf.filled", "sparkles", "star", "bell", "hammer", "hammer.circle",
            "gearshape", "globe", "doc.text", "terminal", "wand.and.stars", "chart.bar",
            "slider.horizontal.3", "eye", "trash", "arrow.clockwise", "link",
            "dot.radiowaves.left.and.right", "puzzlepiece.extension", "info.circle",
            "checkmark.circle", "exclamationmark.triangle",
        ]
        return allowed.contains(key) ? key : "cube.transparent"
    }
}

enum PluginSlotColor {
    static func resolve(_ raw: String?, fallback: UIColor = .tintColor) -> UIColor {
        guard let raw else { return fallback }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "accent", "blue": return .systemBlue
        case "green", "ok": return .systemGreen
        case "orange", "warn", "warning": return .systemOrange
        case "red", "danger", "error": return .systemRed
        case "purple": return .systemPurple
        case "teal", "cyan": return .systemTeal
        case "pink": return .systemPink
        case "gray", "muted": return .secondaryLabel
        default:
            if key.hasPrefix("#"), key.count == 7, let hex = UInt32(key.dropFirst(), radix: 16) {
                let r = CGFloat((hex >> 16) & 0xff) / 255.0
                let g = CGFloat((hex >> 8) & 0xff) / 255.0
                let b = CGFloat(hex & 0xff) / 255.0
                return UIColor(red: r, green: g, blue: b, alpha: 1.0)
            }
            return fallback
        }
    }
}

/// Central main-thread coordinator for all declarative native global UI slots.
///
/// Mirrors `<DataRoot>/Plugins/ui-slots.json` updated by `Luros --plugin-host` (or the
/// in-process fallback engine) and notifies live views whenever slots change.
@MainActor
final class PluginUISlotManager {
    static let shared = PluginUISlotManager()

    private(set) var snapshot: PluginUISlotsSnapshot = .empty
    private var started = false
    private var darwinToken: Int32 = 0
    private var observingDarwin = false
    private var lastHandledPresentID: String?

    private init() {}

    func start() {
        guard !started else {
            refreshFromDisk()
            return
        }
        started = true
        PluginGlobalUIEngine.shared.start()
        refreshFromDisk()

        var token: Int32 = 0
        if notify_register_dispatch(PluginPaths.uiSlotsNotification, &token, DispatchQueue.main, { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshFromDisk()
            }
        }) == NOTIFY_STATUS_OK {
            darwinToken = token
            observingDarwin = true
        }

        NotificationCenter.default.addObserver(
            forName: .lurosPluginsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshFromDisk()
            }
        }
    }

    func refreshFromDisk() {
        let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-slots.json")
        let next: PluginUISlotsSnapshot
        // persisted-read: transient live mirror written by the plugin host; never written back here.
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PluginUISlotsSnapshot.self, from: data)
        {
            next = decoded
        } else {
            next = .empty
        }

        if next != snapshot {
            snapshot = next
            NotificationCenter.default.post(name: .lurosPluginUISlotsDidChange, object: nil)
        }

        if let directive = next.latestPresent,
           directive.id != lastHandledPresentID,
           Date().timeIntervalSince1970 - directive.timestamp <= 10.0
        {
            lastHandledPresentID = directive.id
            handlePresentDirective(directive)
        }
    }

    /// Applies plugin menu mutations (`hide`, `rename`, `add`) to a list of `UIMenuElement`.
    func applyMenuMutations(
        slot: String,
        to baseItems: [UIMenuElement],
        from presenter: UIViewController?,
        contextPayload: [String: JSONValue] = [:]
    ) -> [UIMenuElement] {
        let mutations = snapshot.menuMutations.filter { $0.slot == slot }
        guard !mutations.isEmpty else { return baseItems }

        let hiddenTargets = Set(
            mutations
                .filter { $0.operation == "hide" }
                .compactMap { $0.target?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        var renameMap: [String: String] = [:]
        for mut in mutations where mut.operation == "rename" {
            if let target = mut.target?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let title = mut.title, !title.isEmpty
            {
                renameMap[target] = title
            }
        }

        var result: [UIMenuElement] = []
        for element in baseItems {
            let key = element.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if hiddenTargets.contains(key) { continue }
            if let action = element as? UIKit.UIAction, let renamed = renameMap[key] {
                action.title = renamed
            }
            result.append(element)
        }

        let additions = mutations.filter { $0.operation == "add" }
        for add in additions {
            guard let title = add.title, !title.isEmpty else { continue }
            let attrs: UIMenuElement.Attributes = add.destructive ? [.destructive] : []
            let action = UIKit.UIAction(
                title: title,
                image: PluginSafeSymbol.image(named: add.symbol),
                attributes: attrs
            ) { [weak presenter] _ in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: add.pluginID,
                        surface: "menu",
                        targetID: add.mutationID,
                        payload: .object(contextPayload),
                        from: presenter
                    )
                }
            }
            result.append(action)
        }
        return result
    }

    /// Builds plugin-contributed actions for `MessageActionSheet` (`slot == "message.actions"`).
    func messageSheetActions(
        for message: ChatMessage,
        from presenter: UIViewController?
    ) -> [MessageActionSheet.Action] {
        let additions = snapshot.menuMutations.filter { $0.slot == "message.actions" && $0.operation == "add" }
        return additions.compactMap { add in
            guard let title = add.title, !title.isEmpty else { return nil }
            return MessageActionSheet.Action(
                title: title,
                subtitle: nil,
                symbol: PluginSafeSymbol.symbolName(for: add.symbol),
                destructive: add.destructive,
                enabled: true
            ) { [weak presenter] in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: add.pluginID,
                        surface: "menu",
                        targetID: add.mutationID,
                        payload: .object([
                            "messageID": .string(message.id.uuidString),
                            "text": .string(message.text),
                            "isUser": .bool(message.role == .user),
                        ]),
                        from: presenter
                    )
                }
            }
        }
    }

    func performSlotAction(
        pluginID: String,
        surface: String,
        targetID: String,
        payload: JSONValue = .object([:]),
        from presenter: UIViewController? = nil
    ) async {
        do {
            let response = try await PluginHostClient.shared.invokeUISlot(
                pluginID: pluginID,
                surface: surface,
                targetID: targetID,
                payload: payload
            )
            applyActionResponse(response, pluginID: pluginID, from: presenter ?? Self.topViewController())
        } catch {
            SPIndicator.present(
                title: String(localized: "Plugin Error"),
                message: error.localizedDescription,
                preset: .error,
                haptic: .error
            )
        }
    }

    private func applyActionResponse(
        _ response: PluginUIActionResponse,
        pluginID: String,
        from presenter: UIViewController?
    ) {
        if let prompt = response.sendPrompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
        }
        if response.openPanel == true,
           let record = PluginStore.shared.pluginRecord(id: pluginID),
           let presenter
        {
            let panel = PluginWebPanelController(record: record) { prompt in
                NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
            }
            presenter.presentPageAsFormSheet(panel)
            return
        }
        if let message = response.message, !message.isEmpty {
            if let title = response.title, !title.isEmpty, let presenter {
                let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default))
                presenter.present(alert, animated: true)
            } else {
                SPIndicator.present(
                    title: response.title ?? PluginStore.shared.pluginRecord(id: pluginID)?.manifest.localizedName() ?? String(localized: "Plugins"),
                    message: message,
                    preset: .done,
                    haptic: .success
                )
            }
        }
    }

    private func handlePresentDirective(_ directive: PluginUIPresentDirective) {
        let presenter = Self.topViewController()
        switch directive.kind {
        case "panel":
            if let record = PluginStore.shared.pluginRecord(id: directive.pluginID), let presenter {
                let panel = PluginWebPanelController(record: record) { prompt in
                    NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
                }
                presenter.presentPageAsFormSheet(panel)
            }
        case "alert":
            if let presenter {
                let alert = UIAlertController(
                    title: directive.title ?? PluginStore.shared.pluginRecord(id: directive.pluginID)?.manifest.localizedName(),
                    message: directive.message,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default))
                presenter.present(alert, animated: true)
            }
        default:
            SPIndicator.present(
                title: directive.title ?? PluginStore.shared.pluginRecord(id: directive.pluginID)?.manifest.localizedName() ?? String(localized: "Plugins"),
                message: directive.message,
                preset: .done,
                haptic: .success
            )
        }
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

/// Native ring / badge / icon control rendered inside `ComposerModelBar` beside the context ring.
final class PluginComposerSlotButton: UIControl {
    let item: PluginComposerSlotItem
    var tapAction: () -> Void = {}

    private let ring = ProgressRing()
    private let textLabel = UILabel()
    private let iconView = UIImageView()

    init(item: PluginComposerSlotItem) {
        self.item = item
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = item.title
        accessibilityValue = item.text

        addTarget(self, action: #selector(handleTap), for: .touchUpInside)

        switch item.kind {
        case "badge":
            backgroundColor = PluginSlotColor.resolve(item.color).withAlphaComponent(0.14)
            layer.cornerRadius = 11
            layer.cornerCurve = .continuous
            layer.borderWidth = 1.0 / UIScreen.main.scale
            layer.borderColor = PluginSlotColor.resolve(item.color).withAlphaComponent(0.35).cgColor

            textLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            textLabel.textColor = PluginSlotColor.resolve(item.color)
            textLabel.textAlignment = .center
            textLabel.text = item.text ?? item.title
            textLabel.isUserInteractionEnabled = false
            addSubview(textLabel)

        case "icon":
            iconView.image = PluginSafeSymbol.image(
                named: item.symbol,
                configuration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            )?.withRenderingMode(.alwaysTemplate)
            iconView.tintColor = PluginSlotColor.resolve(item.color, fallback: .secondaryLabel)
            iconView.contentMode = .scaleAspectFit
            iconView.isUserInteractionEnabled = false
            addSubview(iconView)

        default: // "ring"
            let tint = PluginSlotColor.resolve(item.color)
            ring.isUserInteractionEnabled = false
            ring.tintColor = tint
            ring.set(.progress(max(0, min(1, item.progress ?? 0))), animated: false)
            addSubview(ring)

            textLabel.font = .monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
            textLabel.textColor = tint
            textLabel.textAlignment = .center
            textLabel.adjustsFontSizeToFitWidth = true
            textLabel.minimumScaleFactor = 0.6
            textLabel.text = item.text ?? "\(Int(round(max(0, min(1, item.progress ?? 0)) * 100)))"
            textLabel.isUserInteractionEnabled = false
            addSubview(textLabel)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(item:)")
    }

    var preferredSize: CGSize {
        switch item.kind {
        case "badge":
            let textSize = textLabel.sizeThatFits(CGSize(width: 96, height: 22))
            return CGSize(width: min(max(34, ceil(textSize.width) + 14), 96), height: 22)
        default:
            return CGSize(width: ContextUsageButton.size, height: ContextUsageButton.size)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        switch item.kind {
        case "badge":
            textLabel.frame = bounds.insetBy(dx: 6, dy: 0)
        case "icon":
            iconView.frame = bounds.insetBy(dx: 2, dy: 2)
        default:
            ring.frame = bounds
            textLabel.frame = bounds.insetBy(dx: 3, dy: 3)
        }
    }

    @objc private func handleTap() {
        tapAction()
    }
}

/// Global top status banner displayed inside chat when any enabled plugin registers a banner.
final class PluginGlobalBannerView: UIView {
    var onAction: ((PluginBannerItem) -> Void)?

    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private var currentItem: PluginBannerItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1.0 / UIScreen.main.scale

        titleLabel.font = .preferredFont(forTextStyle: .footnote).withTraits(.traitBold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 1

        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 2

        let textStack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        actionButton.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.addTarget(self, action: #selector(actionTapped), for: .touchUpInside)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(textStack)
        stack.addArrangedSubview(actionButton)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func configure(with item: PluginBannerItem?) {
        currentItem = item
        guard let item else {
            isHidden = true
            return
        }
        isHidden = false
        let tint = PluginSlotColor.resolve(item.color)
        backgroundColor = tint.withAlphaComponent(0.14)
        layer.borderColor = tint.withAlphaComponent(0.35).cgColor
        titleLabel.text = item.title
        titleLabel.textColor = tint
        detailLabel.text = item.detail
        detailLabel.isHidden = (item.detail ?? "").isEmpty
        if let actionTitle = item.actionTitle, !actionTitle.isEmpty {
            actionButton.setTitle(actionTitle, for: .normal)
            actionButton.tintColor = tint
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    @objc private func actionTapped() {
        guard let item = currentItem else { return }
        onAction?(item)
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
