import Foundation
import Synchronization
@testable import OpenCodeKit

final class AnswerBarWire: URLProtocol {
    struct Request: Sendable {
        let route: String
        let body: OCValue?
    }
    struct Fixture: Sendable {
        let expected: Int?
        let rootRule: String?
        let rootInline: String?
        init(expected: Int?, rootRule: String? = nil, rootInline: String? = nil) {
            (self.expected, self.rootRule, self.rootInline) = (expected, rootRule, rootInline)
        }
    }
    static let fixtures = Mutex([String: Fixture]())
    static let requests = Mutex([Request]())
    static let failPrompt = Mutex(Set<String>())
    static let info: OCValue = ["id": "art_bar", "entry": "index.html", "title": "Launch plan", "provider": "local",
                                "visibility": "local", "sessionID": "ses_author"]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let route = "\(method) \(url.path)"
        let body = method == "POST" ? readBody() : nil
        Self.requests.withLock { $0.append(Request(route: route, body: body)) }
        let host = url.host ?? ""
        let fixture = Self.fixtures.withLock { $0[host] }
        let html = Self.html(expected: fixture?.expected, rootRule: fixture?.rootRule, rootInline: fixture?.rootInline)
        let reply: OCValue
        var headers = ["Content-Type": "application/json"]
        switch route {
        case "GET /api/experimental/artifacts/art_bar":
            reply = ["data": ["info": Self.info, "files": .object(["index.html": .string(html)]), "omitted": .object([:])]]
        case "GET /api/experimental/artifacts/art_bar/view/":
            let data = Data(html.utf8)
            headers = ["Content-Type": "text/html; charset=utf-8", "Content-Length": String(data.count)]
            respond(url: url, status: 200, headers: headers, data: data)
            return
        case "GET /api/session/ses_reader/form":
            reply = ["data": []]
        case "POST /api/session/ses_reader/prompt":
            if Self.failPrompt.withLock({ $0.remove(host) != nil }) {
                respond(url: url, status: 500, headers: headers,
                        data: Data(#"{"name":"UnknownError","data":{"message":"fixture failure"}}"#.utf8))
                return
            }
            reply = ["data": ["id": body?["id"] ?? .null, "sessionID": "ses_reader", "type": "user",
                              "payload": ["text": body?["text"] ?? .null]]]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        guard let data = try? JSONEncoder().encode(reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        respond(url: url, status: 200, headers: headers, data: data)
    }

    private func respond(url: URL, status: Int, headers: [String: String], data: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }

    static func html(expected: Int?, rootRule: String? = nil, rootInline: String? = nil) -> String {
        let expectedLine = expected.map { "const expected = \($0);" } ?? "const expected = null;"
        let rootStyle = rootInline.map { " style=\"\($0)\"" } ?? ""
        let rule = rootRule.map { $0 + "\n" } ?? ""
        return """
        <!doctype html>
        <html lang="en"\(rootStyle)>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            \(rule)
            :root { color-scheme: light dark; --bg: #fbf8f2; --ink: #201f1c; --muted: #6b665e; --card: #ffffff; --line: #e4ddd0; --accent: #2f5c50; --soft: #eef4f1; }
            @media (prefers-color-scheme: dark) { :root { --bg: #17191a; --ink: #f3f1ec; --muted: #b0aea8; --card: #202426; --line: #333a3c; --accent: #8cc8b5; --soft: #1d2b28; } }
            * { box-sizing: border-box; }
            html, body { margin: 0; min-height: 100%; }
            body { min-height: 100dvh; display: flex; flex-direction: column; background: var(--bg); color: var(--ink);
              font: 17px/1.45 -apple-system, system-ui, sans-serif; }
            main { flex: 1; width: 100%; max-width: 560px; margin: 0 auto; padding: 28px 22px 18px; }
            .eyebrow { color: var(--muted); font-size: 14px; letter-spacing: .04em; text-transform: uppercase; margin: 0 0 18px; }
            h1 { font-size: 28px; line-height: 1.2; letter-spacing: -.01em; margin: 0 0 22px; }
            .options { display: grid; gap: 12px; }
            button.option { width: 100%; text-align: left; font: inherit; font-weight: 600; color: var(--ink); background: var(--card);
              border: 1.5px solid var(--line); border-radius: 16px; padding: 16px 18px; min-height: 56px; cursor: pointer; }
            button.option[aria-pressed="true"] { border-color: var(--accent); background: var(--soft); }
            .note { color: var(--muted); font-size: 14px; margin: 16px 0 0; }
            footer { flex: 0 0 auto; width: 100%; max-width: 560px; margin: 0 auto; padding: 10px 22px calc(20px + var(--unbound-safe-bottom, 0px)); display: flex; gap: 10px; align-items: center; }
            .steps { color: var(--muted); font-size: 14px; margin-right: auto; }
            #next { font: inherit; font-weight: 600; font-size: 16px; min-height: 46px; padding: 0 22px; border-radius: 23px; border: 1px solid var(--accent);
              background: var(--accent); color: var(--bg); cursor: pointer; }
            #next:disabled { opacity: .38; cursor: default; }
            @media (max-height: 500px) {
              main { padding: 14px 22px 10px; }
              .eyebrow { margin-bottom: 8px; }
              h1 { font-size: 22px; margin-bottom: 14px; }
              .options { gap: 8px; }
              button.option { min-height: 46px; padding: 10px 16px; }
              .note { margin-top: 10px; }
              footer { padding-top: 6px; padding-bottom: calc(12px + var(--unbound-safe-bottom, 0px)); }
            }
          </style>
        </head>
        <body>
          <main>
            <p class="eyebrow" id="step">Question 1 of 6</p>
            <h1 id="question">Loading…</h1>
            <div class="options" id="options"></div>
            <p class="note">One decision per screen. Pick one, then continue.</p>
          </main>
          <footer>
            <span class="steps">Launch plan</span>
            <button id="next" type="button" disabled>Next</button>
          </footer>
          <script>
            const bridge = window.webkit?.messageHandlers?.unboundAnswers;
            \(expectedLine)
            const questions = [
              { id: "layout", question: "Which layout should the launch page use?", options: ["Cards", "Story"] },
              { id: "pace", question: "How fast should we open?", options: ["Two weeks", "One month"] },
              { id: "tone", question: "Which tone should the writing take?", options: ["Warm", "Direct"] },
              { id: "audience", question: "Who is this first for?", options: ["New teams", "Existing customers"] },
              { id: "proof", question: "What should lead the page?", options: ["Customer story", "Product tour"] },
              { id: "reminder", question: "When should we check in?", options: ["Every Friday", "At the end"] },
            ];
            let picks = {}, index = 0;
            const current = () => questions[index];
            const rows = () => questions.filter(q => picks[q.id]).map(q => ({ id: q.id, question: q.question, answer: picks[q.id] }));
            async function saveAnswers() {
              if (!bridge) return;
              const list = rows();
              try {
                return await bridge.postMessage(JSON.stringify(expected === null ? { action: "save", answers: list } : { action: "save", answers: list, expected }));
              } catch (error) {
                if (expected === null) throw error;
                return await bridge.postMessage(JSON.stringify({ action: "save", answers: list }));
              }
            }
            async function saveState() {
              if (!bridge) return;
              try { await bridge.postMessage({ stateAction: "save", json: JSON.stringify({ picks, index }) }); } catch {}
            }
            function render() {
              const q = current();
              document.getElementById("step").textContent = "Question " + (index + 1) + " of 6";
              document.getElementById("question").textContent = q.question;
              const host = document.getElementById("options");
              host.replaceChildren(...q.options.map(option => {
                const button = document.createElement("button");
                button.type = "button";
                button.className = "option";
                button.setAttribute("data-value", option);
                button.setAttribute("aria-pressed", String(picks[q.id] === option));
                button.textContent = option;
                button.addEventListener("click", async () => {
                  picks[q.id] = option;
                  render();
                  await saveAnswers();
                  await saveState();
                });
                return button;
              }));
              document.getElementById("next").disabled = !picks[q.id];
            }
            document.getElementById("next").addEventListener("click", async () => {
              if (!picks[current().id] || index >= questions.length - 1) return;
              index += 1;
              render();
              await saveState();
              scrollTo(0, 0);
            });
            (async () => {
              try {
                const saved = bridge ? JSON.parse(await bridge.postMessage(JSON.stringify({ action: "load" }))) : [];
                for (const row of saved) if (questions.some(q => q.id === row.id)) picks[row.id] = row.answer;
              } catch {}
              const first = questions.findIndex(q => !picks[q.id]);
              index = first < 0 ? questions.length - 1 : first;
              render();
              document.body.dataset.ready = "1";
            })();
          </script>
        </body>
        </html>
        """
    }
}
