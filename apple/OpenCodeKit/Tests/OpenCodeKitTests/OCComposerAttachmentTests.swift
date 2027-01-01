import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Suite struct OCComposerAttachmentTests {
    @Test func renderedPhotosDoNotReserveSpaceForTheFilename() async throws {
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let photo = try OCAttachmentImport.photo(png, index: 1)
        let renamed = OCComposeFile(name: "A much longer filename for the same photo.png", mime: photo.mime, data: photo.data)
        let preview = await OCComposerAttachmentPreview.load(photo.data)
        guard case .thumbnail = preview else {
            Issue.record("Expected a thumbnail from the PNG fixture")
            return
        }

        let width = try renderedWidth(photo, preview)
        let renamedWidth = try renderedWidth(renamed, preview)
        let loadingWidth = try renderedWidth(renamed, .loading)
        // A visible filename would give these otherwise identical chips different widths.
        #expect(width == renamedWidth)
        #expect(width == loadingWidth)
    }

    @Test func anUnreadablePhotoKeepsItsVisibleFilename() async throws {
        let file = OCComposeFile(name: "Unavailable workshop photo.png", mime: "image/png", data: Data())
        let preview = await OCComposerAttachmentPreview.load(file.data)
        #expect(try renderedWidth(file, preview) > renderedWidth(file, .loading))
    }

    @Test(arguments: [("text/plain", "txt"), ("audio/wav", "wav")])
    func documentsAndRecordingsStillShowTheirNames(mime: String, ext: String) throws {
        let short = OCComposeFile(name: "A.\(ext)", mime: mime, data: Data())
        let long = OCComposeFile(name: "Workshop notes from the last planning session.\(ext)", mime: mime, data: Data())
        #expect(try renderedWidth(long, .loading) > renderedWidth(short, .loading))
    }

    @Test func aRecordingStillHasRoomForItsTranscriptionStatus() throws {
        let recording = OCComposeFile(name: "A.wav", mime: "audio/wav", data: Data())
        #expect(try renderedWidth(recording, .loading, status: "Transcript included")
            > renderedWidth(recording, .loading))
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func aPictureIsASquareTileAndAFileIsAsTallAtAnyTextSize(type: DynamicTypeSize) throws {
        let photo = OCComposeFile(name: "A.png", mime: "image/png", data: Data())
        let notes = OCComposeFile(name: String(repeating: "Workshop notes ", count: 20) + ".txt", mime: "text/plain", data: Data())
        let recording = OCComposeFile(name: "A.wav", mime: "audio/wav", data: Data())
        // The tile, and the room its remove button reaches into.
        let side = Int(OCComposerTile.side + OCComposerTile.gap)

        let tile = try rendered(photo, .loading, type: type)
        #expect(tile.width == side && tile.height == side)
        let chip = try rendered(notes, .loading, type: type)
        #expect(chip.height == side)
        // A long name is shortened, not laid out in full.
        #expect(chip.width < 260)
        #expect(try rendered(recording, .loading, status: "Transcript included", type: type).height == side)
    }

    @Test func aTallPictureStillHasEnoughPixelsToFillItsTile() async throws {
        let context = try #require(CGContext(data: nil, width: 600, height: 1_300, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let png = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(writer))

        guard case .thumbnail(let image) = await OCComposerAttachmentPreview.load(png as Data) else {
            Issue.record("Expected a thumbnail from the PNG fixture")
            return
        }
        #expect(image.width >= Int(OCComposerTile.side) * 3)
        #expect(image.height < 1_300)
    }

    private func renderedWidth(_ file: OCComposeFile, _ preview: OCComposerAttachmentPreview,
                               status: String? = nil) throws -> Int {
        try rendered(file, preview, status: status).width
    }

    private func rendered(_ file: OCComposeFile, _ preview: OCComposerAttachmentPreview, status: String? = nil,
                          type: DynamicTypeSize = .large) throws -> CGImage {
        let attachment = OCComposerAttachment(file: file, preview: preview, open: {}, remove: {}) {
            if let status { Text(verbatim: status) }
        }
        let renderer = ImageRenderer(content: attachment.fixedSize().dynamicTypeSize(type))
        renderer.scale = 1
        return try #require(renderer.cgImage)
    }
}
