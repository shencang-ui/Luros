import LurosCore
import LurosProtocol
import ImageIO
import UIKit

/// One project as the sidebar's title and the picker show it.
struct ProjectSummary: Hashable, Sendable {
    static func load() async throws -> [ProjectSummary] {
        let folder = DataFolder.app
        return try await Task.detached {
            try folder.makeLevels(to: folder.projects)
            guard let projectsPath = CanonicalPath.resolve(folder.projects.path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return try FileManager.default.contentsOfDirectory(
                atPath: folder.projects.path,
            ).sorted().compactMap { name in
                guard let url = folder.project(named: name), let root = CanonicalPath.resolve(url.path),
                      root == projectsPath + "/" + name,
                      let manifest = CanonicalPath.resolve(root + "/luros-project.json"),
                      manifest == root + "/luros-project.json",
                      let data = try? Data(contentsOf: URL(fileURLWithPath: manifest)),
                      let rawDocument = try? JSONCoding.decode(JSONValue.self, from: data),
                      rawDocument["projectID"]?.stringValue != nil
                else { return nil }
                let rootURL = URL(fileURLWithPath: root, isDirectory: true)
                let manifestURL = URL(fileURLWithPath: manifest)
                let document = ProjectBuildMethod.syncAndroidManifestIfNeeded(
                    at: rootURL,
                    manifestURL: manifestURL,
                    manifest: rawDocument,
                )
                let buildMethod = ProjectBuildMethod(manifest: document, projectRoot: rootURL)
                let kind: DevelopmentExtensionKind = switch document["kind"]?.stringValue {
                case "app", "android": .app
                case "tweak": .tweak
                case "cli": .commandLineTool
                case "preferences": .preferenceBundle
                default: buildMethod == .gradle ? .app : .workspace
                }
                return ProjectSummary(
                    name: name,
                    kind: kind,
                    displayName: document["displayName"]?.stringValue,
                    projectID: document["projectID"]?.stringValue,
                    automaticallyNamed: document["autoName"]?.boolValue == true,
                    buildMethod: buildMethod,
                    created: (try? FileManager.default.attributesOfItem(atPath: root))?[.creationDate] as? Date,
                )
            }
        }.value
    }

    let name: String
    let kind: DevelopmentExtensionKind
    var displayName: String?
    var projectID: String?
    var automaticallyNamed = false
    /// How its package is built, if it can be yet (`ProjectBuildMethod`).
    var buildMethod = ProjectBuildMethod.missingDescription
    /// When its folder was made, which the project menu counts as its
    /// first use (`ProjectMenuOrder`); nil when it could not be read.
    var created: Date?

    var displayTitle: String {
        displayName.flatMap { ProjectDisplayName.isValid($0) ? $0 : nil } ?? name
    }

    var isAndroid: Bool {
        buildMethod == .gradle
    }

    var kindName: String {
        isAndroid ? String(localized: "Android App") : kind.displayName
    }
}

extension DevelopmentExtensionKind {
    /// The order kinds are listed in, workspace first.
    static let displayOrder: [DevelopmentExtensionKind] = [
        .workspace, .app, .tweak, .commandLineTool, .preferenceBundle,
    ]

    /// The kind as a section header names it.
    var displayName: String {
        switch self {
        case .workspace: String(localized: "Workspace")
        case .app: String(localized: "App")
        case .tweak: String(localized: "Tweak")
        case .commandLineTool: String(localized: "Command-Line Tool")
        case .preferenceBundle: String(localized: "Preference Bundle")
        }
    }
}

/// A project's icon: its own, when the project has one, else its kind's.
enum ProjectIcon {
    /// The project's own icon, beside its description: a square PNG. Whoever
    /// can write the project changes the icon by writing this file — the
    /// agent's file tools included — and an app sets it to the app's icon.
    static let fileName = "luros-icon.png"

    static func image(for project: ProjectSummary) -> UIImage? {
        if let folder = DataFolder.app.project(named: project.name),
           let own = thumbnail(of: folder.appendingPathComponent(fileName))
        {
            return rounded(own)
        }
        if project.isAndroid {
            return androidImage(side: 36)
        }
        return image(for: project.kind)
    }

