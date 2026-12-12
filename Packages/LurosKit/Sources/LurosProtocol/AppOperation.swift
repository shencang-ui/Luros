/// The wire between the app and lurosd: a closed list of operations, every
/// one of them data, and none of them `exec(path, argv)`.
///
/// Adding an operation touches, together: a case here (and in `domain` and
/// `requestType`), its request/response types and `LurosService` method in
/// `Operations/<Domain>.swift`, its case in lurosd's
/// `Lurosd/Dispatch/<Domain>Handler.swift`, and the list in `AGENTS.md` ▸
/// Decisions. `CallerPolicy` in the session host says whether a worker may
/// call it too.
public enum AppOperation: String, Codable, CaseIterable, Sendable {
    case hello

    case toolchainStatus
    case toolchainCatalog
    case toolchainSetup
    case toolchainRemove
    case toolchainSelfTest
    case toolchainSetDefault

    case sdkList
    case sdkImport
    case sdkRemove

    case environmentAttach
    case environmentCancel
    /// Settings ▸ Environment ▸ Third-Party Tools: the device tools Luros's
    /// own work needs, read and installed from the repositories on the device.
    case developmentTools

    /// On-device Android toolchain (OpenJDK 17, SDK, Gradle, NDK/CMake),
    /// managed release keystores, and wireless ADB device operations.
    case androidStatus
    case androidCatalog
    case androidInstall
    case androidRemove
    case androidSelfTest
    case androidDevices
    case androidPair
    case androidConnect
    case androidInstallAPK
    case androidLogcat
    case androidKeystoreList
    case androidKeystoreCreate
    case androidSetDefaults

    case extensionList
    case projectCreate
    case projectCheck
    case projectRename
    /// The Distribute page's obfuscation quick switch: writes or removes the
    /// preset members of `configurations.<configuration>.obfuscation`.
    case projectConfigureObfuscation
    case projectDelete

    case buildStart
    case buildAttach
    case buildCancel

    case installPackage
    case removePackage
    case installationList
    /// Settings ▸ Apps: the apps under the bootstrap's `Applications`.
    case applicationList
    case applicationRemove
    case respring
    case approvalDigestState
    /// In-app self-update of `com.fluoxetine.luros`, app caller only.
    case selfUpdate
    case selfUpdateStatus
    case relaunchApp

    case fileRead
    case protectedEditOpen
    case protectedEditCommit

    case ptyOpen
    case ptyAttach
    case ptyResize
    case ptyClose

    case logStream
    case crashList
    case crashOpen
    case crashSymbolicate

    case confirmLoaded
    case confirmLoadedAttach
    case confirmLoadedCancel
    case captureScreen
    case readUITree
    case uiAction
    case devicePasscodeState
    case devicePasscodeSave
    case devicePasscodeRemove

    case agentOpen
    case agentDelegation
    case agentPrompt
    case agentGenerateImage
    case agentSteer
    case agentAbort
    case agentCompact
    /// The model the next message will use, applied to a session that is
    /// already open, so the total the ring draws is the new model's at once.
    case agentConfigure
    /// The run mode the next run uses, told to a session that is already
    /// open: a pill changed while a run works must not disturb that run, but
    /// the message queued behind it starts in the mode the reader chose.
    case agentSetRunMode
    case agentQueue
    case agentApprove
    case agentAttach
    case agentList
    case agentClose
    case agentRunCode
    case agentCredentialImport
    case agentAccountList
    case agentProviderQuota
    case agentSkillList
    /// Rewrites a composer draft: one turn of the chosen model, with no
    /// session and no tools, asked to improve the text and answer with it.
    case agentRewritePrompt
    /// A connectivity probe: exactly one user `Hi`, no session history or tools.
    case agentModelTest
    case agentAPIConfiguration
    case agentModelList
    case agentModelActivate
    case agentSignIn
    case agentSignInRespond
    case agentSignInCancel
    case agentSignOut
    /// The reader's changes to a conversation's history (`AgentHistory`).
    case agentRewind
    case agentEditMessage
    case agentDeleteReply
    case agentFork

    case toolHostOpen
    case toolHostClose
    case toolHostCall

