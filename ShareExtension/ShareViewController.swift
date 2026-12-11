import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await handOff() }
    }

    private func handOff() async {
        guard let context = extensionContext else { return }
        guard let directory = Self.handoffDirectory(),
              let appURL = Self.appURL(),
              let batch = try? IncomingShareHandoff.beginBatch(in: directory) else {
            return context.cancelRequest(withError: CocoaError(.fileWriteUnknown))
        }
        let providers = (context.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var skipped = 0
        for (index, provider) in providers.enumerated() {
            guard let type = Self.sharedType(of: provider),
                  (try? await Self.copy(provider, type: type, into: batch, index: index)) != nil else {
                skipped += 1
                continue
            }
        }
        do {
            try batch.commit()
        } catch {
            batch.discard()
            return context.cancelRequest(withError: error)
        }
        if skipped > 0 { await tellSkipped(skipped) }
        if await openHostApp(appURL) {
            context.completeRequest(returningItems: nil)
        } else {
            askToOpenApp { context.completeRequest(returningItems: nil) }
        }
    }

    private func openHostApp(_ url: URL) async -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                return await withCheckedContinuation { continuation in
                    application.open(url, options: [:]) { continuation.resume(returning: $0) }
                }
            }
            responder = current.next
        }
        return false
    }

    private func tellSkipped(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alert = UIAlertController(
                title: String(localized: "Not Everything Was Shared"),
                message: String(localized: "\(count) items couldn't be shared. The rest are ready in White Noise."),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in continuation.resume() })
            present(alert, animated: true)
        }
    }

    private func askToOpenApp(then finish: @escaping () -> Void) {
        let alert = UIAlertController(
            title: String(localized: "Open White Noise"),
            message: String(localized: "Your photos are ready in White Noise. Open White Noise to choose a chat."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in finish() })
        present(alert, animated: true)
    }

    private static func handoffDirectory() -> URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String, !group.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return IncomingShareHandoff.directory(inContainer: container)
    }

    private static func appURL() -> URL? {
        let scheme = (Bundle.main.object(forInfoDictionaryKey: "WNURLScheme") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "marmot"
        return IncomingShareHandoff.url(scheme: scheme)
    }

    private static func sharedType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredContentTypes
        return types.first { $0.conforms(to: .image) } ?? types.first { $0.conforms(to: .movie) }
    }

    private static func fileName(for provider: NSItemProvider, type: UTType) -> String {
        let fallback = type.conforms(to: .movie) ? "Video" : "Photo"
        let name = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        guard (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension else { return name }
        return name + "." + ext
    }

    private static func copy(
        _ provider: NSItemProvider,
        type: UTType,
        into batch: IncomingShareHandoff.Batch,
        index: Int
    ) async throws {
        let name = fileName(for: provider, type: type)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    try batch.add(copyOf: url, index: index, name: name)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
