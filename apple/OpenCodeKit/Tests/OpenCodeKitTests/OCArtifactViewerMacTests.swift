#if os(macOS)
import AVFoundation
import AppKit
import CoreVideo
import Foundation
import Testing
import WebKit
@testable import OpenCodeKit

private final class OCSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var response: HTTPURLResponse?
    var body = Data()
    var finished = false
    var error: Error?

    init(_ url: URL, headers: [String: String] = [:], method: String = "GET") {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        self.request = request
    }

    func didReceive(_ response: URLResponse) { self.response = response as? HTTPURLResponse }
    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { self.error = error }
}

private enum OCTestFailure: Error, LocalizedError, Sendable {
    case timedOut(what: String, seconds: Double)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let what, let seconds): "Timed out after \(Int(seconds)) s while \(what)."
        case .failed(let message): message
        }
    }
}

/// Holds the first answer from either the work or its deadline, so a stalled system call cannot leave the test waiting forever.
@MainActor
private final class OCOneResult<Value: Sendable> {
    private var result: Result<Value, OCTestFailure>?
    private var waiter: CheckedContinuation<Result<Value, OCTestFailure>, Never>?

    func settle(_ result: Result<Value, OCTestFailure>) {
        guard self.result == nil else { return }
        self.result = result
        waiter?.resume(returning: result)
        waiter = nil
    }

