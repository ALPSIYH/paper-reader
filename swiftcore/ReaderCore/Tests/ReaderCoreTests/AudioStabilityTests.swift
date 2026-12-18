import Foundation
import XCTest
@testable import ReaderCore

/// Each test uses a new, empty directory. No configured voices, accounts, or network.
final class AudioStabilityTests: XCTestCase {
    private var root: URL!
    private var app: CoreApp!
    private var synth: CoreSynth!
    private var voice: String!
    private let text = "First sentence. Next sentence."

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        app = try CoreApp(dataDir: root, dev: true)
        synth = CoreSynth.shared(app)
        synth.engine.fake = true
        synth.engine.target = { [app = app!] in
            SynthTarget(service: SpeechCatalog.service(app), base: "http://127.0.0.1:9", hasKey: { false }, key: { "" })
        }
        voice = SpeechCatalog.service(app).defaultVoice
    }

    override func tearDownWithError() throws {
        synth?.stop()
        if let app { CoreShell.shared(app).shutdown() }
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func submit(_ line: String, redo: Bool = false) throws -> SynthWaiter {
        try synth.docs.sync {
            try synth.request(line, "plus", voice, "cloud", prio: redo ? 0 : 2,
                              origin: redo ? "redo" : "prebuild", sentences: ["First sentence.", "Next sentence."],
                              force: redo, docId: redo ? "second" : "first", n: 1)
        }
    }

    func testEndpointChangeRacingRedoKeepsBothWaiters() throws {
        let queued = try submit(text)
        // Signal from inside the worker's docs.sync. The test's docs.sync can
        // therefore change the endpoint only after the old target was captured.
        let captured = DispatchSemaphore(value: 0)
        let target = synth.engine.target
        synth.engine.target = {
            captured.signal()
            return target()
        }
        synth.start()
        XCTAssertEqual(captured.wait(timeout: .now() + 5), .success)
        let redo = try synth.docs.sync {
            let waiter = try submit(text, redo: true)
            synth.endpointChanged()
            return waiter
        }
        XCTAssertTrue(redo.wait(5))
        XCTAssertTrue(queued.wait(1), "An explicit redo must not strand the original prebuild on retry")
        XCTAssertEqual(queued.state, "done")
        XCTAssertEqual(queued.name, redo.name)
        XCTAssertEqual(synth.storedCount, 1)
        XCTAssertFalse(synth.busy)
    }

    func testFinishedWorkReleasesWaitersAndReusesAudio() throws {
        weak var finished: SynthWaiter?
        let name: String
        do {
            let waiter = try submit(text)
            finished = waiter
            synth.start()
            XCTAssertTrue(waiter.wait(5))
            name = try XCTUnwrap(waiter.name)
        }
        for _ in 0..<100 where finished != nil { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertNil(finished, "Completed work retained its waiter")
        for _ in 0..<1000 {
            let cached = try submit(text)
            XCTAssertTrue(cached.wait(0))
            XCTAssertEqual(cached.state, "cached")
            XCTAssertEqual(cached.name, name)
        }
        XCTAssertEqual(synth.storedCount, 1)
        XCTAssertEqual(try app.db.val("SELECT count(*) FROM usage") as? Int64, 0)
    }

    func testStopNotifiesAnInflightWaiterExactlyOnce() throws {
        let waiter = try submit(text)
        let gate = DispatchSemaphore(value: 0), claimed = DispatchSemaphore(value: 0)
        synth.onClaimed = { _ in claimed.signal(); _ = gate.wait(timeout: .now() + 5) }
        synth.start()
        XCTAssertEqual(claimed.wait(timeout: .now() + 5), .success)
        synth.stop()
        XCTAssertTrue(waiter.wait(1))
        XCTAssertEqual(waiter.state, "cancelled")
        gate.signal()
        for _ in 0..<400 where synth.busy { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertFalse(synth.busy)
        XCTAssertFalse(waiter.wait(0.05))
        XCTAssertEqual(waiter.state, "cancelled")
    }

    func testConcurrentLibraryScansDoNotDoubleCountInternalWrites() throws {
        let speech = synth.speech
        let goal = 24
        let requests = try (0..<goal).map { try submit("Section \($0). " + text) }
        let before = speech.generation
        synth.start()
        let end = Date().addingTimeInterval(12)
        while synth.busy && Date() < end {
            _ = try synth.docs.sync { try speech.indexScan() }
            Thread.sleep(forTimeInterval: 0.0004)
        }
        for w in requests { XCTAssertTrue(w.wait(1)); XCTAssertEqual(w.state, "done") }
        let final = try synth.docs.sync { try speech.indexScan() }
        XCTAssertEqual(final.changed, 0)
        XCTAssertEqual(speech.fileRecords.count, goal)
        XCTAssertEqual(speech.generation - before, goal)
        XCTAssertEqual(try app.db.val("SELECT count(*) FROM files WHERE machine='cloud' AND offsets IS NOT NULL") as? Int64, Int64(goal))
        XCTAssertEqual(try app.db.val("PRAGMA quick_check") as? String, "ok")
    }
}
