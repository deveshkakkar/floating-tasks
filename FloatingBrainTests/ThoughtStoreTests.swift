import XCTest
@testable import FloatingBrain

final class ThoughtStoreTests: XCTestCase {
    func testThoughtsPersistInAnAccountScopedKeyAndKeepFollowUps() {
        let defaults = UserDefaults(suiteName: "ThoughtStoreTests.(UUID().uuidString)")!
        let firstAccount = UUID()
        let secondAccount = UUID()
        let first = ThoughtStore(sessionID: firstAccount, defaults: defaults)
        let second = ThoughtStore(sessionID: secondAccount, defaults: defaults)
        let thought = ThoughtRecord(text: "Try an e-ink agent display")
        var updated = [thought]
        updated[0].followUps.append(ThoughtFollowUp(text: "Use the waiting-for-input count"))
        first.write(updated)

        XCTAssertEqual(first.read(), updated)
        XCTAssertTrue(second.read().isEmpty)
        XCTAssertEqual(first.read()[0].text, thought.text)
        XCTAssertEqual(first.read()[0].followUps[0].text, "Use the waiting-for-input count")
    }

    func testCaptureInboxStillEncodesTaskMetadataWithoutThoughts() {
        let defaults = UserDefaults(suiteName: "CaptureInboxTests.(UUID().uuidString)")!
        let inbox = CaptureInbox(defaults: defaults)
        let task = CapturedTask(text: "A task", dueAt: Date(timeIntervalSince1970: 100), priority: 1,
                                repeatFrequency: "weekly")
        inbox.append(task)
        XCTAssertEqual(inbox.pending(), [task])
        XCTAssertNotEqual(inbox.pending().first?.text, "A thought")
    }
}
