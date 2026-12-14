import SnapKit
import Then
import UIKit

/// The Git screen's page switch: the platform's own segmented control,
/// centred at the bottom of the page inside a Liquid Glass capsule.
///
/// The reference app grew its own floating bar; here the platform draws the
/// control, so a reader gets the system's materials, motion, Dynamic Type
/// and VoiceOver behaviour without the page imitating any of them.
final class GitGlassTabs: UIView {
    /// Called when the reader picks a segment.
    var onSelect: ((Int) -> Void)?

    weak var backdropSourceView: UIView? {
        didSet {
            liquidSegmented?.backdropSourceView = backdropSourceView
        }
    }

    private var glass: UIVisualEffectView?
    private var control: UISegmentedControl?
    private var liquidSegmented: LiquidGlassSegmentedControl?
    private var selectedIndex: Int = UISegmentedControl.noSegment
    private var observers: [NSObjectProtocol] = []

    init(titles: [String]) {
        super.init(frame: .zero)
        clipsToBounds = false

        let effect = UIVisualEffectView()
        effect.layer.cornerRadius = 23
        effect.layer.cornerCurve = .continuous
        effect.clipsToBounds = true
        effect.contentView.backgroundColor = .clear
        addSubview(effect)
        effect.snp.makeConstraints { make in make.edges.equalToSuperview() }

        let segmented = UISegmentedControl(items: titles)
        segmented.selectedSegmentIndex = UISegmentedControl.noSegment
        segmented.backgroundColor = .clear
        segmented.addTarget(self, action: #selector(selectionChanged), for: .valueChanged)
        // No title attributes: the platform draws the titles, and scales them
        // with the reader's text size, which a font set here would freeze.
        effect.contentView.addSubview(segmented)
        segmented.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(UIEdgeInsets(top: 7, left: 7, bottom: 7, right: 7))
        }
        glass = effect
        control = segmented

        if #unavailable(iOS 26.0) {
            let liquid = LiquidGlassSegmentedControl(titles: titles)
            liquid.onSelect = { [weak self] index in
                self?.selectedIndex = index
                self?.onSelect?(index)
            }
            addSubview(liquid)
            liquid.snp.makeConstraints { make in make.edges.equalToSuperview() }
            liquidSegmented = liquid
        }

        observers = [
            NotificationCenter.default.addObserver(
                forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                self?.applySurfaceAppearance()
            },
            NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applySurfaceAppearance()
                }
            },
        ]
        applySurfaceAppearance()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applySurfaceAppearance()
    }

    @objc private dynamic func applySurfaceAppearance() {
        let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        let highContrast = traitCollection.accessibilityContrast == .high
        let pixel = Hairline.length(for: self)

        if let liquidSegmented {
            let useMetalGlass = LiquidGlassAppearance.isEnabled && !reduceTransparency
            liquidSegmented.isHidden = !useMetalGlass
            glass?.isHidden = useMetalGlass
            if useMetalGlass {
                if selectedIndex != UISegmentedControl.noSegment {
                    liquidSegmented.select(selectedIndex, animated: false)
                }
                return
            }
            if let control, selectedIndex >= 0, selectedIndex < control.numberOfSegments,
               control.selectedSegmentIndex != selectedIndex {
                control.selectedSegmentIndex = selectedIndex
            }
        }

        guard let glass else { return }
        if reduceTransparency {
            glass.effect = nil
            glass.backgroundColor = .secondarySystemGroupedBackground
            glass.layer.borderWidth = pixel
            glass.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        } else {
            glass.backgroundColor = .clear
            glass.layer.borderWidth = highContrast ? pixel : 0
            glass.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
            if #available(iOS 26.0, *) {
                glass.effect = UIGlassEffect(style: .regular)
            } else {
                glass.effect = UIBlurEffect(style: .systemThickMaterial)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The segment that is shown, without telling the reader's handler.
    func select(_ index: Int) {
        selectedIndex = index
        if let control, index >= 0, index < control.numberOfSegments, control.selectedSegmentIndex != index {
            control.selectedSegmentIndex = index
        }
        liquidSegmented?.select(index, animated: true)
    }

    @objc private func selectionChanged() {
        guard let control else { return }
        selectedIndex = control.selectedSegmentIndex
        onSelect?(control.selectedSegmentIndex)
    }
}
