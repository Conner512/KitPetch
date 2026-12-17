import AppKit
import ApplicationServices

/// The checks used by screenshot capture and direct paste. Never prompt on refresh.
struct PermissionStatus: Equatable {
    var screen = false
    var accessibility = false
    var postEvents = false
    var directPaste: Bool { accessibility && postEvents }

    static var current: Self {
        Self(screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
             postEvents: CGPreflightPostEventAccess())
    }
}

enum PermissionRecovery: String, CaseIterable, Sendable {
    case screen = "ScreenCapture"
    case accessibility = "Accessibility"

    static let appID = "com.conner.kitpetch"
    static let tool = URL(fileURLWithPath: "/usr/bin/tccutil")
    var arguments: [String] { ["reset", rawValue, Self.appID] }

    enum Result { case unchanged, reset, failed }

    func needsReset(_ status: PermissionStatus) -> Bool {
        // Permission to send a keystroke can be missing independently of AX.
        // Never revoke a working Accessibility grant to fix that case.
        switch self {
        case .screen: return !status.screen
        case .accessibility: return !status.accessibility
        }
    }

    @MainActor
    func recover(confirmedBy confirm: () -> Bool) async -> Result {
        await recover(bundleID: Bundle.main.bundleIdentifier, status: { .current }, confirm: confirm) { permission in
            await Task.detached(priority: .userInitiated) {
                guard geteuid() != 0, getuid() == geteuid() else { return false }
                let process = Process()
                process.executableURL = Self.tool
                process.arguments = permission.arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationReason == .exit && process.terminationStatus == 0
                } catch {
                    return false
                }
            }.value
        }
    }

    @MainActor
    func recover(bundleID: String?, status: () -> PermissionStatus, confirm: () -> Bool,
                 run: (Self) async -> Bool) async -> Result {
        guard bundleID == Self.appID else { return .failed }
        guard needsReset(status()), confirm(), needsReset(status()), !Task.isCancelled else { return .unchanged }
        return await run(self) ? .reset : .failed
    }
}
