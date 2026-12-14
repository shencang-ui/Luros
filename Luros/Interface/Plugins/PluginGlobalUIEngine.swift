import CAppXPC
import Foundation
import LurosCore
import LurosProtocol
import ObjectiveC.runtime
import UIKit

/// Universal UIKit engine that brings plugin extensibility to EVERY screen in Luros:
/// - Global `UIViewController` lifecycle tracking + live view-tree export (`ui-tree.json`)
/// - Universal navigation bar item injection & menu mutation across any screen
/// - Cross-screen draggable window overlays (`ring`, `pill`, `button`, `html`)
/// - Reversible declarative view-tree patching (`setText`, `setColor`, `hide`, `inject`, `addTableRow`)
/// - App-wide theme token overrides (`accentColor`, `navBarTint`, `pageBackground`)
@MainActor
final class PluginGlobalUIEngine {
    static let shared = PluginGlobalUIEngine()

    private final class OriginalViewState {
        var text: String?
        var hasText = false
        var textColor: UIColor?
        var hasTextColor = false
        var tintColor: UIColor?
        var hasTintColor = false
        var backgroundColor: UIColor?
        var hasBackgroundColor = false
        var isHidden: Bool?
    }

    private final class OriginalFooterState {
        let footerView: UIView?
        init(footerView: UIView?) { self.footerView = footerView }
    }

