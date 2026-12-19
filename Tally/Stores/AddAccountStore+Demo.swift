import Foundation

// The Debug-only capture flags of the add-account flow, split out of AddAccountStore.swift (line limit).
extension AddAccountStore {
    /// `-TallyDemoAddAccount landing|landed` (Debug, demo data): Settings' Claude list before and
    /// after the second fixture lands (see `init`). Every other launch gets `order` back untouched.
    static func demoLanding(_ order: [String], _ providerID: String) -> [String] {
        #if DEBUG
        guard DemoUsage.isActive, providerID == "claude" else { return order }
        switch UserDefaults.standard.string(forKey: "TallyDemoAddAccount") {
        case "landing": return Array(order.prefix(1))
        case "landed": return Array(order.prefix(2))
        default: return order
        }
        #else
        return order
        #endif
    }
}
