// Stands in for Tally/Core/DemoUsage.swift (which drags in the whole provider model) so the store compiles alone.
// Settable so the demo-mode case can turn it on.
enum DemoUsage { nonisolated(unsafe) static var isActive = false }
