// Command-line front end for the Virtualization.framework executor spike: boots a guest, runs one command under a policy and reports timings.
// It builds a GuestPolicy from flags, drives GuestMachine, and exits with the guest command's status.

import Darwin
import Foundation
import VZSpikeCore

struct Options {
    var kernel = ""
    var initrd = ""
    var policy = GuestPolicy(workspace: "")
    var repeatCount = 0
    var json = false
    var natControl = false
    var command = ""
}

func usage() -> Never {
    FileHandle.standardError.write(
        Data(
            """
            usage: vzspike --kernel IMAGE --initrd INITRAMFS --workspace DIR [--memory-mb N] [--cpus N]
                           [--timeout SECONDS] [--repeat N] [--json] [--nat-control] -- COMMAND

            """.utf8))
    exit(64)
}

func parse(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    func value() -> String {
        index += 1
        guard index < arguments.count else { usage() }
        return arguments[index]
    }
    while index < arguments.count {
        switch arguments[index] {
        case "--kernel": options.kernel = value()
        case "--initrd": options.initrd = value()
        case "--workspace": options.policy.workspace = value()
        case "--memory-mb": options.policy.limits.memoryMegabytes = Int(value()) ?? 0
        case "--cpus": options.policy.limits.cpuCount = Int(value()) ?? 0
        case "--timeout": options.policy.timeoutSeconds = Int(value()) ?? 0
        case "--repeat": options.repeatCount = Int(value()) ?? 0
        case "--json": options.json = true
        case "--nat-control": options.natControl = true
        case "--":
            options.command = arguments[(index + 1)...].joined(separator: " ")
            index = arguments.count
        default: usage()
        }
        index += 1
    }
    if options.kernel.isEmpty || options.initrd.isEmpty || options.command.isEmpty { usage() }
    return options
}

func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}

func footprintMegabytes() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

@MainActor
func runSpike(_ options: Options) async -> Int32 {
    let launched = DispatchTime.now()
    var machineForLog: GuestMachine?
    defer {
        if let log = machineForLog?.bootLog, !log.isEmpty {
            FileHandle.standardError.write(Data(("guest console:\n" + log.joined(separator: "\n") + "\n").utf8))
        }
    }
    do {
        try options.policy.validate { FileManager.default.fileExists(atPath: $0) }
        let machine = try GuestMachine(
            images: GuestImages(
                kernel: URL(fileURLWithPath: options.kernel), initialRamdisk: URL(fileURLWithPath: options.initrd)),
            policy: options.policy, natControl: options.natControl)
        machineForLog = machine
        try await machine.start()
        let startedMs = milliseconds(since: launched)
        let guestUptime = try await machine.waitUntilReady(timeoutSeconds: options.policy.timeoutSeconds)
        let readyMs = milliseconds(since: launched)
        let first = try await machine.run(script: options.command)
        let firstMs = milliseconds(since: launched)
        var warm: [Double] = []
        for _ in 0..<options.repeatCount {
            let began = DispatchTime.now()
            _ = try await machine.run(script: options.command)
            warm.append(milliseconds(since: began))
        }
        let report: [String: Any] = [
            "vm_start_ms": startedMs, "ready_ms": readyMs, "first_command_ms": firstMs,
            "guest_uptime_at_ready_s": guestUptime, "warm_run_ms": warm,
            "tool_footprint_mb": footprintMegabytes(), "network_devices": machine.networkDeviceCount,
            "socket_devices": machine.socketDeviceCount, "exit_status": Int(first.exitStatus),
            "stdout": String(decoding: first.standardOutput, as: UTF8.self),
            "stderr": String(decoding: first.standardError, as: UTF8.self),
        ]
        if options.json {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } else {
            FileHandle.standardOutput.write(first.standardOutput)
            FileHandle.standardError.write(first.standardError)
        }
        await machine.stop()
        return first.exitStatus
    } catch let error as GuestMachineError {
        FileHandle.standardError.write(Data("vzspike: \(error)\n".utf8))
        if case .timedOut = error { return 124 }
        return 70
    } catch {
        FileHandle.standardError.write(Data("vzspike: \(error)\n".utf8))
        return 70
    }
}

let options = parse(Array(CommandLine.arguments.dropFirst()))
Task { @MainActor in
    exit(await runSpike(options))
}
dispatchMain()
