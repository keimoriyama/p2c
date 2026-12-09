import SwiftUI
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        let screen = ShareReceipt(providers: providers) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        let host = UIHostingController(rootView: screen)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private struct ShareReceipt: View {
    let providers: [NSItemProvider]
    let done: () -> Void

    @State private var result: Result<ReceivedCSV, Error>?

    var body: some View {
        NavigationStack {
            Group {
                switch result {
                case .success(let file):
                    ContentUnavailableView("CSVを受け取りました", systemImage: "checkmark.circle",
                                           description: Text("\(file.name)\n「P2C」を開くと取り込まれます。"))
                case .failure(let error):
                    ContentUnavailableView("CSVを受け取れませんでした", systemImage: "exclamationmark.circle",
                                           description: Text(error.localizedDescription))
                case nil:
                    ProgressView("CSVを確認中")
                }
            }
            .navigationTitle("P2C")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了", action: done).disabled(result == nil)
                }
            }
        }
        .task {
            guard result == nil else { return }
            do {
                var file = try await SharedAttachment.read(providers)
                if case .moneyForward = try SharedCSV(data: file.data) {
                    file.isMoneyForwardHistory = true
                }
                let received = file
                try await Task.detached(priority: .userInitiated) { try Inbox.receiveShared(received) }.value
                result = .success(file)
            } catch {
                result = .failure(error)
            }
        }
    }
}

private enum SharedAttachment {
    static func read(_ providers: [NSItemProvider]) async throws -> ReceivedCSV {
        let csvType = UTType.commaSeparatedText.identifier
        var lastError: Error?
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(csvType) {
                do {
                    return try await fileRepresentation(provider, type: csvType)
                } catch {
                    lastError = error
                }
                do {
                    return try await dataRepresentation(provider, type: csvType)
                } catch {
                    lastError = error
                }
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                do {
                    return try await fileURL(provider)
                } catch {
                    lastError = error
                }
            }
            if let name = provider.suggestedName, name.lowercased().hasSuffix(".csv") {
                for type in provider.registeredTypeIdentifiers where UTType(type)?.conforms(to: .data) == true {
                    if let file = try? await fileRepresentation(provider, type: type) { return file }
                }
            }
        }
        throw lastError ?? ImportError.message("PayPayかマネーフォワード MEのCSVファイルを共有してください。")
    }

    private static func dataRepresentation(_ provider: NSItemProvider, type: String) async throws -> ReceivedCSV {
        let name = provider.suggestedName ?? "明細.csv"
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                continuation.resume(with: Result {
                    guard let data else { throw error ?? ImportError.message("共有ファイルを読み込めません。") }
                    guard data.count <= Inbox.maxBytes else { throw ImportError.message("5 MB以下のCSVを選んでください。") }
                    let csvName = name.lowercased().hasSuffix(".csv") ? name : name + ".csv"
                    return ReceivedCSV(name: csvName, data: data)
                })
            }
        }
    }

    private static func fileRepresentation(_ provider: NSItemProvider, type: String) async throws -> ReceivedCSV {
        let suggestedName = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                continuation.resume(with: Result {
                    guard let url else { throw error ?? ImportError.message("共有ファイルを開けません。") }
                    let name = suggestedName ?? url.lastPathComponent
                    return try received(url, name: name, requiresCSVExtension: false)
                })
            }
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async throws -> ReceivedCSV {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                continuation.resume(with: Result {
                    let url: URL?
                    if let file = item as? URL { url = file }
                    else if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                    else { url = nil }
                    guard let url, url.isFileURL else { throw error ?? ImportError.message("共有ファイルを開けません。") }
                    return try received(url, name: url.lastPathComponent, requiresCSVExtension: true)
                })
            }
        }
    }

    private static func received(_ url: URL, name: String, requiresCSVExtension: Bool) throws -> ReceivedCSV {
        let csvName = name.lowercased().hasSuffix(".csv") ? name : name + ".csv"
        guard !requiresCSVExtension || csvName == name else { throw ImportError.message("CSVを共有してください。") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try ReceivedCSV(name: csvName, data: Inbox.readFile(url))
    }
}