    private var started = false
    private let trackedControllers = NSHashTable<UIViewController>.weakObjects()
    private let originalViewStates = NSMapTable<UIView, OriginalViewState>.weakToStrongObjects()
    private let originalFooters = NSMapTable<UITableView, OriginalFooterState>.weakToStrongObjects()
    private let originalBarMenus = NSMapTable<UIBarButtonItem, UIMenu>.weakToStrongObjects()
    private weak var topController: UIViewController?
    private weak var overlayHost: PluginOverlayHostView?
    private var savedOverlayCenters: [String: CGPoint] = [:]
    private var originalWindowTint: UIColor?
    private var capturedOriginalWindowTint = false
    private var exportPending = false
    private var lastExportedAt: TimeInterval = 0

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        UIViewController.installPluginGlobalLifecycleHooks()
        PluginAppExecutorClient.shared.start()
        PluginNativeExecutor.shared.onEvent = { pluginID, subID, payload in
            if PluginAppExecutorClient.shared.isConnected {
                PluginAppExecutorClient.shared.pushEvent(pluginID: pluginID, subID: subID, payload: payload)
            } else {
                PluginRuntimeEngine.shared.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload)
            }
        }
        PluginNativeExecutor.shared.createCustomObject = { name in
            switch name {
            case "SettingsViewController": return SettingsViewController()
            case "ChatPreferencesController": return ChatPreferencesController()
            case "DesktopPetController": return DesktopPetController()
            case "ModelProvidersController": return ModelProvidersController()
            case "DefaultModelsController": return DefaultModelsController()
            case "PermissionModeController": return PermissionModeController()
            case "PromptInjectionController": return PromptInjectionController()
            case "MemoriesController": return MemoriesController()
            case "SkillsController": return SkillsController()
            case "PluginsController": return PluginsController()
            case "ToolchainController": return ToolchainController()
            case "SDKListController": return SDKListController()
            case "DevelopmentToolController": return DevelopmentToolController()
            case "AppsController": return AppsController()
            case "TemplatesController": return TemplatesController()
            case "StorageController": return StorageController()
            case "ChannelController": return ChannelController()
            case "GitSettingsController": return GitSettingsController()
            case "AboutViewController": return AboutViewController()
            default: return nil
            }
        }
        PluginStore.shared.onNativeRestore = { pluginID in
            Task { @MainActor in
                if let pluginID {
                    PluginNativeExecutor.shared.restore(pluginID: pluginID)
                } else {
                    PluginNativeExecutor.shared.restoreAll()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .lurosPluginUISlotsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reapplyAll()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reapplyAll()
                self?.scheduleTreeExport(force: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.reapplyAll()
            self?.scheduleTreeExport(force: true)
        }
    }

    func handleViewWillAppear(_ controller: UIViewController) {
        guard Self.isAppScreen(controller) else { return }
        trackedControllers.add(controller)
        let snapshot = PluginUISlotManager.shared.snapshot
        let screen = Self.screenName(for: controller)
        applyNavBarItems(snapshot.navbarItems, screen: screen, to: controller)
        applyUniversalNavMenus(snapshot.menuMutations, screen: screen, to: controller)
    }

    func handleViewDidAppear(_ controller: UIViewController) {
        guard Self.isAppScreen(controller) else { return }
        trackedControllers.add(controller)
        topController = controller
        let snapshot = PluginUISlotManager.shared.snapshot
        applySlots(snapshot, to: controller)
        applyOverlays(snapshot)
        applyTheme(snapshot)
        scheduleTreeExport(force: false)
    }

    func reapplyAll() {
        let snapshot = PluginUISlotManager.shared.snapshot
        PluginNativeExecutor.shared.sweepRestores()
        restoreAllPatchedViews()
        restoreAllPatchedFooters()
        restoreAllPatchedBarMenus()

        for controller in trackedControllers.allObjects {
            guard controller.viewIfLoaded != nil else { continue }
            applySlots(snapshot, to: controller)
        }
        applyOverlays(snapshot)
        applyTheme(snapshot)
    }

    // MARK: - Screen Matching & Naming

    static func screenName(for controller: UIViewController) -> String {
        let full = NSStringFromClass(type(of: controller))
        if let dot = full.lastIndex(of: ".") {
            return String(full[full.index(after: dot)...])
        }
        return full
    }

    static func isAppScreen(_ controller: UIViewController) -> Bool {
        if controller is UINavigationController
            || controller is UITabBarController
            || controller is UISplitViewController
            || controller is UIAlertController
            || controller is UIActivityViewController
            || controller is UIPageViewController
        {
            return false
        }
        let name = screenName(for: controller)
        if name.hasPrefix("_") || name.hasPrefix("UI") || name.hasPrefix("SF") || name.hasPrefix("WK")
            || name.hasPrefix("QL") || name.hasPrefix("AV") || name.hasPrefix("PK")
            || name.hasPrefix("CN") || name.hasPrefix("MF")
        {
            return false
        }
        return true
    }

    static func screenMatches(pattern rawPattern: String, screen: String) -> Bool {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "*" { return true }
        let target = screen.lowercased()
        for part in trimmed.split(separator: ",") {
            let p = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if p.isEmpty || p == "*" { return true }
            if p.hasPrefix("*"), p.hasSuffix("*"), p.count > 2 {
                let needle = String(p.dropFirst().dropLast())
                if target.contains(needle) { return true }
            } else if p.hasPrefix("*") {
                if target.hasSuffix(String(p.dropFirst())) { return true }
            } else if p.hasSuffix("*") {
                if target.hasPrefix(String(p.dropLast())) { return true }
            } else if target == p {
                return true
            }
        }
        return false
    }

    // MARK: - Per-Screen Application (NavBar + View Patches)

    private func applySlots(_ snapshot: PluginUISlotsSnapshot, to controller: UIViewController) {
        let screen = Self.screenName(for: controller)
        applyNavBarItems(snapshot.navbarItems, screen: screen, to: controller)
        applyUniversalNavMenus(snapshot.menuMutations, screen: screen, to: controller)
        applyViewPatches(snapshot.viewPatches, screen: screen, to: controller)
    }

    private func applyUniversalNavMenus(
        _ allMutations: [PluginMenuSlotMutation],
        screen: String,
        to controller: UIViewController
    ) {
        let navSlot = "nav:\(screen)"
        let hasUniversal = allMutations.contains {
            $0.slot == "*" || $0.slot.caseInsensitiveCompare(navSlot) == .orderedSame
        }
        guard hasUniversal else { return }

        let allItems = (controller.navigationItem.rightBarButtonItems ?? [])
            + (controller.navigationItem.leftBarButtonItems ?? [])
        for item in allItems where !(item is PluginInjectedBarButtonItem) {
            guard let existingMenu = item.menu else { continue }
            if originalBarMenus.object(forKey: item) == nil {
                originalBarMenus.setObject(existingMenu, forKey: item)
            }
            let base = originalBarMenus.object(forKey: item) ?? existingMenu
            let payload: [String: JSONValue] = ["screen": .string(screen)]
            var merged = PluginUISlotManager.shared.applyMenuMutations(
                slot: "*",
                to: base.children,
                from: controller,
                contextPayload: payload
            )
            merged = PluginUISlotManager.shared.applyMenuMutations(
                slot: navSlot,
                to: merged,
                from: controller,
                contextPayload: payload
            )
            item.menu = UIMenu(title: base.title, children: merged)
        }
    }

    private func restoreAllPatchedBarMenus() {
        let enumerator = originalBarMenus.keyEnumerator()
        var pairs: [(UIBarButtonItem, UIMenu)] = []
        while let item = enumerator.nextObject() as? UIBarButtonItem {
            if let menu = originalBarMenus.object(forKey: item) {
                pairs.append((item, menu))
            }
        }
        for (item, menu) in pairs {
            item.menu = menu
        }
        originalBarMenus.removeAllObjects()
    }

    private func applyNavBarItems(
        _ allItems: [PluginNavBarItem],
        screen: String,
        to controller: UIViewController
    ) {
        let navItem = controller.navigationItem

        let currentRight = navItem.rightBarButtonItems ?? []
        let currentLeft = navItem.leftBarButtonItems ?? []
        let baseRight = currentRight.filter { !($0 is PluginInjectedBarButtonItem) }
        let baseLeft = currentLeft.filter { !($0 is PluginInjectedBarButtonItem) }
        let existingRightSpecs = currentRight.compactMap { ($0 as? PluginInjectedBarButtonItem)?.pluginNavItem }
        let existingLeftSpecs = currentLeft.compactMap { ($0 as? PluginInjectedBarButtonItem)?.pluginNavItem }

        let matching = allItems.filter { Self.screenMatches(pattern: $0.screen, screen: screen) }
        let rightAdds = Array(matching.filter { $0.position.lowercased() != "left" }.prefix(3))
        let leftAdds = Array(matching.filter { $0.position.lowercased() == "left" }.prefix(2))

        if existingRightSpecs != rightAdds || (rightAdds.isEmpty && currentRight.count != baseRight.count) {
            if rightAdds.isEmpty {
                navItem.rightBarButtonItems = baseRight.isEmpty ? nil : baseRight
            } else {
                let injected = rightAdds.map { makeBarButtonItem(for: $0, screen: screen, presenter: controller) }
                navItem.rightBarButtonItems = baseRight + injected
            }
        }

        if existingLeftSpecs != leftAdds || (leftAdds.isEmpty && currentLeft.count != baseLeft.count) {
            if leftAdds.isEmpty {
                navItem.leftBarButtonItems = baseLeft.isEmpty ? nil : baseLeft
            } else {
                let injected = leftAdds.map { makeBarButtonItem(for: $0, screen: screen, presenter: controller) }
                navItem.leftBarButtonItems = baseLeft + injected
            }
        }
    }

    private func makeBarButtonItem(
        for item: PluginNavBarItem,
        screen: String,
        presenter: UIViewController
    ) -> PluginInjectedBarButtonItem {
        let payload: [String: JSONValue] = [
            "screen": .string(screen),
            "itemID": .string(item.itemID),
        ]
        if item.kind == "ring" || item.kind == "badge" {
            let slotItem = PluginComposerSlotItem(
                pluginID: item.pluginID,
                itemID: item.itemID,
                kind: item.kind,
                title: item.title,
                text: item.text,
                progress: item.progress,
                color: item.color,
                symbol: item.symbol,
                order: item.order
            )
            let button = PluginComposerSlotButton(item: slotItem)
            let size = button.preferredSize
            button.frame = CGRect(origin: .zero, size: size)
            button.tapAction = { [weak presenter] in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: item.pluginID,
                        surface: "navbar",
                        targetID: item.itemID,
                        payload: .object(payload),
                        from: presenter
                    )
                }
            }
            let barItem = PluginInjectedBarButtonItem(customView: button)
            barItem.pluginNavItem = item
            return barItem
        }

        let hasCustomStyle = item.iconSize != nil || item.spacing != nil
        let clampedSize = CGFloat(min(max(item.iconSize ?? 17.0, 10.0), 32.0))
        let clampedSpacing = CGFloat(min(max(item.spacing ?? 8.0, -8.0), 24.0))
        let symConfig: UIImage.SymbolConfiguration? = item.iconSize != nil
            ? UIImage.SymbolConfiguration(pointSize: clampedSize, weight: .regular)
            : nil
        let iconImage = item.kind == "text" ? nil : PluginSafeSymbol.image(named: item.symbol, configuration: symConfig)

        let action = UIKit.UIAction(
            title: item.kind == "text" ? (item.text ?? item.title) : "",
            image: iconImage
        ) { [weak presenter] _ in
            Task { @MainActor in
                await PluginUISlotManager.shared.performSlotAction(
                    pluginID: item.pluginID,
                    surface: "navbar",
                    targetID: item.itemID,
                    payload: .object(payload),
                    from: presenter
                )
            }
        }

        if hasCustomStyle {
            var config = UIButton.Configuration.plain()
            config.image = iconImage
            config.title = item.kind == "text" ? (item.text ?? item.title) : nil
            if let symConfig {
                config.preferredSymbolConfigurationForImage = symConfig
            }
            config.contentInsets = .zero
            if let color = item.color {
                config.baseForegroundColor = PluginSlotColor.resolve(color)
            }
            let button = UIButton(configuration: config, primaryAction: action)
            button.accessibilityLabel = item.title
            button.translatesAutoresizingMaskIntoConstraints = false
            let height = max(32.0, clampedSize + 12.0)
            if item.kind != "text" {
                let width = max(clampedSize + 4.0, clampedSize + 12.0 + clampedSpacing)
                button.frame = CGRect(origin: .zero, size: CGSize(width: width, height: height))
                NSLayoutConstraint.activate([
                    button.widthAnchor.constraint(equalToConstant: width),
                    button.heightAnchor.constraint(equalToConstant: height),
                ])
            } else {
                button.sizeToFit()
                NSLayoutConstraint.activate([
                    button.heightAnchor.constraint(equalToConstant: height),
                ])
            }
            let barItem = PluginInjectedBarButtonItem(customView: button)
            barItem.pluginNavItem = item
            barItem.accessibilityLabel = item.title
            return barItem
        }

        let barItem = PluginInjectedBarButtonItem(primaryAction: action)
        barItem.pluginNavItem = item
        barItem.accessibilityLabel = item.title
        if let color = item.color {
            barItem.tintColor = PluginSlotColor.resolve(color)
        }
        return barItem
    }

    // MARK: - Declarative View-Tree Patches

    private func applyViewPatches(
        _ allPatches: [PluginViewPatch],
        screen: String,
        to controller: UIViewController
    ) {
        guard let rootView = controller.viewIfLoaded else { return }
        removeInjectedViews(under: rootView)

        let matching = allPatches.filter { Self.screenMatches(pattern: $0.screen, screen: screen) }
        guard !matching.isEmpty else { return }

        // Separate table-row additions from direct view mutations/injections.
        let tableRowPatches = matching.filter { $0.operation == "addTableRow" }
        if !tableRowPatches.isEmpty, let tableView = findFirstTableView(in: rootView) {
            applyTableRowPatches(tableRowPatches, screen: screen, to: tableView, presenter: controller)
        }

        let directPatches = matching.filter { $0.operation != "addTableRow" }
        guard !directPatches.isEmpty else { return }

        var visited = 0
        walkViews(rootView, visited: &visited, limit: 350) { view in
            guard !(view is PluginInjectedMarker) else { return }
            for patch in directPatches {
                guard viewMatches(view, patch: patch) else { continue }
                applyDirectPatch(patch, screen: screen, to: view, presenter: controller)
            }
        }
    }

    private func applyDirectPatch(
        _ patch: PluginViewPatch,
        screen: String,
        to view: UIView,
        presenter: UIViewController
    ) {
        switch patch.operation {
        case "hide":
            let state = captureOriginalState(for: view)
            if state.isHidden == nil { state.isHidden = view.isHidden }
            view.isHidden = true

        case "setText":
            guard let newText = patch.value ?? patch.title else { return }
            let state = captureOriginalState(for: view)
            if let label = view as? UILabel {
                if !state.hasText { state.text = label.text; state.hasText = true }
                label.text = newText
            } else if let button = view as? UIButton {
                if !state.hasText { state.text = button.title(for: .normal); state.hasText = true }
                button.setTitle(newText, for: .normal)
            }

        case "setColor":
            let state = captureOriginalState(for: view)
            if let fg = patch.color {
                let resolved = PluginSlotColor.resolve(fg)
                if let label = view as? UILabel {
                    if !state.hasTextColor { state.textColor = label.textColor; state.hasTextColor = true }
                    label.textColor = resolved
                } else {
                    if !state.hasTintColor { state.tintColor = view.tintColor; state.hasTintColor = true }
                    view.tintColor = resolved
                }
            }
            if let bg = patch.backgroundColor {
                if !state.hasBackgroundColor { state.backgroundColor = view.backgroundColor; state.hasBackgroundColor = true }
                view.backgroundColor = PluginSlotColor.resolve(bg)
            }

        case "inject":
            let slotItem = PluginComposerSlotItem(
                pluginID: patch.pluginID,
                itemID: patch.patchID,
                kind: patch.kind ?? "badge",
                title: patch.title ?? patch.value ?? patch.patchID,
                text: patch.value ?? patch.title,
                progress: patch.progress,
                color: patch.color,
                symbol: patch.symbol,
                order: patch.order
            )
            let injected = PluginInjectedControlWrapper(item: slotItem) { [weak presenter] in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: patch.pluginID,
                        surface: "patch",
                        targetID: patch.patchID,
                        payload: .object(["screen": .string(screen), "patchID": .string(patch.patchID)]),
                        from: presenter
                    )
                }
            }
            if let stack = view as? UIStackView {
                if patch.position?.lowercased() == "start" || patch.position?.lowercased() == "leading" {
                    stack.insertArrangedSubview(injected, at: 0)
                } else {
                    stack.addArrangedSubview(injected)
                }
            } else {
                let sz = injected.intrinsicContentSize
                injected.frame = CGRect(
                    x: max(8, view.bounds.width - sz.width - 12),
                    y: max(4, (view.bounds.height - sz.height) / 2),
                    width: sz.width,
                    height: sz.height
                )
                injected.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin, .flexibleBottomMargin]
                view.addSubview(injected)
            }

        default:
            break
        }
    }

    private func applyTableRowPatches(
        _ patches: [PluginViewPatch],
        screen: String,
        to tableView: UITableView,
        presenter: UIViewController
    ) {
        if originalFooters.object(forKey: tableView) == nil {
            if !(tableView.tableFooterView is PluginTableFooterPanelView) {
                originalFooters.setObject(OriginalFooterState(footerView: tableView.tableFooterView), forKey: tableView)
            }
        }
        let panel = PluginTableFooterPanelView(
            patches: patches,
            onTap: { [weak presenter] patch in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: patch.pluginID,
                        surface: "patch",
                        targetID: patch.patchID,
                        payload: .object(["screen": .string(screen), "patchID": .string(patch.patchID)]),
                        from: presenter
                    )
                }
            },
            onToggle: { [weak presenter] patch, isOn in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: patch.pluginID,
                        surface: "patchToggle",
                        targetID: patch.patchID,
                        payload: .object([
                            "screen": .string(screen),
                            "patchID": .string(patch.patchID),
                            "value": .bool(isOn),
                        ]),
                        from: presenter
                    )
                }
            }
        )
        let width = max(tableView.bounds.width, 320)
        let targetSize = panel.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        panel.frame = CGRect(x: 0, y: 0, width: width, height: ceil(targetSize.height))
        tableView.tableFooterView = panel
    }

    private func captureOriginalState(for view: UIView) -> OriginalViewState {
        if let existing = originalViewStates.object(forKey: view) {
            return existing
        }
        let state = OriginalViewState()
        originalViewStates.setObject(state, forKey: view)
        return state
    }

    private func restoreAllPatchedViews() {
        let enumerator = originalViewStates.keyEnumerator()
        var pairs: [(UIView, OriginalViewState)] = []
        while let view = enumerator.nextObject() as? UIView {
            if let state = originalViewStates.object(forKey: view) {
                pairs.append((view, state))
            }
        }
        for (view, state) in pairs {
            if let hidden = state.isHidden {
                view.isHidden = hidden
            }
            if state.hasText {
                if let label = view as? UILabel {
                    label.text = state.text
                } else if let button = view as? UIButton {
                    button.setTitle(state.text, for: .normal)
                }
            }
            if state.hasTextColor, let label = view as? UILabel {
                label.textColor = state.textColor
            }
            if state.hasTintColor {
                view.tintColor = state.tintColor
            }
            if state.hasBackgroundColor {
                view.backgroundColor = state.backgroundColor
            }
        }
        originalViewStates.removeAllObjects()
    }

    private func restoreAllPatchedFooters() {
        let enumerator = originalFooters.keyEnumerator()
        var pairs: [(UITableView, OriginalFooterState)] = []
        while let table = enumerator.nextObject() as? UITableView {
            if let state = originalFooters.object(forKey: table) {
                pairs.append((table, state))
            }
        }
        for (table, state) in pairs {
            if table.tableFooterView is PluginTableFooterPanelView {
                table.tableFooterView = state.footerView
            }
        }
        originalFooters.removeAllObjects()
    }

    private func removeInjectedViews(under root: UIView) {
        for subview in root.subviews {
            if subview is PluginInjectedMarker {
                if let stack = root as? UIStackView {
                    stack.removeArrangedSubview(subview)
                }
                subview.removeFromSuperview()
            } else {
                removeInjectedViews(under: subview)
            }
        }
    }

    private func viewMatches(_ view: UIView, patch: PluginViewPatch) -> Bool {
        if let wantType = patch.targetType?.trimmingCharacters(in: .whitespacesAndNewlines), !wantType.isEmpty {
            let cls = Self.shortClassName(of: view)
            if !cls.localizedCaseInsensitiveContains(wantType) { return false }
        }
        if let wantID = patch.targetID?.trimmingCharacters(in: .whitespacesAndNewlines), !wantID.isEmpty {
            guard view.accessibilityIdentifier?.caseInsensitiveCompare(wantID) == .orderedSame else { return false }
        }
        if let wantText = patch.targetText?.trimmingCharacters(in: .whitespacesAndNewlines), !wantText.isEmpty {
            let needle = wantText.lowercased()
            let text = Self.extractText(from: view)?.lowercased() ?? ""
            let label = view.accessibilityLabel?.lowercased() ?? ""
            guard text.contains(needle) || label.contains(needle) else { return false }
        }
        // Require at least one matcher to avoid blindly patching every single view on screen.
        let hasMatcher = !(patch.targetType ?? "").isEmpty
            || !(patch.targetID ?? "").isEmpty
            || !(patch.targetText ?? "").isEmpty
        return hasMatcher
    }

    private func findFirstTableView(in root: UIView) -> UITableView? {
        if let table = root as? UITableView { return table }
        for sub in root.subviews {
            if let found = findFirstTableView(in: sub) { return found }
        }
        return nil
    }

    private func walkViews(_ view: UIView, visited: inout Int, limit: Int, body: (UIView) -> Void) {
        guard visited < limit else { return }
        visited += 1
        body(view)
        for sub in view.subviews {
            guard visited < limit else { break }
            walkViews(sub, visited: &visited, limit: limit, body: body)
        }
    }

    // MARK: - Window Overlays (Cross-Screen Draggable Widgets)

    private func applyOverlays(_ snapshot: PluginUISlotsSnapshot) {
        let currentScreen = topController.map { Self.screenName(for: $0) } ?? ""
        let matching = snapshot.overlays.filter {
            currentScreen.isEmpty || Self.screenMatches(pattern: $0.screen, screen: currentScreen)
        }

        guard !matching.isEmpty else {
            overlayHost?.removeFromSuperview()
            overlayHost = nil
            return
        }
        guard let window = Self.activeKeyWindow() else { return }

        let host: PluginOverlayHostView
        if let existing = overlayHost, existing.superview === window {
            host = existing
        } else {
            overlayHost?.removeFromSuperview()
            let created = PluginOverlayHostView(frame: window.bounds)
            created.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(created)
            overlayHost = created
            host = created
        }
        window.bringSubviewToFront(host)

        host.sync(
            items: matching,
            savedCenters: savedOverlayCenters,
            onMove: { [weak self] key, center in
                self?.savedOverlayCenters[key] = center
            },
            onTap: { [weak self] item in
                let screen = self?.topController.map { Self.screenName(for: $0) } ?? ""
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: item.pluginID,
                        surface: "overlay",
                        targetID: item.overlayID,
                        payload: .object([
                            "screen": .string(screen),
                            "overlayID": .string(item.overlayID),
                        ]),
                        from: PluginUISlotManager.topViewController()
                    )
                }
            }
        )
    }

    // MARK: - App-Wide Theme Overrides

    private func applyTheme(_ snapshot: PluginUISlotsSnapshot) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard !windows.isEmpty else { return }

        if !capturedOriginalWindowTint {
            originalWindowTint = windows.first?.tintColor
            capturedOriginalWindowTint = true
        }

        let effective = snapshot.themeOverrides.last
        let accent = effective?.accentColor.map { PluginSlotColor.resolve($0) }
        for window in windows {
            window.tintColor = accent ?? originalWindowTint
        }

        if let navTintStr = effective?.navBarTint {
            let navTint = PluginSlotColor.resolve(navTintStr)
            for controller in trackedControllers.allObjects {
                controller.navigationController?.navigationBar.tintColor = navTint
            }
        } else {
            for controller in trackedControllers.allObjects {
                controller.navigationController?.navigationBar.tintColor = accent ?? originalWindowTint
            }
        }
    }

    // MARK: - Live View-Tree Export (`ui-tree.json`)

    private func scheduleTreeExport(force: Bool) {
        let now = Date().timeIntervalSince1970
        if !force, now - lastExportedAt < 0.25 { return }
        guard !exportPending else { return }
        exportPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.exportPending = false
            self.exportLiveTreeNow()
        }
    }

    private func exportLiveTreeNow() {
        guard let window = Self.activeKeyWindow() else { return }
        lastExportedAt = Date().timeIntervalSince1970

        var visibleScreens: [String] = []
        if let root = window.rootViewController {
            collectVisibleScreens(from: root, into: &visibleScreens)
        }
        let activeVC = topController ?? PluginUISlotManager.topViewController()
        let topName = activeVC.map { Self.screenName(for: $0) } ?? (visibleScreens.last ?? "")
        let topTitle = activeVC?.navigationItem.title ?? activeVC?.title

        var nodeBudget = 180
        let rootNode = activeVC?.viewIfLoaded.map { buildTreeNode(for: $0, depth: 0, maxDepth: 6, budget: &nodeBudget) }
        let snapshot = PluginScreenTreeSnapshot(
            updatedAt: lastExportedAt,
            topScreen: topName,
            title: topTitle,
            visibleScreens: visibleScreens,
            tree: rootNode
        )

        let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-tree.json")
        DispatchQueue.global(qos: .utility).async {
            try? PluginStore.shared.ensureDirectory()
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
                notify_post(PluginPaths.screenChangedNotification)
            }
        }
    }

    private func collectVisibleScreens(from controller: UIViewController, into result: inout [String]) {
        if Self.isAppScreen(controller) {
            let name = Self.screenName(for: controller)
            if !result.contains(name) { result.append(name) }
        }
        for child in controller.children {
            collectVisibleScreens(from: child, into: &result)
        }
        if let presented = controller.presentedViewController {
            collectVisibleScreens(from: presented, into: &result)
        }
    }

    private func buildTreeNode(
        for view: UIView,
        depth: Int,
        maxDepth: Int,
        budget: inout Int
    ) -> PluginViewTreeNode {
        budget -= 1
        let f = view.frame
        let roundedFrame = [
            Double(round(f.origin.x)),
            Double(round(f.origin.y)),
            Double(round(f.size.width)),
            Double(round(f.size.height)),
        ]
        var children: [PluginViewTreeNode] = []
        if depth < maxDepth, budget > 0 {
            for sub in view.subviews {
                guard budget > 0 else { break }
                if sub is PluginInjectedMarker || sub is PluginOverlayHostView { continue }
                children.append(buildTreeNode(for: sub, depth: depth + 1, maxDepth: maxDepth, budget: &budget))
            }
        }
        return PluginViewTreeNode(
            viewClass: Self.shortClassName(of: view),
            id: view.accessibilityIdentifier,
            text: Self.extractText(from: view),
            label: view.accessibilityLabel,
            hidden: view.isHidden,
            frame: roundedFrame,
            children: children.isEmpty ? nil : children
        )
    }

    private static func shortClassName(of view: UIView) -> String {
        let full = NSStringFromClass(type(of: view))
        if let dot = full.lastIndex(of: ".") {
            return String(full[full.index(after: dot)...])
        }
        return full
    }

    private static func extractText(from view: UIView) -> String? {
        if let label = view as? UILabel { return label.text }
        if let button = view as? UIButton { return button.title(for: .normal) ?? button.configuration?.title }
        if let field = view as? UITextField { return field.text ?? field.placeholder }
        if let tv = view as? UITextView { return tv.text }
        return nil
    }

    private static func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    }
}

