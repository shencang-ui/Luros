// Lakr233's Inhouse Code, from FlowDown.
// I CAN DO WHAT THE FUCK I WANT.

import UIKit

/// FlowDown's horizontal image and document previews, with removable draft items.
final class ComposerAttachmentsBar: ComposerSectionView, UICollectionViewDataSource,
    UICollectionViewDelegateFlowLayout
{
    @objc dynamic var onRemove: ((UUID) -> Void)?
    var onPreview: ((ComposerAttachment) -> Void)?
    private let inset = UIEdgeInsets(top: 10, left: 10, bottom: 0, right: 10)

    private var items: [ComposerAttachment] = []
    private let collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        let layout = collectionView.collectionViewLayout as! UICollectionViewFlowLayout
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 10
        layout.sectionInset = UIEdgeInsets(top: 0, left: inset.left, bottom: 0, right: inset.right)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(AttachmentCell.self, forCellWithReuseIdentifier: "attachment")
        addSubview(collectionView)
    }

    func show(_ attachments: [ComposerAttachment]) {
        items = attachments
        collectionView.reloadData()
        heightPublisher.send(items.isEmpty ? 0 : 80 + inset.top + inset.bottom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        collectionView.frame = CGRect(x: 0, y: inset.top, width: bounds.width, height: 80)
    }

    @objc dynamic func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        items.count
    }

    @objc dynamic func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath,
    ) -> UICollectionViewCell {
        let item = items[indexPath.item]
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "attachment",
            for: indexPath,
        ) as! AttachmentCell
        cell.show(item)
        cell.remove = { [weak self] in self?.onRemove?(item.id) }
        return cell
    }

    @objc dynamic func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onPreview?(items[indexPath.item])
    }

    @objc dynamic func collectionView(
        _: UICollectionView,
        layout _: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath,
    ) -> CGSize {
        CGSize(width: items[indexPath.item].isImage ? 80 : 240, height: 80)
    }
}

private final class AttachmentCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let nameLabel = UILabel()
    private let textLabel = UILabel()
    private let deleteButton = UIButton(type: .system)
    private var deleteGlassView: LiquidGlassView?
    private var appearanceObserver: NSObjectProtocol?
    @objc dynamic var remove: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .gray.withAlphaComponent(0.1)
        contentView.layer.cornerRadius = 10
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        nameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        textLabel.font = .systemFont(ofSize: 12)
        textLabel.textColor = .secondaryLabel
        nameLabel.lineBreakMode = .byTruncatingTail
        textLabel.numberOfLines = 0
        textLabel.lineBreakMode = .byTruncatingTail
        for view in [imageView, nameLabel, textLabel, deleteButton] {
            contentView.addSubview(view)
        }
        // A glass disc, as the system draws one on iOS 26: the mark sits on a
        // photograph the app did not choose, so it needs a ground of its own
        // that the photograph can be read through. Before 26 the same shape is
        // a thin blur under a white glyph, which is what that photograph
        // needed there.
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .glass()
            configuration.baseForegroundColor = .label
        } else {
            configuration = .plain()
            configuration.baseForegroundColor = .white
            configuration.background.backgroundColor = .clear
        }
        configuration.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold),
        )
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        deleteButton.configuration = configuration
        if #unavailable(iOS 26) {
            @MainActor func badgeConfig() -> LiquidGlassConfiguration {
                var c = LiquidGlassPreset.control(shadowOpacity: 0.14)
                c.shadowRadius = 6.0
                c.shadowOffset = CGSize(width: 0, height: 2)
                return c
            }
            let glass = LiquidGlassView(
                style: .custom(badgeConfig()),
                shape: .circle,
                isInteractive: false
            )
            glass.isUserInteractionEnabled = false
            glass.captureScale = 1.0
            glass.backdropSourceView = imageView
            LiquidGlassPreset.bind(glass) { badgeConfig() }
            deleteButton.clipsToBounds = false
            deleteButton.insertSubview(glass, at: 0)
            glass.frame = deleteButton.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            deleteGlassView = glass

            appearanceObserver = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyDeleteButtonStyle()
                }
            }
            applyDeleteButtonStyle()
        }
        deleteButton.accessibilityLabel = String(localized: "Remove Attachment")
        deleteButton.addAction(UIAction { [weak self] _ in self?.remove?() }, for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    private func applyDeleteButtonStyle() {
        guard #unavailable(iOS 26), var configuration = deleteButton.configuration else { return }
        let useGlass = LiquidGlassAppearance.isEnabled
        deleteGlassView?.isHidden = !useGlass
        if useGlass {
            configuration.background.customView = nil
            configuration.background.backgroundColor = .clear
        } else {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
            blur.isUserInteractionEnabled = false
            configuration.background.customView = blur
        }
        deleteButton.configuration = configuration
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func show(_ item: ComposerAttachment) {
        imageView.image = item.isImage ? MessageAttachmentPreviews.shared.image(for: item) : nil
        nameLabel.text = item.isImage ? nil : item.name
        textLabel.text = item.isImage
            ? nil
            : item.text.map { String($0.replacingOccurrences(of: "\n", with: " ").prefix(500)) }
            ?? ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file)
        accessibilityLabel = item.name
        accessibilityHint = String(localized: "Opens the attachment preview.")
        accessibilityCustomActions = [UIAccessibilityCustomAction(
            name: String(localized: "Remove Attachment"),
        ) { [weak self] _ in
            self?.remove?()
            return true
        }]
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageView.image = nil
        remove = nil
        accessibilityCustomActions = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds
        // the remove button at the trailing corner, the name before it
        deleteButton.frame = contentView.directionalFrame(CGRect(x: bounds.width - 30, y: 4, width: 26, height: 26))
        nameLabel.frame = contentView.directionalFrame(CGRect(x: 4, y: 6, width: bounds.width - 38, height: 20))
        textLabel.frame = CGRect(x: 4, y: 28, width: bounds.width - 8, height: bounds.height - 32)
    }
}
