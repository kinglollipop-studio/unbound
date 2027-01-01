import Testing
@testable import OpenCodeKit

struct OCScheduleResumeMarkTests {
    @Test(arguments: ["active", "paused", "done", "checking"])
    func clockRequiresAConfirmedResume(status: String) {
        #expect(OCScheduleResumeMark.matches(previous: "paused", returned: status, rendered: status) == (status == "active"))
        #expect(OCScheduleResumeMark.matches(previous: status, returned: "active", rendered: "active") == (status == "paused"))
        #expect(!OCScheduleResumeMark.matches(previous: "paused", returned: "active", rendered: "done"))
    }
}
