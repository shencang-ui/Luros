import UIKit

/// The glyph every Settings row carries at its leading edge, in one place:
/// Apple's own SF Symbols, one per row, read as the row's hint rather than as
/// its meaning — the title and the value beside it stay the only things read
/// aloud, so a glyph here is never a label of its own.
///
/// Each case names its symbol in a `systemName:` literal, which is what
/// `Scripts/check-symbol-availability.py` reads: a name newer than the
/// deployment target draws nothing at all, and a name reached through a
/// variable would pass that check unseen.
enum SettingsGlyph {
    // MARK: Settings' own pages

    case preferences
    case desktopPet
    case modelProviders
    case defaultModels
    case permissionMode
    case promptInjection
    case memories
    case skills
    case plugins
    case toolchains
    case sdks
    case android
    case developmentTools
    case apps
    case templates
    case storage
    case channel
    case git
    case about

    // MARK: Preferences

    case language
    case launch
    case returnKey
    case compression
    case theme

    // MARK: Permission Mode

    case modeConfirm
    case modeRelaxed
    case modeFull
    case screenAccess
    case unlock
    case passcode

    // MARK: Git

    case account
    case publishing
    case credentials
    case createRepository
    case linkRepository
    case repositoryCard

    // MARK: Environment, models and About

    case importFile
    case selfTest
    case catalogEntry
    case parameter
    case version
    case update
    case sourceCode
    case licenses
    case logs
    case title
    case vision
    case imageGeneration
    case search
    case refresh
    /// A number a reader types — WeChat's sign-in code.
    case code

    // MARK: Actions a row takes

    case wipe
    case signIn
    case folder
    case live

    /// The box every row's glyph is laid out in, so a title starts at the same
    /// place on every page whether its row carries a glyph or not. It is a
    /// hint beside the title, not an illustration: the slot is kept small, so
    /// a row is only a little taller than its words.
    static let slot = CGSize(width: 22, height: 22)

    /// The largest the glyph itself draws, inside `slot`.
    static let size = CGSize(width: 19, height: 19)

    /// Scales with the text style beside it, as the reader's text size does.
    private static let configuration = UIImage.SymbolConfiguration(textStyle: .subheadline)

