import AVFoundation
import SwiftUI

/// The picture or video that was made, or why there is none.
struct OCMadeMediaView: View {
    let made: OCMadeMedia
    let messageID: String
    let place: OCReplyPlace
    let workspace: OCWorkspace
    let askAgain: ((String) -> Void)?
    let play: (OCMediaItem) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if made.state == .finished {
            let items = made.items(in: place.directory, messageID: messageID)
            VStack(alignment: .leading, spacing: 8) {
                if made.kind == .picture {
                    OCPictureGroup(api: place.api, items: items) { index, items in
                        place.open(.pictures(items, start: index))
                    }
                } else {
                    ForEach(items) { item in OCVideoPoster(api: place.api, item: item) { play(item) } }
                }
                if items.count < made.paths.count || made.paths.isEmpty {
                    Label("Saved outside this project, so it can’t be shown here.",
                          systemImage: made.kind == .video ? "film" : "photo")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("message.made")
        } else {
            OCMadeProblem(made: made, place: place, workspace: workspace, askAgain: askAgain)
        }
    }
}

/// A picture or video that failed or was stopped, with a way to ask for it again.
private struct OCMadeProblem: View {
    let made: OCMadeMedia
    let place: OCReplyPlace
    let workspace: OCWorkspace
    let askAgain: ((String) -> Void)?
    /// A model from another provider, for when this one can't.
    @State private var other: OCModelOption?
    @Environment(\.duetPalette) private var palette

    private var title: LocalizedStringKey {
        switch (made.kind, made.state) {
        case (.picture, .stopped): "Picture stopped"
        case (.video, .stopped): "Video stopped"
        case (.picture, _): "Couldn’t make the picture"
        case (.video, _): "Couldn’t make the video"
        }
    }

