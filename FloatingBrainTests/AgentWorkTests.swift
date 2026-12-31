import XCTest
@testable import FloatingBrain

final class AgentWorkTests: XCTestCase {
    func testReviewFingerprintChangesWithNewEvidence() {
        var note = ThoughtRecord(text: "Private wording")
        let before = AgentWorkDecision.revision(of: note)
        XCTAssertEqual(before.count, 64)
        note.followUps.append(ThoughtFollowUp(text: "New evidence"))
        XCTAssertNotEqual(AgentWorkDecision.revision(of: note), before)
    }

    func testDecisionUsesSeparateApprovalActionAndOutcomeKind() throws {
        let decision = AgentWorkDecision(action: "approve", id: UUID(), kind: "outcome",
                                         integrationId: nil, title: "Verify deployment",
                                         externalId: "task-1", modifiedAt: "rev-1", autoComplete: true)
        let data = try JSONEncoder().encode(decision)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["action"] as? String, "approve")
        XCTAssertEqual(json["kind"] as? String, "outcome")
        XCTAssertEqual(json["autoComplete"] as? Bool, true)
        XCTAssertEqual(json["modifiedAt"] as? String, "rev-1")
    }

    func testWorkItemDecodesEvidenceFields() throws {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id.uuidString, "kind": "research", "status": "PENDING",
            "title": "Find feasibility", "autoComplete": false
        ])
        let item = try JSONDecoder().decode(AgentWorkItem.self, from: data)
        XCTAssertEqual(item.id, id)
        XCTAssertEqual(item.kind, "research")
        XCTAssertEqual(item.status, "PENDING")
        XCTAssertNil(item.result)
    }
}
