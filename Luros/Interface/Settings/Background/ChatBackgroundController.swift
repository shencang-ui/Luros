import ImageIO
import LurosCore
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import os

/// Settings ▸ Preferences ▸ Theme: the app's own background, one of
/// the papers Luros draws, or a picture of the reader's that the chat shows
/// through by the opacity they pick.
///
/// A paper is drawn, so it is shown in full and has no opacity of its own;
/// only the reader's picture can be faded, which is the whole point of a
/// picture — the app's colours show behind it.
final class ChatBackgroundController: TableController {
    private enum Section: Hashable {
        case plain
        case papers
        case picture
        case bubbles
        case glass
    }

    private enum Row: Hashable {
        case none
        case paper(ChatBackground.Paper)
        case image
        case choose
        case opacity
        case remove
        case bubble(ChatBubbleStyle)
        case liquidGlass
        case clearGlass
    }

    private struct RowContent: Equatable {
        let row: Row
        let title: String
        let detail: String?
        let selected: Bool
        let preview: UIImage?
    }

    private lazy var dataSource = TableDataSource<Section, Row, RowContent>(
        tableView: tableView,
        identifier: { $0.row },
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    init() {
        super.init(style: .insetGrouped)
        title = String(localized: "Theme")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.register(OpacityCell.self, forCellReuseIdentifier: "opacity")
        dataSource.headerTitle = { section in
            switch section {
            case .papers: String(localized: "Chat Background")
            case .bubbles: String(localized: "Bubbles")
            case .glass: String(localized: "Liquid Glass")
            case .plain, .picture: nil
            }
        }
        dataSource.footerTitle = { section in
            guard section == .glass else { return nil }
            return LiquidGlassAppearance.isEnabled
                ? String(localized: "Uses frosted Regular glass by default. Turn on for crystal-clear glass.")
                : String(localized: "Turn off to use classic system materials, menus, and controls.")
        }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateRows()
    }

    private func updateRows() {
        let current = ChatBackground.current
        let chosen: ChatBackground.Paper? = {
            if case let .paper(paper) = current { return paper }
            return nil
        }()
        var sections: [(Section, [RowContent])] = [
            (.plain, [
                RowContent(row: .none, title: String(localized: "None"), detail: nil, selected: current == .none, preview: nil),
            ]),
            (.papers, ChatBackground.Paper.allCases.map { paper in
                RowContent(
                    row: .paper(paper),
                    title: paper.title,
                    detail: nil,
                    selected: chosen == paper,
                    preview: ChatBackgroundView.preview(paper, size: CGSize(width: 44, height: 44), traits: traitCollection),
                )
            }),
        ]
        let hasImage = ChatBackground.hasImage
        let picturePreview = hasImage
            ? ChatBackgroundView.picturePreview(size: CGSize(width: 44, height: 44))
            : nil
        var picture: [RowContent] = []
        if hasImage {
            picture.append(RowContent(
                row: .image,
                title: String(localized: "Image"),
                detail: nil,
                selected: current == .image,
                preview: picturePreview,
            ))
        }
        picture.append(RowContent(
            row: .choose,
            title: hasImage
                ? String(localized: "Replace Image")
                : String(localized: "Choose Image"),
            detail: nil,
            selected: false,
            preview: picturePreview,
        ))
        if hasImage {
            picture.append(RowContent(
                row: .opacity,
                title: String(localized: "Opacity"),
                detail: nil,
                selected: false,
                preview: nil,
            ))
            picture.append(RowContent(
                row: .remove,
                title: String(localized: "Remove Image"),
                detail: nil,
                selected: false,
                preview: nil,
            ))
        }
        sections.append((.picture, picture))
        let bubble = ChatBubbleStyle.current
        sections.append((.bubbles, ChatBubbleStyle.allCases.map { style in
            RowContent(
                row: .bubble(style),
                title: style.title,
                detail: nil,
                selected: bubble == style,
                preview: style.preview(
                    size: CGSize(width: 56, height: 36),
                    traits: traitCollection,
                    accent: view.tintColor,
                ),
            )
        }))
        if #unavailable(iOS 26) {
            var glassRows: [RowContent] = [
                RowContent(
                    row: .liquidGlass,
                    title: String(localized: "Liquid Glass"),
                    detail: nil,
                    selected: false,
                    preview: nil,
                ),
            ]
            if LiquidGlassAppearance.isEnabled {
                glassRows.append(RowContent(
                    row: .clearGlass,
                    title: String(localized: "Clear Glass"),
                    detail: nil,
                    selected: false,
                    preview: nil,
                ))
            }
            sections.append((.glass, glassRows))
        }
        dataSource.update(sections, reconfigure: true)
    }

