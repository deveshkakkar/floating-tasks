import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private var presented = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !presented else { return }
        presented = true
        Task { await captureSharedContent() }
    }

    private func captureSharedContent() async {
        guard let inbox = SharedDropInbox.shared, let owner = inbox.activeOwner else {
            showFailure("Open Floating Brain and sign in before sharing.")
            return
        }
        guard let text = await sharedText()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            extensionContext?.cancelRequest(withError: ShareCaptureError.noText)
            return
        }
        let capture = CapturedTask(text: text)
        let alert = UIAlertController(title: "Save to Floating Brain", message: text, preferredStyle: .alert)
        func add(_ title: String, destination: SharedDropInbox.Destination) {
            let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
                do {
                    try inbox.enqueue(capture, destination: destination, owner: owner)
                    self?.extensionContext?.completeRequest(returningItems: nil)
                } catch {
                    self?.extensionContext?.cancelRequest(withError: ShareCaptureError.saveFailed)
                }
            }
            alert.addAction(action)
            if destination == .brain { alert.preferredAction = action }
        }
        add("Private thought on this device", destination: .brain)
        if text.unicodeScalars.count <= 500 { add("Create cloud task", destination: .task) }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        })
        present(alert, animated: true)
    }

    private func showFailure(_ message: String) {
        let alert = UIAlertController(title: "Sharing unavailable", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.extensionContext?.cancelRequest(withError: ShareCaptureError.saveFailed)
        })
        present(alert, animated: true)
    }

    private func sharedText() async -> String? {
        let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] ?? []

        // Share sheets often expose a web page title as attributedContentText
        // alongside the actual URL attachment. Prefer the URL so a website
        // share retains its destination in either Brain or All Tasks.
        for item in extensionItems {
            for attachment in item.attachments ?? [] {
                guard attachment.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                      let value = try? await loadItem(from: attachment, type: .url) else {
                    continue
                }

                if let url = value as? URL {
                    return url.absoluteString
                }
                if let urlString = value as? String, !urlString.isEmpty {
                    return urlString
                }
            }
        }

        for item in extensionItems {
            for attachment in item.attachments ?? [] {
                if attachment.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let value = try? await loadItem(from: attachment, type: .plainText),
                   let text = value as? String {
                    return text
                }
            }

            if let text = item.attributedContentText?.string, !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private func loadItem(from provider: NSItemProvider, type: UTType) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let item {
                    continuation.resume(returning: item)
                } else {
                    continuation.resume(throwing: ShareCaptureError.noText)
                }
            }
        }
    }
}

private enum ShareCaptureError: LocalizedError {
    case noText, saveFailed

    var errorDescription: String? {
        switch self {
        case .noText: return "No shareable text was found."
        case .saveFailed: return "Couldn’t save this share. Open Floating Brain and try again."
        }
    }
}
