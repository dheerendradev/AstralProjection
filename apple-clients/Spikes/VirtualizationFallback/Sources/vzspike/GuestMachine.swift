// Boots a Linux guest with VZLinuxBootLoader, one virtiofs workspace share and one virtio console, with no network or vsock device.
// It frames commands with VZSpikeCore's protocol and returns each command's output and exit status to main.swift.

import Foundation
import VZSpikeCore
@preconcurrency import Virtualization

struct GuestImages {
    let kernel: URL
    let initialRamdisk: URL
}

enum GuestMachineError: Error, CustomStringConvertible {
    case notReady
    case guestStopped
    case timedOut(Int)

    var description: String {
        switch self {
        case .notReady: return "guest did not report ready"
        case .guestStopped: return "guest stopped before the command finished"
        case .timedOut(let seconds): return "no result after \(seconds) seconds"
        }
    }
}

@MainActor
final class GuestMachine: NSObject, VZVirtualMachineDelegate {
    private let machine: VZVirtualMachine
    private let policy: GuestPolicy
    private let toGuest = Pipe()
    private let fromGuest = Pipe()
    private var parser = ChannelParser()
    private var nextID = 1
    private var readyUptime: Double?
    private var readyWaiter: CheckedContinuation<Double, Error>?
    private var resultWaiters: [Int: CheckedContinuation<CommandResult, Error>] = [:]
    private(set) var bootLog: [String] = []
    private(set) var stopped = false

    init(images: GuestImages, policy: GuestPolicy, natControl: Bool = false) throws {
        self.policy = policy
        let configuration = VZVirtualMachineConfiguration()
        let boot = VZLinuxBootLoader(kernelURL: images.kernel)
        boot.initialRamdiskURL = images.initialRamdisk
        boot.commandLine = "console=hvc0 quiet loglevel=0 rdinit=/spike-init" + (natControl ? " spike.net=1" : "")
        configuration.bootLoader = boot
        configuration.cpuCount = policy.limits.cpuCount
        configuration.memorySize = UInt64(policy.limits.memoryMegabytes) << 20
        configuration.platform = VZGenericPlatformConfiguration()

        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: toGuest.fileHandleForReading,
            fileHandleForWriting: fromGuest.fileHandleForWriting)
        configuration.serialPorts = [console]

        let share = VZVirtioFileSystemDeviceConfiguration(tag: "workspace")
        let directory = VZSharedDirectory(url: URL(fileURLWithPath: policy.workspace), readOnly: false)
        share.share = VZSingleDirectoryShare(directory: directory)
        configuration.directorySharingDevices = [share]
        if natControl {
            let nic = VZVirtioNetworkDeviceConfiguration()
            nic.attachment = VZNATNetworkDeviceAttachment()
            configuration.networkDevices = [nic]
        }
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        try configuration.validate()
        machine = VZVirtualMachine(configuration: configuration)
        super.init()
        machine.delegate = self
        fromGuest.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.consume(data) }
        }
    }

    var networkDeviceCount: Int { machine.networkDevices.count }
    var socketDeviceCount: Int { machine.socketDevices.count }

    func start() async throws {
        try await machine.start()
    }

    func waitUntilReady(timeoutSeconds: Int) async throws -> Double {
        if let uptime = readyUptime { return uptime }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds) * 1_000_000_000)
            self.readyWaiter?.resume(throwing: GuestMachineError.notReady)
            self.readyWaiter = nil
        }
        return try await withCheckedThrowingContinuation { readyWaiter = $0 }
    }

    func run(script: String) async throws -> CommandResult {
        guard !stopped else { throw GuestMachineError.guestStopped }
        let id = nextID
        nextID += 1
        let request = encodeRequest(id: id, script: policy.guestPrelude() + script)
        let seconds = policy.timeoutSeconds
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            self.resultWaiters.removeValue(forKey: id)?.resume(throwing: GuestMachineError.timedOut(seconds))
        }
        return try await withCheckedThrowingContinuation { continuation in
            resultWaiters[id] = continuation
            toGuest.fileHandleForWriting.write(request)
        }
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        fromGuest.fileHandleForReading.readabilityHandler = nil
        try? await machine.stop()
        failWaiters(GuestMachineError.guestStopped)
    }

    private func consume(_ data: Data) {
        for event in parser.feed(data) {
            switch event {
            case .ready(let uptime):
                readyUptime = uptime
                readyWaiter?.resume(returning: uptime)
                readyWaiter = nil
            case .result(let result):
                resultWaiters.removeValue(forKey: result.id)?.resume(returning: result)
            case .log(let line):
                bootLog.append(line)
            }
        }
    }

    private func failWaiters(_ error: Error) {
        readyWaiter?.resume(throwing: error)
        readyWaiter = nil
        for (_, waiter) in resultWaiters { waiter.resume(throwing: error) }
        resultWaiters.removeAll()
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in
            self.stopped = true
            self.failWaiters(GuestMachineError.guestStopped)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in
            self.bootLog.append("vm error: \(error)")
            self.stopped = true
            self.failWaiters(error)
        }
    }
}