    case gitStatus
    case gitDiff
    case gitStage
    case gitUnstage
    case gitCommit
    case gitInit
    case gitClone
    case gitCloneInto
    case gitFetch
    case gitPull
    case gitPush
    case gitSettings
    case gitAuthorSet
    case gitCredentialSet
    case gitCredentialRemove
    case gitRepositoryCreate
    case gitIssueCreate
    case gitIssue
    case gitPullRequest
    case gitSquash
    case gitRemoteList
    case gitRemoteSet
    case gitRemoteRemove
    case gitResetPreview
    case gitResetToRemote
    case gitBranches
    case gitBranchCreate
    case gitBranchCheckout
    case gitBranchDelete
    case gitBranchRename
    case gitMerge
    case gitMergeAbort
    /// Settles the conflicts of a merge by keeping this branch's side.
    case gitMergeKeepOurs
    case gitTagCreate
    case gitTagDelete
    case gitLog
    case gitCommitDetail
    case gitCommitFileDiff
    case gitFileVersions
    case gitRestore
    case gitDeletePaths
    case gitIgnoreAppend
    case gitReset
    case gitStashList
    case gitStashSave
    case gitStashApply
    case gitStashDrop
    case gitStashClear
    /// The work tree before a message's run, saved and put back
    /// (`GitCheckpoint`).
    case gitCheckpointSave
    case gitCheckpointRestore

    case distributionRepositoryList
    case distributionRepositoryCreate
    case distributionRepositoryLink
    case distributionRepositoryUnlink
    case distributionPublish
    /// Settings ▸ Plugins: the WeChat ClawBot channel — signing in with a
    /// code to scan, the project its conversations run in, and whether it is
    /// on. Served by the session host, which holds the sign-in and the poll.
    case channelStatus
    case channelSignIn
    case channelVerifyCode
    case channelConfigure
    case channelSignOut
    case distributionRelease
    case feedbackSend
    case feedbackRead
    case feedbackEdit
    case feedbackStarState
    case feedbackStar
    case transferExport
    case transferInspect
    case transferImport

    /// Settings ▸ Storage: what each place Luros keeps bytes costs, asked one
    /// area at a time so a slow folder holds nothing else up, and the
    /// emptying of the folders no model indexes.
    case storageUsage
    case storagePurge

    /// Full-stack JS plugin host process supervision (`Luros --plugin-host`).
    case pluginHostEnsure
    case pluginHostRestart
    case pluginHostStatus

    /// Which `Operations/<Domain>.swift` and `Dispatch/<Domain>Handler.swift`
    /// own the operation.
    public var domain: OperationDomain {
        switch self {
        case .hello: .hello
        case .toolchainStatus, .toolchainCatalog, .toolchainSetup, .toolchainRemove, .toolchainSelfTest, .toolchainSetDefault: .toolchain
        case .sdkList, .sdkImport, .sdkRemove: .sdk
        case .environmentAttach, .environmentCancel, .developmentTools,
             .androidStatus, .androidCatalog, .androidInstall, .androidRemove, .androidSelfTest,
             .androidDevices, .androidPair, .androidConnect, .androidInstallAPK, .androidLogcat,
             .androidKeystoreList, .androidKeystoreCreate, .androidSetDefaults:
            .environment
        case .extensionList, .projectCreate, .projectCheck, .projectRename, .projectConfigureObfuscation, .projectDelete: .project
        case .buildStart, .buildAttach, .buildCancel: .build
        case .installPackage, .removePackage, .installationList, .applicationList, .applicationRemove,
             .respring, .approvalDigestState, .selfUpdate, .selfUpdateStatus, .relaunchApp: .install
        case .fileRead, .protectedEditOpen, .protectedEditCommit: .files
        case .ptyOpen, .ptyAttach, .ptyResize, .ptyClose: .terminal
        case .logStream, .crashList, .crashOpen, .crashSymbolicate: .logs
        case .confirmLoaded, .confirmLoadedAttach, .confirmLoadedCancel, .captureScreen, .readUITree, .uiAction,
             .devicePasscodeState, .devicePasscodeSave, .devicePasscodeRemove:
            .diagnostics
        case .agentDelegation, .agentOpen, .agentPrompt, .agentGenerateImage, .agentSteer, .agentAbort, .agentCompact, .agentConfigure, .agentSetRunMode, .agentQueue, .agentApprove, .agentAttach, .agentList,
             .agentClose, .agentRunCode, .agentCredentialImport, .agentAccountList, .agentProviderQuota, .agentSkillList,
             .agentRewritePrompt, .agentModelTest,
             .agentAPIConfiguration, .agentModelList,
             .agentModelActivate, .agentSignIn, .agentSignInRespond, .agentSignInCancel, .agentSignOut,
             .agentRewind, .agentEditMessage, .agentDeleteReply, .agentFork:
            .agent
        case .toolHostOpen, .toolHostClose, .toolHostCall: .toolHost
        case .gitStatus, .gitDiff, .gitStage, .gitUnstage, .gitCommit, .gitInit, .gitClone, .gitCloneInto, .gitFetch,
             .gitPull,
             .gitPush, .gitSettings, .gitAuthorSet, .gitCredentialSet, .gitCredentialRemove, .gitRepositoryCreate,
             .gitIssueCreate, .gitIssue, .gitPullRequest, .gitSquash, .gitRemoteList, .gitRemoteSet, .gitRemoteRemove, .gitResetPreview,
             .gitResetToRemote, .gitBranches, .gitBranchCreate, .gitBranchCheckout, .gitBranchDelete,
             .gitBranchRename, .gitMerge, .gitMergeAbort, .gitMergeKeepOurs, .gitTagCreate, .gitTagDelete, .gitLog,
             .gitCommitDetail, .gitCommitFileDiff, .gitFileVersions, .gitRestore, .gitDeletePaths,
             .gitIgnoreAppend, .gitReset, .gitStashList, .gitStashSave, .gitStashApply, .gitStashDrop,
             .gitStashClear, .gitCheckpointSave, .gitCheckpointRestore:
            .git
        case .transferExport, .transferInspect, .transferImport: .transfer
        case .distributionRepositoryList, .distributionRepositoryCreate, .distributionRepositoryLink,
             .distributionRepositoryUnlink, .distributionPublish, .distributionRelease, .feedbackSend, .feedbackRead, .feedbackEdit,
             .feedbackStarState, .feedbackStar:
            .distribution
        case .channelStatus, .channelSignIn, .channelVerifyCode, .channelConfigure, .channelSignOut:
            .channel
        case .storageUsage, .storagePurge: .storage
        case .pluginHostEnsure, .pluginHostRestart, .pluginHostStatus: .plugins
        }
    }

