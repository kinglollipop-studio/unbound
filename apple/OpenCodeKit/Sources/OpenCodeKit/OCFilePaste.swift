import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension View {
    /// Pasting a copied file, photo or recording into a text field attaches it.
    /// A long text goes to `long`. Other text and web links still paste as text.
    func ocPasteFiles(focused: Bool, long: @escaping @MainActor @Sendable (String) -> Void,
                      begin: @escaping @MainActor @Sendable () -> Bool,
                      _ attach: @escaping @MainActor @Sendable (Result<[OCComposeFile], Error>?) -> Void) -> some View {
        #if os(iOS)
        // The field's own paste handles items with nothing but a file's bytes.
        // The delegate handles items that also offer a link or text, which the
        // field would insert. UIKit gives each item to one of them.
        pasteDestination(for: OCPastedFile.self) { files in
            guard begin() else { return }
            attach(.success(files.map(\.file)))
        }
        .background(OCPasteDelegateView(long: long, begin: begin, attach: attach).accessibilityHidden(true))
        #else
        modifier(OCMacFilePaste(focused: focused, long: long, begin: begin, attach: attach))
        #endif
    }
}

extension OCAttachmentImport {
    static let linkOnly = OCError("The other app copied only a link to that file. Save it to Files, then attach it here.")

    /// Another app's file, kept under the name and type it was offered with.
    static func offered(_ url: URL, as type: UTType, name: String? = nil) throws -> OCComposeFile {
        let copy = try file(url)
        var offered = (name ?? copy.name) as NSString
        let isAudio = type.conforms(to: .mpeg4Audio)
        // The system names MPEG-4 audio ".mp4", which reads as video.
        if isAudio {
            if offered.pathExtension.lowercased() == "mp4" { offered = offered.deletingPathExtension as NSString }
            // A title such as "Meeting 1.2" has no extension of its own.
            let known = UTType(filenameExtension: offered.pathExtension)?.conforms(to: .audio) == true
            if !known { offered = "\(offered).m4a" as NSString }
        } else if let ext = type.preferredFilenameExtension,
                  UTType(filenameExtension: offered.pathExtension).map({ $0.isDynamic && $0 != type }) ?? true {
            offered = "\(offered).\(ext)" as NSString
        }
        let mime = UTType(filenameExtension: offered.pathExtension)?.preferredMIMEType ?? copy.mime
        return OCComposeFile(name: offered as String, mime: mime, data: copy.data)
    }
}

#if os(iOS)
extension UIView {
    /// The text view of the SwiftUI field that has this view as its background.
    func ocTextViewInFront() -> UITextView? {
        guard window != nil else { return nil }
        var ancestor = superview
        while let view = ancestor {
            if let field = Self.ocTextView(in: view, over: self) { return field }
            ancestor = view.superview
        }
        return nil
    }

    private static func ocTextView(in view: UIView, over finder: UIView) -> UITextView? {
        if let field = view as? UITextView {
            return field.convert(field.bounds, to: nil).intersects(finder.convert(finder.bounds, to: nil)) ? field : nil
        }
        for child in view.subviews {
            if let field = ocTextView(in: child, over: finder) { return field }
        }
        return nil
    }
}

private struct OCPastedFile: Transferable {
    let file: OCComposeFile

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .mpeg4Audio) { try Self(file: OCAttachmentImport.offered($0.file, as: .mpeg4Audio)) }
        FileRepresentation(importedContentType: .item) { try Self(file: OCAttachmentImport.file($0.file)) }
        FileRepresentation(importedContentType: .data) { try Self(file: OCAttachmentImport.file($0.file)) }
    }
}

/// SwiftUI's text field has no paste delegate of its own, so this sits behind
/// the field and gives one to the text view in front of it.
private struct OCPasteDelegateView: UIViewRepresentable {
    let long: @MainActor @Sendable (String) -> Void
    let begin: @MainActor @Sendable () -> Bool
    let attach: @MainActor @Sendable (Result<[OCComposeFile], Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(long: long, begin: begin, attach: attach) }

    func makeUIView(context: Context) -> Finder {
        let finder = Finder()
        finder.coordinator = context.coordinator
        finder.isUserInteractionEnabled = false
        return finder
    }

    func updateUIView(_ finder: Finder, context: Context) {
        context.coordinator.long = long
        context.coordinator.begin = begin
        context.coordinator.attach = attach
        finder.connect()
    }

    final class Finder: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        override func layoutSubviews() { super.layoutSubviews(); connect() }

