// Checks console framing and policy validation for the Virtualization.framework spike without booting a VM.
// Covers split reads, boot noise between frames, empty streams, malformed frames and the fail-closed host list.

import XCTest

@testable import VZSpikeCore

final class ChannelProtocolTests: XCTestCase {
    func testRequestRoundTripsScriptThroughBase64() throws {
        let data = encodeRequest(id: 7, script: "echo hi; exit 3")
        let line = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(line.hasPrefix("RUN 7 "))
        XCTAssertTrue(line.hasSuffix("\n"))
        let payload = line.dropFirst(6).dropLast()
        XCTAssertEqual(String(decoding: Data(base64Encoded: String(payload))!, as: UTF8.self), "echo hi; exit 3")
    }

    func testParsesReadyAndResultAcrossSplitReads() {
        var parser = ChannelParser()
        let out = Data("hello\n".utf8).base64EncodedString()
        let frame = "kernel noise\n@@READY 1.25\n@@DONE 1 3 \(out) -\n"
        let bytes = Data(frame.utf8)
        var events: [GuestEvent] = []
        for start in stride(from: 0, to: bytes.count, by: 5) {
            events += parser.feed(bytes[start..<min(start + 5, bytes.count)])
        }
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[0], .log("kernel noise"))
        XCTAssertEqual(events[1], .ready(guestUptime: 1.25))
        XCTAssertEqual(
            events[2],
            .result(CommandResult(id: 1, exitStatus: 3, standardOutput: Data("hello\n".utf8), standardError: Data())))
    }

    func testMalformedFramesBecomeLogLines() {
        var parser = ChannelParser()
        let events = parser.feed(Data("@@DONE x 0 - -\n@@DONE 1 0 !!! -\r\n@@READY nope\n".utf8))
        XCTAssertEqual(events.count, 3)
        for event in events {
            if case .log = event { continue }
            XCTFail("expected log, got \(event)")
        }
    }

    func testPartialLineWaitsForNewline() {
        var parser = ChannelParser()
        XCTAssertTrue(parser.feed(Data("@@READY 2.0".utf8)).isEmpty)
        XCTAssertEqual(parser.feed(Data("\n".utf8)), [.ready(guestUptime: 2.0)])
    }

    func testPolicyRefusesHostsMissingWorkspaceAndBadLimits() {
        var policy = GuestPolicy(workspace: "/w")
        XCTAssertNoThrow(try policy.validate(fileExists: { _ in true }))
        XCTAssertThrowsError(try policy.validate(fileExists: { _ in false })) {
            XCTAssertEqual($0 as? GuestPolicyError, .workspaceMissing("/w"))
        }
        policy.allowedHosts = ["example.com"]
        XCTAssertThrowsError(try policy.validate(fileExists: { _ in true })) {
            XCTAssertEqual($0 as? GuestPolicyError, .hostsNotSupported)
        }
        policy.allowedHosts = []
        policy.readOnlyPaths = ["/etc"]
        XCTAssertThrowsError(try policy.validate(fileExists: { _ in true })) {
            XCTAssertEqual($0 as? GuestPolicyError, .readOnlyPathsNotSupported)
        }
        policy.readOnlyPaths = []
        policy.limits.memoryMegabytes = 64
        XCTAssertThrowsError(try policy.validate(fileExists: { _ in true }))
        policy.limits.memoryMegabytes = 512
        policy.timeoutSeconds = 0
        XCTAssertThrowsError(try policy.validate(fileExists: { _ in true })) {
            XCTAssertEqual($0 as? GuestPolicyError, .invalidTimeout)
        }
    }

    func testPreludeAppliesLimits() {
        let prelude = GuestPolicy(workspace: "/w").guestPrelude()
        XCTAssertTrue(prelude.contains("ulimit -u 256"))
        XCTAssertTrue(prelude.contains("ulimit -n 256"))
    }
}
