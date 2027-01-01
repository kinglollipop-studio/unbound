import Foundation

enum OCPairScanValidation {
    static func pairingURL(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased() else { return nil }
        components.scheme = scheme
        guard let normalized = components.url?.absoluteString,
              (try? OCPairing(link: normalized)) != nil else { return nil }
        return normalized
    }
}

#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit
import Vision
import VisionKit

struct OCPairScanner: View {
    let onRead: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var state: ScannerState = .checking
    @State private var didRead = false
    @State private var showInvalidNotice = false
    @State private var noticeTask: Task<Void, Never>?

    init(onRead: @escaping @MainActor (String) -> Void) {
        self.onRead = onRead
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                content
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .accessibilityAction(.escape) { dismiss() }
        .sensoryFeedback(.success, trigger: didRead)
        .task { await evaluateAccess(requestIfNeeded: true) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await evaluateAccess(requestIfNeeded: false) }
            }
        }
        .onDisappear {
            noticeTask?.cancel()
            noticeTask = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .checking:
            ProgressView("Preparing camera")
                .controlSize(.regular)
                .padding()
        case .ready:
            ZStack {
                ScannerRepresentable(
                    isActive: scenePhase == .active && !didRead,
                    onValidRead: handleValidRead,
                    onInvalidRead: handleInvalidRead,
                    onUnavailable: handleUnavailable,
                    onError: { state = .unavailable($0) }
                )
                .ignoresSafeArea()
                .accessibilityLabel("Live camera pairing scanner")
                scannerOverlay
            }
        case .denied:
            ContentUnavailableView {
                Label("Camera access needed", systemImage: "camera.fill")
            } description: {
                Text("Allow camera access in Settings to scan an OpenCode pairing code.")
            } actions: {
                Button("Open settings", action: openSettings)
                    .ocProminent()
            }
        case .restricted:
            ContentUnavailableView(
                "Camera restricted",
                systemImage: "lock.fill",
                description: Text("Camera access is restricted on this device.")
            )
        case .unsupported:
            ContentUnavailableView(
                "Camera scanner unavailable",
                systemImage: "qrcode.viewfinder",
                description: Text("This device doesn’t support live camera code scanning.")
            )
        case .unavailable(let message):
            ContentUnavailableView {
                Label("Camera unavailable", systemImage: "exclamationmark.triangle.fill")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") {
                    Task { await evaluateAccess(requestIfNeeded: true) }
                }
                .ocProminent()
            }
        }
    }

    private var scannerOverlay: some View {
        VStack(spacing: 20) {
            Spacer()
            if !dynamicTypeSize.isAccessibilitySize {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.white.opacity(didRead ? 0.95 : 0.8), lineWidth: 2.5)
                    .frame(maxWidth: 250, maxHeight: 250)
                    .aspectRatio(1, contentMode: .fit)
                    .padding(.horizontal, 36)
                    .accessibilityHidden(true)
            }
            Spacer()
            HStack(spacing: 8) {
                Image(systemName: statusIcon)
                    .accessibilityHidden(true)
                Text(statusMessage)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .accessibilityElement(children: .combine)
        }
        .allowsHitTesting(false)
    }

    private var statusIcon: String {
        if didRead { return "checkmark.circle.fill" }
        return showInvalidNotice ? "exclamationmark.circle.fill" : "qrcode.viewfinder"
    }

    private var statusMessage: String {
        if didRead { return "Pairing code found" }
        if showInvalidNotice { return "That code isn’t for OpenCode pairing." }
        return "Point the camera at an OpenCode pairing code."
    }

    private func evaluateAccess(requestIfNeeded: Bool) async {
        guard DataScannerViewController.isSupported else {
            state = .unsupported
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            state = DataScannerViewController.isAvailable ? .ready : .unavailable("Camera scanning is currently unavailable.")
        case .notDetermined:
            guard requestIfNeeded else { return }
            state = .checking
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            if granted {
                state = DataScannerViewController.isAvailable ? .ready : .unavailable("Camera scanning is currently unavailable.")
            } else {
                state = .denied
            }
        case .denied:
            state = .denied
        case .restricted:
            state = .restricted
        @unknown default:
            state = .unavailable("Camera access is currently unavailable.")
        }
    }

    private func handleValidRead(_ urlString: String) {
        guard !didRead else { return }
        didRead = true
        noticeTask?.cancel()
        noticeTask = nil
        showInvalidNotice = false
        AccessibilityNotification.Announcement("Pairing code found").post()
        onRead(urlString)
    }

    private func handleInvalidRead() {
        guard !didRead else { return }
        if !showInvalidNotice {
            showInvalidNotice = true
            AccessibilityNotification.Announcement("That code isn’t for OpenCode pairing.").post()
        }
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            showInvalidNotice = false
        }
    }

    private func handleUnavailable(_ error: DataScannerViewController.ScanningUnavailable) {
        switch error {
        case .unsupported:
            state = .unsupported
        case .cameraRestricted:
            state = AVCaptureDevice.authorizationStatus(for: .video) == .denied ? .denied : .restricted
        @unknown default:
            state = .unavailable("Camera scanning stopped unexpectedly.")
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    nonisolated static func validatedPairingURL(from raw: String) -> String? {
        OCPairScanValidation.pairingURL(from: raw)
    }

    private enum ScannerState: Equatable {
        case checking, ready, denied, restricted, unsupported, unavailable(String)
    }
}

private struct ScannerRepresentable: UIViewControllerRepresentable {
    let isActive: Bool
    let onValidRead: @MainActor (String) -> Void
    let onInvalidRead: @MainActor () -> Void
    let onUnavailable: @MainActor (DataScannerViewController.ScanningUnavailable) -> Void
    let onError: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onValidRead: onValidRead, onInvalidRead: onInvalidRead, onUnavailable: onUnavailable)
    }

    func makeUIViewController(context: Context) -> ScannerHostController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return ScannerHostController(scanner: scanner, onStartError: onError)
    }

    func updateUIViewController(_ uiViewController: ScannerHostController, context: Context) {
        context.coordinator.onValidRead = onValidRead
        context.coordinator.onInvalidRead = onInvalidRead
        context.coordinator.onUnavailable = onUnavailable
        uiViewController.onStartError = onError
        uiViewController.setScanning(isActive)
    }

    static func dismantleUIViewController(_ uiViewController: ScannerHostController, coordinator: Coordinator) {
        uiViewController.stopAndDetach()
    }

    @MainActor
    final class Coordinator: DataScannerViewControllerDelegate {
        var onValidRead: @MainActor (String) -> Void
        var onInvalidRead: @MainActor () -> Void
        var onUnavailable: @MainActor (DataScannerViewController.ScanningUnavailable) -> Void
        private var hasDelivered = false
        private var ignoredIDs: Set<UUID> = []

        init(onValidRead: @escaping @MainActor (String) -> Void,
             onInvalidRead: @escaping @MainActor () -> Void,
             onUnavailable: @escaping @MainActor (DataScannerViewController.ScanningUnavailable) -> Void) {
            self.onValidRead = onValidRead
            self.onInvalidRead = onInvalidRead
            self.onUnavailable = onUnavailable
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            process(addedItems, in: dataScanner)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            process(updatedItems, in: dataScanner)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didRemove removedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in removedItems { ignoredIDs.remove(item.id) }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            dataScanner.stopScanning()
            onUnavailable(error)
        }

        private func process(_ items: [RecognizedItem], in scanner: DataScannerViewController) {
            for item in items {
                guard !hasDelivered else { return }
                guard case .barcode(let barcode) = item,
                      barcode.observation.symbology == .qr,
                      let payload = barcode.payloadStringValue else { continue }
                if let validURL = OCPairScanner.validatedPairingURL(from: payload) {
                    hasDelivered = true
                    scanner.stopScanning()
                    onValidRead(validURL)
                    return
                } else if ignoredIDs.insert(item.id).inserted {
                    onInvalidRead()
                }
            }
        }
    }
}

@MainActor
private final class ScannerHostController: UIViewController {
    private let scanner: DataScannerViewController
    var onStartError: @MainActor (String) -> Void
    private var isViewVisible = false
    private var shouldScan = false

    init(scanner: DataScannerViewController, onStartError: @escaping @MainActor (String) -> Void) {
        self.scanner = scanner
        self.onStartError = onStartError
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(scanner)
        scanner.view.frame = view.bounds
        scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        syncScanning()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        stopScanning()
    }

    func setScanning(_ active: Bool) {
        shouldScan = active
        syncScanning()
    }

    func stopAndDetach() {
        shouldScan = false
        isViewVisible = false
        stopScanning()
        scanner.delegate = nil
    }

    private func stopScanning() {
        if scanner.isScanning { scanner.stopScanning() }
    }

    private func syncScanning() {
        guard isViewVisible, shouldScan else {
            stopScanning()
            return
        }
        guard !scanner.isScanning else { return }
        do {
            try scanner.startScanning()
        } catch {
            Task { @MainActor in self.onStartError("Couldn’t start the camera right now.") }
        }
    }
}
#endif
