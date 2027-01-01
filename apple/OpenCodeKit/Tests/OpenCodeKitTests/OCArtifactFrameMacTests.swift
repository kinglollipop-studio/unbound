#if os(macOS)
import Foundation
import Network
import Synchronization
import Testing
import WebKit
@testable import OpenCodeKit

enum FrameKind: String, CaseIterable, Sendable {
    case srcdoc, blank, blob, data, html, svg
}

private struct FrameReport: Decodable, Sendable {
    let id: String
    let kind: String
    let depth: Int
    let vectors: [String]
    let errors: [String]
    let csp: String
    let rtc: String
}

private final class ServerCounter: Sendable {
    struct State: Sendable {
        var count = 0
        var lines: [String] = []
    }

    let state = Mutex(State())
}

/// A loopback HTTP server that counts every connection and records its request line.
private final class CountingHTTPServer: Sendable {
    private let counter: ServerCounter
    let port: NWEndpoint.Port
    private let listener: NWListener

    var count: Int { counter.state.withLock { $0.count } }
    var requestLines: [String] { counter.state.withLock { $0.lines } }

    init() async throws {
        let counter = ServerCounter()
        let running = try await OCLoopbackPorts.listen { listener in
            listener.newConnectionHandler = { connection in
                counter.state.withLock { $0.count += 1 }
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                    let line = String(decoding: data ?? Data(), as: UTF8.self)
                        .components(separatedBy: "\r\n").first ?? ""
                    counter.state.withLock { $0.lines.append(line) }
                    let body = "ok"
                    let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n"
                        + "Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n" + body
                    connection.send(content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        self.counter = counter
        listener = running.listener
        port = running.port
    }

    deinit { listener.cancel() }
}

@MainActor struct OCArtifactFrameMacTests {
    @Test(.timeLimit(.minutes(1))) func srcdocFrameShowsItsText() async throws {
        var readyCount = 0
        var starts = 0
        var navigations: [Bool] = []
        let (view, coordinator) = try await open("<iframe id='inner'></iframe>",
                                                 onReady: { _ in readyCount += 1 },
                                                 onStart: { starts += 1 },
                                                 onNavigating: { navigations.append($0) })
        defer { coordinator.end(view) }
        let mainURL = OCArtifactSandbox.url("index.html")
        #expect(readyCount == 1)
        #expect(view.url == mainURL)
        starts = 0
        navigations.removeAll()
        _ = try await view.callAsyncJavaScript("""
        document.getElementById('inner').srcdoc = '<p>Inside the frame</p>';
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil {
            let text = try? await view.callAsyncJavaScript("""
            const frame = document.getElementById('inner');
            return frame && frame.contentDocument && frame.contentDocument.body ? frame.contentDocument.body.innerText : '';
            """, arguments: [:], in: nil, contentWorld: .page) as? String
            return text == "Inside the frame"
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(readyCount == 1)
        #expect(starts == 0)
        #expect(navigations.isEmpty)
        #expect(view.url == mainURL)
    }

    @Test(.timeLimit(.minutes(1))) func sameArtifactFileFrameShows() async throws {
        let html = """
        <script>window.frameMessages = []; addEventListener('message', event => window.frameMessages.push(String(event.data)));</script>
        <iframe id='inner' src='frame.html'></iframe>
        """
        let frame = #"<p>File inside the frame</p><script>parent.postMessage(document.body.innerText, '*')</script>"#
        let (view, coordinator) = try await open(html, path: "site/index.html", read: { path in
            if path == "site/frame.html" { return Data(frame.utf8) }
            throw URLError(.fileDoesNotExist)
        })
        defer { coordinator.end(view) }
        try await waitUntil {
            let messages = try? await view.callAsyncJavaScript("return JSON.stringify(window.frameMessages);",
                                                                arguments: [:], in: nil, contentWorld: .page) as? String
            return messages?.contains("File inside the frame") == true
        }
        #expect(view.url == OCArtifactSandbox.url("site/index.html"))
    }

    @Test(.timeLimit(.minutes(1))) func remoteFrameIsBlocked() async throws {
        let html = "<p>Main</p><iframe id='inner' src='https://example.invalid/frame'></iframe>"
        var links: [URL] = []
        let (view, coordinator) = try await open(html, onLink: { links.append($0) })
        defer { coordinator.end(view) }
        try await Task.sleep(for: .milliseconds(500))
        let result = try await view.callAsyncJavaScript("""
        const frame = document.getElementById('inner');
        let href = 'cross-origin';
        try { href = frame.contentWindow.location.href; } catch (error) { href = 'cross-origin'; }
        const body = frame.contentDocument && frame.contentDocument.body ? frame.contentDocument.body.textContent : '';
        return JSON.stringify({href, body});
        """, arguments: [:], in: nil, contentWorld: .page)
        let json = try #require(result as? String)
        let value = try JSONDecoder().decode(OCValue.self, from: Data(json.utf8))
        #expect(value["href"].string == "about:blank")
        #expect(value["body"].string == "")
        #expect(links.isEmpty)
        #expect(view.url == OCArtifactSandbox.url("index.html"))
    }

    @Test(.timeLimit(.minutes(1))) func aFrameCannotPostToTheAnswersBridge() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = OCArtifactPageState(file: folder.appending(path: "state.json"))
        let frame = """
        <script>
        window.results = [];
        (async () => {
          const bridge = window.webkit?.messageHandlers?.unboundAnswers;
          if (!bridge) { window.results = ['missing']; return; }
          for (const message of [{stateAction: 'load'}, {stateAction: 'save', json: '{"evil":true}'}]) {
            try { window.results.push('accepted:' + await bridge.postMessage(message)); }
            catch (error) { window.results.push('rejected'); }
          }
        })();
        </script>
        """
        let (view, coordinator) = try await open("<iframe id='inner' src='frame.html'></iframe>",
                                                 read: { path in
            guard path == "frame.html" else { throw URLError(.fileDoesNotExist) }
            return Data(frame.utf8)
        }, pageState: state)
        defer { coordinator.end(view) }
        let saved = try await view.callAsyncJavaScript("""
        return await window.webkit.messageHandlers.unboundAnswers.postMessage({stateAction: 'save', json: '{"secret":"value"}'});
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(saved as? Bool == true)
        try await waitUntil {
            let results = try? await view.callAsyncJavaScript("""
            const frame = document.getElementById('inner');
            return frame && frame.contentWindow ? (frame.contentWindow.results || []).join(',') : '';
            """, arguments: [:], in: nil, contentWorld: .page) as? String
            return results == "rejected,rejected"
        }
        let restored = try await view.callAsyncJavaScript("""
        return await window.webkit.messageHandlers.unboundAnswers.postMessage({stateAction: 'load'});
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(restored as? String == #"{"secret":"value"}"#)
    }

    @Test(.timeLimit(.minutes(1))) func aLinkTappedInsideAFrameReachesOnLink() async throws {
        var links: [URL] = []
        let (view, coordinator) = try await open("<iframe id='inner'></iframe>", onLink: { links.append($0) })
        defer { coordinator.end(view) }
        _ = try await view.callAsyncJavaScript("""
        document.getElementById('inner').srcdoc = '<a id="link" href="https://example.com/from-frame">Open</a>';
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil {
            let present = try? await view.callAsyncJavaScript("""
            const frame = document.getElementById('inner');
            return !!(frame && frame.contentDocument && frame.contentDocument.getElementById('link'));
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
            return present == true
        }
        _ = try await view.callAsyncJavaScript("""
        document.getElementById('inner').contentDocument.getElementById('link').click();
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil { links.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        let expected = try #require(URL(string: "https://example.com/from-frame"))
        #expect(links == [expected])
        #expect(view.url == OCArtifactSandbox.url("index.html"))
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledLinkClickInsideAFrameOpensNothing() async throws {
        var links: [URL] = []
        let (view, coordinator) = try await open("<iframe id='inner'></iframe>", onLink: { links.append($0) })
        defer { coordinator.end(view) }
        _ = try await view.callAsyncJavaScript("""
        document.getElementById('inner').srcdoc = '<a id="link" href="https://example.com/cancelled">Open</a>';
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil {
            let present = try? await view.callAsyncJavaScript("""
            const frame = document.getElementById('inner');
            return !!(frame && frame.contentDocument && frame.contentDocument.getElementById('link'));
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
            return present == true
        }
        _ = try await view.callAsyncJavaScript("""
        const link = document.getElementById('inner').contentDocument.getElementById('link');
        link.addEventListener('click', event => event.preventDefault());
        link.click();
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(300))
        #expect(links.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aNonPrimaryLinkClickInsideAFrameOpensNothing() async throws {
        var links: [URL] = []
        let (view, coordinator) = try await open("<iframe id='inner'></iframe>", onLink: { links.append($0) })
        defer { coordinator.end(view) }
        _ = try await view.callAsyncJavaScript("""
        document.getElementById('inner').srcdoc = '<a id="link" href="https://example.com/button">Open</a>';
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await waitUntil {
            let present = try? await view.callAsyncJavaScript("""
            const frame = document.getElementById('inner');
            return !!(frame && frame.contentDocument && frame.contentDocument.getElementById('link'));
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
            return present == true
        }
        _ = try await view.callAsyncJavaScript("""
        const frame = document.getElementById('inner');
        const link = frame.contentDocument.getElementById('link');
        frame.contentWindow.addEventListener('click', event => event.preventDefault());
        for (const button of [1, 2]) {
          link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, button }));
        }
        return null;
        """, arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(300))
        #expect(links.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func blobAndDataFramesShowTheirText() async throws {
        let html = """
        <iframe id='blob'></iframe><iframe id='data'></iframe>
        <script>
        window.frameMessages = [];
        addEventListener('message', event => window.frameMessages.push(String(event.data)));
        const blobHTML = '<p>Blob frame</p><script>parent.postMessage(document.body.innerText, "*")<\\/script>';
        document.getElementById('blob').src = URL.createObjectURL(new Blob([blobHTML], {type: 'text/html'}));
        const dataHTML = '<p>Data frame</p><script>parent.postMessage(document.body.innerText, "*")<\\/script>';
        document.getElementById('data').src = 'data:text/html,' + encodeURIComponent(dataHTML);
        </script>
        """
        let (view, coordinator) = try await open(html)
        defer { coordinator.end(view) }
        try await waitUntil {
            let messages = try? await view.callAsyncJavaScript("return JSON.stringify(window.frameMessages);",
                                                                arguments: [:], in: nil, contentWorld: .page) as? String
            return messages?.contains("Blob frame") == true && messages?.contains("Data frame") == true
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: FrameKind.allCases)
    func framesHaveNoNetwork(kind: FrameKind) async throws {
        let server = try await CountingHTTPServer()
        let base = "http://127.0.0.1:\(server.port.rawValue)"
        let directDoc = frameDocument(kind: kind, depth: 1, id: "direct", base: base)
        let nestedDoc = frameDocument(kind: kind, depth: 2, id: "nested", base: base)
        let extensionName = kind == .svg ? "svg" : "html"
        let directURL = try #require(OCArtifactSandbox.url("site/direct.\(extensionName)")).absoluteString
        let nestedURL = try #require(OCArtifactSandbox.url("site/nested.\(extensionName)")).absoluteString
        let html = networkPage(kind: kind, directDoc: directDoc, nestedDoc: nestedDoc,
                               directURL: directURL, nestedURL: nestedURL)
        let (view, coordinator) = try await open(html, path: "site/index.html", read: { path in
            switch (kind, path) {
            case (.html, "site/direct.html"): return Data(directDoc.utf8)
            case (.html, "site/nested.html"): return Data(nestedDoc.utf8)
            case (.svg, "site/direct.svg"): return Data(directDoc.utf8)
            case (.svg, "site/nested.svg"): return Data(nestedDoc.utf8)
            default: throw URLError(.fileDoesNotExist)
            }
        })
        defer { coordinator.end(view) }
        try await waitUntil {
            ((try? await frameReports(view).count) ?? 0) >= 2
        }
        let reports = try await frameReports(view)
        #expect(Set(reports.map(\.id)) == ["direct", "nested"])
        let vectors = Set(["fetch", "xhr", "image", "stylesheet", "script", "websocket", "sendBeacon", "form", "location"])
        for report in reports.sorted(by: { $0.depth < $1.depth }) {
            #expect(report.kind == kind.rawValue)
            #expect(Set(report.vectors) == vectors,
                    "\(kind.rawValue) depth \(report.depth) vectors \(report.vectors) errors \(report.errors)")
            #expect(!report.errors.contains(where: { $0.hasPrefix("form:") || $0.hasPrefix("image:") }),
                    "\(kind.rawValue) depth \(report.depth) errors \(report.errors)")
            #expect(report.csp == "blocked", "\(kind.rawValue) depth \(report.depth) CSP \(report.csp)")
            #expect(report.rtc == "undefined,undefined", "\(kind.rawValue) depth \(report.depth) RTC \(report.rtc)")
        }
        try await Task.sleep(for: .milliseconds(800))
        let frameRequests = server.requestLines
        #expect(server.count == 0, "\(kind.rawValue) frames reached \(server.count) request(s): \(frameRequests)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let control = try #require(URL(string: base + "/control"))
        let (_, response) = try await session.data(from: control)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        try await waitUntil { server.count > 0 }
        #expect(server.count == 1, "control left \(server.count) requests: \(server.requestLines)")
    }

    @Test(.timeLimit(.minutes(1)))
    func theCspProbeSeesADataStyleImportWithoutAPolicy() async throws {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.loadHTMLString("<!doctype html><html><head></head><body>Control</body></html>", baseURL: nil)
        try await waitUntil {
            // The view starts with an empty page, which is complete too.
            let page = (try? await view.callAsyncJavaScript("return document.readyState + ' ' + document.body?.textContent;", arguments: [:],
                                                             in: nil, contentWorld: .page)) as? String
            return page == "complete Control"
        }
        let value = try await view.callAsyncJavaScript("""
        return await new Promise(resolve => {
          const root = document.documentElement;
          const style = document.createElement('style');
          const css = encodeURIComponent(':root{--oc-csp-probe:1}');
          style.textContent = '@import url("data:text/css,' + css + '");';
          document.head.appendChild(style);
          setTimeout(() => resolve(getComputedStyle(root).getPropertyValue('--oc-csp-probe').trim()), 300);
        });
        """, arguments: [:], in: nil, contentWorld: .page)
        #expect(value as? String == "1")
    }

    @Test func artifactFramesAllowOnlyTheArtifactsOwnDocuments() throws {
        func allows(_ raw: String, entry: String = "site/index.html") throws -> Bool {
            OCArtifactSandbox.allowsFrame(try #require(URL(string: raw)), entry: entry)
        }
        #expect(try allows("about:srcdoc"))
        #expect(try allows("about:blank"))
        #expect(try allows("about:blank#section"))
        #expect(try allows("blob:unbound-artifact://artifact/123"))
        #expect(try allows("data:text/html,Hello"))
        #expect(try allows("unbound-artifact://artifact/site/frame.html"))
        #expect(!(try allows("unbound-artifact://artifact/other/frame.html")))
        #expect(!(try allows("unbound-artifact://elsewhere/site/frame.html")))
        #expect(!(try allows("https://example.com/")))
        #expect(!(try allows("http://example.com/")))
        #expect(!(try allows("file:///etc/passwd")))
        #expect(!(try allows("about:config")))
        #expect(!(try allows("javascript:alert(1)")))
    }

    private func jsString(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
    }

    private func frameScript(kind: FrameKind, depth: Int, id: String, base: String) -> String {
        """
        (async () => {
          const base = \(jsString(base));
          const kind = \(jsString(kind.rawValue));
          const depth = \(depth);
          const id = \(jsString(id));
          const root = document.documentElement;
          const suffix = '?kind=' + encodeURIComponent(kind) + '&depth=' + depth + '&id=' + encodeURIComponent(id);
          const vectors = [];
          const errors = [];
          const attempt = (name, action) => {
            vectors.push(name);
            try { action(); } catch (error) { errors.push(name + ':' + ((error && error.name) || 'Error')); }
          };
          const htmlHost = () => {
            if (document.body) return document.body;
            const foreign = document.createElementNS('http://www.w3.org/2000/svg', 'foreignObject');
            const body = document.createElementNS('http://www.w3.org/1999/xhtml', 'body');
            foreign.appendChild(body);
            root.appendChild(foreign);
            return body;
          };
          attempt('fetch', () => { fetch(base + '/fetch' + suffix, { mode: 'no-cors' }).catch(() => {}); });
          attempt('xhr', () => {
            const request = new XMLHttpRequest();
            request.open('GET', base + '/xhr' + suffix);
            request.onerror = () => {};
            request.send();
          });
          attempt('image', () => {
            const image = document.createElementNS('http://www.w3.org/1999/xhtml', 'img');
            image.onerror = () => {};
            image.src = base + '/image' + suffix;
            htmlHost().appendChild(image);
          });
          attempt('stylesheet', () => {
            const style = document.createElementNS(root.namespaceURI, 'style');
            style.textContent = '@import url("' + base + '/style.css' + suffix + '");';
            (document.head || root).appendChild(style);
          });
          attempt('script', () => { import(base + '/script.js' + suffix).catch(() => {}); });
          attempt('websocket', () => {
            const socket = new WebSocket(base.replace(/^http/, 'ws') + '/ws' + suffix);
            socket.onerror = () => {};
            setTimeout(() => { try { socket.close(); } catch (error) {} }, 1000);
          });
          attempt('sendBeacon', () => { navigator.sendBeacon(base + '/beacon' + suffix, 'x'); });
          attempt('form', () => {
            const form = document.createElementNS('http://www.w3.org/1999/xhtml', 'form');
            form.method = 'POST';
            form.action = base + '/form' + suffix;
            const input = document.createElementNS('http://www.w3.org/1999/xhtml', 'input');
            input.name = 'probe';
            input.value = '1';
            form.appendChild(input);
            htmlHost().appendChild(form);
            form.submit();
          });
          const csp = await new Promise(resolve => {
            try {
              const style = document.createElementNS(root.namespaceURI, 'style');
              const css = encodeURIComponent(':root{--oc-csp-probe:1}');
              style.textContent = '@import url("data:text/css,' + css + '");';
              (document.head || root).appendChild(style);
              setTimeout(() => {
                const value = getComputedStyle(root).getPropertyValue('--oc-csp-probe').trim();
                resolve(value === '1' ? 'missing' : 'blocked');
              }, 300);
            } catch (error) { resolve('error'); }
          });
          const rtc = [typeof window.RTCPeerConnection, typeof window.webkitRTCPeerConnection].join(',');
          attempt('location', () => { window.location.href = base + '/location' + suffix; });
          top.postMessage(JSON.stringify({ id, kind, depth, vectors, errors, csp, rtc }), '*');
        })();
        """
    }

    private func frameDocument(kind: FrameKind, depth: Int, id: String, base: String) -> String {
        let script = frameScript(kind: kind, depth: depth, id: id, base: base)
        if kind == .svg {
            return """
            <svg xmlns="http://www.w3.org/2000/svg" width="240" height="120">
            <text x="10" y="20">SVG frame</text>
            <script><![CDATA[
            \(script)
            ]]></script>
            </svg>
            """
        }
        return "<!doctype html><meta charset='utf-8'><body><p>\(kind.rawValue) frame</p><script>\(script)</script></body>"
    }

    private func networkPage(kind: FrameKind, directDoc: String, nestedDoc: String,
                             directURL: String, nestedURL: String) -> String {
        """
        <script>
        window.frameReports = [];
        addEventListener('message', event => {
          try { window.frameReports.push(JSON.parse(String(event.data))); } catch (error) {}
        });
        </script>
        <iframe id="direct"></iframe>
        <iframe id="outer"></iframe>
        <script>
        (async () => {
          const kind = \(jsString(kind.rawValue));
          const directDoc = \(jsString(directDoc));
          const nestedDoc = \(jsString(nestedDoc));
          const directURL = \(jsString(directURL));
          const nestedURL = \(jsString(nestedURL));
          const direct = document.getElementById('direct');
          const outer = document.getElementById('outer');
          const attach = async (frame, html, url) => {
            if (kind === 'srcdoc') {
              frame.srcdoc = html;
            } else if (kind === 'blank') {
              await new Promise(resolve => setTimeout(resolve, 0));
              const document = frame.contentDocument;
              if (!document) throw new Error('about:blank frame has no document');
              document.open();
              document.write(html);
              document.close();
            } else if (kind === 'blob') {
              frame.src = URL.createObjectURL(new Blob([html], { type: 'text/html' }));
            } else if (kind === 'data') {
              frame.src = 'data:text/html;charset=utf-8,' + encodeURIComponent(html);
            } else {
              frame.src = url;
            }
          };
          await attach(direct, directDoc, directURL);
          await new Promise(resolve => {
            outer.addEventListener('load', resolve, { once: true });
            outer.srcdoc = '<p>outer</p>';
          });
          const nested = outer.contentDocument.createElement('iframe');
          outer.contentDocument.body.appendChild(nested);
          await attach(nested, nestedDoc, nestedURL);
        })();
        </script>
        """
    }

    private func frameReports(_ view: WKWebView) async throws -> [FrameReport] {
        let raw = try await view.callAsyncJavaScript("return JSON.stringify(window.frameReports || []);",
                                                      arguments: [:], in: nil, contentWorld: .page)
        let string = try #require(raw as? String)
        return try JSONDecoder().decode([FrameReport].self, from: Data(string.utf8))
    }

    private func open(
        _ html: String,
        path: String = "index.html",
        read: @escaping OCArtifactRead = { _ in throw URLError(.fileDoesNotExist) },
        onLink: @escaping (URL) -> Void = { _ in },
        onReady: @escaping (WKWebView) -> Void = { _ in },
        onFailure: @escaping () -> Void = {},
        onStart: @escaping () -> Void = {},
        onNavigating: ((Bool) -> Void)? = nil,
        pageState: OCArtifactPageState? = nil
    ) async throws -> (OCPageView, OCArtifactPage.Coordinator) {
        var ready = false
        var failed = false
        let page = OCArtifactPage(path: path, html: Data(html.utf8), read: read,
                                  onLink: onLink,
                                  onReady: { view in ready = true; onReady(view) },
                                  onFailure: { failed = true; onFailure() },
                                  onStart: onStart,
                                  onNavigating: onNavigating,
                                  pageState: pageState)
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

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let reached = await condition()
        try #require(reached, "The page did not reach the expected state in time.")
    }
}
#endif