    private func cell(in tableView: UITableView, content value: RowContent) -> UITableViewCell {
        if case .opacity = value.row {
            let cell = tableView.dequeueReusableCell(withIdentifier: "opacity") as? OpacityCell
                ?? OpacityCell(style: .default, reuseIdentifier: "opacity")
            cell.configure(ChatBackground.opacity)
            cell.onChange = { opacity in ChatBackground.opacity = opacity }
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "background")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "background")
        var content = UIListContentConfiguration.valueCell()
        content.text = value.title
        content.secondaryText = value.detail
        if let preview = value.preview {
            content.image = preview
            content.imageProperties.maximumSize = CGSize(width: 44, height: 44)
            content.imageProperties.cornerRadius = 4
        }
        cell.contentConfiguration = content
        cell.accessoryView = nil
        switch value.row {
        case .none, .paper, .image, .bubble:
            cell.accessoryType = value.selected ? .checkmark : .none
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : [.button]
        case .choose:
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = [.button]
        case .remove:
            cell.accessoryType = .none
            cell.selectionStyle = .default
            cell.accessibilityTraits = [.button]
            content.textProperties.color = .systemRed
            cell.contentConfiguration = content
        case .liquidGlass:
            cell.clipsToBounds = false
            cell.contentView.clipsToBounds = false
            let toggle = LurosSwitch.reuse(cell.accessoryView)
            toggle.removeTarget(nil, action: nil, for: .valueChanged)
            toggle.isOn = LiquidGlassAppearance.isEnabled
            toggle.accessibilityLabel = value.title
            toggle.addAction(
                UIAction(identifier: UIAction.Identifier("liquid-glass")) { [weak self, weak toggle] _ in
                    guard let self, let toggle else { return }
                    LiquidGlassAppearance.isEnabled = toggle.isOn
                    self.updateRows()
                    if let sectionIndex = self.dataSource.snapshot().indexOfSection(.glass) {
                        self.tableView.headerView(forSection: sectionIndex)?.setNeedsLayout()
                        self.tableView.footerView(forSection: sectionIndex)?.textLabel?.text = self.dataSource.footerTitle?(.glass)
                        self.tableView.footerView(forSection: sectionIndex)?.setNeedsLayout()
                    }
                },
                for: .valueChanged,
            )
            cell.accessoryView = toggle
            cell.accessoryType = .none
            cell.selectionStyle = .none
            cell.accessibilityTraits = []
        case .clearGlass:
            cell.clipsToBounds = false
            cell.contentView.clipsToBounds = false
            let toggle = LurosSwitch.reuse(cell.accessoryView)
            toggle.removeTarget(nil, action: nil, for: .valueChanged)
            toggle.isOn = LiquidGlassAppearance.isClearStyle
            toggle.accessibilityLabel = value.title
            toggle.addAction(
                UIAction(identifier: UIAction.Identifier("clear-glass")) { [weak toggle] _ in
                    guard let toggle else { return }
                    LiquidGlassAppearance.isClearStyle = toggle.isOn
                },
                for: .valueChanged,
            )
            cell.accessoryView = toggle
            cell.accessoryType = .none
            cell.selectionStyle = .none
            cell.accessibilityTraits = []
        case .opacity:
            break
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath)?.row else { return }
        switch row {
        case .none:
            ChatBackground.current = .none
            updateRows()
        case let .paper(paper):
            ChatBackground.current = .paper(paper)
            updateRows()
        case .image:
            ChatBackground.current = .image
            updateRows()
        case .choose:
            choosePicture()
        case .opacity:
            break
        case let .bubble(style):
            if style == .custom {
                chooseBubbleColor()
            } else {
                ChatBubbleStyle.current = style
                updateRows()
            }
        case .remove:
            confirmRemoval()
        case .liquidGlass, .clearGlass:
            break
        }
    }

    // MARK: - The reader's own picture

    private func choosePicture() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    @objc private dynamic func chooseBubbleColor() {
        let picker = UIColorPickerViewController()
        picker.delegate = self
        picker.selectedColor = ChatBubbleStyle.customColor
        picker.supportsAlpha = false
        present(picker, animated: true)
    }

    private func confirmRemoval() {
        let alert = UIAlertController(
            title: String(localized: "Remove Image"),
            message: String(localized: "The picture is deleted from Luros's folder. The chat goes back to the app's own background."),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
            do {
                try ChatBackground.removeImage()
            } catch {
                log.error("removing the picture failed: \(error.localizedDescription, privacy: .public)")
                self?.notice(String(localized: "The picture could not be removed."), detail: error.localizedDescription)
            }
            self?.updateRows()
        })
        present(alert, animated: true)
    }

    private nonisolated static func store(_ jpeg: Data) throws {
        let folder = ChatBackground.imageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpeg.write(to: ChatBackground.imageURL, options: .atomic)
    }

    private func notice(_ title: String, detail: String? = nil) {
        let alert = UIAlertController(
            title: title,
            message: detail,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default))
        present(alert, animated: true)
    }
}