// MARK: - UIViewController Lifecycle Hook

private extension UIViewController {
    private static var didInstallPluginGlobalHooks = false

    static func installPluginGlobalLifecycleHooks() {
        guard !didInstallPluginGlobalHooks else { return }
        didInstallPluginGlobalHooks = true
        if let originalWill = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.viewWillAppear(_:))),
           let swizzledWill = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.luros_plugin_viewWillAppear(_:)))
        {
            method_exchangeImplementations(originalWill, swizzledWill)
        }
        if let originalDid = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.viewDidAppear(_:))),
           let swizzledDid = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.luros_plugin_viewDidAppear(_:)))
        {
            method_exchangeImplementations(originalDid, swizzledDid)
        }
    }

    @objc func luros_plugin_viewWillAppear(_ animated: Bool) {
        luros_plugin_viewWillAppear(animated)
        MainActor.assumeIsolated {
            PluginGlobalUIEngine.shared.handleViewWillAppear(self)
        }
    }

    @objc func luros_plugin_viewDidAppear(_ animated: Bool) {
        luros_plugin_viewDidAppear(animated)
        MainActor.assumeIsolated {
            PluginGlobalUIEngine.shared.handleViewDidAppear(self)
        }
    }
}

// MARK: - Injected Markers & Native Auxiliary Controls