    private var again: String {
        made.kind == .picture ? String(localized: "Try making the picture again.") : String(localized: "Try making the video again.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: made.state == .stopped ? "stop.circle" : "exclamationmark.circle")
                    .foregroundStyle(made.state == .stopped ? palette.muted : palette.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(verbatim: made.problem ?? String(localized: "Nothing was saved")).font(.subheadline).foregroundStyle(palette.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let askAgain {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons(askAgain) }
                    VStack(spacing: 8) { buttons(askAgain) }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 470, alignment: .leading)
        .foregroundStyle(palette.ink)
        .duetCard(cornerRadius: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message.made.problem")
        .task(id: askAgain == nil) {
            guard askAgain != nil, made.state == .failed, other == nil,
                  let used = [workspace.thread, workspace.shownOrigin].compactMap({ $0 })
                      .lazy.compactMap({ OCMadeMedia.model(of: made.jobID, in: $0.rows) }).first else { return }
            other = try? await OCMediaSettings.models(place.api, kind: made.kind, directory: place.directory)
                .first { $0.reference.providerID != used.providerID }
        }
    }

    @ViewBuilder private func buttons(_ ask: @escaping (String) -> Void) -> some View {
        if let other {
            OCCardButton("Use \(other.reference.family ?? other.name) this time") {
                // OpenCode only takes another model when the owner names it.
                ask(made.kind == .picture ? String(localized: "Make that picture again, this time with \(other.name).")
                    : String(localized: "Make that video again, this time with \(other.name)."))
            }
            .accessibilityIdentifier("message.made.other")
        }
        OCCardButton("Try again", .main) { ask(again) }
            .accessibilityIdentifier("message.made.again")
    }
}

/// The first picture of a video, with its length. A tap plays it.
struct OCVideoPoster: View {
    let api: OCAPI
    let item: OCMediaItem
    let play: () -> Void
    @State private var poster: OCPoster?
    @State private var failed = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let shape = poster?.shape ?? OCPictureShapes.known(item.id) ?? 16 / 9
        Button(action: play) {
            palette.subtle
                .aspectRatio(shape, contentMode: .fit)
                .overlay {
                    if let poster { Image(decorative: poster.image, scale: 1).resizable().scaledToFill() }
                }
                .overlay {
                    if poster == nil && !failed {
                        ProgressView()
                    } else {
                        Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 60, height: 60)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let length = poster?.length {
                        Text(verbatim: length).font(.footnote.weight(.medium).monospacedDigit()).foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(10)
                    }
                }
                .clipShape(.rect(cornerRadius: 18, style: .continuous))
                .contentShape(.rect(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        // An upright video would fill the whole screen.
        .frame(maxWidth: shape < 1 ? 470 * shape : 470, alignment: .leading)
        .accessibilityLabel(label)
        .accessibilityHint("Plays the video")
        .accessibilityIdentifier("message.made.video")
        .task(id: item.id) {
            guard poster == nil else { return }
            do {
                let found = try await OCPoster.read(api, item)
                OCPictureShapes.keep(found.shape, for: item.id)
                poster = found
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    private var label: String {
        let name = if case .project(let file) = item, !file.name.isEmpty { file.name } else { item.filename }
        return [String(localized: "Video"), name, poster?.length].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Kept in memory, so scrolling back doesn't download the video again.
@MainActor
final class OCPoster {
    let image: CGImage
    let length: String?
    var shape: CGFloat { CGFloat(image.width) / CGFloat(max(1, image.height)) }

    private static let kept: NSCache<NSString, OCPoster> = {
        let cache = NSCache<NSString, OCPoster>()
        cache.countLimit = 30
        return cache
    }()

    private init(image: CGImage, length: String?) {
        self.image = image
        self.length = length
    }

    static func read(_ api: OCAPI, _ item: OCMediaItem) async throws -> OCPoster {
        let key = "\(api.scopeID) \(item.id)" as NSString
        if let poster = kept.object(forKey: key) { return poster }
        let file = try await item.load(api: api)
        let (image, seconds) = try await frame(of: file)
        let poster = OCPoster(image: image, length: seconds.map(length))
        kept.setObject(poster, forKey: key)
        return poster
    }

    /// The file has to stay until its picture is read.
    private nonisolated static func frame(of file: OCMediaFile) async throws -> (CGImage, Double?) {
        let asset = AVURLAsset(url: file.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_000, height: 1_000)
        let image = try await generator.image(at: .zero).image
        let seconds = try? await asset.load(.duration).seconds
        return withExtendedLifetime(file) { (image, seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) }
    }

    /// "0:06"
    nonisolated static func length(_ seconds: Double) -> String {
        let whole = max(1, Int(seconds.rounded()))
        return Duration.seconds(whole).formatted(.time(pattern: whole >= 3_600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// Pictures and videos that are being made for this chat, each with what is done and a way to stop it.
struct OCMakingCards: View {
    let workspace: OCWorkspace
    let thread: OCThread
    let active: Bool
    @State private var jobs: [OCMakingJob] = []
    @Environment(\.scenePhase) private var scenePhase

    private struct Reading: Equatable {
        let ids: [String]
        let running: Bool
    }

    static func knownJobs(workspace: OCWorkspace, sessionID: String) -> [OCTaskJob] {
        (workspace.taskJobs[sessionID] ?? []).filter { $0.sessionID == sessionID && OCMadeKind(rawValue: $0.kind) != nil }
    }

    var body: some View {
        let known = Self.knownJobs(workspace: workspace, sessionID: thread.id)
        VStack(spacing: 10) {
            ForEach(jobs.filter { job in known.contains { $0.id == job.id } }) { job in
                OCMakingCard(job: job) { try await stop(job) } failed: { thread.error = OCServerSelection.explain($0) }
            }
        }
        // Only while one is being made and someone can see it.
        .task(id: Reading(ids: known.map(\.id), running: active && scenePhase == .active)) {
            guard !known.isEmpty, active, scenePhase == .active else { return }
            while !Task.isCancelled {
                if let read = try? await OCMakingJob.read(workspace.api, sessionID: thread.id), !Task.isCancelled {
                    if jobs != read { jobs = read }
                    if read.isEmpty { return workspace.reloadTasks() }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stop(_ job: OCMakingJob) async throws {
        defer { workspace.reloadTasks() }
        do { try await workspace.api.send("POST", "/api/experimental/job/" + OCAPI.segment(job.id) + "/cancel") }
        catch let error as OCError where error.status == 404 {} // It finished first.
    }
}

private struct OCMakingCard: View {
    let job: OCMakingJob
    let stop: () async throws -> Void
    let failed: (Error) -> Void
    @State private var stopping = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ring
                VStack(alignment: .leading, spacing: 1) {
                    Text(job.kind == .video ? "Making a video" : "Making a picture").font(.callout.weight(.semibold))
                    Text(verbatim: stopping ? String(localized: "Stopping…") : job.line)
                        .font(.footnote.monospacedDigit()).foregroundStyle(palette.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button {
                    stopping = true
                    Task { do { try await stop() } catch { stopping = false; failed(error) } }
                } label: {
                    Text("Stop").font(.callout.weight(.semibold)).foregroundStyle(palette.muted)
                        .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(stopping)
                .accessibilityLabel(job.kind == .video ? "Stop making the video" : "Stop making the picture")
                .accessibilityIdentifier("chat.making.stop")
            }
            if let fraction = job.fraction {
                Capsule().fill(palette.subtle).frame(height: 4)
                    .overlay(alignment: .leading) {
                        GeometryReader { box in Capsule().fill(palette.accent).frame(width: box.size.width * fraction) }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: fraction)
                    .padding(.trailing, 6)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.top, 6).padding(.bottom, job.fraction == nil ? 6 : 14)
        .foregroundStyle(palette.ink)
        .background(palette.surface, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(palette.border).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.making")
    }

    @ViewBuilder private var ring: some View {
        if let fraction = job.fraction {
            Circle().stroke(palette.subtle, lineWidth: 3)
                .overlay {
                    Circle().trim(from: 0, to: fraction)
                        .stroke(palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 22, height: 22).accessibilityHidden(true)
        } else {
            ProgressView().controlSize(.small).frame(width: 22, height: 22).accessibilityHidden(true)
        }
    }
}
