import Foundation
import XCTest
@testable import NahtV0MixerApp

final class ForwardExclusionsTests: XCTestCase {
    private func apply(_ controller: RouteController, _ requests: [String: RouteRequest],
                       enabled: Bool = true, extra: Set<UInt32> = []) async {
        await withCheckedContinuation { continuation in
            controller.apply(requests, mixerEnabled: enabled, additionalExclusions: extra) { _, _ in
                continuation.resume()
            }
        }
    }

    func testExclusionsBeforeTapCreationAndUntilRouteStopped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ForwardExclusions.json")
        var snapshots: [ForwardExclusions.Snapshot] = []
        let publisher = ForwardExclusions(directory: dir, notify: {
            do {
                let bytes = try Data(contentsOf: file)
                let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(Set(keys.keys), ["pid", "enabled", "excluded"])
                let snapshot = try JSONDecoder().decode(ForwardExclusions.Snapshot.self, from: bytes)
                XCTAssertEqual(snapshot.pid, getpid())
                snapshots.append(snapshot)
                for (url, mode) in [(dir, 0o700), (file, 0o600)] {
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    XCTAssertEqual(attrs[.posixPermissions] as? Int, mode)
                }
            } catch { XCTFail("Invalid notification: \(error)") }
        }, onError: { XCTFail("Failed to write exclusions") })
        var stopped: [[UInt32]] = []
        let controller = RouteController(exclusions: publisher, makeRoute: { request in
            XCTAssertTrue(Set(request.processIDs).isSubset(of: snapshots.last?.excluded ?? []))
            return TestRoute {
                stopped.append(snapshots.last?.excluded ?? [])
            }
        })
        var request = RouteRequest(processIDs: [7, 2, 7], outputID: 42, sampleRate: 48_000, gain: 0)
        await apply(controller, ["app": request], extra: [0, 3])
        XCTAssertEqual(snapshots.last?.excluded, [2, 3, 7])
        request = RouteRequest(processIDs: [7, 2, 7], outputID: 42, sampleRate: 48_000, gain: 0.37)
        await apply(controller, ["app": request], extra: [3])
        XCTAssertEqual(snapshots.count, 1, "The gain knob must not recreate the capture")
        request = RouteRequest(processIDs: [9], outputID: 42, sampleRate: 48_000, gain: 0.37)
        await apply(controller, ["app": request])
        XCTAssertEqual(stopped, [[2, 7, 9]], "Both sources stay covered through replacement")
        XCTAssertEqual(snapshots.last?.excluded, [9])
        await apply(controller, [:], enabled: false, extra: [9])
        XCTAssertEqual(stopped.last, [9])
        XCTAssertEqual(snapshots.last, .init(pid: getpid(), enabled: false, excluded: []))
        let count = snapshots.count
        controller.stopAll()
        XCTAssertEqual(snapshots.count, count)
    }

    func testFailedTapStillExcludesRequestedMuteThroughDeviceChange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ForwardExclusions.json")
        let publisher = ForwardExclusions(directory: dir, notify: {}, onError: { XCTFail("Unexpected I/O error") })
        func read() throws -> ForwardExclusions.Snapshot {
            try JSONDecoder().decode(ForwardExclusions.Snapshot.self, from: Data(contentsOf: file))
        }
        let controller = RouteController(exclusions: publisher, makeRoute: { _ in throw POSIXError(.EIO) })
        let request = RouteRequest(processIDs: [19], outputID: 42, sampleRate: 48_000, gain: 0)
        await apply(controller, ["app": request])
        XCTAssertEqual(try read().excluded, [19])
        controller.stopAll(preserveExclusions: true)
        XCTAssertEqual(try read().excluded, [19])
        controller.stopAll()
        XCTAssertEqual(try read(), .init(pid: getpid(), enabled: false, excluded: []))
    }

    func testRejectsSymlinkDirectoryAndRetriesOnNextReconciliation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("mixer")
        try fm.createSymbolicLink(at: dir, withDestinationURL: root)
        var failures = 0
        let publisher = ForwardExclusions(directory: dir, notify: {}, onError: { failures += 1 })
        publisher.publish(enabled: true, ids: [19])
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("ForwardExclusions.json").path))
        try fm.removeItem(at: dir)
        publisher.publish(enabled: true, ids: [19])
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("ForwardExclusions.json").path))
    }
}

private final class TestRoute: MixerAudioRoute {
    private let onStop: () -> Void
    init(_ onStop: @escaping () -> Void) { self.onStop = onStop }
    let processedFrameCount: UInt64 = 1
    let hasRenderFailure = false
    let configurationIsCurrent = true
    func setGain(_ gain: Float) {}
    func stop() { onStop() }
}