private protocol PluginInjectedMarker {}

private final class PluginInjectedBarButtonItem: UIBarButtonItem {
    var pluginNavItem: PluginNavBarItem?
}

private final class PluginInjectedControlWrapper: UIView, PluginInjectedMarker {
    private let button: PluginComposerSlotButton

    init(item: PluginComposerSlotItem, onTap: @escaping () -> Void) {
        self.button = PluginComposerSlotButton(item: item)
        super.init(frame: .zero)
        button.tapAction = onTap
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        let sz = button.preferredSize
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.widthAnchor.constraint(equalToConstant: sz.width),
            button.heightAnchor.constraint(equalToConstant: sz.height),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(item:onTap:)")
    }

    override var intrinsicContentSize: CGSize {
        button.preferredSize
    }
}

/// Non-intrusive inset-grouped footer panel for `addTableRow` patches on ANY `UITableView` screen.
private final class PluginTableFooterPanelView: UIView, PluginInjectedMarker {
    private let card = UIView()
    private let stack = UIStackView()

    init(
        patches: [PluginViewPatch],
        onTap: @escaping (PluginViewPatch) -> Void,
        onToggle: @escaping (PluginViewPatch, Bool) -> Void
    ) {
        super.init(frame: .zero)
        backgroundColor = .clear

        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 12
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])

        for (index, patch) in patches.enumerated() {
            if index > 0 {
                let sep = UIView()
                sep.backgroundColor = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
                stack.addArrangedSubview(sep)
            }
            stack.addArrangedSubview(makeRow(for: patch, onTap: onTap, onToggle: onToggle))
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(patches:onTap:onToggle:)")
    }

    private func makeRow(
        for patch: PluginViewPatch,
        onTap: @escaping (PluginViewPatch) -> Void,
        onToggle: @escaping (PluginViewPatch, Bool) -> Void
    ) -> UIView {
        let row = UIView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(
            image: PluginSafeSymbol.image(
                named: patch.symbol,
                configuration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            )
        )
        icon.tintColor = PluginSlotColor.resolve(patch.color)
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let titleLabel = UILabel()
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.text = patch.title ?? patch.patchID
        titleLabel.textColor = .label

        let detailLabel = UILabel()
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.text = patch.detail ?? patch.value
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .right
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)

        let hStack = UIStackView(arrangedSubviews: [icon, titleLabel])
        hStack.axis = .horizontal
        hStack.alignment = .center
        hStack.spacing = 12
        hStack.translatesAutoresizingMaskIntoConstraints = false

        if let toggleValue = patch.toggleValue {
            let toggle = LurosSwitch.make()
            toggle.isOn = toggleValue
            toggle.accessibilityLabel = titleLabel.text
            toggle.addAction(UIKit.UIAction { [weak toggle] _ in
                guard let toggle else { return }
                onToggle(patch, toggle.isOn)
            }, for: .valueChanged)
            hStack.addArrangedSubview(toggle)
        } else {
            if !(detailLabel.text ?? "").isEmpty {
                hStack.addArrangedSubview(detailLabel)
            }
            let tapButton = UIButton(type: .system)
            tapButton.accessibilityLabel = titleLabel.text
            tapButton.translatesAutoresizingMaskIntoConstraints = false
            tapButton.addAction(UIKit.UIAction { _ in onTap(patch) }, for: .touchUpInside)
            row.addSubview(tapButton)
            NSLayoutConstraint.activate([
                tapButton.topAnchor.constraint(equalTo: row.topAnchor),
                tapButton.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                tapButton.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                tapButton.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            ])
            hStack.isUserInteractionEnabled = false
        }

        row.addSubview(hStack)
        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 11),
            hStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -11),
            hStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            hStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        return row
    }
}