    /// The request type the payload decodes as. Its `Response` is the reply.
    public var requestType: any OperationRequest.Type {
        switch self {
        case .hello: HelloRequest.self
        case .toolchainStatus: ToolchainStatusRequest.self
        case .toolchainCatalog: ToolchainCatalogRequest.self
        case .toolchainSetup: ToolchainSetupRequest.self
        case .toolchainRemove: ToolchainRemoveRequest.self
        case .toolchainSelfTest: ToolchainSelfTestRequest.self
        case .toolchainSetDefault: ToolchainSetDefaultRequest.self
        case .sdkList: SDKListRequest.self
        case .sdkImport: SDKImportRequest.self
        case .sdkRemove: SDKRemoveRequest.self
        case .environmentAttach: EnvironmentAttachRequest.self
        case .environmentCancel: EnvironmentCancelRequest.self
        case .developmentTools: DevelopmentToolsRequest.self
        case .androidStatus: AndroidStatusRequest.self
        case .androidCatalog: AndroidCatalogRequest.self
        case .androidInstall: AndroidInstallRequest.self
        case .androidRemove: AndroidRemoveRequest.self
        case .androidSelfTest: AndroidSelfTestRequest.self
        case .androidDevices: AndroidDevicesRequest.self
        case .androidPair: AndroidPairRequest.self
        case .androidConnect: AndroidConnectRequest.self
        case .androidInstallAPK: AndroidInstallAPKRequest.self
        case .androidLogcat: AndroidLogcatRequest.self
        case .androidKeystoreList: AndroidKeystoreListRequest.self
        case .androidKeystoreCreate: AndroidKeystoreCreateRequest.self
        case .androidSetDefaults: AndroidSetDefaultsRequest.self
        case .extensionList: ExtensionListRequest.self
        case .projectCreate: ProjectCreateRequest.self
        case .projectCheck: ProjectCheckRequest.self
        case .projectRename: ProjectRenameRequest.self
        case .projectConfigureObfuscation: ProjectConfigureObfuscationRequest.self
        case .projectDelete: ProjectDeleteRequest.self
        case .buildStart: BuildStartRequest.self
        case .buildAttach: BuildAttachRequest.self
        case .buildCancel: BuildCancelRequest.self
        case .installPackage: InstallPackageRequest.self
        case .removePackage: RemovePackageRequest.self
        case .installationList: InstallationListRequest.self
        case .applicationList: ApplicationListRequest.self
        case .applicationRemove: ApplicationRemoveRequest.self
        case .respring: RespringRequest.self
        case .approvalDigestState: ApprovalDigestStateRequest.self
        case .selfUpdate: SelfUpdateRequest.self
        case .selfUpdateStatus: SelfUpdateStatusRequest.self
        case .relaunchApp: RelaunchAppRequest.self
        case .fileRead: FileReadRequest.self
        case .protectedEditOpen: ProtectedEditOpenRequest.self
        case .protectedEditCommit: ProtectedEditCommitRequest.self
        case .ptyOpen: PtyOpenRequest.self
        case .ptyAttach: PtyAttachRequest.self
        case .ptyResize: PtyResizeRequest.self
        case .ptyClose: PtyCloseRequest.self
        case .logStream: LogStreamRequest.self
        case .crashList: CrashListRequest.self
        case .crashOpen: CrashOpenRequest.self
        case .crashSymbolicate: CrashSymbolicateRequest.self
        case .confirmLoaded: ConfirmLoadedRequest.self
        case .confirmLoadedAttach: ConfirmLoadedAttachRequest.self
        case .captureScreen: CaptureScreenRequest.self
        case .readUITree: ReadUITreeRequest.self
        case .uiAction: UIActionRequest.self
        case .agentDelegation: AgentDelegationRequest.self
        case .devicePasscodeState: DevicePasscodeStateRequest.self
        case .devicePasscodeSave: DevicePasscodeSaveRequest.self
        case .devicePasscodeRemove: DevicePasscodeRemoveRequest.self
        case .confirmLoadedCancel: ConfirmLoadedCancelRequest.self
        case .agentOpen: AgentOpenRequest.self
        case .agentPrompt: AgentPromptRequest.self
        case .agentGenerateImage: AgentGenerateImageRequest.self
        case .agentSteer: AgentSteerRequest.self
        case .agentAbort: AgentAbortRequest.self
        case .agentCompact: AgentCompactRequest.self
        case .agentQueue: AgentQueueRequest.self
        case .agentConfigure: AgentConfigureRequest.self
        case .agentSetRunMode: AgentSetRunModeRequest.self
        case .agentApprove: AgentApproveRequest.self
        case .agentAttach: AgentAttachRequest.self
        case .agentList: AgentListRequest.self
        case .agentClose: AgentCloseRequest.self
        case .agentRunCode: AgentRunCodeRequest.self
        case .agentCredentialImport: AgentCredentialImportRequest.self
        case .agentAccountList: AgentAccountListRequest.self
        case .agentProviderQuota: AgentProviderQuotaRequest.self
        case .agentSkillList: AgentSkillListRequest.self
        case .agentRewritePrompt: AgentRewritePromptRequest.self
        case .agentModelTest: AgentModelTestRequest.self
        case .agentAPIConfiguration: AgentAPIConfigurationRequest.self
        case .agentModelList: AgentModelListRequest.self
        case .agentModelActivate: AgentModelActivateRequest.self
        case .agentSignIn: AgentSignInRequest.self
        case .agentSignInRespond: AgentSignInRespondRequest.self
        case .agentSignInCancel: AgentSignInCancelRequest.self
        case .agentSignOut: AgentSignOutRequest.self
        case .agentRewind: AgentRewindRequest.self
        case .agentEditMessage: AgentEditMessageRequest.self
        case .agentDeleteReply: AgentDeleteReplyRequest.self
        case .agentFork: AgentForkRequest.self
        case .toolHostOpen: ToolHostOpenRequest.self
        case .toolHostClose: ToolHostCloseRequest.self
        case .toolHostCall: ToolHostCallRequest.self
        case .gitStatus: GitStatusRequest.self
        case .gitDiff: GitDiffRequest.self
        case .gitStage: GitStageRequest.self
        case .gitUnstage: GitUnstageRequest.self
        case .gitCommit: GitCommitRequest.self
        case .gitInit: GitInitRequest.self
        case .gitClone: GitCloneRequest.self
        case .gitCloneInto: GitCloneIntoRequest.self
        case .gitFetch: GitFetchRequest.self
        case .gitPull: GitPullRequest.self
        case .gitPush: GitPushRequest.self
        case .gitSettings: GitSettingsRequest.self
        case .gitAuthorSet: GitAuthorSetRequest.self
        case .gitCredentialSet: GitCredentialSetRequest.self
        case .gitCredentialRemove: GitCredentialRemoveRequest.self
        case .gitRepositoryCreate: GitRepositoryCreateRequest.self
        case .gitIssueCreate: GitIssueCreateRequest.self
        case .gitIssue: IssueQueryRequest.self
        case .gitPullRequest: PullRequestQueryRequest.self
        case .gitSquash: GitSquashRequest.self
        case .gitRemoteList: GitRemoteListRequest.self
        case .gitRemoteSet: GitRemoteSetRequest.self
        case .gitRemoteRemove: GitRemoteRemoveRequest.self
        case .gitResetPreview: GitResetPreviewRequest.self
        case .gitResetToRemote: GitResetToRemoteRequest.self
        case .gitBranches: GitBranchesRequest.self
        case .gitBranchCreate: GitBranchCreateRequest.self
        case .gitBranchCheckout: GitBranchCheckoutRequest.self
        case .gitBranchDelete: GitBranchDeleteRequest.self
        case .gitBranchRename: GitBranchRenameRequest.self
        case .gitMerge: GitMergeRequest.self
        case .gitMergeAbort: GitMergeAbortRequest.self
        case .gitMergeKeepOurs: GitMergeKeepOursRequest.self
        case .gitTagCreate: GitTagCreateRequest.self
        case .gitTagDelete: GitTagDeleteRequest.self
        case .gitLog: GitLogRequest.self
        case .gitCommitDetail: GitCommitDetailRequest.self
        case .gitCommitFileDiff: GitCommitFileDiffRequest.self
        case .gitFileVersions: GitFileVersionsRequest.self
        case .gitRestore: GitRestoreRequest.self
        case .gitDeletePaths: GitDeletePathsRequest.self
        case .gitIgnoreAppend: GitIgnoreAppendRequest.self
        case .gitReset: GitResetRequest.self
        case .gitStashList: GitStashListRequest.self
        case .gitStashSave: GitStashSaveRequest.self
        case .gitStashApply: GitStashApplyRequest.self
        case .gitStashDrop: GitStashDropRequest.self
        case .gitStashClear: GitStashClearRequest.self
        case .gitCheckpointSave: GitCheckpointSaveRequest.self
        case .gitCheckpointRestore: GitCheckpointRestoreRequest.self
        case .distributionRepositoryList: DistributionRepositoryListRequest.self
        case .distributionRepositoryCreate: DistributionRepositoryCreateRequest.self
        case .distributionRepositoryLink: DistributionRepositoryLinkRequest.self
        case .distributionRepositoryUnlink: DistributionRepositoryUnlinkRequest.self
        case .distributionPublish: DistributionPublishRequest.self
        case .distributionRelease: DistributionReleaseRequest.self
        case .feedbackSend: FeedbackSendRequest.self
        case .feedbackRead: FeedbackReadRequest.self
        case .feedbackEdit: FeedbackEditRequest.self
        case .feedbackStarState: FeedbackStarStateRequest.self
        case .feedbackStar: FeedbackStarRequest.self
        case .transferExport: TransferExportRequest.self
        case .transferInspect: TransferInspectRequest.self
        case .transferImport: TransferImportRequest.self
        case .channelStatus: ChannelStatusRequest.self
        case .channelSignIn: ChannelSignInRequest.self
        case .channelVerifyCode: ChannelVerifyCodeRequest.self
        case .channelConfigure: ChannelConfigureRequest.self
        case .channelSignOut: ChannelSignOutRequest.self
        case .storageUsage: StorageUsageRequest.self
        case .storagePurge: StoragePurgeRequest.self
        case .pluginHostEnsure: PluginHostEnsureRequest.self
        case .pluginHostRestart: PluginHostRestartRequest.self
        case .pluginHostStatus: PluginHostStatusRequest.self
        }
    }
}

/// One per `Operations/<Domain>.swift` and `Lurosd/Dispatch/<Domain>Handler.swift`.
public enum OperationDomain: String, Codable, CaseIterable, Sendable {
    case hello
    case toolchain
    case sdk
    case environment
    case project
    case build
    case install
    case files
    case terminal
    case logs
    case diagnostics
    case agent
    case toolHost
    case git
    case transfer
    case distribution
    case channel
    case storage
    case plugins
}

/// A request on the wire. Each operation has exactly one request type, and
/// the type names the operation, so a request cannot be sent as another.
public protocol OperationRequest: Codable, Sendable {
    associatedtype Response: Codable & Sendable
    static var operation: AppOperation { get }
}

/// The reply of an operation that answers nothing but success.
public struct Acknowledged: Codable, Sendable, Equatable {
    public init() {}
}

/// A file descriptor passed beside the JSON payload. The JSON carries the
/// index into the message's descriptor list; the integer itself means nothing
/// in another process.
public struct DescriptorSlot: Codable, Sendable, Equatable {
    public var index: Int
    public init(index: Int) {
        self.index = index
    }
}
