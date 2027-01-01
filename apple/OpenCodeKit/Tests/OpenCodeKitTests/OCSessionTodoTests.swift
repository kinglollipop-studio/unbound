import Testing
@testable import OpenCodeKit

@Suite struct OCSessionTodoTests {
    private struct TodoSnapshot: Equatable, Sendable {
        let content: String
        let status: String
        init(_ content: String, _ status: String) { self.content = content; self.status = status }
    }

    private static let malformedPayloads: [OCValue] = [
        .null,
        "not an array",
        123,
        true,
        ["content": "Wrapped", "status": "pending"],
        [.null, ["content": "", "status": "completed"], ["content": 7]],
    ]

    private func snapshot(_ todos: [OCSessionTodo]?) -> [TodoSnapshot]? {
        todos?.map { TodoSnapshot($0.content, $0.status) }
    }

    private func todoItem(_ content: String, status: String) -> OCValue {
        ["content": .string(content), "status": .string(status)]
    }

    private func todoTool(
        _ todos: OCValue,
        id: String = "tool_1",
        name: String = "todowrite",
        status: String = "completed"
    ) -> OCValue {
        [
            "id": .string(id),
            "type": "tool",
            "name": .string(name),
            "state": ["status": .string(status), "input": ["todos": todos]],
        ]
    }