// MARK: - Window Overlay Host & Draggable Widgets

private final class PluginOverlayHostView: UIView {
    private var widgets: [String: PluginOverlayWidgetView] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    /// Pass every touch outside visible plugin widgets straight through to the app below.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for widget in widgets.values where !widget.isHidden && widget.alpha > 0.01 {
            let local = convert(point, to: widget)
            if let hit = widget.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }

    func sync(
        items: [PluginOverlayItem],
        savedCenters: [String: CGPoint],
        onMove: @escaping (String, CGPoint) -> Void,
        onTap: @escaping (PluginOverlayItem) -> Void
    ) {
        var aliveKeys = Set<String>()
        for item in items {
            let key = "\(item.pluginID)::\(item.overlayID)"
            aliveKeys.insert(key)
            if let existing = widgets[key] {
                existing.configure(with: item, onTap: { onTap(item) })
            } else {
                let widget = PluginOverlayWidgetView(item: item, onMove: { center in
                    onMove(key, center)
                }, onTap: {
                    onTap(item)
                })
                addSubview(widget)
                widgets[key] = widget
                position(widget, for: item, savedCenter: savedCenters[key])
            }
        }
        for (key, widget) in widgets where !aliveKeys.contains(key) {
            widget.removeFromSuperview()
            widgets.removeValue(forKey: key)
        }
    }

    private func position(_ widget: PluginOverlayWidgetView, for item: PluginOverlayItem, savedCenter: CGPoint?) {
        let size = widget.preferredSize
        widget.bounds = CGRect(origin: .zero, size: size)
        if let saved = savedCenter {
            widget.center = clamped(saved, widgetSize: size)
            return
        }
        let insets = safeAreaInsets
        let ox = CGFloat(item.offsetX)
        let oy = CGFloat(item.offsetY)
        let x: CGFloat
        let y: CGFloat
        switch item.anchor {
        case "topLeft":
            x = insets.left + ox + size.width / 2
            y = insets.top + oy + size.height / 2
        case "topRight":
            x = bounds.width - insets.right - ox - size.width / 2
            y = insets.top + oy + size.height / 2
        case "topCenter":
            x = bounds.midX + ox
            y = insets.top + oy + size.height / 2
        case "bottomLeft":
            x = insets.left + ox + size.width / 2
            y = bounds.height - insets.bottom - oy - size.height / 2
        case "bottomCenter":
            x = bounds.midX + ox
            y = bounds.height - insets.bottom - oy - size.height / 2
        default: // "bottomRight"
            x = bounds.width - insets.right - ox - size.width / 2
            y = bounds.height - insets.bottom - oy - size.height / 2
        }
        widget.center = clamped(CGPoint(x: x, y: y), widgetSize: size)
    }

    fileprivate func clamped(_ center: CGPoint, widgetSize: CGSize) -> CGPoint {
        let insets = safeAreaInsets
        let minX = insets.left + widgetSize.width / 2 + 6
        let maxX = max(minX, bounds.width - insets.right - widgetSize.width / 2 - 6)
        let minY = insets.top + widgetSize.height / 2 + 6
        let maxY = max(minY, bounds.height - insets.bottom - widgetSize.height / 2 - 6)
        return CGPoint(x: min(max(center.x, minX), maxX), y: min(max(center.y, minY), maxY))
    }
}

