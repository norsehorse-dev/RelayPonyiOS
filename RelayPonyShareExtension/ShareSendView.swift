//
//  ShareSendView.swift
//  RelayPonyShareExtension
//
//  4.0 (plan section 17): the extension no longer sends. It copies what was shared into a
//  handoff batch in the App Group (RelayPonyKit's ShareHandoff), opens RelayPony, and closes.
//  The app takes the batch and lands on its Send-to sheet, so a share gets the same devices,
//  routes (nearby and over the internet), pair-and-send, signed HELLO and transfer screen as
//  anything picked inside the app.
//
//  Links and text become text drops (ClipDrop), exactly as the app's Text button makes them.
//  Files are moved out of the provider's temporary copy when the system allows it, so a large
//  video is not copied twice.
//

import SwiftUI
import Combine
import UniformTypeIdentifiers
import RelayPonyKit

// MARK: - Model

@MainActor
final class ShareModel: ObservableObject {

    enum Phase: Equatable {
        case preparing(done: Int, total: Int)
        case blocked(String)
        case opening
        case openFailed
    }

    @Published var phase: Phase = .preparing(done: 0, total: 0)

    private var batch: ShareHandoff.Batch?
    private var work: Task<Void, Never>?

    func start(
        with context: NSExtensionContext?,
        openApp: @escaping (URL, @escaping (Bool) -> Void) -> Void,
        onFinished: @escaping () -> Void
    ) {
        guard work == nil else { return }
        guard let root = ShareHandoff.root() else {
            phase = .blocked(String(localized: "Open RelayPony once, then try sharing again."))
            return
        }
        let providers = (context?.inputItems as? [NSExtensionItem])?
            .compactMap(\.attachments).flatMap { $0 } ?? []
        guard !providers.isEmpty else {
            phase = .blocked(String(localized: "Nothing here can be sent."))
            return
        }
        let batch: ShareHandoff.Batch
        do {
            batch = try ShareHandoff.begin(in: root)
        } catch {
            phase = .blocked(String(localized: "Couldn't prepare the share. Check that this iPhone has free space."))
            return
        }
        self.batch = batch
        phase = .preparing(done: 0, total: providers.count)

        work = Task {
            var count = 0
            for (index, provider) in providers.enumerated() {
                if Task.isCancelled { return }
                if let slot = try? batch.slot(), await Self.resolve(provider, into: slot) {
                    count += 1
                }
                phase = .preparing(done: index + 1, total: providers.count)
            }
            if Task.isCancelled { return }
            guard count > 0, (try? batch.seal()) != nil else {
                batch.discard()
                self.batch = nil
                phase = .blocked(String(localized: "Nothing here can be sent."))
                return
            }
            self.batch = nil
            phase = .opening
            openApp(ShareHandoff.openURL) { [weak self] opened in
                if opened {
                    onFinished()
                } else {
                    self?.phase = .openFailed
                }
            }
        }
    }

    /// Cancel before the batch is sealed throws it away. After sealing it belongs to the app.
    func cancel() {
        work?.cancel()
        work = nil
        batch?.discard()
        batch = nil
    }

    // MARK: resolving one item

    /// Write one shared item into `slot`. Links and text become text drops; anything else is
    /// taken as a file (or a folder, which the app zips like one picked in the app).
    nonisolated private static func resolve(_ provider: NSItemProvider, into slot: URL) async -> Bool {
        let isFile = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        if !isFile, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadItem(provider, UTType.url) as? URL {
                return writeText(url.absoluteString, into: slot)
            }
        }
        if !isFile, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let item = await loadItem(provider, UTType.plainText)
            if let text = text(from: item) {
                return writeText(text, into: slot)
            }
        }
        if isFile, let url = await loadItem(provider, UTType.fileURL) as? URL, url.isFileURL {
            if copyIn(url, into: slot, move: false) { return true }
        }
        var types = [UTType.item.identifier]
        if let first = provider.registeredTypeIdentifiers.first, first != types[0] { types.append(first) }
        for type in types where provider.hasItemConformingToTypeIdentifier(type) {
            if await loadFile(provider, type: type, into: slot) { return true }
        }
        return false
    }

    nonisolated private static func loadItem(_ provider: NSItemProvider, _ type: UTType) async -> NSSecureCoding? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    /// The provider's temporary file is deleted when its handler returns, so it is moved (or
    /// copied) into the slot inside the handler.
    nonisolated private static func loadFile(_ provider: NSItemProvider, type: String, into slot: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard let url else { return continuation.resume(returning: false) }
                continuation.resume(returning: copyIn(url, into: slot, move: true))
            }
        }
    }

    nonisolated private static func copyIn(_ url: URL, into slot: URL, move: Bool) -> Bool {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
        let dest = slot.appendingPathComponent(name)
        let fm = FileManager.default
        if move, (try? fm.moveItem(at: url, to: dest)) != nil { return true }
        if (try? fm.copyItem(at: url, to: dest)) != nil { return true }
        var failure: Bool = false
        var coordinated: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &coordinated) { readable in
            failure = (try? fm.copyItem(at: readable, to: dest)) == nil
        }
        return coordinated == nil && !failure && fm.fileExists(atPath: dest.path)
    }

    nonisolated private static func text(from item: NSSecureCoding?) -> String? {
        guard let item else { return nil }
        let text: String?
        switch item {
        case let s as String: text = s
        case let a as NSAttributedString: text = a.string
        case let d as Data: text = String(data: d, encoding: .utf8)
        case let u as URL where u.isFileURL: text = try? String(contentsOf: u, encoding: .utf8)
        case let u as URL: text = u.absoluteString
        default: text = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    nonisolated private static func writeText(_ text: String, into slot: URL) -> Bool {
        (try? ClipDrop.write(text, to: slot)) != nil
    }
}

// MARK: - View

struct ShareSendView: View {
    let extensionContext: NSExtensionContext?
    let openApp: (URL, @escaping (Bool) -> Void) -> Void
    let onFinished: () -> Void
    let onCancelled: () -> Void

    @StateObject private var model = ShareModel()

    var body: some View {
        NavigationStack {
            content
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("RelayPony")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if model.phase != .openFailed {
                            Button("Cancel") { model.cancel(); onCancelled() }
                        }
                    }
                }
        }
        .onAppear { model.start(with: extensionContext, openApp: openApp, onFinished: onFinished) }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .preparing(let done, let total):
            VStack(spacing: 14) {
                ProgressView()
                if total > 1 {
                    Text("Preparing \(done) of \(total)").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("Preparing").foregroundStyle(.secondary)
                }
            }
        case .opening:
            VStack(spacing: 14) {
                ProgressView()
                Text("Opening RelayPony").foregroundStyle(.secondary)
            }
        case .openFailed:
            VStack(spacing: 12) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Ready to send. Open RelayPony to choose a device.")
                    .multilineTextAlignment(.center)
                Button("Done") { onFinished() }.buttonStyle(.borderedProminent)
            }
        case .blocked(let why):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 40)).foregroundStyle(.secondary)
                Text(why).multilineTextAlignment(.center)
                Button("Close") { onCancelled() }.buttonStyle(.bordered)
            }
        }
    }
}