extension ChatBackgroundController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider else { return }
        let types = provider.registeredTypeIdentifiers.joined(separator: ", ")
        log.info("picture picked, types: \(types, privacy: .public)")
        Task { @MainActor in
            guard let jpeg = await Self.jpeg(from: provider) else {
                self.notice(String(localized: "That picture could not be read."))
                return
            }
            do {
                try Self.store(jpeg)
                ChatBackground.current = .image
                self.updateRows()
            } catch {
                log.error("saving the picture failed: \(error.localizedDescription, privacy: .public)")
                self.notice(
                    String(localized: "The picture could not be saved."),
                    detail: error.localizedDescription,
                )
            }
        }
    }

    /// The picture the provider holds, as a JPEG: its own bytes first, and
    /// the image itself when it will not hand them over.
    private static func jpeg(from provider: NSItemProvider) async -> Data? {
        if let data = await rawData(from: provider) {
            let jpeg = await Task.detached(priority: .userInitiated) {
                ChatBackgroundPicture.storedJPEG(data)
            }.value
            if let jpeg { return jpeg }
        }
        guard let image = await picture(from: provider) else { return nil }
        log.info("picture handed over as an image, not as bytes")
        return ChatBackgroundPicture.storedJPEG(image)
    }

    /// The picture's bytes, under the type the provider actually registered.
    /// A camera photo is usually HEIC — `public.heic`, not `public.image` — and
    /// a provider that lists a concrete type is not promised to answer for the
    /// general one.
    private static func rawData(from provider: NSItemProvider) async -> Data? {
        for type in provider.registeredTypeIdentifiers
        where UTType(type)?.conforms(to: .image) ?? false {
            let data: Data? = await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                    if let error {
                        log.error("loading \(type, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    }
                    continuation.resume(returning: data)
                }
            }
            if let data { return data }
        }
        return nil
    }

    private static func picture(from provider: NSItemProvider) async -> UIImage? {
        await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: UIImage.self) { object, error in
                if let error {
                    log.error("loading as UIImage failed: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: object as? UIImage)
            }
        }
    }
}

extension ChatBackgroundController: UIColorPickerViewControllerDelegate {
    func colorPickerViewControllerDidSelectColor(_ viewController: UIColorPickerViewController) {
        ChatBubbleStyle.customColor = viewController.selectedColor
        ChatBubbleStyle.current = .custom
        updateRows()
    }

    func colorPickerViewControllerDidFinish(_: UIColorPickerViewController) {
        updateRows()
    }
}

