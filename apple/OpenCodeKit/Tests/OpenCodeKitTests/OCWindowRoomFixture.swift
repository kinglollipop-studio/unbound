import Foundation
@testable import OpenCodeKit

extension OpenCodeApplication {
    func setFixtureRoom(side: Bool? = nil, pane: Bool? = nil) {
        let scene = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        var room = windowRoom(in: scene)
        if let side { room.hasSideRoom = side }
        if let pane { room.hasPaneRoom = pane; room.split = pane }
        updateWindowRoom(room, for: scene)
    }
}
