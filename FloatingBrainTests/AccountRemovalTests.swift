import XCTest
@testable import FloatingBrain

final class AccountRemovalTests: XCTestCase {
    func testUnassignedCaptureCannotReplayOnAnotherAccount() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = try JSONEncoder().encode([CapturedTask(text: "Old owner")])
        defaults.set(legacy, forKey: "pending-captures")
        CaptureInbox.quarantineLegacy(in: defaults)
        CaptureInbox.quarantineLegacy(in: defaults)
        XCTAssertNil(defaults.data(forKey: "pending-captures"))
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("unassigned-captures-") }
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(defaults.data(forKey: try XCTUnwrap(keys.first)), legacy)
    }

    func testCleanupIsRepeatableAndScopedToOwner() throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UUID(), other = UUID()
        let shares = SharedDropInbox(directory: directory.appendingPathComponent("shares"))
        try shares.bind(owner)
        try shares.enqueue(CapturedTask(text: "Queued"), destination: .brain, owner: owner)
        for id in [owner, other] {
            try ThoughtStore(owner: id, directory: directory).write([ThoughtRecord(text: "Fixture")])
        }
        for _ in 0..<2 { try LocalRemoval.clear(owner: owner, shares: shares, directory: directory) }
        XCTAssertNil(shares.activeOwner)
        XCTAssertTrue(try shares.pending(owner).isEmpty)
        XCTAssertTrue(try ThoughtStore(owner: owner, directory: directory).read().isEmpty)
        XCTAssertEqual(try ThoughtStore(owner: other, directory: directory).read().count, 1)
    }
}
