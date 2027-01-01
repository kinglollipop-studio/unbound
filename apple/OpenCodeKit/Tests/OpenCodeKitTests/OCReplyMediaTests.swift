import Foundation
import ImageIO
import Testing
@testable import OpenCodeKit

@Test func onlyDrawingBlocksDraw() {
    let svg = "<svg viewBox=\"0 0 320 200\"><title>Counter &amp; window</title><desc>A plan.</desc></svg>"
    let blocks = OCTranscriptBlock.parse("""
    Here it is.
    ```svg
    \(svg)
    ```
    ~~~HTML visual
    <title>Cups</title><input type="range">
    ~~~
    ```html
    <p>Only code</p>
    ```
    ```svg
    not a drawing
    ```
    """)
    #expect(blocks == [
        .prose("Here it is."), .drawing(.init(source: svg, runs: false)),
        .drawing(.init(source: "<title>Cups</title><input type=\"range\">", runs: true)),
        .code(language: "html", text: "<p>Only code</p>"), .code(language: "svg", text: "not a drawing"),
    ])
    let drawing = OCDrawing(source: svg, runs: false)
    #expect(drawing.title == "Counter & window" && drawing.detail == "A plan." && drawing.shape == 1.6)
}

@Test(arguments: [
    ("<svg viewBox='0,0,100,400'>", 0.4), ("<svg width=\"300px\" height=\"100\">", 3), ("<svg width=\"100%\" height=\"100\">", 1.6),
    ("<svg stroke-width=\"9\" viewBox=\"0 0 200 100\">", 2), ("<svg viewBox=\"0 0 0 10\">", 1.6), ("<svg viewBox=\"0 0 nan 1\">", 1.6),
])
func aDrawingKeepsItsShape(_ tag: String, _ shape: Double) {
    #expect(abs(Double(OCDrawing(source: tag, runs: false).shape) - shape) < 0.001)
}

@Test func aDrawingWithoutAViewBoxStillShrinks() {
    #expect(OCDrawing(source: "<svg width=\"800\" height=\"400px\"><g/></svg>", runs: false).markup
            == "<svg viewBox=\"0 0 800.0 400.0\" width=\"800\" height=\"400px\"><g/></svg>")
    for source in ["<svg viewBox=\"0 0 8 4\" width=\"800\" height=\"400\"></svg>", "<svg width=\"100%\"></svg>"] {
        #expect(OCDrawing(source: source, runs: false).markup == source)
    }
}

@Test @MainActor func drawingExportKeepsTheBottomAndLimitsTheBitmap() async throws {
    let drawing = OCDrawing(source: """
    <svg viewBox="0 0 100 800">
      <rect width="100" height="400" fill="#0000ff"/>
      <rect y="400" width="100" height="400" fill="#ff0000"/>
    </svg>
    """, runs: false)
    let bytes = try #require(await OCOpenedDrawing.png(drawing, style: OCPageStyle(.dark, runs: false)))
    let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == 256 && image.height == 2_048)
    let bottom = try #require(image.cropping(to: CGRect(x: 128, y: 1_900, width: 1, height: 1)))
    let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(bottom, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    #expect(pixel[0] > 200 && pixel[2] < 50)

    let extreme = OCDrawing(source: "<svg viewBox='0 0 1 10000000'></svg>", runs: false)
    #expect(extreme.exportSize == CGSize(width: 1, height: 2_048))
}

@Test func projectPicturesStandTogetherAndOthersStayWords() {
    let blocks = OCTranscriptBlock.parse("""
    Two signs:
    ![Orange sign](signs/orange.png)

    ![Cream sign](<./signs/cream sign.png> "Cream") ![](/srv/cafe/a%20b.JPG)
    See ![this](signs/orange.png) here.
    ![Tracked](https://example.invalid/pixel.png)
    """)
    #expect(blocks == [
        .prose("Two signs:"),
        .pictures([.init(name: "Orange sign", path: "signs/orange.png"), .init(name: "Cream sign", path: "signs/cream sign.png"),
                   .init(name: "", path: "/srv/cafe/a b.JPG")]),
        .prose("See ![this](signs/orange.png) here.\n![Tracked](https://example.invalid/pixel.png)"),
    ])
    let whole = OCReplyPicture(name: "", path: "/srv/cafe/a b.JPG")
    #expect(whole.path(in: "/srv/cafe") == "a b.JPG" && whole.path(in: "/srv/caf") == nil && whole.path(in: "") == nil)
    #expect(OCReplyPicture(name: "", path: "../secret.png").path(in: "/srv/cafe") == nil)
    for line in ["![a](file://host/a.png)", "![a](//host/a.png)", "![a](data:image/png;base64,AA.png)", "![a](a.svg)", "![a](a.png) b",
                 "    ![a](a.png)"] {
        #expect(OCReplyPicture.line(line[...]) == nil, "\(line)")
    }
}

