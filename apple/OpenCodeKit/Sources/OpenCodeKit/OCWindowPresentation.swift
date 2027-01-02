import SwiftUI

/// The presentation owned by one scene. OpenCode data and the connection still
/// belong to the application; closing one window does not close another window's work.
@MainActor @Observable
final class OCWindowPresentation {
    let artifactFrames = OCRowFrames()
    var artifact: OCArtifactWindowPresentation?
    /// The transcript under a reader or docked editor belongs to this window even if
    /// selecting a chat elsewhere changes the workspace's default selection.
    var readerChat: OCThread?
    var readerTab: DuetTab = .chat
    var visitorNotice: OCVisitorNotice?
    var pane: OCPane?
    var paneOrigin: OCThread?
    var paneChat: OCThread?
    var paneExpanded = false
    var tasksBehindPane = false

    func paneThread(in workspace: OCWorkspace?) -> OCThread? {
        guard pane != nil else { return nil }
        return paneOrigin ?? paneChat ?? readerChat ?? workspace?.thread
    }

    func finish() {
        artifact?.finish()
        artifact = nil
        visitorNotice = nil
        readerChat = nil
        readerTab = .chat
        pane = nil
        paneOrigin = nil
        paneChat = nil
        paneExpanded = false
        tasksBehindPane = false
    }
}

/// One actual opening, not an artifact-wide cache. The width can change freely
/// while this identity, its WebKit reader, and its visitor review remain alive.
@MainActor @Observable
final class OCArtifactWindowPresentation {
    let id = UUID()
    let item: OCOpened
    let back = OCArtifactBack()
    private(set) var finished = false
    let originID: String?
    let reading: OCArtifactReading?
    let visitorReview: OCVisitorReviewSession?
    var visitorFocus: OCVisitorFocus?
    var visitorScope: OCVisitorScope?
    var expanded: Bool {
        didSet { if expanded != oldValue { changed?() } }
    }
    var growFrom: OCGrowTransition.Place?
    @ObservationIgnored var changed: (() -> Void)?

    init(item: OCOpened, originID: String?, expanded: Bool = false,
         saved: OCArtifactReturn.Reading = .init(), publication: OCValue? = nil) {
        self.item = item
        self.originID = originID
        self.expanded = expanded
        if case .artifact = item {
            reading = OCArtifactReading(saved, publication: publication)
            visitorReview = OCVisitorReviewSession()
        } else {
            reading = nil
            visitorReview = nil
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        visitorReview?.finish()
        changed = nil
        reading?.changed = nil
    }
}
