// Frames commands sent to the guest and parses the READY and DONE lines the guest init prints on the virtio console.
// Guest/spike-init is the peer that writes these lines, and GuestMachine feeds raw console bytes into ChannelParser.

import Foundation

public struct CommandResult: Equatable, Sendable {
    public let id: Int
    public let exitStatus: Int32
    public let standardOutput: Data
    public let standardError: Data

    public init(id: Int, exitStatus: Int32, standardOutput: Data, standardError: Data) {
        self.id = id
        self.exitStatus = exitStatus
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

public enum GuestEvent: Equatable, Sendable {
    case ready(guestUptime: Double)
    case result(CommandResult)
    case log(String)
}

public func encodeRequest(id: Int, script: String) -> Data {
    let payload = Data(script.utf8).base64EncodedString()
    return Data("RUN \(id) \(payload)\n".utf8)
}

public struct ChannelParser {
    private var pending = Data()
    private var scanned = 0

    public init() {}

    public mutating func feed(_ bytes: Data) -> [GuestEvent] {
        pending.append(bytes)
        var events: [GuestEvent] = []
        while let newline = pending[scanned...].firstIndex(of: 0x0A) {
            let lineData = pending[0..<newline]
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            pending.removeSubrange(0...newline)
            scanned = 0
            if line.isEmpty { continue }
            events.append(Self.parse(line))
        }
        scanned = pending.count
        return events
    }

    private static func parse(_ line: String) -> GuestEvent {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        if fields.count == 2, fields[0] == "@@READY", let uptime = Double(fields[1]) {
            return .ready(guestUptime: uptime)
        }
        if fields.count == 5, fields[0] == "@@DONE", let id = Int(fields[1]), let status = Int32(fields[2]),
            let out = decode(fields[3]), let err = decode(fields[4])
        {
            return .result(CommandResult(id: id, exitStatus: status, standardOutput: out, standardError: err))
        }
        return .log(line)
    }

    private static func decode(_ field: Substring) -> Data? {
        if field == "-" { return Data() }
        return Data(base64Encoded: String(field))
    }
}
