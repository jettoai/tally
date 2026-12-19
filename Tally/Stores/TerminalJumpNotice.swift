import Foundation
import Observation

/// Installation of any particular terminal says nothing about an unreachable session.
@MainActor @Observable
final class TerminalJumpNotice {
    static let shared = TerminalJumpNotice()
    private(set) var unavailable = false
    private let preview: Bool

    private init() {
        #if DEBUG
        preview = (DemoUsage.isActive || BuildVariant.isDev)
            && UserDefaults.standard.bool(forKey: "TallyGhosttyMissingPreview")
        #else
        preview = false
        #endif
        unavailable = preview
    }

    func jumpFailed() { unavailable = true }
    func clear() { unavailable = preview }
}
