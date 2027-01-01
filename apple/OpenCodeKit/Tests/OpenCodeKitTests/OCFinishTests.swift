import Testing
@testable import OpenCodeKit

struct OCFinishTests {
    @Test func countsWorkThatEndsOnScreenOnce() {
        var moment = OCFinishMoment()
        moment.see(.working, running: true, openSteps: true, live: true)
        moment.see(.done, running: false, openSteps: false, live: true)
        moment.see(.done, running: false, openSteps: false, live: true)
        #expect(moment.count == 1)
    }

    @Test func staysQuietForWorkThatWasAlreadyDone() {
        var moment = OCFinishMoment()
        moment.see(.done, running: false, openSteps: false, live: true)
        #expect(moment.count == 0)
    }

    @Test func waitsForTheLastStep() {
        var moment = OCFinishMoment()
        moment.see(.working, running: true, openSteps: true, live: true)
        moment.see(.done, running: false, openSteps: true, live: true)
        #expect(moment.count == 0)
        moment.see(.done, running: false, openSteps: false, live: true)
        #expect(moment.count == 1)
    }

    @Test func ignoresStoppedWorkAndTheLastKnownState() {
        var moment = OCFinishMoment()
        moment.see(.working, running: true, openSteps: false, live: true)
        moment.see(.stopped, running: false, openSteps: false, live: true)
        moment.see(.done, running: false, openSteps: false, live: true)
        moment.see(.working, running: true, openSteps: false, live: true)
        moment.see(.done, running: false, openSteps: false, live: false)
        #expect(moment.count == 0)
    }

    @Test func staysQuietForWorkThatEndedWhileAway() {
        var moment = OCFinishMoment()
        moment.see(.working, running: true, openSteps: true, live: true)
        moment.see(.working, running: true, openSteps: true, live: false)
        // Back again: the end is known, but its last steps are still loading.
        moment.see(.working, running: false, openSteps: true, live: true)
        moment.see(.done, running: false, openSteps: false, live: true)
        #expect(moment.count == 0)
    }

    @Test func countsWorkThatIsStillRunningAfterBeingAway() {
        var moment = OCFinishMoment()
        moment.see(.working, running: true, openSteps: true, live: true)
        moment.see(.working, running: true, openSteps: true, live: false)
        moment.see(.working, running: true, openSteps: true, live: true)
        moment.see(.working, running: false, openSteps: true, live: true)
        moment.see(.done, running: false, openSteps: false, live: true)
        #expect(moment.count == 1)
    }
}
