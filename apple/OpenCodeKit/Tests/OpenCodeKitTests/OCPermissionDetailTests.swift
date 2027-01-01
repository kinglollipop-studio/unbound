import Testing
@testable import OpenCodeKit

struct OCPermissionDetailTests {
    @Test func aShortenedCommandReplacesDetailsOnlyUntilTheFullRequestIsShown() {
        var preview = OCPermissionCommandPreview()
        #expect(!preview.showsWarning(detailsOpen: false))

        preview.setShortened(true, for: .input)
        preview.setShortened(true, for: .resource(0))
        #expect(preview.showsWarning(detailsOpen: false))
        #expect(!preview.showsWarning(detailsOpen: true))

        preview.setShortened(false, for: .input)
        #expect(preview.showsWarning(detailsOpen: false))
        preview.setShortened(false, for: .resource(0))
        #expect(!preview.showsWarning(detailsOpen: false))
    }

    @Test func aConnectedToolsInputReadsAsPlainRowsInFull() {
        let long = String(repeating: "Running late, see you at 6/7. ", count: 40) + "\nBring the charger."
        let metadata: OCValue = ["input": ["recipient_name": "Sam", "recipient": "+15550100", "text": .string(long)]]
        let rows = OCPermissionDetail.input(metadata)
        #expect(rows.map(\.label) == ["Recipient", "Recipient Name", "Text"])
        #expect(rows.map(\.value) == ["+15550100", "Sam", long])
        #expect(rows.allSatisfy { !$0.isCode })
        #expect(OCPermissionDetail.other(metadata, resources: ["*"]).isEmpty)
    }

    @Test func nestedInputStaysCode() {
        let rows = OCPermissionDetail.input(["input": ["filter": ["a": 1], "draft": false, "count": 3]])
        #expect(rows.map(\.label) == ["Count", "Draft", "Filter"])
        #expect(rows.map(\.isCode) == [false, false, true])
        #expect(rows[1].value == "No")
    }

    @Test func showsExplicitEmptyAndWhitespaceArgumentsBesideTheOtherInput() {
        let metadata: OCValue = ["input": [
            "add_tags": [], "clear_text": "", "fields": [:], "note": " \t\n", "padded": " text ",
            "record_id": "example", "replace_with": .null,
        ]]
        let rows = OCPermissionDetail.input(metadata)
        #expect(rows.map(\.label) == ["Add Tags", "Clear Text", "Fields", "Note", "Padded", "Record Id", "Replace With"])
        #expect(rows.map(\.value) == ["[]", "\"\"", "{}", #"" \t\n""#, #"" text ""#, "example", "null"])
        #expect(rows.map(\.isCode) == [true, true, true, true, true, false, true])
        #expect(OCPermissionDetail.other(metadata, resources: []).isEmpty)
    }

    @Test func aSimpleListIsOneLineForEachItem() {
        let rows = OCPermissionDetail.input(["input": ["files": ["a.pdf", "b c.pdf"], "padded": [" a"], "tricky": ["a\nb", "c"]]])
        #expect(rows.map(\.value).first == "a.pdf\nb c.pdf")
        #expect(rows.map(\.isCode) == [false, true, true])
    }

    @Test func inputThatIsNotAnObjectStaysInDetails() {
        let metadata: OCValue = ["input": "ls /tmp", "description": "List", "diff": "+a", "path": "/tmp"]
        #expect(OCPermissionDetail.input(metadata).isEmpty)
        #expect(OCPermissionDetail.other(metadata, resources: ["/tmp"]).map(\.id) == ["input"])
        #expect(OCPermissionDetail.other(["input": [:]], resources: []).map(\.value) == ["{}"])
        #expect(OCPermissionDetail.other(["input": .null], resources: []).map(\.value) == ["null"])
    }
}