private final class PluginOverlayWidgetView: UIView {
    private var item: PluginOverlayItem
    private let onMove: (CGPoint) -> Void
    private var onTap: () -> Void

    private var blurBackdrop: UIVisualEffectView?
    private var glassBackdrop: LiquidGlassView?
    private let backdropContent: UIView
    private var appearanceObserver: NSObjectProtocol?
    private let ring = ProgressRing()
    private let iconView = UIImageView()
    private let label = UILabel()
    private let tapButton = UIButton(type: .system)
    private var webView: UIWebView?
    private var lastHTML: String?
    private let panGesture = UIPanGestureRecognizer()

    init(item: PluginOverlayItem, onMove: @escaping (CGPoint) -> Void, onTap: @escaping () -> Void) {
        self.item = item
        self.onMove = onMove
        self.onTap = onTap
        let host = UIView()
        let effect = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        effect.clipsToBounds = true
        effect.layer.cornerCurve = .continuous
        effect.layer.borderWidth = 1.0 / UIScreen.main.scale
        blurBackdrop = effect

        if #available(iOS 26, *) {
            backdropContent = effect.contentView
        } else {
            let glass = LiquidGlassView(
                style: .custom(LiquidGlassPreset.control(shadowOpacity: 0.16)),
                shape: .capsule,
                isInteractive: false
            )
            glass.isUserInteractionEnabled = false
            glass.captureScale = 1.0
            glassBackdrop = glass
            backdropContent = host
        }
        super.init(frame: .zero)
        clipsToBounds = false

