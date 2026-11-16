// Supplies the three small types MacComputerEgressProxy.swift expects from MacComputerSandbox.swift, which cannot be
// compiled here because it pulls in the whole app target. The decision sink keeps decisions in memory so the driver can print them.

#if os(macOS)
    import AstralCore
    import Foundation

    nonisolated protocol MacComputerEgressProxying: AnyObject, Sendable {
        var port: UInt16 { get }
        func start() throws
        func stop()
    }

    nonisolated struct MacComputerEgressProxyRequest: Sendable {
        let jobId: String
        let policy: ComputerEgressPolicy
        let secrets: @Sendable (String) -> String?
        let sink: MacComputerEgressDecisionSink
    }

    nonisolated final class MacComputerEgressDecisionSink: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ComputerEgressDecision] = []

        func send(_ decision: ComputerEgressDecision) {
            lock.withLock { stored.append(decision) }
        }

        var decisions: [ComputerEgressDecision] { lock.withLock { stored } }
    }
#endif
