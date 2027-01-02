import SwiftUI
import Testing
@testable import OpenCodeKit

@Suite struct OCAdaptiveTaskVisibilityTests {
    @Test func hiddenPanesStopRefreshingTasksAndProactiveWork() {
        #expect(OCProjectWork.canReadTaskBoard(phase: .active, online: true, outOfSight: false))
        #expect(!OCProjectWork.canReadTaskBoard(phase: .active, online: true, outOfSight: true))
        #expect(!OCProjectWork.canReadTaskBoard(phase: .inactive, online: true, outOfSight: false))
        #expect(!OCProjectWork.canReadTaskBoard(phase: .active, online: false, outOfSight: false))

        #expect(OCProactiveSectionView.isActive(phase: .active, online: true, outOfSight: false))
        #expect(!OCProactiveSectionView.isActive(phase: .active, online: true, outOfSight: true))
        #expect(!OCProactiveSectionView.isActive(phase: .background, online: true, outOfSight: false))
        #expect(!OCProactiveSectionView.isActive(phase: .active, online: false, outOfSight: false))

        #expect(OCTaskDetail.canFollow(phase: .active, online: true, outOfSight: false))
        #expect(!OCTaskDetail.canFollow(phase: .active, online: true, outOfSight: true))
        #expect(!OCTaskDetail.canFollow(phase: .inactive, online: true, outOfSight: false))
        #expect(!OCTaskDetail.canFollow(phase: .active, online: false, outOfSight: false))
    }
}
