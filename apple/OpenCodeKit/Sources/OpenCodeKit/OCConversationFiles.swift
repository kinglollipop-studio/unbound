import UniformTypeIdentifiers

extension OCMessageAttachment {
    var isConversationPicture: Bool {
        canRead && (UTType(mimeType: mimeType) ?? .data).conforms(to: .image) && mimeType.lowercased() != "image/svg+xml"
    }
}

extension OCToolCard {
    /// Code Mode flattens the attachments without recording which call
    /// returned each one. Hide them only if every potential producer was
    /// an inspection; shell returns text, even when it creates a file on disk.
    var isPictureInspection: Bool {
        guard status == "completed", error == .null else { return false }
        if name != "execute" { return Self.inspectsPictures(name) }
        let calls = raw["state"]["metadata"]["toolCalls"].array
        guard !scriptStopped, !calls.isEmpty else { return false }
        var inspected = false
        for call in calls {
            guard call["status"] == "completed",
                  let name = call["tool"].string ?? call["name"].string else { return false }
            if Self.inspectsPictures(name) { inspected = true }
            else if name != "shell" { return false }
        }
        return inspected
    }

    private static func inspectsPictures(_ name: String) -> Bool {
        switch name {
        case "read", "artifact_look", "browse.screenshot", "browse_screenshot",
             "browse.screenshot_diff", "browse_screenshot_diff",
             "server-chrome.browser_take_screenshot", "server-chrome_browser_take_screenshot",
             "server_chrome.browser_take_screenshot", "server_chrome_browser_take_screenshot",
             "mac-studio.look", "mac-studio_look", "mac-studio.see", "mac-studio_see",
             "mac-studio.image", "mac-studio_image", "mac-studio.capture", "mac-studio_capture":
            return true
        default:
            if let capture = OCWatchCall(name), case .mac = capture.place {
                return ["look", "see", "image"].contains(capture.action)
            }
            return false
        }
    }

    /// The file paths of reads that completed in this code step.
    private var readPaths: [String] {
        guard name == "execute", status == "completed", error == .null else { return [] }
        return raw["state"]["metadata"]["toolCalls"].array.compactMap { call in
            guard (call["tool"].string ?? call["name"].string) == "read",
                  call["status"].string == "completed",
                  let path = call["input"]["path"].string, !path.isEmpty else { return nil }
            return path
        }
    }

    var inspectionPictures: [OCMessageAttachment] {
        if isPictureInspection { return files.filter { $0.isConversationPicture } }
        // A picture named by a completed read in the same code step is only
        // something the agent looked at, even beside other calls.
        let paths = readPaths
        guard !paths.isEmpty else { return [] }
        return files.filter { $0.isConversationPicture && $0.name.map(paths.contains) == true }
    }

    /// A script that stopped early still says "completed"; only this mark tells.
    /// When the owner presses Stop, the whole step says "error" instead.
    var scriptStopped: Bool {
        name == "execute" && (raw["state"]["metadata"]["error"].bool == true || status == "error")
    }
}