@Test func aVideoInAReplyPlaysLikeAPictureShows() {
    let line = OCReplyPicture.line("![Tides](Videos/tide.MP4) ![Moon](moon.png)")
    #expect(line?.map(\.isVideo) == [true, false])
    #expect(line?.first?.path(in: "/srv/cafe") == "Videos/tide.MP4")
    #expect(OCReplyPicture.line("![Tides](https://example.invalid/tide.mp4)") == nil)
}

@Test func picturesKeepTheirShapeAndShareARow() {
    #expect(OCPictureShape.size(0.75, inside: 280) == CGSize(width: 210, height: 280))
    #expect(OCPictureShape.size(2, inside: 280) == CGSize(width: 280, height: 140))
    #expect(OCPictureShape.size(.nan, inside: 280).width == 280)
    let row = OCPictureShape.rows([0.75, 0.75, 1.5], width: 470)
    #expect(row.count == 3 && row[0].height == row[1].height && row[0].maxX + 10 == row[1].minX)
    #expect(row[1].maxX <= 470 && row[2].minY == row[0].maxY + 10 && row[2].width <= 470)
    #expect(OCPictureShape.rows([], width: 470).isEmpty)
}

@Test(arguments: [496.0, 1_180.0, 390.0])
func aPartialGalleryDragSettlesOnAWholePicture(width: CGFloat) {
    let count = 20
    for (distance, page) in [(0.30, 1), (0.48, 1), (0.52, 2)] {
        #expect(OCPictureSnap.correction(at: width * (1 + distance), contentWidth: width * 20, count: count) == page)
    }
    #expect(OCPictureSnap.correction(at: width * 2 - 0.25, contentWidth: width * 20, count: count) == nil)
    #expect(OCPictureSnap.correction(at: -20, contentWidth: width * 20, count: count) == 0)
    #expect(OCPictureSnap.correction(at: width * 20, contentWidth: width * 20, count: count) == 19)
}

@Test(arguments: [1, 2, 3, 4, 5, 20])
func inlinePicturesStayInsideOneFrame(count: Int) {
    let size = CGSize(width: 280, height: 210)
    let tiles = OCPictureShape.tiles(count: count, size: size)
    #expect(tiles.count == min(count, 4))
    #expect(tiles.reduce(CGRect.null) { $0.union($1) } == CGRect(origin: .zero, size: size))
    #expect(tiles.enumerated().allSatisfy { index, tile in
        tiles.dropFirst(index + 1).allSatisfy { !tile.intersects($0) }
    })
    if count >= 4 { #expect(tiles.allSatisfy { $0.size == CGSize(width: 138, height: 103) }) }
    if count == 2 { #expect(tiles.map(\.height) == [210, 210]) }
    if count == 3 { #expect(tiles.map(\.height) == [210, 103, 103]) }
}

@Test func outOfProjectPicturesDoNotHideSiblingProjectMedia() {
    let pictures: [OCReplyPicture] = [
        .init(name: "Chart", path: "charts/sales.png"),
        .init(name: "Outside", path: "/tmp/ref.png"),
        .init(name: "Demo", path: "Videos/demo.mp4"),
        .init(name: "Parent", path: "../other.png"),
    ]
    let split = OCReplyPictures.split(pictures, key: "msg-0", directory: "/srv/cafe")
    #expect(split.shown.map(\.item.id) == ["project.9./srv/cafe.msg-0.0.charts/sales.png", "project.9./srv/cafe.msg-0.2.Videos/demo.mp4"])
    #expect(split.shown.map(\.isVideo) == [false, true])
    #expect(split.missing.map(\.picture.path) == ["/tmp/ref.png", "../other.png"])

    let hidden = OCReplyPictures.split([.init(name: "Chart", path: "charts/sales.png")],
                                       key: "msg-0", directory: "/srv/cafe",
                                       alreadyShown: ["charts/sales.png"])
    #expect(hidden.shown.isEmpty && hidden.missing.isEmpty)
}