    private func message(_ id: String, type: String = "assistant", parts: [OCValue] = []) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": .string(type), "content": .array(parts)])
    }

    @Test func emptyMessagesReturnNil() {
        #expect(OCSessionTodo.latest([], boundary: nil) == nil)
    }

    @Test func ignoresNonCompletedNonAssistantAndOtherTools() throws {
        let fakeTextPart: OCValue = [
            "id": "t_text",
            "type": "text",
            "name": "todowrite",
            "state": ["status": "completed", "input": ["todos": [todoItem("Fake part", status: "pending")]]],
        ]
        let messages = [
            try message("msg_1", type: "user", parts: [todoTool([todoItem("User item", status: "pending")])]),
            try message("msg_2", type: "system", parts: [todoTool([todoItem("System item", status: "pending")])]),
            try message("msg_3", parts: [
                fakeTextPart,
                todoTool([todoItem("Wrong tool", status: "pending")], id: "t2", name: "todoread"),
                todoTool([todoItem("Pending call", status: "pending")], id: "t3", status: "pending"),
                todoTool([todoItem("Running call", status: "in_progress")], id: "t4", status: "running"),
                todoTool([todoItem("Failed call", status: "completed")], id: "t5", status: "error"),
            ]),
        ]
        #expect(OCSessionTodo.latest(messages, boundary: nil) == nil)
    }

    @Test func preservesAllStockStatusesOrderAndExtraFields() throws {
        let items: OCValue = [
            ["content": "First", "status": "pending", "priority": "high"],
            todoItem("Second", status: "in_progress"),
            todoItem("Third", status: "completed"),
            todoItem("Fourth", status: "cancelled"),
        ]
        let messages = [try message("msg_1", parts: [todoTool(items)])]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: nil)) == [
            TodoSnapshot("First", "pending"),
            TodoSnapshot("Second", "in_progress"),
            TodoSnapshot("Third", "completed"),
            TodoSnapshot("Fourth", "cancelled"),
        ])
    }

    @Test func replacesOldItemsWithLatestCompletedAcrossAndWithinMessages() throws {
        let messages = [
            try message("msg_1", parts: [
                todoTool([todoItem("Old one", status: "pending"), todoItem("Old two", status: "completed")], id: "t1"),
            ]),
            try message("msg_2", parts: [
                todoTool([todoItem("Middle", status: "in_progress")], id: "t2"),
                todoTool([todoItem("Current", status: "in_progress")], id: "t3"),
                todoTool([todoItem("Still running", status: "pending")], id: "t4", status: "running"),
                todoTool([todoItem("Other tool", status: "pending")], id: "t5", name: "bash"),
            ]),
            try message("msg_3", type: "user", parts: [todoTool([todoItem("Spoofed", status: "pending")], id: "t6")]),
            try message("msg_4", parts: [todoTool([todoItem("Failed update", status: "pending")], id: "t7", status: "error")]),
        ]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: nil)) == [TodoSnapshot("Current", "in_progress")])
    }

    @Test func successfulListClearedReturnsEmptyListOverOldItems() throws {
        let messages = [
            try message("msg_1", parts: [todoTool([todoItem("Old item", status: "pending")], id: "t1")]),
            try message("msg_2", parts: [todoTool(.array([]), id: "t2")]),
            try message("msg_3", parts: [todoTool([todoItem("Unfinished", status: "in_progress")], id: "t3", status: "running")]),
        ]
        let todos = try #require(OCSessionTodo.latest(messages, boundary: nil))
        #expect(todos.isEmpty)
    }

    @Test func boundaryExcludesBoundaryMessageAndSubsequentUpdates() throws {
        let messages = [
            try message("msg_1", parts: [todoTool([todoItem("First list", status: "pending")], id: "t1")]),
            try message("msg_2", type: "user"),
            try message("msg_3", parts: [todoTool([todoItem("Second list", status: "in_progress")], id: "t2")]),
            try message("msg_4", parts: [todoTool(.array([]), id: "t3")]),
        ]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: "msg_2")) == [TodoSnapshot("First list", "pending")])
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: "msg_3")) == [TodoSnapshot("First list", "pending")])
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: "msg_4")) == [TodoSnapshot("Second list", "in_progress")])
    }

    @Test func boundaryBeforeAnyCompletedTodoWriteReturnsNil() throws {
        let messages = [
            try message("msg_1", type: "user"),
            try message("msg_2", parts: [todoTool([todoItem("Later item", status: "pending")], id: "t1")]),
        ]
        #expect(OCSessionTodo.latest(messages, boundary: "msg_1") == nil)
        #expect(OCSessionTodo.latest(messages, boundary: "msg_2") == nil)
    }

    @Test func unknownOrEmptyBoundaryIncludesAllMessages() throws {
        let messages = [
            try message("msg_1", parts: [todoTool([todoItem("Old item", status: "pending")], id: "t1")]),
            try message("msg_2", parts: [todoTool([todoItem("Latest item", status: "completed")], id: "t2")]),
        ]
        let expected = [TodoSnapshot("Latest item", "completed")]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: "msg_unknown")) == expected)
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: "")) == expected)
    }

    @Test func missingAndUnknownStatusesDefaultToPending() throws {
        let cases: [(String, OCValue?)] = [
            ("Missing status", nil),
            ("Null status", .null),
            ("Empty status", ""),
            ("Unknown status", "done"),
            ("Single l spelling", "canceled"),
            ("Uppercase status", "COMPLETED"),
            ("Numeric status", 1),
            ("Boolean status", true),
            ("Array status", ["completed"]),
            ("Object status", ["value": "completed"]),
        ]
        let items: OCValue = .array(cases.map { content, status in
            var entry: [String: OCValue] = ["content": .string(content)]
            if let status { entry["status"] = status }
            return .object(entry)
        })
        let messages = [try message("msg_1", parts: [todoTool(items)])]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: nil)) == cases.map { TodoSnapshot($0.0, "pending") })
    }

    @Test func malformedContentEntriesAreSkipped() throws {
        let items: OCValue = [
            .null,
            "plain string",
            42,
            true,
            ["nested"],
            .object([:]),
            ["content": .null, "status": "completed"],
            ["content": "", "status": "in_progress"],
            ["content": 99, "status": "pending"],
            ["content": true, "status": "pending"],
            ["content": ["array"], "status": "pending"],
            ["content": ["text": "object"], "status": "pending"],
            ["content": "Valid active", "status": "in_progress"],
            ["content": "Valid fallback"],
        ]
        let messages = [try message("msg_1", parts: [todoTool(items)])]
        #expect(snapshot(OCSessionTodo.latest(messages, boundary: nil)) == [
            TodoSnapshot("Valid active", "in_progress"),
            TodoSnapshot("Valid fallback", "pending"),
        ])
    }

    @Test(arguments: OCSessionTodoTests.malformedPayloads)
    func malformedTodosPayloadOverridesOldItemsWithEmptyList(_ payload: OCValue) throws {
        let messages = [
            try message("msg_1", parts: [todoTool([todoItem("Old item", status: "pending")], id: "t1")]),
            try message("msg_2", parts: [todoTool(payload, id: "t2")]),
        ]
        let todos = try #require(OCSessionTodo.latest(messages, boundary: nil))
        #expect(todos.isEmpty)
    }

    @Test func missingInputOrTodosFieldOverridesOldItemsWithEmptyList() throws {
        let oldMessage = try message("msg_1", parts: [todoTool([todoItem("Old item", status: "pending")], id: "t1")])
        let missingTodos: OCValue = [
            "id": "t2", "type": "tool", "name": "todowrite",
            "state": ["status": "completed", "input": .object([:])],
        ]
        let missingInput: OCValue = [
            "id": "t3", "type": "tool", "name": "todowrite",
            "state": ["status": "completed"],
        ]
        #expect(try #require(OCSessionTodo.latest([oldMessage, try message("msg_2", parts: [missingTodos])], boundary: nil)).isEmpty)
        #expect(try #require(OCSessionTodo.latest([oldMessage, try message("msg_3", parts: [missingInput])], boundary: nil)).isEmpty)
    }

    @Test func iconsReflectEachStepStatusRegardlessOfOrder() {
        #expect(OCSessionTodo(id: 0, content: "First", status: "pending").icon == "circle")
        #expect(OCSessionTodo(id: 1, content: "Second", status: "in_progress").icon == "circle.dotted")
        #expect(OCSessionTodo(id: 2, content: "Third", status: "completed").icon == "checkmark.circle.fill")
        #expect(OCSessionTodo(id: 3, content: "Fourth", status: "cancelled").icon == "minus.circle")
    }
}
