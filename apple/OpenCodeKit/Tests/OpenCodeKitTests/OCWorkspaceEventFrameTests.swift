import Foundation
import Testing
@testable import OpenCodeKit

struct OCWorkspaceEventFrameTests {
    @Test func ordinaryOutputIsNotDeliveredButWatchAndChecklistsAre() throws {
        let wire: OCValue = [
            "type": "session.tool.success", "durable": ["aggregateID": "ses_child", "seq": 81],
            "data": ["sessionID": "ses_child", "id": "tool_1", "assistantMessageID": "msg_1",
                     "metadata": ["todos": [["content": "Don't lose the checklist", "status": "completed"]]],
                     "content": [["type": "text", "text": "Invented file contents"],
                                 ["type": "text", "text": "- Page URL: https://example.com"],
                                 ["type": "file", "mime": "image/png", "url": "data:image/png;base64,AAAA"]]]
        ]
        let decoded = try JSONDecoder().decode(OCWorkspaceEventFrame.Payload.self, from: Data(wire.json().utf8)).value
        #expect(decoded["durable"] == wire["durable"])
        #expect(decoded["data"]["content"].array == Array(wire["data"]["content"].array.dropFirst()))
        #expect(OCSessionTodo.announced("session.tool.success", decoded["data"])?.map(\.content) == ["Don't lose the checklist"])
    }

    @Test func hiddenDecisionsAndUnknownExtensionsKeepTheirPayload() throws {
        for type in ["form.created", "permission.asked", "rpc.future.extension"] {
            let wire: OCValue = ["type": .string(type), "data": ["form": ["sessionID": "ses_hidden", "id": "form_1"],
                                                                   "extra": ["future": true]]]
            let decoded = try JSONDecoder().decode(OCWorkspaceEventFrame.Payload.self, from: Data(wire.json().utf8)).value
            #expect(decoded == wire)
        }
    }
}
