import LurosProtocol

/// Install through irisind, managed removal and its list, respring and the
/// approval ledger's read side: the host's own work (Session/Install/InstallBridge,
/// Session/Approval/ApprovalLedger), never a worker's.
enum InstallHandler: DomainHandler {
    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .installPackage:
            await request.serve(InstallPackageRequest.self) { install in
                try await host.install.install(install, caller: request.caller)
            }
        case .removePackage:
            await request.serve(RemovePackageRequest.self) { remove in
                try await host.install.remove(remove, caller: request.caller)
            }
        case .installationList:
            await request.serve(InstallationListRequest.self) { query in
                try await host.install.list(query, caller: request.caller)
            }
        case .applicationList:
            await request.serve(ApplicationListRequest.self) { _ in
                try await host.install.applicationList()
            }
        case .applicationRemove:
            await request.serve(ApplicationRemoveRequest.self) { remove in
                try await host.install.removeApplication(remove)
            }
        case .respring:
            await request.serve(RespringRequest.self) { _ in
                try await host.install.respring()
                return Acknowledged()
            }
        case .approvalDigestState:
            await request.serve(ApprovalDigestStateRequest.self) { query in
                try await host.approvals.state(of: query.digest, kind: query.kind, project: query.projectID)
            }
        case .selfUpdate:
            await request.serve(SelfUpdateRequest.self) { update in
                let activeTasks = await host.registry.activeCount
                return try await host.install.selfUpdate(update, caller: request.caller, activeTasks: activeTasks)
            }
        case .selfUpdateStatus:
            await request.serve(SelfUpdateStatusRequest.self) { status in
                try await host.install.selfUpdateStatus(status, caller: request.caller)
            }
        case .relaunchApp:
            await request.serve(RelaunchAppRequest.self) { relaunch in
                try await host.install.relaunchApp(relaunch, caller: request.caller)
                return Acknowledged()
            }
        default:
            request.fail(LurosError(.badRequest, "\(request.operation.rawValue) is not an install operation"))
        }
    }
}
