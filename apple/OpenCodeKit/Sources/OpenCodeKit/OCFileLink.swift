import SwiftUI

/// A link in a reply to a file of the project, such as `[plan](docs/plan.md)`.
enum OCFileLink {
    static let scheme = "unbound-file"

    /// Nil when the link can’t open a project file or the native artifact reader.
    static func url(for link: URL) -> URL? {
        if let artifact = OCArtifactViewLink.transcriptURL(for: link) { return artifact }
        // `Notes.md:12` reads like a scheme with a dot in it.
        guard link.scheme == nil || link.isFileURL || link.scheme?.contains(".") == true else { return nil }
        // A fragment-only URL is not a file, but a percent-encoded leading # is part of its name.
        guard !link.absoluteString.hasPrefix("#") else { return nil }
        let raw = link.isFileURL ? link.path(percentEncoded: false)
            : link.absoluteString.removingPercentEncoding ?? link.absoluteString
        guard !raw.isEmpty, !raw.hasPrefix("//"), !raw.hasSuffix("/") else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: raw)]
        return components.url
    }

    static func path(of url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value
    }

    /// The path within the project, without the line it points at. Nil for a file somewhere else.
    static func inProject(_ raw: String, directory: String) -> String? {
        var path = raw.replacingOccurrences(of: #"(#L?\d+(-L?\d+)?|(:\d+){1,2})$"#, with: "", options: .regularExpression)
        let root = directory.hasSuffix("/") ? directory : directory + "/"
        if root != "/", path.hasPrefix(root) { path.removeFirst(root.count) }
        while path.hasPrefix("./") { path.removeFirst(2) }
        return OCPath.relative(path)
    }
}

/// The file, on a page over the chat that linked to it.
struct OCLinkedFile: View {
    let api: OCAPI
    let directory: String
    let path: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            OCFilePreview(api: api, directory: directory, filePath: path)
                .ocOnEscape { dismiss() }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}