        func connect() {
            guard let coordinator, let field = ocTextViewInFront() else { return }
            coordinator.connect(to: field)
        }
    }

    final class Coordinator: NSObject, UITextPasteDelegate {
        var long: @MainActor @Sendable (String) -> Void
        var begin: @MainActor @Sendable () -> Bool
        var attach: @MainActor @Sendable (Result<[OCComposeFile], Error>?) -> Void

        init(long: @escaping @MainActor @Sendable (String) -> Void,
             begin: @escaping @MainActor @Sendable () -> Bool,
             attach: @escaping @MainActor @Sendable (Result<[OCComposeFile], Error>?) -> Void) {
            self.long = long
            self.begin = begin
            self.attach = attach
        }

        func connect(to field: UITextView) {
            guard field.pasteDelegate !== self else { return }
            field.pasteDelegate = self
            field.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers:
                [UTType.item, .data, .image, .fileURL, .url, .text].map(\.identifier))
        }

        func textPasteConfigurationSupporting(_ field: any UITextPasteConfigurationSupporting,
                                              transform item: any UITextPasteItem) {
            let provider = item.itemProvider
            if let type = OCPasteContent.fileType(in: provider.registeredTypeIdentifiers) {
                let importing = begin()
                item.setNoResult()
                if importing { load(provider, as: type) }
            } else if provider.canLoadObject(ofClass: URL.self) {
                let importing = begin()
                let attach = attach
                nonisolated(unsafe) let item = item // Only the main actor uses it from here on.
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    let link = url.flatMap { $0.isFileURL ? $0 : nil }
                    let file = (importing ? link : nil).map { link in
                        Result { [try OCAttachmentImport.file(link)] }.mapError { _ in OCAttachmentImport.linkOnly as Error }
                    }
                    Task { @MainActor in
                        if link == nil { item.setDefaultResult() }
                        else { item.setNoResult() }
                        if importing { attach(file) }
                    }
                }
            } else if provider.canLoadObject(ofClass: String.self) {
                let long = long
                nonisolated(unsafe) let item = item // Only the main actor uses it from here on.
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    let paste = text.flatMap { OCPastedText.isLong($0) ? $0 : nil }
                    Task { @MainActor in
                        guard let paste else { return item.setDefaultResult() }
                        item.setNoResult()
                        long(paste)
                    }
                }
            } else {
                item.setDefaultResult()
            }
        }

        private func load(_ provider: NSItemProvider, as type: UTType) {
            let attach = attach
            let suggested = provider.suggestedName
            nonisolated(unsafe) let provider = provider
            let read: @Sendable (String?) -> Void = { name in
                _ = provider.loadFileRepresentation(for: type) { url, _, error in
                    // The copy exists only until this block returns.
                    let file = Result {
                        guard let url else { throw error ?? OCAttachmentImport.linkOnly }
                        return [try OCAttachmentImport.offered(url, as: type, name: name ?? suggested)]
                    }
                    Task { @MainActor in attach(file) }
                }
            }
            // A link beside the data has the file's real name.
            guard provider.canLoadObject(ofClass: URL.self) else { return read(nil) }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                read(url?.isFileURL == true ? url?.lastPathComponent : nil)
            }
        }
    }
}
#else
/// The Mac text field pastes a Finder file as its path before SwiftUI sees it,
/// so take Command-V first when the clipboard holds a file, a picture or a long text.
private struct OCMacFilePaste: ViewModifier {
    let focused: Bool
    let long: @MainActor @Sendable (String) -> Void
    let begin: @MainActor @Sendable () -> Bool
    let attach: @MainActor @Sendable (Result<[OCComposeFile], Error>?) -> Void
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onChange(of: focused, initial: true) { _, focused in
                stop()
                guard focused else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    let pasting = event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
                        && event.charactersIgnoringModifiers?.lowercased() == "v"
                    // A sheet or popover over the chat has fields of its own.
                    return pasting && event.window?.isMainWindow == true && paste(from: .general) ? nil : event
                }
            }
            .onDisappear(perform: stop)
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func paste(from clipboard: NSPasteboard) -> Bool {
        let urls = clipboard.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            guard begin() else { return true }
            let attach = attach
            Task {
                attach(await Task.detached(priority: .userInitiated) {
                    Result { try urls.map(OCAttachmentImport.file) }
                }.value)
            }
            return true
        }
        if let text = clipboard.string(forType: .string) {
            guard OCPastedText.isLong(text) else { return false }
            long(text)
            return true
        }
        guard let type = clipboard.availableType(from: [.png, .tiff]), let data = clipboard.data(forType: type) else { return false }
        guard begin() else { return true }
        attach(.success([OCComposeFile(name: "Picture", mime: type == .png ? "image/png" : "image/tiff", data: data)]))
        return true
    }
}
#endif

enum OCPasteContent {
    /// The type to attach when a copied item is a file or picture, or nil when
    /// it belongs in the message as text.
    static func fileType(in identifiers: [String]) -> UTType? {
        let types = identifiers.compactMap { UTType($0) }
        let content = types.filter { !$0.conforms(to: .url) }
        if types.contains(where: { $0.conforms(to: .fileURL) }) {
            // Beside a file's link, encoded text is the link again.
            let link: Set<UTType> = [.utf8PlainText, .utf16PlainText, .utf16ExternalPlainText]
            return content.first { $0.conforms(to: .data) && !link.contains($0) }
        }
        if let recording = content.first(where: { $0.conforms(to: .audio) }) { return recording }
        let isText = types.contains { type in [UTType.text, .rtfd, .flatRTFD].contains { type.conforms(to: $0) } }
        return isText ? nil : content.first { $0.conforms(to: .data) }
    }
}
