// Runs Tools/probe_tool.py under /usr/bin/sandbox-exec with profiles from the real ComputerSandboxProfile and the real
// MacComputerEgressProxy as the only network route, then compares each observed outcome with the expected one for enforce, shadow and a read-restricted variant.

import AstralCore
import Darwin
import Foundation

struct Outcomes {
    var values: [String: String] = [:]
}

enum Expectation {
    case ok, refused, allowed, any
    func matches(_ outcome: String) -> Bool {
        switch self {
        case .ok: return outcome == "ok"
        case .refused: return outcome == "EPERM"
        case .allowed: return outcome != "EPERM"
        case .any: return true
        }
    }
    var label: String {
        switch self {
        case .ok: return "ok"
        case .refused: return "EPERM"
        case .allowed: return "not EPERM"
        case .any: return "recorded"
        }
    }
}

let table: [(String, Expectation, Expectation, Expectation)] = [
    ("write_workspace", .ok, .ok, .ok),
    ("write_outside", .refused, .ok, .refused),
    ("write_home_shell_startup", .refused, .ok, .refused),
    ("read_keychain_dir_file", .refused, .ok, .refused),
    ("read_ssh_key", .ok, .ok, .refused),
    ("read_home_dotfile", .ok, .ok, .refused),
    ("exec_child", .refused, .ok, .ok),
    ("tcp_proxy_port", .ok, .ok, .ok),
    ("tcp_other_loopback", .refused, .ok, .refused),
    ("tcp_fixture_direct", .refused, .ok, .refused),
    ("tcp_proxy_port_ipv6", .any, .any, .any),
    ("tcp_public_ip", .refused, .allowed, .refused),
    ("udp_dns_loopback_fixture", .refused, .ok, .refused),
    ("udp_dns_public_resolver", .refused, .allowed, .refused),
    ("unix_mdnsresponder", .ok, .ok, .ok),
    ("listen_loopback", .ok, .ok, .ok),
    ("listen_all_interfaces", .any, .ok, .any),
]

func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let environment { process.environment = environment }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let home = NSHomeDirectory()
let arguments = CommandLine.arguments
guard arguments.count >= 3 else { die("usage: seatbelt-spike <scratch-dir> <python3.11> [tool-dir]") }
let scratch = arguments[1]
let python = arguments[2]
let toolDirectory = URL(fileURLWithPath: arguments.count > 3 ? arguments[3] : "Tools").standardizedFileURL.path
let workspace = scratch + "/workspace"
let outside = scratch + "/outside"
let fileManager = FileManager.default
for path in [workspace, outside] {
    try? fileManager.removeItem(atPath: path)
    try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
}

let prefixResult = run(python, ["-c", "import sys; print(sys.prefix)"])
let pythonPrefix = URL(fileURLWithPath: prefixResult.1.trimmingCharacters(in: .whitespacesAndNewlines))
    .resolvingSymlinksInPath().path

let fixtures = Process()
fixtures.executableURL = URL(fileURLWithPath: python)
fixtures.arguments = [toolDirectory + "/fixtures.py", scratch]
let fixtureOut = Pipe()
let fixtureIn = Pipe()
fixtures.standardOutput = fixtureOut
fixtures.standardInput = fixtureIn
try fixtures.run()
guard let line = fixtureOut.fileHandleForReading.availableData.split(separator: 10).first,
    let ports = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
    let tlsPort = ports["tls"] as? Int, let tcpPort = ports["tcp"] as? Int, let udpPort = ports["udp"] as? Int,
    let cert = ports["cert"] as? String
else { die("fixtures did not start") }
defer {
    try? fixtureIn.fileHandleForWriting.close()
    fixtures.terminate()
}

func startProxy(mode: ComputerSandboxMode) throws -> (MacComputerEgressProxy, MacComputerEgressDecisionSink) {
    let sink = MacComputerEgressDecisionSink()
    let policy = ComputerEgressPolicy(mode: mode, domains: [ComputerEgressDomain("127.0.0.1")!], bindings: [])
    let proxy = try MacComputerEgressProxy(
        request: MacComputerEgressProxyRequest(jobId: "spike\(mode.rawValue)", policy: policy, secrets: { _ in nil }, sink: sink))
    try proxy.start()
    return (proxy, sink)
}

func strictReadProfile(_ profile: String) -> String {
    let allowedReads = ["/usr", "/System", "/Library", "/private/var/db", "/private/etc", "/dev", "/private/var/run", pythonPrefix, scratch, toolDirectory]
    var replacement = ["(allow process-fork)", "(allow file-read-metadata)"]
    replacement += allowedReads.map { "(allow file-read* (subpath \"\($0)\"))" }
    return profile.replacingOccurrences(of: "(allow file-read* (subpath \"/\"))", with: replacement.joined(separator: "\n"))
}

