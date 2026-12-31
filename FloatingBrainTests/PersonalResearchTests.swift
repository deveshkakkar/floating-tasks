import XCTest
@testable import FloatingBrain

final class PersonalResearchTests: XCTestCase {
    func testLocalResearchIsOptInAndExcludesPrivateAndHandledThoughts() {
        let privateThought = ThoughtRecord(text: "Private thought that should stay hidden", isPrivate: true)
        var handled = ThoughtRecord(text: "A handled thought should not become a new insight")
        handled.taskCreatedAt = Date()
        let ordinary = ThoughtRecord(text: "Explore a small e-ink display for the dashboard")

        XCTAssertNil(PersonalResearch.insight(for: ordinary))
        let enabled = ResearchPreferences(enabled: true, dailyBudget: 3, paused: false)
        XCTAssertNotNil(PersonalResearch.insight(for: ordinary, preferences: enabled))
        XCTAssertNil(PersonalResearch.insight(for: privateThought, preferences: enabled))
        XCTAssertNil(PersonalResearch.insight(for: handled, preferences: enabled))
    }

    func testBudgetPauseAndDeduplicationAreDeterministic() {
        let thought = ThoughtRecord(text: "Consider the Raspberry Pi display project")
        let duplicate = ThoughtRecord(id: thought.id, text: thought.text)
        let preferences = ResearchPreferences(enabled: true, dailyBudget: 1, paused: false)
        let insights = PersonalResearch.insights(for: [thought, duplicate], preferences: preferences)
        XCTAssertEqual(insights.count, 1)
        XCTAssertEqual(insights.first?.thoughtID, thought.id)
        XCTAssertTrue(PersonalResearch.insights(for: [thought], preferences: ResearchPreferences(enabled: true, dailyBudget: 3, paused: true)).isEmpty)
    }

    func testDailyAdmissionsAreIdempotentAndDismissingDoesNotRefundBudget() throws {
        var state = ResearchState()
        state.preferences = ResearchPreferences(enabled: true, dailyBudget: 1)
        let a = try XCTUnwrap(PersonalResearch.insight(for: ThoughtRecord(text: "Explore garden tools"), preferences: state.preferences))
        let b = try XCTUnwrap(PersonalResearch.insight(for: ThoughtRecord(text: "Explore bike routes"), preferences: state.preferences))
        XCTAssertEqual(state.admit([a,b], day: "one").map(\.thoughtID), [a.thoughtID])
        XCTAssertEqual(state.admit([a], day: "one").count, 1)
        XCTAssertEqual(state.usedToday, 1)
        state.dismissed.insert(a.thoughtID)
        XCTAssertTrue(state.admit([a,b], day: "one").isEmpty)
        XCTAssertEqual(state.admit([a,b], day: "two").map(\.thoughtID), [b.thoughtID])
    }

    func testFollowUpEvidenceAppearsInTheInsight() {
        let followUp = ThoughtFollowUp(text: "The dashboard now exposes agent waiting status")
        let thought = ThoughtRecord(text: "Build a display for agent status", followUps: [followUp])
        let preferences = ResearchPreferences(enabled: true, dailyBudget: 2, paused: false)
        let insight = PersonalResearch.insight(for: thought, preferences: preferences)
        XCTAssertEqual(insight?.evidence, followUp.text)
        XCTAssertTrue(insight?.summary.contains("follow-up") == true)
    }

    func testThemesUseMultipleDatedThoughtsAndOwnerScopedStore() throws {
        let first = ThoughtRecord(text: "Raspberry Pi dashboard", capturedAt: Date(timeIntervalSince1970: 10))
        let second = ThoughtRecord(text: "Raspberry Pi agents", capturedAt: Date(timeIntervalSince1970: 20))
        XCTAssertTrue(PersonalResearch.themes(for: [first, second]).contains { $0.name == "Raspberry" && $0.thoughtIDs.count == 2 })
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PersonalResearchStore(owner: UUID(), directory: dir)
        var state = try store.read()
        state.preferences.enabled = true
        state.themes = PersonalResearch.themes(for: [first, second])
        try store.write(state)
        XCTAssertEqual(try store.read(), state)
        XCTAssertTrue(try PersonalResearchStore(owner: UUID(), directory: dir).read().themes.isEmpty)
    }
}