    var image: UIImage? {
        switch self {
        case .preferences: UIImage(systemName: "slider.horizontal.3", withConfiguration: Self.configuration)
        case .desktopPet: UIImage(systemName: "pawprint", withConfiguration: Self.configuration)
        case .modelProviders: UIImage(systemName: "person.2", withConfiguration: Self.configuration)
        case .defaultModels: UIImage(systemName: "star", withConfiguration: Self.configuration)
        case .permissionMode: UIImage(systemName: "lock.shield", withConfiguration: Self.configuration)
        case .promptInjection: UIImage(systemName: "text.quote", withConfiguration: Self.configuration)
        case .memories: UIImage(systemName: "brain.head.profile", withConfiguration: Self.configuration)
        case .skills: UIImage(systemName: "puzzlepiece.extension", withConfiguration: Self.configuration)
        case .plugins: UIImage(systemName: "cube.transparent", withConfiguration: Self.configuration)
        case .toolchains: UIImage(systemName: "hammer", withConfiguration: Self.configuration)
        case .sdks: UIImage(systemName: "shippingbox", withConfiguration: Self.configuration)
        case .android: UIImage(systemName: "cpu", withConfiguration: Self.configuration)
        case .developmentTools: UIImage(systemName: "wrench.and.screwdriver", withConfiguration: Self.configuration)
        case .apps: UIImage(systemName: "square.grid.2x2", withConfiguration: Self.configuration)
        case .templates: UIImage(systemName: "rectangle.stack", withConfiguration: Self.configuration)
        case .storage: UIImage(systemName: "internaldrive", withConfiguration: Self.configuration)
        case .channel: UIImage(systemName: "bubble.left.and.bubble.right", withConfiguration: Self.configuration)
        case .git: UIImage(systemName: "arrow.triangle.branch", withConfiguration: Self.configuration)
        case .about: UIImage(systemName: "info.circle", withConfiguration: Self.configuration)

        case .language: UIImage(systemName: "globe", withConfiguration: Self.configuration)
        case .launch: UIImage(systemName: "play.circle", withConfiguration: Self.configuration)
        case .returnKey: UIImage(systemName: "return", withConfiguration: Self.configuration)
        case .compression: UIImage(systemName: "rectangle.compress.vertical", withConfiguration: Self.configuration)
        case .theme: UIImage(systemName: "paintbrush", withConfiguration: Self.configuration)

        case .modeConfirm: UIImage(systemName: "hand.raised", withConfiguration: Self.configuration)
        case .modeRelaxed: UIImage(systemName: "bolt", withConfiguration: Self.configuration)
        case .modeFull: UIImage(systemName: "exclamationmark.shield", withConfiguration: Self.configuration)
        case .screenAccess: UIImage(systemName: "eye", withConfiguration: Self.configuration)
        case .unlock: UIImage(systemName: "lock.open", withConfiguration: Self.configuration)
        case .passcode: UIImage(systemName: "key", withConfiguration: Self.configuration)

        case .account: UIImage(systemName: "person.crop.circle", withConfiguration: Self.configuration)
        case .publishing: UIImage(systemName: "shippingbox", withConfiguration: Self.configuration)
        case .credentials: UIImage(systemName: "key", withConfiguration: Self.configuration)
        case .createRepository: UIImage(systemName: "plus.rectangle.on.folder", withConfiguration: Self.configuration)
        case .linkRepository: UIImage(systemName: "link", withConfiguration: Self.configuration)
        case .repositoryCard: UIImage(systemName: "qrcode", withConfiguration: Self.configuration)

        case .importFile: UIImage(systemName: "square.and.arrow.down", withConfiguration: Self.configuration)
        case .selfTest: UIImage(systemName: "checkmark.seal", withConfiguration: Self.configuration)
        case .catalogEntry: UIImage(systemName: "book", withConfiguration: Self.configuration)
        case .parameter: UIImage(systemName: "slider.horizontal.3", withConfiguration: Self.configuration)
        case .version: UIImage(systemName: "number", withConfiguration: Self.configuration)
        case .update: UIImage(systemName: "arrow.down.circle", withConfiguration: Self.configuration)
        case .sourceCode: UIImage(systemName: "chevron.left.forwardslash.chevron.right", withConfiguration: Self.configuration)
        case .code: UIImage(systemName: "number", withConfiguration: Self.configuration)
        case .licenses: UIImage(systemName: "doc.text", withConfiguration: Self.configuration)
        case .logs: UIImage(systemName: "doc.text.magnifyingglass", withConfiguration: Self.configuration)
        case .title: UIImage(systemName: "textformat", withConfiguration: Self.configuration)
        case .vision: UIImage(systemName: "photo", withConfiguration: Self.configuration)
        case .imageGeneration: UIImage(systemName: "wand.and.stars", withConfiguration: Self.configuration)
        case .search: UIImage(systemName: "magnifyingglass", withConfiguration: Self.configuration)
        case .refresh: UIImage(systemName: "arrow.clockwise", withConfiguration: Self.configuration)

        case .wipe: UIImage(systemName: "trash", withConfiguration: Self.configuration)
        case .signIn: UIImage(systemName: "arrow.right.square", withConfiguration: Self.configuration)
        case .folder: UIImage(systemName: "folder", withConfiguration: Self.configuration)
        case .live: UIImage(systemName: "dot.radiowaves.left.and.right", withConfiguration: Self.configuration)
        }
    }
}

extension UIListContentConfiguration {
    /// Puts `glyph` at the row's leading edge, in the one slot every Settings
    /// page reserves, so titles line up from page to page. `tint` is for the
    /// rows whose meaning is a warning — a wipe, a sign-out.
    mutating func leadingGlyph(_ glyph: SettingsGlyph?, tint: UIColor? = nil) {
        guard let glyph else { return }
        image = glyph.image
        imageProperties.maximumSize = SettingsGlyph.size
        imageProperties.reservedLayoutSize = SettingsGlyph.slot
        if let tint {
            imageProperties.tintColor = tint
        }
    }
}
