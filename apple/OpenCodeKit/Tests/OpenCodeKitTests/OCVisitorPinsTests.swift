import Foundation
import Testing
@testable import OpenCodeKit

struct OCVisitorPinsTests {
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
