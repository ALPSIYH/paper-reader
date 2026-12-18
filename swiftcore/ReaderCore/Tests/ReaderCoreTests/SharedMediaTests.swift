import Foundation
import XCTest
@testable import ReaderCore

/// Synthetic documents and an isolated local sync directory. No iCloud, network or user library.
final class SharedMediaTests: XCTestCase {
    private var base: URL!
    private var cloud: URL { base.appendingPathComponent("cloud") }
    private var mac: URL { base.appendingPathComponent("mac") }
    private var phone: URL { base.appendingPathComponent("phone") }
    private let id = "paper-3205"
    private let reading = "bilingual_v1.md"
    private let media = ReaderSharedMedia()
    private let fm = FileManager.default
    override func setUpWithError() throws {
        base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for dir in [cloud, phone, mac] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        for dir in [phone, mac] { try put("PDF original", dir, "source.pdf") }
    }
    override func tearDownWithError() throws { try fm.removeItem(at: base) }
    private func put(_ s: String, _ dir: URL, _ name: String) throws {
        try Data(s.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
    }
    private func cycle(_ dir: URL, paper: String? = nil) throws -> ReaderSharedMedia.Exchange {
        func local(_ name: String) -> URL? {
            let path = dir.appendingPathComponent(name)
            return fm.fileExists(atPath: path.path) ? path : nil
        }
        return try media.exchange(root: cloud, paper: paper ?? id, pdf: dir.appendingPathComponent("source.pdf"),
                                  draft: local(reading), digest: local("summary.json"), draftFolder: dir, digestFolder: dir)
    }
    private var packets: URL { cloud.appendingPathComponent("products-v1/" + id) }

    func testTwoDirectionsIncludeOnlyReferencedImagesAndNoPDF() throws {
        try fm.createDirectory(at: mac.appendingPathComponent("assets"), withIntermediateDirectories: false)
        let body = "# Example\n![figure](assets/sha256-412-p3.png)"
        let digest = #"{"chapters":[{"zh":"一","en":"1","body":"test"}]}"#
        try put(body, mac, reading)
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try image.write(to: mac.appendingPathComponent("assets/sha256-412-p3.png"))
        try put("unused", mac, "assets/other.png")
        try put(digest, phone, "summary.json")
        XCTAssertEqual(try cycle(mac).sent, 1)
        let r = try cycle(phone)
        XCTAssertEqual(r.received, 1)
        XCTAssertEqual(r.sent, 1)
        XCTAssertEqual(try cycle(mac).received, 1)
        XCTAssertEqual(try String(contentsOf: mac.appendingPathComponent("summary.json"), encoding: .utf8), digest)
        XCTAssertEqual(try String(contentsOf: phone.appendingPathComponent(reading), encoding: .utf8), body)
        XCTAssertEqual(try Data(contentsOf: phone.appendingPathComponent("assets/sha256-412-p3.png")), image)
        XCTAssertFalse(fm.fileExists(atPath: phone.appendingPathComponent("assets/other.png").path))
        XCTAssertEqual(try ReaderSharedMedia.paperIDs(in: cloud), [id])
        XCTAssertEqual(try cycle(phone).sent, 0)
        XCTAssertEqual(try cycle(mac).conflicts, 0)
        let items = try fm.contentsOfDirectory(at: packets, includingPropertiesForKeys: nil)
        XCTAssertEqual(items.count, 2)
        for file in items {
            let raw = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(raw.contains(Data("PDF original".utf8).base64EncodedString()))
            XCTAssertFalse(raw.contains(base.path))
            XCTAssertFalse(raw.contains("unused"))
        }
    }
    func testDifferentSourceOrIDDoesNotMatchAndNeitherRevisionIsOverwritten() throws {
        try put("desktop reading", mac, reading)
        XCTAssertEqual(try cycle(mac).sent, 1)
        XCTAssertEqual(try cycle(phone, paper: "other").received, 0)
        try put("replaced PDF", phone, "source.pdf")
        XCTAssertEqual(try cycle(phone).received, 0)
        try put("PDF original", phone, "source.pdf")
        try put("personal revision", phone, reading)
        XCTAssertEqual(try cycle(phone).conflicts, 1)
        XCTAssertEqual(try cycle(mac).conflicts, 1)
        XCTAssertEqual(try String(contentsOf: phone.appendingPathComponent(reading), encoding: .utf8), "personal revision")
        XCTAssertEqual(try String(contentsOf: mac.appendingPathComponent(reading), encoding: .utf8), "desktop reading")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: packets.path).count, 2)
    }
    func testAnExistingDraftCannotBeReassignedWhenItsPDFChanges() throws {
        try put("first", mac, reading)
        _ = try cycle(mac)
        XCTAssertEqual(try cycle(phone).received, 1)
        try put("different PDF", phone, "source.pdf")
        XCTAssertThrowsError(try cycle(phone))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: packets.path).count, 1)
    }
    func testRenamedPDFAndCredentialFieldsAreNotShared() throws {
        try put("![example](bad.png)", mac, reading)
        try put("%PDF-1.7", mac, "bad.png")
        XCTAssertThrowsError(try cycle(mac))
        try put("API_KEY=EXAMPLE_VALUE_FOR_TEST_ONLY", mac, reading)
        XCTAssertThrowsError(try cycle(mac))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: packets.path).count, 0)
    }
    func testUnprovenMultiVersionProductsRemainLocal() throws {
        try put("notes kept locally", mac, reading)
        try put(#"{"chapters":[]}"#, mac, "summary.json")
        let md = mac.appendingPathComponent(reading), summary = mac.appendingPathComponent("summary.json")
        let pdf = mac.appendingPathComponent("source.pdf")
        let change = try media.exchange(root: cloud, paper: id, pdf: pdf, draft: md, digest: summary,
                                        draftFolder: mac, digestFolder: mac, multiplePDFs: true)
        XCTAssertEqual(change.sent, 0)
        XCTAssertEqual(change.conflicts, 2)
        XCTAssertTrue(ReaderSharedMedia.canDisplay(md, paper: id, pdf: pdf))
        XCTAssertTrue(ReaderSharedMedia.canDisplay(summary, paper: id, pdf: pdf))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: packets.path), [])
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: mac.path).contains { $0.hasSuffix(".source") })
    }

    func testBoundContentSurvivesSwitchAndIsNotUsedForAnotherPDF() throws {
        try put("bound text", mac, reading)
        try put(#"{"chapters":[]}"#, mac, "summary.json")
        XCTAssertEqual(try cycle(mac).sent, 2)
        XCTAssertEqual(try cycle(phone).received, 2)
        let pdf = phone.appendingPathComponent("source.pdf"), md = phone.appendingPathComponent(reading)
        let digest = phone.appendingPathComponent("summary.json")
        XCTAssertTrue(ReaderSharedMedia.canDisplay(md, paper: id, pdf: pdf))
        try put("other version", phone, "source.pdf")
        XCTAssertThrowsError(try cycle(phone))
        XCTAssertFalse(ReaderSharedMedia.canDisplay(md, paper: id, pdf: pdf))
        XCTAssertFalse(ReaderSharedMedia.canDisplay(digest, paper: id, pdf: pdf))
        XCTAssertEqual(try String(contentsOf: md, encoding: .utf8), "bound text")
        try put("hand edited", phone, reading)
        XCTAssertTrue(ReaderSharedMedia.canDisplay(md, paper: id, pdf: pdf))
        let changed = try media.exchange(root: cloud, paper: id, pdf: pdf, draft: md, digest: nil,
                                         draftFolder: phone, digestFolder: phone, multiplePDFs: true)
        XCTAssertEqual(changed.sent, 0)
    }
    func testMultiVersionSelectionIsDeterministic() {
        let a = mac.appendingPathComponent("v1.pdf"), b = mac.appendingPathComponent("v2.pdf")
        let meta = [(label:"v1",file:"v1.pdf"), (label:"v2",file:"v2.pdf")]
        XCTAssertEqual(ReaderSharedMedia.preferredPDF([a,b], source:"pdfs/v1.pdf", versions:meta), a)
        XCTAssertEqual(ReaderSharedMedia.preferredPDF([b,a], source:"missing.pdf", versions:meta), b)
        XCTAssertEqual(ReaderSharedMedia.preferredPDF([b,a], source:"", versions:[]), b)
        XCTAssertEqual(ReaderSharedMedia.preferredPDF([a,b], source:"", versions:[]), b)
    }
    func testTamperedPacketIsRejectedBeforeWriting() throws {
        try put("first", mac, reading)
        _ = try cycle(mac)
        let packet = try XCTUnwrap(fm.contentsOfDirectory(at: packets, includingPropertiesForKeys: nil).first)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: packet)) as? [String: Any])
        json["body"] = Data("changed".utf8).base64EncodedString()
        try JSONSerialization.data(withJSONObject: json).write(to: packet)
        XCTAssertThrowsError(try cycle(phone))
        XCTAssertFalse(fm.fileExists(atPath: phone.appendingPathComponent(reading).path))
    }
    func testTraversalAndSymlinksAreRefused() throws {
        try put("![leak](%2e%2e/secret.png)", mac, reading)
        XCTAssertThrowsError(try cycle(mac))
        XCTAssertThrowsError(try cycle(mac, paper: "../outside"))
        try put("![leak](assets/secret.png)", mac, reading)
        try put("not a figure", base, "secret.png")
        try fm.createSymbolicLink(at: mac.appendingPathComponent("assets"), withDestinationURL: base)
        XCTAssertThrowsError(try cycle(mac))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: packets.path).count, 0)
    }
    func testAudioCompatibilityAndRecipeIsolation() throws {
        let app = try CoreApp(dataDir: base.appendingPathComponent("app"), dev: true)
        defer { CoreShell.shared(app).shutdown() }
        let service = SpeechCatalog.service(app), voice = service.defaultVoice
        let settings = CoreSpeech.shared(app).recipeSettings("plus", "cloud")
        let text = "A synthetic recording."
        let recipe = CoreSpeech.recipeIdOf("plus", voice, settings)
        let wire = ReaderSharedMedia.audioName(text: text, voice: voice, model: service.modelTag)
        XCTAssertEqual(wire, CoreSpeech.fileName(recipe: recipe, text: text))
        XCTAssertNotEqual(wire, ReaderSharedMedia.audioName(text: text, voice: voice, model: "other:model"))
        XCTAssertNotEqual(wire, ReaderSharedMedia.audioName(text: text, voice: "other", model: service.modelTag))
        XCTAssertNotEqual(wire, ReaderSharedMedia.audioName(text: text + "!", voice: voice, model: service.modelTag))
        XCTAssertNil(try ReaderSharedMedia.audio(root: cloud, name: wire, local: nil))
        let wav = phone.appendingPathComponent("sample.wav"), aac = phone.appendingPathComponent("sample.m4a")
        try SynthAudio.wavBytes(Data(repeating: 0, count: 48_000)).write(to: wav)
        try SharedAudio.encode(wav, to: aac)
        _ = try ReaderSharedMedia.audio(root: cloud, name: wire, local: aac)
        let stored = try XCTUnwrap(SharedAudio.target(cloud, name: wire))
        XCTAssertGreaterThan(try SharedAudio.decode(stored).count, 100)
        XCTAssertEqual(try ReaderSharedMedia.audio(root: cloud, name: wire, local: nil), try Data(contentsOf: aac))
        XCTAssertThrowsError(try ReaderSharedMedia.audio(root: cloud, name: "../outside", local: aac))
    }
}
