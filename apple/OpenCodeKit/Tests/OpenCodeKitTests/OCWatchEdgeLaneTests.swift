import CoreGraphics
import SwiftUI
import Testing
@testable import OpenCodeKit

private let noInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)

private func room(
    viewport: CGRect,
    chat: CGRect? = nil,
    frames: [OCWatchChatBounds.Part: [CGRect]] = [:],
    edgeInsets: EdgeInsets = noInsets,
    chatDockEdges: HorizontalEdge.Set = []
) -> OCWatchOverlayRoom {
    var all = frames
    all[.chat] = all[.chat] ?? [chat ?? viewport]
    return OCWatchOverlayRoom(in: viewport, frames: all, edgeInsets: edgeInsets, chatDockEdges: chatDockEdges)
}

@Test func withoutAFreeSideStripTheTabUsesTheTrueEdgeEvenWhenTheChatIsNarrower() {
    let viewport = CGRect(x: 0, y: 0, width: 466, height: 678)
    let frames: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 466, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 466, height: 82)],
    ]
    let folded = room(viewport: viewport, chat: CGRect(x: 72, y: 0, width: 354, height: 678), frames: frames)
    #expect(folded.tabBounds == viewport)
    #expect(folded.tabLane(on: .right) == CGRect(x: 422, y: 92, width: 44, height: 504))
    #expect(folded.tabLane(on: .left) == CGRect(x: 0, y: 92, width: 44, height: 504))

    let camera = CGRect(x: 466, y: 264, width: 40, height: 150)
    let narrow = room(viewport: viewport, frames: frames.merging([.occlusion: [camera]]) { left, _ in left },
                      edgeInsets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 40))
    #expect(narrow.tabBounds == CGRect(x: 0, y: 0, width: 506, height: 678))
    #expect(narrow.tabLane(on: .right) == CGRect(x: 462, y: 414, width: 44, height: 182))
}

@Test func unfoldedSideStripIsFlushWithThePhysicalEdgeAndClearsItsButtons() throws {
    let viewport = CGRect(x: 0, y: 0, width: 879, height: 669)
    let insets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 72)
    let rail = CGRect(x: 891, y: 430, width: 48, height: 190)
    let camera = CGRect(x: 891, y: 630, width: 60, height: 39)
    let frames: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 879, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 879, height: 73)],
        .rail: [rail],
        .occlusion: [camera],
    ]
    let unfolded = room(viewport: viewport, frames: frames, edgeInsets: insets)
    #expect(unfolded.tabBounds == CGRect(x: 0, y: 0, width: 951, height: 669))
    let right = try #require(unfolded.tabLane(on: .right))
    #expect(right == CGRect(x: 907, y: 92, width: 44, height: 338))
    #expect(right.maxX == unfolded.tabBounds.maxX)
    #expect(right.minX >= viewport.maxX, "The free strip must sit outside the chat content.")
    #expect(right.intersection(rail).isEmpty && right.intersection(camera).isEmpty)

    // There is no leading gutter, so the left edge keeps the chat's safe edge.
    #expect(unfolded.tabLane(on: .left) == CGRect(x: 0, y: 92, width: 44, height: 504))
}

@Test func theTabFollowsBothChatEdgesAsSidePanesOpenAndClose() throws {
    let viewport = CGRect(x: 0, y: 0, width: 1120, height: 820)
    let insets = EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 72)
    // The unoccupied edge can use the safe-area strip. Once a pane opens,
    // the whole target belongs on the chat side of the divider.
    let layouts: [(chatStart: CGFloat, chatEnd: CGFloat, edges: HorizontalEdge.Set, left: CGFloat, right: CGFloat)] = [
        (0, 1120, [], -24, 1192),
        (244, 1120, .leading, 244, 1192),
        (244, 768, [.leading, .trailing], 244, 768),
        (0, 768, .trailing, -24, 768),
        (0, 1120, [], -24, 1192),
        // A task's conversation can also sit to the right of the progress list.
        (560, 1120, .leading, 560, 1192),
        (0, 1120, [], -24, 1192),
    ]
    for layout in layouts {
        let chat = CGRect(x: layout.chatStart, y: 0, width: layout.chatEnd - layout.chatStart, height: viewport.height)
        let room = room(viewport: viewport, chat: chat, edgeInsets: insets, chatDockEdges: layout.edges)
        let left = try #require(room.tabLane(on: .left))
        let right = try #require(room.tabLane(on: .right))
        #expect(left.minX == layout.left && left.width == 44)
        #expect(right.maxX == layout.right && right.width == 44)
    }
}

@Test func collisionsCutGapsOutOfTheEdgeStripAndCardsOutOfTheSafeEdge() {
    let viewport = CGRect(x: 0, y: 0, width: 879, height: 669)
    let insets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 72)
    let frames: [OCWatchChatBounds.Part: [CGRect]] = [
        .rail: [CGRect(x: 891, y: 200, width: 48, height: 100)],
        .occlusion: [CGRect(x: 907, y: 400, width: 44, height: 40)],
    ]
    let unfolded = room(viewport: viewport, frames: frames, edgeInsets: insets)
    #expect(unfolded.tabLane(on: .right) == CGRect(x: 907, y: 440, width: 44, height: 185))

    let foldedViewport = CGRect(x: 0, y: 0, width: 466, height: 678)
    let foldedFrames: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 466, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 466, height: 82)],
        .latest: [CGRect(x: 400, y: 300, width: 66, height: 80)],
    ]
    let folded = room(viewport: foldedViewport, frames: foldedFrames)
    // Free spans are 92...300 (208) and 380...596 (216); the longer lower span wins.
    #expect(folded.tabLane(on: .right) == CGRect(x: 422, y: 380, width: 44, height: 216))
}