    /// Distinctive green Android robot badge inside Luros's standard squircle,
    /// keeping Android apps clearly separated from iOS Apps and empty workspaces.
    static func androidImage(side: CGFloat = 36) -> UIImage {
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { ctx in
            let cg = ctx.cgContext
            let clip = UIBezierPath(roundedRect: bounds, cornerRadius: side * 0.2237)
            clip.addClip()

            let top = UIColor(red: 0.20, green: 0.78, blue: 0.45, alpha: 1.0).cgColor
            let bottom = UIColor(red: 0.12, green: 0.62, blue: 0.34, alpha: 1.0).cgColor
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [top, bottom] as CFArray,
                locations: [0.0, 1.0],
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: side * 0.5, y: 0),
                    end: CGPoint(x: side * 0.5, y: side),
                    options: [],
                )
            } else {
                UIColor.systemGreen.setFill()
                cg.fill(bounds)
            }

            // Minimalist Android head silhouette (semicircle dome + two antennae + eyes)
            UIColor.white.setFill()
            UIColor.white.setStroke()

            let cx = side * 0.5
            let domeRadius = side * 0.27
            let baseY = side * 0.66
            let dome = UIBezierPath(
                arcCenter: CGPoint(x: cx, y: baseY),
                radius: domeRadius,
                startAngle: .pi,
                endAngle: 0,
                clockwise: true,
            )
            dome.close()
            dome.fill()

            let antenna = UIBezierPath()
            antenna.lineWidth = max(1.5, side * 0.055)
            antenna.lineCapStyle = .round
            antenna.move(to: CGPoint(x: cx - domeRadius * 0.45, y: baseY - domeRadius * 0.82))
            antenna.addLine(to: CGPoint(x: cx - domeRadius * 0.78, y: baseY - domeRadius * 1.28))
            antenna.move(to: CGPoint(x: cx + domeRadius * 0.45, y: baseY - domeRadius * 0.82))
            antenna.addLine(to: CGPoint(x: cx + domeRadius * 0.78, y: baseY - domeRadius * 1.28))
            antenna.stroke()

            let eyeRadius = max(1.1, side * 0.042)
            let eyeY = baseY - domeRadius * 0.42
            let eyeDX = domeRadius * 0.40
            UIColor(red: 0.14, green: 0.66, blue: 0.36, alpha: 1.0).setFill()
            UIBezierPath(
                ovalIn: CGRect(x: cx - eyeDX - eyeRadius, y: eyeY - eyeRadius, width: eyeRadius * 2, height: eyeRadius * 2)
            ).fill()
            UIBezierPath(
                ovalIn: CGRect(x: cx + eyeDX - eyeRadius, y: eyeY - eyeRadius, width: eyeRadius * 2, height: eyeRadius * 2)
            ).fill()
        }.withRenderingMode(.alwaysOriginal)
    }

    /// Decoded at the most it is drawn, the picker's 36 pt at 3x, never
    /// whole: whoever writes the project writes this file, and a small PNG
    /// can hold an image too large to decode.
    private static func thumbnail(of url: URL) -> UIImage? {
        let scale: CGFloat = 3
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 36 * scale,
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    /// The kind's own icon, for a project or a template of that kind.
    static func image(for kind: DevelopmentExtensionKind) -> UIImage? {
        UIImage(named: assetName(for: kind))
    }

    /// The development extension's own icon, Luros's braces around its
    /// mark, drawn by Scripts/render-package-icons.py.
    private static func assetName(for kind: DevelopmentExtensionKind) -> String {
        switch kind {
        case .workspace: "ProjectIconTool"
        case .app: "ProjectIconApp"
        case .tweak: "ProjectIconTweak"
        case .commandLineTool: "ProjectIconTool"
        case .preferenceBundle: "ProjectIconPreferences"
        }
    }

    /// Only the built-in artwork needs optical compensation for its inset
    /// mark and pale plate. User artwork keeps the standard toolbar size.
    static func menuImage(for project: ProjectSummary) -> UIImage? {
        let image: UIImage
        let side: CGFloat
        if let folder = DataFolder.app.project(named: project.name),
           let own = thumbnail(of: folder.appendingPathComponent(fileName))
        {
            image = rounded(own)
            side = 24
        } else if project.isAndroid {
            return androidImage(side: 24)
        } else {
            guard let fallback = self.image(for: project.kind) else { return nil }
            image = fallback
            side = 28
        }
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(bounds: bounds).image { _ in
            image.draw(in: bounds)
        }.withRenderingMode(.alwaysOriginal)
    }

    /// A project's own image is square; it is shown with an app icon's
    /// corners, as the built-in ones are drawn.
    private static func rounded(_ image: UIImage) -> UIImage {
        let side = min(image.size.width, image.size.height)
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            UIBezierPath(roundedRect: bounds, cornerRadius: side * 0.2237).addClip()
            image.draw(in: bounds)
        }
    }
}
