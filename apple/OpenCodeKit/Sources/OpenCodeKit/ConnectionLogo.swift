import SwiftUI

/// Only bundled marks are displayed. Openly licensed icons come from Simple Icons
/// and LobeHub Icons (see ConnectionMarks.txt and ConnectionIcons-Catalog.json);
/// a custom server or a service without one still gets its own monogram until
/// its endpoint is recognized.
struct ConnectionLogo: View {
    let service: String?
    var title: String = ""
    var size: CGFloat = 38
    var framed = true
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func asset(for service: String?) -> String? {
        guard let service else { return nil }
        let id = service.lowercased().replacingOccurrences(of: "_", with: "-")
        let mark: String
        switch id {
        case "cloudflare-docs", "cloudflare-radar": mark = "cloudflare"
        case "webflow-eu": mark = "webflow"
        case "posthog-eu": mark = "posthog"
        case "microsoft-learn": mark = "microsoft"
        case "openai-docs", "chatgpt": mark = "openai"
        case "claude-agent", "claude-code": mark = "claude"
        case "group:google": mark = "google"
        case "googledrive": mark = "google-drive"
        case "googlecalendar": mark = "google-calendar"
        case "googlecontacts": mark = "google-contacts"
        case "googletasks": mark = "google-tasks"
        case "x-api", "x-post", "twitter": mark = "x"
        case "aws-docs": mark = "aws"
        case "cloudinary-video", "cloudinary-analysis": mark = "cloudinary"
        case "contentful-eu": mark = "contentful"
        case "datadog-eu": mark = "datadog"
        case "amplitude-eu": mark = "amplitude"
        case "intercom-eu": mark = "intercom"
        case "langchain-docs": mark = "langchain"
        case "livekit-docs": mark = "livekit"
        case "mintlify-docs": mark = "mintlify"
        case "mixpanel-eu", "mixpanel-in": mark = "mixpanel"
        case "todoist-automations", "todoist-comms": mark = "todoist"
        default: mark = id
        }
        return bundled.contains(mark) ? "connection-" + mark : nil
    }

    nonisolated static func monogram(title: String, service: String?) -> String {
        for text in [title, service ?? ""] {
            if let initial = text.first(where: { $0.isLetter || $0.isNumber }) {
                return String(initial).uppercased()
            }
        }
        return "+"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
        let tile = framed || colorScheme == .dark
        Group {
            if let name = Self.asset(for: service) {
                let fraction: CGFloat = tile ? 0.64 : 0.88
                Image(name, bundle: .module)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * fraction, height: size * fraction)
                    .frame(width: size, height: size)
                    .background(tile ? Color.white : .clear, in: shape)
                    .overlay(shape.strokeBorder(.black.opacity(framed ? 0.09 : 0), lineWidth: 0.75))
            } else {
                let color = monogramColor
                Text(verbatim: Self.monogram(title: title, service: service))
                    .font(.system(size: size * 0.48, weight: .medium, design: .rounded))
                    .foregroundStyle(color)
                    .frame(width: size, height: size)
                    .background(color.opacity(colorScheme == .dark ? 0.18 : 0.12), in: shape)
            }
        }
        .accessibilityHidden(true)
    }

    private var monogramColor: Color {
        let palette: [Color] = [.blue, .teal, .indigo, .orange, .purple, .green]
        let index = (service ?? title).utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[index]
    }

    /// Exact service marks with openly licensed artwork from Simple Icons or
    /// LobeHub Icons bundled in ConnectionLogos.xcassets.
    private nonisolated static let bundled: Set<String> = [
        "airtable", "anthropic", "antigravity", "astro", "atlassian", "aws", "buildkite", "claude",
        "clickup", "cloudflare", "cloudinary", "coda", "contentful", "datadog", "drawio", "elevenlabs",
        "exa", "expo", "figma", "firecrawl", "framer", "github", "gitlab", "gmail",
        "google", "google-calendar", "google-colab", "google-drive", "google-tasks", "grok", "huggingface", "intercom",
        "langchain", "linear", "livekit", "lucid", "microsoft", "mintlify", "miro", "mixpanel",
        "neon", "notion", "openai", "opencode", "penpot", "posthog", "prisma", "railway",
        "sanity", "sentry", "square", "stripe", "supabase", "svelte", "tavily", "todoist",
        "vercel", "webflow", "x"
    ]
}