@Test func aBlockedSideStripLeavesOnlyTheOtherPhysicalEdge() {
    let viewport = CGRect(x: 0, y: 0, width: 879, height: 669)
    let insets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 72)
    let frames: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 879, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 879, height: 73)],
        .rail: [CGRect(x: 891, y: 0, width: 60, height: 669)],
    ]
    let blocked = room(viewport: viewport, frames: frames, edgeInsets: insets)
    #expect(blocked.tabLane(on: .right) == nil)
    #expect(blocked.tabLane(on: .left) == CGRect(x: 0, y: 92, width: 44, height: 504))
}

@Test func noLaneWhenNeitherEdgeHasRoom() {
    let narrow = room(viewport: CGRect(x: 0, y: 0, width: 30, height: 600))
    #expect(narrow.tabLane(on: .left) == nil && narrow.tabLane(on: .right) == nil)

    let short = room(viewport: CGRect(x: 0, y: 0, width: 390, height: 120), frames: [
        .header: [CGRect(x: 0, y: 0, width: 390, height: 50)],
        .composer: [CGRect(x: 0, y: 70, width: 390, height: 50)],
    ])
    #expect(short.tabLane(on: .left) == nil && short.tabLane(on: .right) == nil)
}

@Test func statusClearanceAndCameraOcclusionBoundTheStrip() throws {
    let viewport = CGRect(x: 0, y: 0, width: 879, height: 669)
    let insets = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 72)
    let camera = CGRect(x: 891, y: 0, width: 60, height: 60)
    let cameraRoom = room(viewport: viewport, frames: [.occlusion: [camera]], edgeInsets: insets)
    #expect(cameraRoom.tabBounds == CGRect(x: 0, y: 0, width: 951, height: 669))
    let lane = try #require(cameraRoom.tabLane(on: .right))
    #expect(lane == CGRect(x: 907, y: 60, width: 44, height: 565))
    #expect(lane.minY >= viewport.minY && lane.maxY <= viewport.maxY)
}

@Test func theDockNeverExtendsAboveOrBelowTheSafeViewport() {
    let viewport = CGRect(x: 0, y: 0, width: 879, height: 669)
    let insets = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)
    let mac = room(viewport: viewport, frames: [
        .header: [CGRect(x: 0, y: 0, width: 879, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 879, height: 73)],
    ], edgeInsets: insets)
    #expect(mac.tabBounds == viewport)
    #expect(mac.tabLane(on: .right) == CGRect(x: 835, y: 92, width: 44, height: 504))
}

@Test func pictureAndMessageAreasKeepTheirAvailableBounds() {
    let viewport = CGRect(x: 0, y: 0, width: 466, height: 678)
    let frames: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 466, height: 92)],
        .composer: [CGRect(x: 0, y: 596, width: 466, height: 82)],
        .latest: [CGRect(x: 400, y: 560, width: 66, height: 36)],
        .decisionCard: [CGRect(x: 40, y: 200, width: 300, height: 100)],
        .pendingDecision: [CGRect(x: 40, y: 200, width: 300, height: 100)],
    ]
    let room = room(viewport: viewport, frames: frames)
    #expect(room.hasDecision)
    #expect(room.messageArea == CGRect(x: 0, y: 92, width: 466, height: 504))
    #expect(room.pictureArea == CGRect(x: 0, y: 92, width: 466, height: 108))
}

@Test func theNotificationOfferKeepsTheEntireTabHitTargetClear() throws {
    let viewport = CGRect(x: 0, y: 0, width: 390, height: 844)
    let offer = CGRect(x: 16, y: 430, width: 358, height: 192)
    let allow = CGRect(x: 224, y: 515, width: 134, height: 48)
    let chrome: [OCWatchChatBounds.Part: [CGRect]] = [
        .header: [CGRect(x: 0, y: 0, width: 390, height: 146)],
        .composer: [CGRect(x: 0, y: 730, width: 390, height: 66)],
    ]
    let offered = room(viewport: viewport, frames: chrome.merging([.notificationOffer: [offer]]) { _, new in new })
    let lane = try #require(offered.tabLane(on: .right))
    let dock = OCWatchDockGeometry(room: lane.size)
    let face = dock.face(in: lane, edge: .right, heightFraction: 0.65)
    let hit = CGRect(x: 346, y: face.minY, width: 44, height: face.height)
    #expect(hit.maxX == viewport.maxX)
    #expect(hit.maxY < offer.minY)
    #expect(!hit.intersects(allow))
    #expect(offered.pictureArea.maxY == offer.minY)
    #expect(!offered.hasDecision, "The optional offer must not queue restoration like a waiting question.")
    #expect(room(viewport: viewport, frames: chrome).tabLane(on: .right)?.maxY == 730)
}
