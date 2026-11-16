// Describes the one policy document an executor backend receives: file reads, one writable workspace, allowed hosts, limits and time.
// GuestMachine in the vzspike target turns it into a VM configuration and a guest-side ulimit prelude.

import Foundation

public struct GuestLimits: Codable, Equatable, Sendable {
    public var memoryMegabytes: Int
    public var cpuCount: Int
    public var maxProcesses: Int
    public var maxOpenFiles: Int
    public var maxFileKilobytes: Int

    public init(
        memoryMegabytes: Int = 512, cpuCount: Int = 2, maxProcesses: Int = 256,
        maxOpenFiles: Int = 256, maxFileKilobytes: Int = 262_144
    ) {
        self.memoryMegabytes = memoryMegabytes
        self.cpuCount = cpuCount
        self.maxProcesses = maxProcesses
        self.maxOpenFiles = maxOpenFiles
        self.maxFileKilobytes = maxFileKilobytes
    }
}

public enum GuestPolicyError: Error, Equatable {
    case workspaceMissing(String)
    case hostsNotSupported
    case readOnlyPathsNotSupported
    case invalidLimit(String)
    case invalidTimeout
}

public struct GuestPolicy: Codable, Equatable, Sendable {
    public var readOnlyPaths: [String]
    public var workspace: String
    public var allowedHosts: [String]
    public var limits: GuestLimits
    public var timeoutSeconds: Int

    public init(
        readOnlyPaths: [String] = [], workspace: String, allowedHosts: [String] = [],
        limits: GuestLimits = GuestLimits(), timeoutSeconds: Int = 60
    ) {
        self.readOnlyPaths = readOnlyPaths
        self.workspace = workspace
        self.allowedHosts = allowedHosts
        self.limits = limits
        self.timeoutSeconds = timeoutSeconds
    }

    public func validate(fileExists: (String) -> Bool) throws {
        guard fileExists(workspace) else { throw GuestPolicyError.workspaceMissing(workspace) }
        guard allowedHosts.isEmpty else { throw GuestPolicyError.hostsNotSupported }
        guard readOnlyPaths.isEmpty else { throw GuestPolicyError.readOnlyPathsNotSupported }
        guard limits.memoryMegabytes >= 128 else { throw GuestPolicyError.invalidLimit("memory") }
        guard limits.cpuCount >= 1 else { throw GuestPolicyError.invalidLimit("cpu") }
        guard limits.maxProcesses >= 1 else { throw GuestPolicyError.invalidLimit("processes") }
        guard limits.maxOpenFiles >= 8 else { throw GuestPolicyError.invalidLimit("files") }
        guard limits.maxFileKilobytes >= 1 else { throw GuestPolicyError.invalidLimit("file size") }
        guard timeoutSeconds >= 1 else { throw GuestPolicyError.invalidTimeout }
    }

    public func guestPrelude() -> String {
        "ulimit -u \(limits.maxProcesses); ulimit -n \(limits.maxOpenFiles); ulimit -f \(limits.maxFileKilobytes * 2)\n"
    }
}