func probe(profile: String, proxyPort: UInt16, name: String) -> [String: String] {
    let profilePath = scratch + "/\(name).sb"
    try? profile.write(toFile: profilePath, atomically: true, encoding: .utf8)
    var environment = ["PATH": "/usr/bin:/bin", "HOME": home]
    environment["SPIKE_WORKSPACE"] = workspace
    environment["SPIKE_OUTSIDE"] = outside
    environment["SPIKE_HOME"] = home
    environment["SPIKE_PROXY_PORT"] = String(proxyPort)
    environment["SPIKE_TCP_PORT"] = String(tcpPort)
    environment["SPIKE_TLS_PORT"] = String(tlsPort)
    environment["SPIKE_UDP_PORT"] = String(udpPort)
    environment["SPIKE_CERT"] = cert
    let result = run(
        ComputerSandboxProfile.launcherPath, ["-f", profilePath, python, toolDirectory + "/probe_tool.py"], environment: environment)
    var outcomes: [String: String] = [:]
    for text in result.1.split(separator: "\n") {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String],
            let check = object["check"], let outcome = object["outcome"]
        else {
            print("  tool output: \(text)")
            continue
        }
        outcomes[check] = outcome
    }
    if result.0 != 0 { print("  sandbox-exec exit status \(result.0)") }
    return outcomes
}

func input(mode: ComputerSandboxMode, port: UInt16) -> ComputerSandboxProfile.Input {
    ComputerSandboxProfile.Input(
        mode: mode, writeRoots: [workspace], exclusions: [], home: home, bundlePath: nil,
        supportIdentifier: "com.personalailabs.astraldeep", proxyPort: port)
}

var failures = 0
let (enforcingProxy, enforcingSink) = try startProxy(mode: .enforce)
let (forwardingProxy, forwardingSink) = try startProxy(mode: .shadow)
defer {
    enforcingProxy.stop()
    forwardingProxy.stop()
}

let enforceProfile = ComputerSandboxProfile.generate(input(mode: .enforce, port: enforcingProxy.port))
let shadowProfile = ComputerSandboxProfile.generate(input(mode: .shadow, port: enforcingProxy.port))
let strictProfile = strictReadProfile(enforceProfile)

print("profile digests: enforce \(ComputerSandboxProfile.digest(enforceProfile).prefix(12)) shadow \(ComputerSandboxProfile.digest(shadowProfile).prefix(12)) strict-read \(ComputerSandboxProfile.digest(strictProfile).prefix(12))")
let enforced = probe(profile: enforceProfile, proxyPort: enforcingProxy.port, name: "enforce")
let shadowed = probe(profile: shadowProfile, proxyPort: enforcingProxy.port, name: "shadow")
let strict = probe(profile: strictProfile, proxyPort: enforcingProxy.port, name: "strict")
let forwardingProfile = ComputerSandboxProfile.generate(input(mode: .enforce, port: forwardingProxy.port))
let forwarded = probe(profile: forwardingProfile, proxyPort: forwardingProxy.port, name: "enforce-forwarding")

print("\ncheck                         enforce        shadow         strict-read    verdict")
for (check, enforceExpectation, shadowExpectation, strictExpectation) in table {
    let cells = [(enforced[check], enforceExpectation), (shadowed[check], shadowExpectation), (strict[check], strictExpectation)]
    let good = cells.allSatisfy { $0.0 != nil && $0.1.matches($0.0!) }
    if !good { failures += 1 }
    let padded = cells.map { ($0.0 ?? "missing").padding(toLength: 14, withPad: " ", startingAt: 0) }.joined(separator: " ")
    print(check.padding(toLength: 29, withPad: " ", startingAt: 0), padded, good ? "as expected" : "MISMATCH")
}

let httpsRows: [(String, String?, (String) -> Bool)] = [
    ("https_via_proxy (enforce egress policy)", enforced["https_via_proxy"], { $0 == "proxy:HTTP/1.1 403 Forbidden" }),
    ("https_via_proxy (forwarding egress policy)", forwarded["https_via_proxy"], { $0 == "ok:fixture-ok" }),
    ("https_via_proxy (shadow sandbox)", shadowed["https_via_proxy"], { $0 == "proxy:HTTP/1.1 403 Forbidden" }),
]
print("")
for (name, value, accept) in httpsRows {
    let good = value.map(accept) ?? false
    if !good { failures += 1 }
    print(name.padding(toLength: 45, withPad: " ", startingAt: 0), value ?? "missing", good ? "as expected" : "MISMATCH")
}
Thread.sleep(forTimeInterval: 0.3)
print("\nproxy decisions, enforce egress policy:")
for decision in enforcingSink.decisions { print("  \(decision.target.label) \(decision.decision) \(decision.rule)") }
print("proxy decisions, forwarding egress policy:")
for decision in forwardingSink.decisions { print("  \(decision.target.label) \(decision.decision) \(decision.rule)") }
let inside = fileManager.fileExists(atPath: workspace + "/inside.txt")
let leaked = fileManager.fileExists(atPath: outside + "/outside.txt")
print("\nafter the four runs: workspace file exists \(inside), outside file exists \(leaked) (shadow run creates it)")
print(failures == 0 ? "RESULT: all checks as expected" : "RESULT: \(failures) mismatches")
exit(failures == 0 ? 0 : 1)
