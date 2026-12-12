import LurosCore
import SnapKit
import UIKit

/// Modal sheet showing details of an available Luros update, release notes,
/// download/install progress, and unprivileged fallback actions.
@MainActor
final class AppUpdateSheetController: UIViewController {
    private enum Phase {
        case idle
        case downloading(Double)
        case verifying
        case installing(String?)
        case restartingService
        case relaunching
        case failed(String)
    }

    private let release: AppUpdateRelease
    private var privilegedAvailable = false
    private var phase: Phase = .idle
    private var actionTask: Task<Void, Never>?

    private let iconView = AppIconView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let notesView = UITextView()
    private let statusLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let primaryButton = UIButton(type: .system)
    private let secondaryButton = UIButton(type: .system)

    init(release: AppUpdateRelease) {
        self.release = release
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        title = String(localized: "Software Update")
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeTapped)
        )

        configureLayout()
        configureContent()
        applyPhase()

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.privilegedAvailable = await AppUpdateManager.shared.isPrivilegedBackendAvailable()
            self.applyPhase()
        }
    }

    private func configureLayout() {
        iconView.isAccessibilityElement = false

        titleLabel.font = .preferredFont(forTextStyle: .title3)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0

        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 0

        let headerTextStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        headerTextStack.axis = .vertical
        headerTextStack.spacing = 4

        let headerStack = UIStackView(arrangedSubviews: [iconView, headerTextStack])
        headerStack.axis = .horizontal
        headerStack.alignment = .center
        headerStack.spacing = 14

        notesView.isEditable = false
        notesView.isSelectable = true
        notesView.backgroundColor = .secondarySystemGroupedBackground
        notesView.layer.cornerRadius = 12
        notesView.layer.cornerCurve = .continuous
        notesView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        notesView.adjustsFontForContentSizeCategory = true

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        progressView.isHidden = true

        primaryButton.addTarget(self, action: #selector(primaryTapped), for: .touchUpInside)
        secondaryButton.addTarget(self, action: #selector(viewReleasePageTapped), for: .touchUpInside)

        let footerStack = UIStackView(arrangedSubviews: [
            statusLabel,
            progressView,
            primaryButton,
            secondaryButton,
        ])
        footerStack.axis = .vertical
        footerStack.spacing = 10

        view.addSubview(headerStack)
        view.addSubview(notesView)
        view.addSubview(footerStack)

        headerStack.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(16)
            make.leading.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.trailing.equalTo(view.safeAreaLayoutGuide).offset(-20)
        }

        notesView.snp.makeConstraints { make in
            make.top.equalTo(headerStack.snp.bottom).offset(16)
            make.leading.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.trailing.equalTo(view.safeAreaLayoutGuide).offset(-20)
            make.bottom.equalTo(footerStack.snp.top).offset(-16)
        }

        footerStack.snp.makeConstraints { make in
            make.leading.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.trailing.equalTo(view.safeAreaLayoutGuide).offset(-20)
            make.bottom.equalTo(view.safeAreaLayoutGuide).offset(-16)
        }
    }

    private func configureContent() {
        let manager = AppUpdateManager.shared
        titleLabel.text = "Luros \(release.version)"
        let current = manager.currentVersionString
        let sizeText = release.fileSize.map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
        }
        if let sizeText {
            subtitleLabel.text = String(localized: "Current \(current) · \(sizeText) · \(release.architecture)")
        } else {
            subtitleLabel.text = String(localized: "Current \(current) · \(release.architecture)")
        }

        let notes = release.releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayNotes = (notes?.isEmpty == false)
            ? notes!
            : String(localized: "No release notes were provided for this version.")
        notesView.attributedText = Self.formattedNotes(displayNotes)
    }

    private static func formattedNotes(_ markdown: String) -> NSAttributedString {
        let baseFont = UIFont.preferredFont(forTextStyle: .body)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: UIColor.label,
        ]
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let parsed = try? AttributedString(markdown: markdown, options: options) {
            let mutable = NSMutableAttributedString(parsed)
            let fullRange = NSRange(location: 0, length: mutable.length)
            mutable.enumerateAttribute(.font, in: fullRange) { value, range, _ in
                guard let existing = value as? UIFont else {
                    mutable.addAttribute(.font, value: baseFont, range: range)
                    return
                }
                let traits = existing.fontDescriptor.symbolicTraits
                if let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                    mutable.addAttribute(.font, value: UIFont(descriptor: descriptor, size: baseFont.pointSize), range: range)
                }
            }
            mutable.addAttribute(.foregroundColor, value: UIColor.label, range: fullRange)
            return mutable
        }
        return NSAttributedString(string: markdown, attributes: attributes)
    }

    private func applyPhase() {
        let isDev = AppUpdateManager.shared.isDevelopmentBuild
        var primaryConfig = UIButton.Configuration.filled()
        primaryConfig.buttonSize = .large
        primaryConfig.cornerStyle = .large

        var secondaryConfig = UIButton.Configuration.plain()
        secondaryConfig.title = String(localized: "View Release Page")
        secondaryButton.configuration = secondaryConfig
        secondaryButton.isHidden = false

        var lockedForInstall = false

        switch phase {
        case .idle:
            progressView.isHidden = true
            if isDev {
                primaryConfig.title = String(localized: "Update Unavailable in Dev Build")
                primaryButton.isEnabled = false
                statusLabel.text = String(localized: "Development builds cannot overwrite the release app.")
                statusLabel.textColor = .secondaryLabel
            } else if privilegedAvailable {
                primaryConfig.title = String(localized: "Update Now")
                primaryButton.isEnabled = true
                statusLabel.text = nil
            } else {
                primaryConfig.title = String(localized: "Download Package")
                primaryButton.isEnabled = true
                statusLabel.text = String(localized: "Background service is unavailable. Download the package to install manually.")
                statusLabel.textColor = .secondaryLabel
            }
        case let .downloading(progress):
            progressView.isHidden = false
            progressView.setProgress(Float(progress), animated: true)
            primaryConfig.title = String(localized: "Cancel Download")
            primaryButton.isEnabled = true
            let percent = Int((progress * 100).rounded())
            statusLabel.text = String(localized: "Downloading update… \(percent)%")
            statusLabel.textColor = .secondaryLabel
        case .verifying:
            progressView.isHidden = false
            progressView.setProgress(1.0, animated: true)
            primaryConfig.title = String(localized: "Verifying…")
            primaryButton.isEnabled = false
            statusLabel.text = String(localized: "Verifying package integrity…")
            statusLabel.textColor = .secondaryLabel
        case let .installing(step):
            lockedForInstall = true
            progressView.isHidden = false
            progressView.setProgress(1.0, animated: true)
            primaryConfig.title = String(localized: "Installing…")
            primaryButton.isEnabled = false
            statusLabel.text = step ?? String(localized: "Installing update…")
            statusLabel.textColor = .secondaryLabel
            secondaryButton.isHidden = true
        case .restartingService:
            lockedForInstall = true
            progressView.isHidden = false
            progressView.setProgress(1.0, animated: true)
            primaryConfig.title = String(localized: "Finishing…")
            primaryButton.isEnabled = false
            statusLabel.text = String(localized: "Restarting background service…")
            statusLabel.textColor = .secondaryLabel
            secondaryButton.isHidden = true
        case .relaunching:
            lockedForInstall = true
            progressView.isHidden = false
            progressView.setProgress(1.0, animated: true)
            primaryConfig.title = String(localized: "Relaunching…")
            primaryButton.isEnabled = false
            statusLabel.text = String(localized: "Update installed. Relaunching Luros…")
            statusLabel.textColor = .secondaryLabel
            secondaryButton.isHidden = true
        case let .failed(message):
            progressView.isHidden = true
            primaryConfig.title = privilegedAvailable
                ? String(localized: "Try Again")
                : String(localized: "Download Package")
            primaryButton.isEnabled = !isDev
            statusLabel.text = message
            statusLabel.textColor = .systemRed
        }

        primaryButton.configuration = primaryConfig
        statusLabel.isHidden = (statusLabel.text?.isEmpty ?? true)
        navigationController?.isModalInPresentation = lockedForInstall
        navigationItem.leftBarButtonItem?.isEnabled = !lockedForInstall
    }

    @objc private func closeTapped() {
        if case .downloading = phase {
            AppUpdateManager.shared.cancelDownload()
            actionTask?.cancel()
        }
        dismiss(animated: true)
    }

    @objc private func viewReleasePageTapped() {
        UIApplication.shared.open(release.releasePageURL)
    }

    @objc private func primaryTapped() {
        if case .downloading = phase {
            AppUpdateManager.shared.cancelDownload()
            actionTask?.cancel()
            phase = .idle
            applyPhase()
            return
        }
        guard !AppUpdateManager.shared.isDevelopmentBuild else { return }

        actionTask?.cancel()
        actionTask = Task { @MainActor [weak self] in
            await self?.runDownloadAndApply(forceInterruptActiveTasks: false, existingFile: nil)
        }
    }

    private func runDownloadAndApply(forceInterruptActiveTasks: Bool, existingFile: URL?) async {
        do {
            let localURL: URL
            if let existingFile, FileManager.default.fileExists(atPath: existingFile.path) {
                localURL = existingFile
            } else {
                phase = .downloading(0)
                applyPhase()
                localURL = try await AppUpdateManager.shared.downloadPackage(release) { [weak self] ratio in
                    guard let self else { return }
                    self.phase = .downloading(ratio)
                    self.applyPhase()
                }
                phase = .verifying
                applyPhase()
            }

            if !privilegedAvailable {
                phase = .idle
                applyPhase()
                shareDownloadedPackage(localURL)
                return
            }

            phase = .installing(nil)
            applyPhase()
            let outcome = try await AppUpdateManager.shared.installDownloadedPackage(
                release,
                localURL: localURL,
                forceInterruptActiveTasks: forceInterruptActiveTasks
            ) { [weak self] stage in
                guard let self else { return }
                switch stage {
                case let .installing(step):
                    self.phase = .installing(step)
                case .restartingService:
                    self.phase = .restartingService
                case .relaunching:
                    self.phase = .relaunching
                }
                self.applyPhase()
            }

            switch outcome {
            case let .needsActiveTaskConfirmation(count):
                phase = .idle
                applyPhase()
                confirmInterruptingActiveTasks(count: count, localURL: localURL)
            case .relaunching:
                phase = .relaunching
                applyPhase()
            }
        } catch AppUpdateError.cancelled {
            phase = .idle
            applyPhase()
        } catch {
            phase = .failed(error.localizedDescription)
            applyPhase()
        }
    }

    private func confirmInterruptingActiveTasks(count: Int, localURL: URL) {
        let alert = UIAlertController(
            title: String(localized: "Tasks Are Still Running"),
            message: String(localized: "\(count) active task(s) will be interrupted while installing this update, and Luros will restart automatically when done."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Update Anyway"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            self.actionTask = Task { @MainActor in
                await self.runDownloadAndApply(forceInterruptActiveTasks: true, existingFile: localURL)
            }
        })
        present(alert, animated: true)
    }

    private func shareDownloadedPackage(_ url: URL) {
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = primaryButton
            popover.sourceRect = primaryButton.bounds
        }
        present(activity, animated: true)
    }

    deinit {
        actionTask?.cancel()
    }
}