    func value() async -> Result<Value, OCTestFailure> {
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}

@MainActor struct OCArtifactViewerMacTests {
    // A comparison page shows nine designs, each in a srcdoc frame with its own script and form.
    @Test(.timeLimit(.minutes(1))) func nineSrcdocDesignsRunScriptsAndForms() async throws {
        let html = """
        <!doctype html><body>
        <script>
        window.framesReady = {};
        window.frameSubmits = {};
        const designs = Array.from({ length: 9 }, (_, i) => ({ id: "design" + i, title: "Design " + (i + 1), tint: ["#f4e7d3", "#dce8f2", "#e4f0dc", "#f2dfe5", "#f0ead2", "#dfe9ec", "#ece2f0", "#f3e6dc", "#e2e6f4"][i] }));
        for (const design of designs) {
          const frame = document.createElement("iframe");
          frame.id = design.id;
          frame.title = design.title;
          frame.srcdoc = `<!doctype html><style>body{margin:0;background:${design.tint};font:16px system-ui}.card{padding:16px}</style>
            <main class="card"><h1>${design.title}</h1>
            <form id="pick" action="https://example.com/outgoing"><input name="choice" required value="Choice ${design.title}"><button type="submit">Choose</button></form>
            <output id="result">waiting</output></main>
            <script>parent.framesReady["${design.id}"] = document.querySelector("h1").textContent;
            document.getElementById("pick").addEventListener("submit", (event) => { event.preventDefault(); parent.frameSubmits["${design.id}"] = document.querySelector("input").value; document.getElementById("result").textContent = "picked"; });<\\/script>`;
          document.body.appendChild(frame);
        }
        </script></body>
        """
        let (view, coordinator) = try await open(html)
        defer { coordinator.end(view) }
        try await waitUntil {
            let count = try? await view.callAsyncJavaScript("return Object.keys(window.framesReady).length;", arguments: [:], in: nil, contentWorld: .page) as? Int
            return count == 9
        }
        let ready = try await view.callAsyncJavaScript("""
        return JSON.stringify(Array.from({ length: 9 }, (_, i) => {
          const frame = document.getElementById("design" + i);
          const doc = frame.contentDocument;
          return { title: doc.querySelector("h1").textContent, tint: getComputedStyle(doc.body).backgroundColor, result: doc.getElementById("result").textContent };
        }));
        """, arguments: [:], in: nil, contentWorld: .page)
        let designs = try JSONDecoder().decode([Design].self, from: Data(try #require(ready as? String).utf8))
        #expect(designs.map(\.title) == (1...9).map { "Design \($0)" })
        #expect(Set(designs.map(\.tint)).count == 9)
        #expect(designs.allSatisfy { $0.result == "waiting" })

        // The first form's required field keeps it from submitting until it has a value.
        let blocked = try await view.callAsyncJavaScript("""
        const doc = document.getElementById("design0").contentDocument;
        doc.querySelector("input").value = "";
        doc.querySelector("button").click();
        return JSON.stringify({ valid: doc.getElementById("pick").checkValidity(), submitted: Object.keys(parent.frameSubmits).length });
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(try #require(blocked as? String) == #"{"valid":false,"submitted":0}"#)

        for index in 0..<9 {
            _ = try await view.callAsyncJavaScript("""
            const doc = document.getElementById("design\(index)").contentDocument;
            doc.querySelector("input").value = "Choice Design \(index + 1)";
            doc.querySelector("button").click();
            return null;
            """, arguments: [:], in: nil, contentWorld: .page)
        }
        try await waitUntil {
            let count = try? await view.callAsyncJavaScript("return Object.keys(window.frameSubmits).length;", arguments: [:], in: nil, contentWorld: .page) as? Int
            return count == 9
        }
        let submitted = try await view.callAsyncJavaScript("return JSON.stringify(window.frameSubmits);", arguments: [:], in: nil, contentWorld: .page)
        let values = try JSONDecoder().decode([String: String].self, from: Data(try #require(submitted as? String).utf8))
        #expect(values == Dictionary(uniqueKeysWithValues: (0..<9).map { ("design\($0)", "Choice Design \($0 + 1)") }))
        let results = try await view.callAsyncJavaScript("""
        return JSON.stringify(Array.from({ length: 9 }, (_, i) => document.getElementById("design" + i).contentDocument.getElementById("result").textContent));
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(try JSONDecoder().decode([String].self, from: Data(try #require(results as? String).utf8)) == Array(repeating: "picked", count: 9))
        #expect(view.url == OCArtifactSandbox.url("index.html"))
    }

    @Test(.timeLimit(.minutes(1))) func formHandlersRunByButtonAndReturnWhileOtherAddressesStayBlocked() async throws {
        let html = """
        <!doctype html><body>
        <form id="f" action="https://example.com/outgoing" method="get">
          <input id="name" name="q" required>
          <button id="send" type="submit">Send</button>
        </form>
        <pre id="out">none</pre>
        <script>
        window.submits = [];
        window.trusted = [];
        window.allow = false;
        document.getElementById("f").addEventListener("submit", (event) => {
          window.submits.push(document.getElementById("name").value);
          window.trusted.push(event.isTrusted);
          if (window.allow) return;
          event.preventDefault();
          document.getElementById("out").textContent = "submitted:" + window.submits.length;
        });
        </script></body>
        """
        let (view, coordinator) = try await open(html)
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        // A real click on the button runs the submit handler with the browser's validation.
        _ = try await view.callAsyncJavaScript("document.getElementById('name').value = 'mouse'; return null;", arguments: [:], in: nil, contentWorld: .page)
        try await click(view, window, selector: "#send")
        try await waitUntil { try await value(view, "window.submits.join(',')") == "mouse" }
        #expect(try await value(view, "window.trusted.join(',')") == "true")

        // A required field left empty prevents the submit event.
        _ = try await view.callAsyncJavaScript("document.getElementById('name').value = ''; window.submits = []; return null;", arguments: [:], in: nil, contentWorld: .page)
        try await click(view, window, selector: "#send")
        try await Task.sleep(for: .milliseconds(250))
        #expect(try await value(view, "window.submits.join(',')") == "")
        #expect(try await value(view, "String(document.getElementById('f').checkValidity())") == "false")

        // Return in the field submits too.
        _ = try await view.callAsyncJavaScript("document.getElementById('name').value = 'return'; document.getElementById('name').focus(); window.submits = []; return null;", arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(100))
        try pressReturn(window)
        try await waitUntil { try await value(view, "window.submits.join(',')") == "return" }

        // Without preventDefault a submission to another address is blocked and the page stays.
        _ = try await view.callAsyncJavaScript("window.allow = true; document.getElementById('name').value = 'blocked'; window.submits = []; return null;", arguments: [:], in: nil, contentWorld: .page)
        try await click(view, window, selector: "#send")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await value(view, "window.submits.join(',')") == "blocked")
        #expect(view.url == OCArtifactSandbox.url("index.html"))
        #expect(try await value(view, "document.getElementById('name').value") == "blocked")
    }

    // The app serves artifact files itself; a Range request gets just that byte range.
    @Test(.timeLimit(.minutes(1))) func renderedFilesAnswerByteRanges() async throws {
        let bytes = Data((0..<100).map { UInt8($0) })
        let page = OCArtifactPage(path: "index.html", html: Data("<p>Hello</p>".utf8), read: { path in
            guard path == "film.mp4" else { throw URLError(.fileDoesNotExist) }
            return bytes
        })
        let coordinator = page.makeCoordinator()
        let view = OCPageView(frame: .zero, configuration: WKWebViewConfiguration())
        let url = try #require(OCArtifactSandbox.url("film.mp4"))

        let full = try await send(view, coordinator, OCSchemeTask(url))
        #expect(full.response?.statusCode == 200)
        #expect(full.response?.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(full.body == bytes)

        let first = try await send(view, coordinator, OCSchemeTask(url, headers: ["Range": "bytes=10-19"]))
        #expect(first.response?.statusCode == 206)
        #expect(first.response?.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(first.response?.value(forHTTPHeaderField: "Content-Range") == "bytes 10-19/100")
        #expect(first.response?.value(forHTTPHeaderField: "Content-Length") == "10")
        #expect(first.body == bytes.subdata(in: 10..<20))

        let open = try await send(view, coordinator, OCSchemeTask(url, headers: ["Range": "bytes=90-"]))
        #expect(open.response?.statusCode == 206)
        #expect(open.response?.value(forHTTPHeaderField: "Content-Range") == "bytes 90-99/100")
        #expect(open.body == bytes.subdata(in: 90..<100))

        let suffix = try await send(view, coordinator, OCSchemeTask(url, headers: ["Range": "bytes=-5"]))
        #expect(suffix.response?.statusCode == 206)
        #expect(suffix.response?.value(forHTTPHeaderField: "Content-Range") == "bytes 95-99/100")
        #expect(suffix.body == bytes.subdata(in: 95..<100))

        let past = try await send(view, coordinator, OCSchemeTask(url, headers: ["Range": "bytes=200-"]))
        #expect(past.response?.statusCode == 416)
        #expect(past.response?.value(forHTTPHeaderField: "Content-Range") == "bytes */100")
        #expect(past.body.isEmpty)
    }

    @Test(.timeLimit(.minutes(2))) func videoPlaysAndSeeksToAPosition() async throws {
        let film = try await makeFilm()
        let html = """
        <video id="v" src="film.mp4" muted playsinline preload="auto"></video>
        """
        let (view, coordinator) = try await open(html, read: { path in
            guard path == "film.mp4" else { throw URLError(.fileDoesNotExist) }
            return film
        })
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        let played = try await bounded(20, "playing the test video") {
            let value = try await view.callAsyncJavaScript("""
            const v = document.getElementById("v");
            await new Promise((done) => {
              if (v.readyState >= 2) return done();
              v.addEventListener("canplay", done, { once: true });
              v.addEventListener("error", done, { once: true });
              setTimeout(done, 6000);
            });
            if (v.error) return JSON.stringify({ ready: v.readyState, duration: 0, position: 0, error: "media error " + v.error.code });
            const started = await Promise.race([
              v.play().then(() => "started", (error) => "play() failed: " + (error && error.message ? error.message : error)),
              new Promise((done) => setTimeout(() => done("play() did not start within 10000 ms"), 10000)),
            ]);
            if (started !== "started") return JSON.stringify({ ready: v.readyState, duration: v.duration || 0, position: 0, error: started + " (ready " + v.readyState + ", network " + v.networkState + ", error " + (v.error ? v.error.code : 0) + ")" });
            await new Promise((done) => setTimeout(done, 500));
            const position = v.currentTime;
            v.pause();
            return JSON.stringify({ ready: v.readyState, duration: v.duration, position, error: null });
            """, arguments: [:], in: nil, contentWorld: .page)
            return try #require(value as? String)
        }
        let first = try JSONDecoder().decode(Playback.self, from: Data(played.utf8))
        #expect(first.error == nil, "Video did not play: \(first.error ?? "")")
        guard first.error == nil else { return }
        #expect(first.ready >= 2)
        #expect(first.duration > 2)
        #expect(first.position > 0.2)

        let seeked = try await bounded(15, "seeking the test video") {
            let value = try await view.callAsyncJavaScript("""
            const v = document.getElementById("v");
            return await new Promise((done) => {
              const started = performance.now();
              let settled = false;
              const finish = (what) => {
                if (settled) return;
                settled = true;
                done(JSON.stringify({ what, ms: Math.round(performance.now() - started), time: v.currentTime, ready: v.readyState, error: v.error ? v.error.code : 0 }));
              };
              v.addEventListener("seeked", () => finish("seeked"), { once: true });
              v.addEventListener("error", () => finish("error"), { once: true });
              setTimeout(() => finish("timeout"), 5000);
              v.currentTime = 1.6;
            });
            """, arguments: [:], in: nil, contentWorld: .page)
            return try #require(value as? String)
        }
        let seek = try JSONDecoder().decode(Seek.self, from: Data(seeked.utf8))
        #expect(seek.what == "seeked", "Video did not finish seeking: \(seek)")
        #expect(abs(seek.time - 1.6) < 0.25)

        let after = try await bounded(20, "resuming the test video after seeking") {
            let value = try await view.callAsyncJavaScript("""
            const v = document.getElementById("v");
            const started = await Promise.race([
              v.play().then(() => "started", (error) => "play() failed: " + (error && error.message ? error.message : error)),
              new Promise((done) => setTimeout(() => done("play() after seeking did not start within 10000 ms"), 10000)),
            ]);
            if (started !== "started") return JSON.stringify({ time: v.currentTime, error: v.error ? v.error.code : 0, failure: started });
            await new Promise((done) => setTimeout(done, 400));
            const time = v.currentTime;
            v.pause();
            return JSON.stringify({ time, error: v.error ? v.error.code : 0, failure: null });
            """, arguments: [:], in: nil, contentWorld: .page)
            return try #require(value as? String)
        }
        let resumed = try JSONDecoder().decode(Resume.self, from: Data(after.utf8))
        #expect(resumed.failure == nil, "Video did not resume after seeking: \(resumed.failure ?? "")")
        guard resumed.failure == nil else { return }
        #expect(resumed.error == 0)
        #expect(resumed.time > 1.75)
    }

    @Test(.timeLimit(.minutes(1))) func artifactCannotStartAudioBeforeSomeoneClicks() async throws {
        let wav = OCVoiceWAV.file(Data(count: 16_000 * 2 * 2))
        let playback = OCArtifactPlayback()
        let html = """
        <audio id="clip" preload="none" src="clip.wav"></audio>
        <button id="play">Play</button>
        <script>
        const clip = document.getElementById("clip");
        window.autoplay = "pending";
        clip.play().then(() => window.autoplay = "played", error => window.autoplay = error.name);
        document.getElementById("play").addEventListener("click", () => clip.play());
        </script>
        """
        let (view, coordinator) = try await open(html, playback: playback, read: { path in
            guard path == "clip.wav" else { throw URLError(.fileDoesNotExist) }
            return wav
        })
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await waitUntil { try await value(view, "window.autoplay") != "pending" }
        #expect(try await value(view, "window.autoplay") == "NotAllowedError")
        #expect(try await value(view, "clip.paused && clip.currentTime === 0") == "true")

        try await click(view, window, selector: "#play")
        try await waitUntil { try await value(view, "!clip.paused && clip.currentTime > 0.2") == "true" }
    }
    @Test(.timeLimit(.minutes(1))) func closingArtifactPausesAudioEvenWhileTheWebViewIsRetained() async throws {
        let wav = OCVoiceWAV.file(Data(count: 16_000 * 2 * 8))
        let playback = OCArtifactPlayback()
        let html = """
        <audio id="clip" preload="none" src="clip.wav"></audio>
        <button id="play">Play</button>
        <script>
        const clip = document.getElementById("clip");
        let graph;
        document.getElementById("play").addEventListener("click", async () => {
          const playing = clip.play();
          graph = new AudioContext();
          const source = graph.createOscillator();
          const muted = graph.createGain();
          muted.gain.value = 0;
          source.connect(muted).connect(graph.destination);
          source.start();
          await graph.resume();
          await playing;
        });
        </script>
        """
        let (view, coordinator) = try await open(html, playback: playback, read: { path in
            guard path == "clip.wav" else { throw URLError(.fileDoesNotExist) }
            return wav
        })
        let window = try host(view)
        defer { window.close() }

        defer { view.stopLoading() }
        try await click(view, window, selector: "#play")
        try await waitUntil {
            try await value(view, "clip.currentTime > 0.2 && graph?.currentTime > 0.2") == "true"
        }
        coordinator.end(view)
        try await waitUntil {
            try await value(view, "clip.paused && graph.state !== 'running'") == "true"
        }
    }

    @Test(.timeLimit(.minutes(1))) func voiceHoldAndLeavingPauseArtifactAudioUntilAnotherClick() async throws {
        let wav = OCVoiceWAV.file(Data(count: 16_000 * 2 * 16))
        let playback = OCArtifactPlayback()
        let html = """
        <audio id="clip" preload="none" src="clip.wav"></audio>
        <button id="play">Play</button>
        <script>
        const clip = document.getElementById("clip");
        document.getElementById("play").addEventListener("click", () => clip.play());
        </script>
        """
        let (view, coordinator) = try await open(html, playback: playback, read: { path in
            guard path == "clip.wav" else { throw URLError(.fileDoesNotExist) }
            return wav
        })
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await click(view, window, selector: "#play")
        try await waitUntil { try await value(view, "!clip.paused && clip.currentTime > 0.15") == "true" }

        let hold = playback.holdForVoice()
        defer { hold.release() }
        await hold.ready()
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        // WebKit settles the element's clock shortly after the pause and suspension complete.
        try await Task.sleep(for: .milliseconds(250))
        let stopped = try await value(view, "clip.currentTime")
        try await Task.sleep(for: .milliseconds(250))
        let later = try await value(view, "clip.currentTime")
        let paused = try await value(view, "clip.paused")
        #expect(later == stopped, "Audio advanced after pause: \(stopped) → \(later) (paused: \(paused))")
        hold.release()
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await value(view, "clip.paused") == "true")

        func waitPlaying(after what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while ContinuousClock.now < deadline {
                try await click(view, window, selector: "#play")
                try await Task.sleep(for: .milliseconds(120))
                if try await value(view, "!clip.paused") == "true" { return }
            }
            Issue.record("Audio did not start after \(what).")
        }
        try await waitPlaying(after: "the voice hold ended")

        playback.sceneChanged(view, active: false)
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        playback.sceneChanged(view, active: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await value(view, "clip.paused") == "true")

        try await waitPlaying(after: "the page became active again")
    }

    private let audioPage = """
    <audio id="clip" preload="none" src="clip.wav"></audio>
    <button id="play">Play</button>
    <script>
    const clip = document.getElementById("clip");
    document.getElementById("play").addEventListener("click", () => clip.play());
    </script>
    """

    private func audioRead() -> OCArtifactRead {
        let wav = OCVoiceWAV.file(Data(count: 16_000 * 2 * 8))
        return { path in
            guard path == "clip.wav" else { throw URLError(.fileDoesNotExist) }
            return wav
        }
    }

    @Test(.timeLimit(.minutes(1))) func pageOpenedDuringVoiceHoldStaysSuspendedUntilHoldEnds() async throws {
        let playback = OCArtifactPlayback()
        let hold = playback.holdForVoice()
        defer { hold.release() }
        let (view, coordinator) = try await open(audioPage, playback: playback, read: audioRead())
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await expectStaysPaused(view, window, "while the voice hold is active")
        hold.release()
        try await waitForPlay(view, window, after: "the voice hold ended")
    }

    @Test(.timeLimit(.minutes(1))) func pageOpenedWhileSceneIsInactivePlaysOnceActive() async throws {
        let playback = OCArtifactPlayback()
        let (view, coordinator) = try await open(audioPage, playback: playback, sceneActive: false, read: audioRead())
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await expectStaysPaused(view, window, "while the scene is inactive")
        playback.sceneChanged(view, active: true)
        try await waitForPlay(view, window, after: "the scene became active")
    }

    @Test(.timeLimit(.minutes(1))) func newDocumentLoadedDuringVoiceHoldStaysSuspended() async throws {
        let playback = OCArtifactPlayback()
        let (view, coordinator) = try await open(audioPage, playback: playback, read: audioRead())
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await click(view, window, selector: "#play")
        try await waitUntil { try await value(view, "!clip.paused && clip.currentTime > 0.15") == "true" }

        let hold = playback.holdForVoice()
        defer { hold.release() }
        await hold.ready()
        try await waitUntil { try await value(view, "clip.paused") == "true" }

        _ = try await view.callAsyncJavaScript("window.__unboundBeforeReload = true; return true;",
                                               arguments: [:], in: nil, contentWorld: .page)
        _ = view.reload()
        try await waitUntil(timeout: .seconds(10)) {
            try await value(view, "typeof window.__unboundBeforeReload === 'undefined' && document.readyState === 'complete' && !!document.getElementById('play')") == "true"
        }

        try await expectStaysPaused(view, window, "in a document loaded during the voice hold")
        hold.release()
        try await waitForPlay(view, window, after: "the reloaded document's voice hold ended")
    }

    @Test(.timeLimit(.minutes(1))) func audioInterruptionEndsOnActiveSceneWithoutResumptionRecommendationAndVoiceHoldStillWins() async throws {
        let playback = OCArtifactPlayback()
        let (view, coordinator) = try await open(audioPage, playback: playback, read: audioRead())
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await click(view, window, selector: "#play")
        try await waitUntil { try await value(view, "!clip.paused && clip.currentTime > 0.15") == "true" }

        // A system interruption deactivates the audio session before the scene changes, and iOS may
        // never recommend resuming it after an answered call or another app taking the audio.
        playback.audioSessionInterrupted(true)
        try await waitUntil { try await value(view, "clip.paused") == "true" }

        playback.sceneChanged(view, active: false)
        try await expectStaysPaused(view, window, "while the interrupted scene was inactive")
        playback.sceneChanged(view, active: true)
        try await waitForPlay(view, window, after: "the interrupted scene became active again")

        // A voice hold keeps sound blocked even though the interruption ended with the active scene.
        let hold = playback.holdForVoice()
        defer { hold.release() }
        await hold.ready()
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        playback.sceneChanged(view, active: true)
        try await expectStaysPaused(view, window, "during a voice hold with the scene active")
        hold.release()
        try await waitForPlay(view, window, after: "the voice hold ended")

        // A resumption recommendation also ends an interruption before the scene changes.
        playback.audioSessionInterrupted(true)
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        playback.audioSessionInterrupted(false)
        try await waitForPlay(view, window, after: "a resumption recommendation")
    }

    @Test(.timeLimit(.minutes(1))) func closingAndReopeningWhileBlockedBalancesSuspension() async throws {
        let playback = OCArtifactPlayback()
        let (view, coordinator) = try await open(audioPage, playback: playback, read: audioRead())
        defer { coordinator.end(view) }
        let window = try host(view)
        defer { window.close() }

        try await click(view, window, selector: "#play")
        try await waitUntil { try await value(view, "!clip.paused && clip.currentTime > 0.15") == "true" }

        // Close while a voice hold is active, then end the hold: the closed page must stay paused.
        let firstHold = playback.holdForVoice()
        defer { firstHold.release() }
        await firstHold.ready()
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        playback.close(view)
        firstHold.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(try await value(view, "clip.paused") == "true")

        // Reopening the same view while active resumes the suspension correctly.
        playback.register(view, sceneActive: true)
        try await waitForPlay(view, window, after: "reopening the view")

        // Close and reopen while still blocked: the page stays suspended until the hold ends.
        let secondHold = playback.holdForVoice()
        defer { secondHold.release() }
        await secondHold.ready()
        try await waitUntil { try await value(view, "clip.paused") == "true" }
        playback.close(view)
        playback.register(view, sceneActive: true)
        try await expectStaysPaused(view, window, "after reopening while still blocked")
        secondHold.release()
        try await waitForPlay(view, window, after: "reopening while blocked and ending the hold")
    }

    @Test(.timeLimit(.minutes(1))) func closingWhileBlockedLeavesClosedViewSilentAndNewViewPlayable() async throws {
        let playback = OCArtifactPlayback()
        let (first, firstCoordinator) = try await open(audioPage, playback: playback, read: audioRead())
        let firstWindow = try host(first)
        defer { firstWindow.close() }

        try await click(first, firstWindow, selector: "#play")
        try await waitUntil { try await value(first, "!clip.paused && clip.currentTime > 0.15") == "true" }

        let hold = playback.holdForVoice()
        defer { hold.release() }
        await hold.ready()
        try await waitUntil { try await value(first, "clip.paused") == "true" }

        // Closing while blocked still tears the coordinator down and keeps the retained view silent after the hold ends.
        firstCoordinator.end(first)
        hold.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(try await value(first, "clip.paused") == "true")

        let (second, secondCoordinator) = try await open(audioPage, playback: playback, read: audioRead())
        defer { secondCoordinator.end(second) }
        let secondWindow = try host(second)
        defer { secondWindow.close() }
        try await waitForPlay(second, secondWindow, after: "opening a new view after closing one while blocked")
    }

    // MARK: Helpers

    private struct Design: Decodable { let title: String; let tint: String; let result: String }
    private struct Playback: Decodable { let ready: Int; let duration: Double; let position: Double; let error: String? }
    private struct Seek: Decodable, CustomStringConvertible {
        let what: String; let ms: Int; let time: Double; let ready: Int; let error: Int
        var description: String { "\(what) after \(ms)ms at \(time)s ready \(ready) error \(error)" }
    }
    private struct Resume: Decodable { let time: Double; let error: Int; let failure: String? }

    private func send(_ view: WKWebView, _ coordinator: OCArtifactPage.Coordinator, _ task: OCSchemeTask) async throws -> OCSchemeTask {
        coordinator.webView(view, start: task)
        let deadline = ContinuousClock.now + .seconds(5)
        while !task.finished, task.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(task.finished && task.error == nil, "The scheme handler did not answer: \(task.error?.localizedDescription ?? "no response")")
        return task
    }

    private func open(_ html: String, path: String = "index.html", playback: OCArtifactPlayback = OCArtifactPlayback(),
                      sceneActive: Bool = true,
                      read: @escaping OCArtifactRead = { _ in throw URLError(.fileDoesNotExist) }) async throws -> (OCPageView, OCArtifactPage.Coordinator) {
        var ready = false, failed = false
        let page = OCArtifactPage(path: path, html: Data(html.utf8), read: read,
                                  onReady: { _ in ready = true }, onFailure: { failed = true }, playback: playback)
        let coordinator = page.makeCoordinator()
        let view = page.makeWebView(coordinator, sceneActive: sceneActive)
        do {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready, !failed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(ready && !failed, "The local artifact preview did not finish loading.")
            return (view, coordinator)
        } catch {
            coordinator.end(view)
            throw error
        }
    }

    private func host(_ view: OCPageView) throws -> NSWindow {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 520), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        window.contentView = view
        window.orderBack(nil)
        window.makeKey()
        return window
    }

    private func click(_ view: OCPageView, _ window: NSWindow, selector: String) async throws {
        try await Task.sleep(for: .milliseconds(150))
        let raw = try await view.callAsyncJavaScript("""
        const rect = document.querySelector(\(JSString(selector))).getBoundingClientRect();
        return JSON.stringify({ x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 });
        """, arguments: [:], in: nil, contentWorld: .page)
        let point = try JSONDecoder().decode([String: Double].self, from: Data(try #require(raw as? String).utf8))
        let local = CGPoint(x: point["x"] ?? 0, y: view.isFlipped ? (point["y"] ?? 0) : view.bounds.height - (point["y"] ?? 0))
        let target = try #require(view.hitTest(view.convert(local, to: view.superview)), "No view under \(selector).")
        let location = view.convert(local, to: nil)
        let time = ProcessInfo.processInfo.systemUptime
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: time,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: time,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        target.mouseDown(with: down)
        try await Task.sleep(for: .milliseconds(60))
        target.mouseUp(with: up)
    }

    private func expectStaysPaused(_ view: OCPageView, _ window: NSWindow, _ when: String) async throws {
        try await click(view, window, selector: "#play")
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await value(view, "clip.paused") == "true", "Audio started \(when).")
    }

    private func waitForPlay(_ view: OCPageView, _ window: NSWindow, after what: String) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            try await click(view, window, selector: "#play")
            try await Task.sleep(for: .milliseconds(120))
            if try await value(view, "!clip.paused") == "true" { return }
        }
        Issue.record("Audio did not start after \(what).")
    }

    private func pressReturn(_ window: NSWindow) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                      charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(event)
        }
    }

