import OpenCodeKit
import SwiftUI
import UIKit

/// Presents Unbound in the share sheet with the files another app offered.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let page = UnboundShareView(items.flatMap { $0.attachments ?? [] }) { [weak self] sending in
            // Swiping the sheet away would stop a send halfway.
            self?.isModalInPresentation = sending
        } close: { [weak self] sent in
            if sent { self?.extensionContext?.completeRequest(returningItems: nil) } else {
                self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
            }
        }
        let sheet = UIHostingController(rootView: page)
        addChild(sheet)
        sheet.view.frame = view.bounds
        sheet.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(sheet.view)
        sheet.didMove(toParent: self)
    }
}