        addSubview(effect)
        if let glassBackdrop {
            LiquidGlassPreset.bind(glassBackdrop) { LiquidGlassPreset.control(shadowOpacity: 0.16) }
            addSubview(glassBackdrop)
            addSubview(host)
            appearanceObserver = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyBackdropAppearance()
                }
            }
        }
        applyBackdropAppearance()

        ring.isUserInteractionEnabled = false
        backdropContent.addSubview(ring)

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        backdropContent.addSubview(iconView)

        label.isUserInteractionEnabled = false
        label.textAlignment = .center
        backdropContent.addSubview(label)

        tapButton.addTarget(self, action: #selector(handleTap), for: .touchUpInside)
        backdropContent.addSubview(tapButton)

        panGesture.addTarget(self, action: #selector(handlePan(_:)))
        addGestureRecognizer(panGesture)

        configure(with: item, onTap: onTap)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(item:onMove:onTap:)")
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
        webView?.delegate = nil
        webView?.stopLoading()
    }

    private func applyBackdropAppearance() {
        let useGlass: Bool
        if #available(iOS 26, *) {
            useGlass = false
        } else {
            useGlass = glassBackdrop != nil && LiquidGlassAppearance.isEnabled
        }
        glassBackdrop?.isHidden = !useGlass
        blurBackdrop?.isHidden = useGlass
        if useGlass {
            layer.shadowOpacity = 0
        } else {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.16
            layer.shadowRadius = 8
            layer.shadowOffset = CGSize(width: 0, height: 3)
        }
    }

    var preferredSize: CGSize {
        if let w = item.width, let h = item.height, w > 24, h > 24 {
            return CGSize(width: min(w, 340), height: min(h, 240))
        }
        switch item.kind {
        case "ring", "button":
            return CGSize(width: 44, height: 44)
        case "html":
            return CGSize(width: 180, height: 64)
        default: // "pill"
            let text = item.text ?? item.title
            let w = ceil((text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .semibold)]).width)
            return CGSize(width: min(max(76, w + 42), 220), height: 34)
        }
    }

    func configure(with newItem: PluginOverlayItem, onTap: @escaping () -> Void) {
        self.item = newItem
        self.onTap = onTap
        panGesture.isEnabled = newItem.draggable
        tapButton.accessibilityLabel = newItem.title
        let tint = PluginSlotColor.resolve(newItem.color)
        blurBackdrop?.layer.borderColor = tint.withAlphaComponent(0.35).cgColor

        if newItem.kind == "html" {
            ring.isHidden = true
            iconView.isHidden = true
            label.isHidden = true
            tapButton.isHidden = true
            let wv: UIWebView
            if let existing = webView {
                wv = existing
            } else {
                wv = UIWebView(frame: .zero)
                wv.isOpaque = false
                wv.backgroundColor = .clear
                wv.scrollView.backgroundColor = .clear
                wv.scrollView.isScrollEnabled = false
                wv.dataDetectorTypes = []
                wv.allowsInlineMediaPlayback = true
                backdropContent.addSubview(wv)
                webView = wv
            }
            wv.isHidden = false
            let html = newItem.html ?? ""
            if html != lastHTML {
                lastHTML = html
                let wrapped = """
                <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <style>html,body{margin:0;padding:0;background:transparent;font-family:-apple-system;color:#111}
                @media(prefers-color-scheme:dark){html,body{color:#f5f5f7}}</style></head><body>\(html)</body></html>
                """
                wv.loadHTMLString(wrapped, baseURL: nil)
            }
        } else {
            webView?.isHidden = true
            tapButton.isHidden = false
            switch newItem.kind {
            case "ring":
                ring.isHidden = false
                iconView.isHidden = true
                label.isHidden = false
                ring.tintColor = tint
                ring.set(.progress(max(0, min(1, newItem.progress ?? 0))), animated: false)
                label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
                label.textColor = tint
                label.text = newItem.text ?? "\(Int(round(max(0, min(1, newItem.progress ?? 0)) * 100)))"
            case "button":
                ring.isHidden = true
                iconView.isHidden = false
                label.isHidden = true
                iconView.image = PluginSafeSymbol.image(
                    named: newItem.symbol,
                    configuration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
                )?.withRenderingMode(.alwaysTemplate)
                iconView.tintColor = tint
            default: // "pill"
                ring.isHidden = true
                iconView.isHidden = false
                label.isHidden = false
                iconView.image = PluginSafeSymbol.image(
                    named: newItem.symbol,
                    configuration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                )?.withRenderingMode(.alwaysTemplate)
                iconView.tintColor = tint
                label.font = .systemFont(ofSize: 12, weight: .semibold)
                label.textColor = .label
                label.text = newItem.text ?? newItem.title
            }
        }

        let sz = preferredSize
        if bounds.size != sz {
            bounds.size = sz
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        blurBackdrop?.frame = bounds
        blurBackdrop?.layer.cornerRadius = item.kind == "html" ? 14 : min(bounds.width, bounds.height) / 2
        if let glassBackdrop {
            backdropContent.frame = bounds
            glassBackdrop.frame = bounds
            switch item.kind {
            case "ring", "button":
                glassBackdrop.shape = .circle
            case "html":
                glassBackdrop.shape = .roundedRect(cornerRadius: 14, continuous: true)
            default:
                glassBackdrop.shape = .capsule
            }
        }
        tapButton.frame = backdropContent.bounds
        webView?.frame = backdropContent.bounds

        switch item.kind {
        case "ring":
            ring.frame = backdropContent.bounds.insetBy(dx: 7, dy: 7)
            label.frame = backdropContent.bounds.insetBy(dx: 4, dy: 4)
        case "button":
            iconView.frame = backdropContent.bounds.insetBy(dx: 10, dy: 10)
        case "pill":
            iconView.frame = CGRect(x: 10, y: (bounds.height - 16) / 2, width: 16, height: 16)
            label.frame = CGRect(x: 30, y: 0, width: max(20, bounds.width - 40), height: bounds.height)
        default:
            break
        }
    }

    @objc private func handleTap() {
        onTap()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let host = superview as? PluginOverlayHostView else { return }
        let delta = gesture.translation(in: host)
        gesture.setTranslation(.zero, in: host)
        let candidate = CGPoint(x: center.x + delta.x, y: center.y + delta.y)
        center = host.clamped(candidate, widgetSize: bounds.size)
        if gesture.state == .ended || gesture.state == .cancelled {
            onMove(center)
        }
    }
}
