import Foundation
import Testing
@testable import OpenCodeKit

struct OCVisitorPinsTests {
    @Test func preciseAnchorSurvivesDecodingAndPlacementStatusIsSeparate() throws {
        let data = Data(#"{"x":0.2,"y":0.3,"width":400,"height":800,"path":"1/0:p","dx":0.25,"dy":0.75,"signature":"0123456789abcdef"}"#.utf8)
        let anchor = try JSONDecoder().decode(OCVisitorComment.Anchor.self, from: data)
        #expect(anchor.path == "1/0:p" && anchor.dx == 0.25 && anchor.dy == 0.75)
        #expect(anchor.signature == "0123456789abcdef")
        if case .visitorPlacements(let places, let paper) = OCPageMark(["visitorPlacements": ["one": true, "two": false], "paper": "#123abc"]) {
            #expect(places == ["one": true, "two": false])
            #expect(paper == "#123abc")
        } else { Issue.record("Visitor placement must use its own channel") }
        let old = try JSONDecoder().decode(OCVisitorComment.Anchor.self,
            from: Data(#"{"x":0.2,"y":0.3,"width":400,"height":800,"label":"Old"}"#.utf8))
        #expect(old.path == nil && old.signature == nil)
        struct OldAnchor: Decodable { let x, y, width, height: Double; let label: String? }
        let newInOld = try JSONDecoder().decode(OldAnchor.self, from: Data(#"{"x":0.2,"y":0.3,"width":400,"height":800,"label":"Old","path":"1/0:p","dx":0.25,"dy":0.75,"signature":"0123456789abcdef"}"#.utf8))
        #expect(newInOld.x == 0.2 && newInOld.label == "Old")
        if case .visitorPlacements(_, let paper) = OCPageMark(["visitorPlacements": [:], "paper": "rgba(1,2,3,0.5)"]) {
            #expect(paper == nil)
        } else { Issue.record("An empty placement report must still be accepted") }
    }
    @Test func aFailedPageLinkKeepsTheShownPagesPinLocations() {
        var reading = OCVisitorPageEvidence()
        reading.show("index.html")
        reading.received(path: "index.html", locations: ["one": true], paper: 0xFFF9EB)
        reading.navigated(failed: false)
        #expect(reading.path == "index.html" && reading.locations == ["one": true] && reading.paper == 0xFFF9EB)
        reading.received(path: "index.html", locations: ["one": true], paper: 0xFFF9EB)
        #expect(reading.locations == ["one": true])
        reading.navigated(failed: true)
        #expect(reading.path == "index.html" && reading.locations == ["one": true])
        reading.show("map.html")
        #expect(reading.path == "map.html" && reading.locations.isEmpty && reading.paper == nil)
        reading.show(nil)
        #expect(reading.path == nil && reading.locations.isEmpty)
    }

    @Test @MainActor func leavingOneReaderDoesNotClearTheNextReadersPinEvidence() {
        let state = OCVisitorPinState()
        let old = UUID(), new = UUID()
        state.show(old, locations: ["first": false])
        state.show(new, locations: ["second": true], paper: 0xfff9eb)
        state.clear(old)
        #expect(state.locations == ["second": true] && state.paper == 0xfff9eb)
        state.clear(new)
        #expect(state.locations.isEmpty && state.paper == nil)
    }

    @Test func exactSourceIncludesEveryFileAndTheRenderedPage() async {
        let page = Data("<h1>Lighthouse</h1>".utf8)
        let binary = Data([1, 10, 42])
        let snapshot = OCPublishedSnapshot([
            "info": ["entry": "index.html", "time": ["updated": 123]],
            "files": ["index.html": .string(String(decoding: page, as: UTF8.self))],
            "omitted": ["photo.jpg": 3],
        ])
        let source = OCVisitorRenderedSource(snapshot: snapshot)
        let expected = OCPublicCopy.bundleDigest(entry: "index.html", files: ["index.html": page, "photo.jpg": binary])
        let reader: OCArtifactRead = { path in
            guard path == "photo.jpg" else { throw URLError(.fileDoesNotExist) }
            return binary
        }
        #expect(await source.digest(for: "index.html", showing: page, read: reader) == expected)
        #expect(await source.digest(for: "index.html", showing: Data("<h1>Harbour</h1>".utf8), read: reader) == nil)
        #expect(await source.digest(for: "index.html", showing: page, read: { _ in Data([1, 10, 43]) }) != expected)
        #expect(await source.digest(for: "index.html", showing: page, read: { _ in throw URLError(.fileDoesNotExist) }) == nil)
    }

    @Test func pinIsOnlyRenderedOnItsOwnFile() {
        let pin = OCPageMarks.Visitor(key: "visitor-1", path: "map.html", number: 1, name: "Sam",
                                     label: "Guest comment 1 from Sam",
                                     nearby: "Lighthouse",
                                     chosen: false)
        let layer = OCPageMarks(picking: false, marks: [], line: "#333", ink: "#fff", visitors: [pin])
        #expect(layer.on("index.html").visitors.isEmpty)
        #expect(layer.on("map.html").visitors == [pin])
        #expect(layer.on("map.html").marks.isEmpty)
    }

    @Test func visitorPinCanAskForItsSlide() {
        if case .showSlide(let index) = OCPageMark(["showSlide": 2]) {
            #expect(index == 2)
        } else {
            Issue.record("A visitor pin on another slide must use the slide channel.")
        }
        if case .some = OCPageMark(["showSlide": -1]) {
            Issue.record("A negative slide index must not be accepted.")
        }
    }

    @Test func visitorPinCannotOpenAnOwnerNote() {
        let identifier = "106FB469-4C97-4EA8-9E53-F5A5F2B6C91D"
        let mark = OCPageMark(["openVisitor": identifier])
        if case .openVisitor(let key) = mark {
            #expect(key == identifier)
        } else {
            Issue.record("The visitor pin did not use the guest review channel.")
        }
    }
}