    private func value(_ view: WKWebView, _ expression: String) async throws -> String {
        try #require(try await view.callAsyncJavaScript("return String(\(expression));", arguments: [:], in: nil, contentWorld: .page) as? String)
    }

    private func JSString(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private func bounded<Value: Sendable>(_ seconds: Double, _ what: String,
                                _ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        let done = OCOneResult<Value>()
        let task = Task { @MainActor in
            do { done.settle(.success(try await work())) }
            catch { done.settle(.failure(.failed(String(describing: error)))) }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            done.settle(.failure(.timedOut(what: what, seconds: seconds)))
        }
        let result = await done.value()
        task.cancel()
        return try result.get()
    }

    // Keep film creation bounded too, so a stalled AVFoundation writer cannot leave the
    // test waiting forever.
    private func makeFilm() async throws -> Data {
        var failure: (any Error)?
        for attempt in 1...3 {
            do {
                return try await bounded(15, "making the test film with AVFoundation") {
                    try await makeFilmOnce()
                }
            } catch {
                failure = error
                if attempt < 3 { print("Test film attempt \(attempt) did not finish: \(error)") }
            }
        }
        throw failure ?? URLError(.unknown)
    }

    private func makeFilmOnce() async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let width = 640, height = 360
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_500_000, AVVideoMaxKeyFrameIntervalKey: 30],
        ])
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: CVImageSize(width: width, height: height))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<90 {
            let buffer = try receiver.pixelBufferPool!.makeMutablePixelBuffer()
            buffer.withUnsafeBuffer { pixel in
                CVPixelBufferLockBaseAddress(pixel, [])
                if let base = CVPixelBufferGetBaseAddress(pixel) {
                    let stride = CVPixelBufferGetBytesPerRow(pixel)
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    for y in 0..<height {
                        let row = bytes + y * stride
                        for x in 0..<width {
                            row[x * 4] = UInt8((x + frame * 2) % 256)
                            row[x * 4 + 1] = UInt8((y + frame) % 256)
                            row[x * 4 + 2] = UInt8((frame * 7 + x / 8) % 256)
                            row[x * 4 + 3] = 255
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixel, [])
            }
            try await receiver.append(CVReadOnlyPixelBuffer(buffer), with: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        receiver.finish()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in writer.finishWriting { done.resume() } }
        guard writer.status == .completed else { throw writer.error ?? URLError(.unknown) }
        return try Data(contentsOf: url)
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if (try? await condition()) == true { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require((try? await condition()) == true, "The page did not reach the expected state in time.")
    }
}
#endif