/// The picture's opacity, a whole percent at a time: the slider moves freely
/// and the value it reports is rounded, so a drag never leaves 83.7% behind.
private final class OpacityCell: UITableViewCell {
    private let title = UILabel()
    private let value = UILabel()
    private let sliderHost = UIView()
    private let nativeSlider = UISlider()
    private let glassSlider: LiquidGlassSlider?
    private var appearanceObserver: NSObjectProtocol?
    private var activeSlider: UIView {
        if #unavailable(iOS 26), let glassSlider, LiquidGlassAppearance.isEnabled {
            return glassSlider
        }
        return nativeSlider
    }
    /// Called with the stepped value (0.01 ... 1) while the slider moves.
    var onChange: ((Double) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        if #available(iOS 26, *) {
            glassSlider = nil
        } else {
            glassSlider = LiquidGlassSlider()
        }
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        clipsToBounds = false
        contentView.clipsToBounds = false
        title.text = String(localized: "Opacity")
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true
        title.isAccessibilityElement = false
        value.font = .preferredFont(forTextStyle: .body)
        value.adjustsFontForContentSizeCategory = true
        value.textColor = .secondaryLabel
        value.textAlignment = .right
        value.isAccessibilityElement = false
        value.setContentCompressionResistancePriority(.required, for: .horizontal)

        sliderHost.clipsToBounds = false
        nativeSlider.minimumValue = 0.01
        nativeSlider.maximumValue = 1
        nativeSlider.isContinuous = true
        nativeSlider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        nativeSlider.translatesAutoresizingMaskIntoConstraints = false
        sliderHost.addSubview(nativeSlider)
        NSLayoutConstraint.activate([
            nativeSlider.leadingAnchor.constraint(equalTo: sliderHost.leadingAnchor),
            nativeSlider.trailingAnchor.constraint(equalTo: sliderHost.trailingAnchor),
            nativeSlider.topAnchor.constraint(equalTo: sliderHost.topAnchor),
            nativeSlider.bottomAnchor.constraint(equalTo: sliderHost.bottomAnchor),
        ])

        if let glassSlider {
            glassSlider.minimumValue = 0.01
            glassSlider.maximumValue = 1
            glassSlider.activeTrackColor = .tintColor
            glassSlider.onValueChanged = { [weak self] val in
                self?.handleOpacityChanged(Double(val))
            }
            glassSlider.translatesAutoresizingMaskIntoConstraints = false
            sliderHost.addSubview(glassSlider)
            NSLayoutConstraint.activate([
                glassSlider.leadingAnchor.constraint(equalTo: sliderHost.leadingAnchor),
                glassSlider.trailingAnchor.constraint(equalTo: sliderHost.trailingAnchor),
                glassSlider.topAnchor.constraint(equalTo: sliderHost.topAnchor),
                glassSlider.bottomAnchor.constraint(equalTo: sliderHost.bottomAnchor),
            ])
            appearanceObserver = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applySliderMode()
                }
            }
        }
        applySliderMode()

        for view in [title, value, sliderHost] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            title.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            title.trailingAnchor.constraint(lessThanOrEqualTo: value.leadingAnchor, constant: -8),
            value.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            value.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            sliderHost.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sliderHost.trailingAnchor.constraint(equalTo: value.trailingAnchor),
            sliderHost.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            sliderHost.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    private func applySliderMode() {
        let useGlass: Bool
        if #available(iOS 26, *) {
            useGlass = false
        } else {
            useGlass = glassSlider != nil && LiquidGlassAppearance.isEnabled
        }
        nativeSlider.isHidden = useGlass
        glassSlider?.isHidden = !useGlass
        activeSlider.accessibilityLabel = title.text
        activeSlider.accessibilityValue = value.text
    }

    func configure(_ opacity: Double) {
        nativeSlider.value = Float(opacity)
        glassSlider?.setValue(CGFloat(opacity), animated: false)
        value.text = Preferences.percentText(opacity)
        applySliderMode()
    }

    @objc dynamic private func sliderChanged() {
        handleOpacityChanged(Double(nativeSlider.value))
    }

    private func handleOpacityChanged(_ rawValue: Double) {
        let stepped = (rawValue * 100).rounded() / 100
        nativeSlider.value = Float(stepped)
        glassSlider?.setValue(CGFloat(stepped), animated: false)
        value.text = Preferences.percentText(stepped)
        activeSlider.accessibilityValue = value.text
        onChange?(stepped)
    }
}

/// One place for what the picker and ImageIO say, so a picture that will not
/// load can be read back out of the device log.
private let log = Logger(subsystem: "com.fluoxetine.luros", category: "ChatBackground")
