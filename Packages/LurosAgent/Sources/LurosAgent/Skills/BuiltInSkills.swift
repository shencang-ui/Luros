import Foundation

/// The skills every session has, one file each in `BuiltIn/`. They are
/// source, not bundle resources: a resource bundle's accessor would carry the
/// build machine's path into the binary.
///
/// What they say about the device was read from Luros's own templates and
/// pipeline and from the sibling apps' sources and notes (Irisin's installer,
/// icli, Xrash, iGhostVT, Fila, LookInside's tweak) and roothide's developer
/// notes; a claim nobody has seen hold on a device stays out.
enum BuiltInSkills {
    static let all: [SkillDocument] = [
        tweakDevelopment,
        bootstrapPaths,
        tweakRuntime,
        preferenceBundle,
        projectDescription,
        externalBuild,
        deviceExecutables,
        packagingAndInstall,
        ipaDevelopment,
        androidDevelopment,
        packageDependencies,
        crashTriage,
        deviceCLI,
        fridaDebugging,
        gitWorkflow,
        githubActions,
        packageRepository,
        packageDepiction,
        createPlugin,
        grillMe,
    ]

    /// Every built-in's name begins `luros-` (owner, 2026-10-25), so none
    /// is taken for a user's skill of the same subject — except `grill-me`
    /// (owner, 2026-12-06), which keeps the name it is typed by, and takes
    /// it from a user skill of that name: `SkillCatalog` reports one.
    /// Transcripts, memories and project instructions from before name them
    /// without the prefix; `luros_skill_read` still finds them by the old
    /// name when no skill has it now.
    static let legacyNames: [String: String] = [
        "tweak-development": "luros-tweak-development",
        "bootstrap-paths": "luros-bootstrap-paths",
        "tweak-runtime": "luros-tweak-runtime",
        "preference-bundle": "luros-preference-bundle",
        "project-description": "luros-project-description",
        "external-build": "luros-external-build",
        "packaging-and-install": "luros-packaging-and-install",
        "package-dependencies": "luros-package-dependencies",
        "crash-triage": "luros-crash-triage",
    ]
}
