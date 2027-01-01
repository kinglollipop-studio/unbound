#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import OpenCodeKit

@MainActor struct OCArtifactPageStateMacTests {
    @Test(.timeLimit(.minutes(1))) func editsSurviveReopenAndRevisionButNotNativeReset() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "state.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let limit = 4 * 1_024 * 1_024
        let exactLength = limit - #"{"notes":""}"#.utf8.count
        let (first, closing) = try await open("First layout", state: OCArtifactPageState(file: file))
        do {
            defer { closing.end(first) }
            let saved = try await first.callAsyncJavaScript("""
            const send = (message) => window.webkit.messageHandlers.unboundAnswers.postMessage(message);
            if (await send({stateAction: 'load'}) !== 'null') return 'not empty';
            const json = JSON.stringify({notes: 'x'.repeat(\(exactLength))});
            const earlier = send({stateAction: 'save', json: '{"notes":"earlier"}'});
            const latest = send({stateAction: 'save', json});
            const loaded = send({stateAction: 'load'});
            const [first, second, restored] = await Promise.all([earlier, latest, loaded]);
            if (first !== true || second !== true) return 'not saved';
            if (restored !== json) return 'out of order';
            try { await send({stateAction: 'save', json: json + ' '}); return 'accepted oversize'; }
            catch {}
            try { localStorage.setItem('layout', 'first'); }
            catch {}
            return 'kept';
            """, arguments: [:], in: nil, contentWorld: .page)
            #expect(saved as? String == "kept")
        }

        let state = OCArtifactPageState(file: file)
        let (revised, coordinator) = try await open("Different layout", state: state)
        defer { coordinator.end(revised) }
        let restored = try await revised.callAsyncJavaScript("""
        let browserValue;
        try { browserValue = localStorage.getItem('layout'); } catch { browserValue = null; }
        const json = await window.webkit.messageHandlers.unboundAnswers.postMessage({stateAction: 'load'});
        return JSON.stringify({heading: document.querySelector('h1').textContent,
                              length: JSON.parse(json).notes.length, browserValue});
        """, arguments: [:], in: nil, contentWorld: .page)
        let json = try #require(restored as? String)
        let value = try JSONDecoder().decode(OCValue.self, from: Data(json.utf8))
        #expect(value["heading"].string == "Different layout")
        #expect(value["length"].int == exactLength)
        #expect(value["browserValue"] == .null)

        try await state.reset()
        let stale = try await revised.callAsyncJavaScript("""
        try {
          await window.webkit.messageHandlers.unboundAnswers.postMessage({stateAction: 'save', json: '{}'});
          return false;
        } catch { return true; }
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(stale as? Bool == true)

        let (reset, reopened) = try await open("Different layout", state: state)
        defer { reopened.end(reset) }
        let empty = try await reset.callAsyncJavaScript("""
        return await window.webkit.messageHandlers.unboundAnswers.postMessage({stateAction: 'load'});
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(empty as? String == "null")

        let (without, embedded) = try await open("Read-only card", state: nil)
        defer { embedded.end(without) }
        let exposed = try await without.callAsyncJavaScript("""
        return !!window.webkit?.messageHandlers?.unboundAnswers;
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(exposed as? Bool == false)
    }

    private func open(_ title: String, state: OCArtifactPageState?) async throws -> (OCPageView, OCArtifactPage.Coordinator) {
        var ready = false, failed = false
        let page = OCArtifactPage(path: "index.html", html: Data("<h1>\(title)</h1>".utf8),
                                  read: { _ in throw URLError(.fileDoesNotExist) },
                                  onReady: { _ in ready = true }, onFailure: { failed = true }, pageState: state)
        let coordinator = page.makeCoordinator()
        let view = page.makeWebView(coordinator)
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
}
#endif
