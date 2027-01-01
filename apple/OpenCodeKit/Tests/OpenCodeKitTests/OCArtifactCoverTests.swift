import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

private let pluginPalette = (0..<5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    .appending(path: "packages/opencode-artifacts-plugin/scenes.mjs")

struct OCArtifactCoverTests {
    /// The card on the open iPhone is wider than on the closed one.
    @Test func aPictureOfAnotherShapeIsTakenAgain() {
        #expect(!OCArtifactPicture.fits(.init(width: 420, height: 190), in: .init(width: 350, height: 190)))
        #expect(!OCArtifactPicture.fits(.init(width: 350, height: 190), in: .init(width: 420, height: 190)))
        #expect(OCArtifactPicture.fits(.init(width: 350, height: 190), in: .init(width: 350.3, height: 190)))
        #expect(OCArtifactPicture.fits(.init(width: 400, height: 200), in: .init(width: 300, height: 150)))
        #expect(OCArtifactPicture.fits(.zero, in: .init(width: 300, height: 150)))
    }

    @MainActor @Test func appearanceChangesRecheckThePictureAtTheSameSize() throws {
        let room = CGSize(width: 350, height: 190)
        let lightKey = OCArtifactPicture.key("drawing", dark: false)
        let darkKey = OCArtifactPicture.key("drawing", dark: true)
        let light = try #require(OCArtifactPicture.Fitting(key: lightKey, room: room, isVisible: true))
        let dark = try #require(OCArtifactPicture.Fitting(key: darkKey, room: room, isVisible: true))
        #expect(light != dark)
        #expect(OCArtifactPicture.Fitting(key: darkKey, room: room, isVisible: false) == nil)
    }

    #if os(macOS)
    /// It pushed the whole conversation off the left edge.
    @MainActor @Test func aWidePictureNeverWidensTheConversation() {
        let name = "test.\(UUID().uuidString)"
        let wide = NSImage(size: .init(width: 420, height: 190), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        let keys = [true, false].map { OCArtifactPicture.key(name, dark: $0) as NSString }
        for key in keys { OCArtifactPicture.store.setObject(.init(Image(nsImage: wide), size: wide.size), forKey: key) }
        defer { for key in keys { OCArtifactPicture.store.removeObject(forKey: key) } }
        var width: CGFloat?
        let host = NSHostingView(rootView: VStack(alignment: .leading) {
            OCArtifactPicture(name: name, path: "page.html", html: Data(), slides: nil,
                              read: { _ in throw URLError(.fileDoesNotExist) }, isVisible: false)
                .frame(maxWidth: .infinity).frame(height: 190)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .frame(width: 350))
        host.frame = .init(x: 0, y: 0, width: 350, height: 190)
        host.layoutSubtreeIfNeeded()
        #expect(width == 350)
    }
    #endif

    @Test func colorsComeFromTheChannel() {
        #expect(OCArtifactTone(channelColor: "green") == .sage)
        #expect(OCArtifactTone(channelColor: nil) == .slate)
    }

    @MainActor @Test func onlyAFewPagesRunAtOnce() {
        let covers = OCDeckCovers()
        let pages = (0..<5).map { _ in UUID() }
        for page in pages { covers.wait(page) }
        #expect(pages.map { covers.isTurn($0) } == [true, true, true, false, false])
        covers.leave(pages[1])
        #expect(pages.map { covers.isTurn($0) } == [true, false, true, true, false])
    }

    /// The plugin's pages and the app's documents have to look like one family.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: pluginPalette.path),
                   "Needs repository fixture packages/opencode-artifacts-plugin/scenes.mjs"))
    func colorsAreThoseOfThePlugin() throws {
        let source = try String(contentsOf: pluginPalette, encoding: .utf8)
        for tone in OCArtifactTone.allCases {
            let start = try #require(source.range(of: "\n  \(tone.rawValue):"))
            let found = source[start.upperBound...].matches(of: /acc: "#([0-9a-f]{6})", bg: "#([0-9a-f]{6})"/).prefix(2)
            #expect(found.count == 2)
            for (match, night) in zip(found, [false, true]) {
                let colors = tone.colors(night: night)
                #expect(UInt32(match.1, radix: 16) == colors.accent && UInt32(match.2, radix: 16) == colors.paper)
            }
        }
    }

    @Test func onlyTheParagraphUnderTheTitleIsLarger() {
        #expect(OCMarkdownPage.opening(OCTranscriptBlock.parse("# Rules\n\nBe kind.\n\n## Tools\n\nClean them.")) == 1)
        #expect(OCMarkdownPage.opening(OCTranscriptBlock.parse("Be kind.\n\n## Tools")) == 0)
        #expect(OCMarkdownPage.opening(OCTranscriptBlock.parse("# Rules\n\n## Tools\n\nClean them.")) == nil)
    }

    @MainActor @Test func aDeckKeepsItsCountAndPicture() throws {
        let covers = OCDeckCovers(), server = UUID()
        let item = try #require(OCArtifactItem(published: ["id": "art_1", "entry": "index.html", "title": "Garden"], workspace: nil))
        let key = OCDeckCovers.Key(server: server, item: item.source, updated: nil, night: false, revision: 0)
        #expect(covers.count(item, server: server) == nil)
        covers.note(5, for: key)
        covers.keep(Image(systemName: "photo"), for: key)
        #expect(covers.count(item, server: server) == 5 && covers.picture(key) != nil)
        #expect(covers.count(item, server: UUID()) == nil)
        covers.note(nil, for: key)
        #expect(covers.count(item, server: server) == nil)
    }

    @MainActor @Test func refreshMissesACachedCoverWithTheSameDate() throws {
        let covers = OCDeckCovers(), server = UUID()
        let item = try #require(OCArtifactItem(published: ["id": "art_1", "entry": "index.html", "title": "Garden"], workspace: nil))
        let old = OCDeckCovers.Key(server: server, item: item.source, updated: nil, night: false, revision: covers.revision)
        covers.keep(Image(systemName: "photo"), for: old)
        #expect(covers.picture(old) != nil)
        covers.refresh()
        let new = OCDeckCovers.Key(server: server, item: item.source, updated: nil, night: false, revision: covers.revision)
        #expect(covers.picture(new) == nil)
        covers.keep(Image(systemName: "photo"), for: new)
        covers.note(5, for: new)
        covers.keep(Image(systemName: "photo"), for: old)
        covers.note(nil, for: old)
        #expect(covers.picture(old) == nil && covers.picture(new) != nil)
        #expect(covers.count(item, server: server) == 5)
    }
}
