//
//  FilesView.swift
//  RelayPony
//
//  Files tab: everything other devices have sent you. Each row shares from its place on disk, and a
//  swipe removes it. This replaces the old received list that lived inside Receive.
//
//  Phase 15: clip drops get first-class actions. A small received .txt is sniffed once (off the
//  render path, cached per row); text offers Copy on the leading swipe, and a single link offers
//  Open link too. Everything else keeps behaving exactly like a file.
//

import SwiftUI
import UIKit
import ImageIO
import RelayPonyKit

struct FilesView: View {
    @ObservedObject var service: TransferService

    @Environment(\.openURL) private var openURL

    /// What a received .txt turned out to contain, cached by file URL so the sniff (a small disk
    /// read) happens once per row, not on every render.
    private enum ClipKind {
        case text(String)
        case link(String)
    }

    @State private var clipKinds: [URL: ClipKind] = [:]
    @State private var thumbnails: [URL: UIImage] = [:]

    var body: some View {
        Group {
            if service.receivedFiles.isEmpty && service.requests.isEmpty {
                EmptyState(
                    title: "No files yet",
                    systemImage: "tray",
                    message: "Files people send you land here."
                )
            } else {
                List {
                    if !service.requests.isEmpty {
                        // Refused senders (PROTOCOL_v3 section 9.3): pairing back lets them send.
                        Section {
                            ForEach(service.requests) { request in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(request.name) tried to send you files").font(.headline)
                                    Text("This device only receives from paired devices. Pair with it to receive from it.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 20) {
                                        Button("Pair") { service.pair.open(.qr) }
                                        Button("Dismiss") { service.dismissRequest(request) }
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.subheadline.weight(.semibold))
                                }
                                .padding(.vertical, 4)
                            }
                        } header: {
                            Text("Requests")
                        }
                    }
                    Section {
                        ForEach(service.receivedFiles, id: \.url) { file in
                            ShareLink(item: file.url) {
                                HStack(spacing: 12) {
                                    leading(for: file)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.name)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(byteLabel(file.size))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if isZip(file.name) {
                                            Text(LocalizedStringKey(service.extractingURL == file.url
                                                 ? "Extracting…"
                                                 : "Swipe right to extract"))
                                                .font(.caption2)
                                                .foregroundStyle(Brand.violet)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "square.and.arrow.up")
                                        .foregroundStyle(Brand.violet)
                                }
                            }
                            .task(id: file.url) {
                                sniffIfClip(file)
                                await loadThumbnail(file)
                            }
                            .swipeActions(edge: .leading) {
                                if isZip(file.name) {
                                    Button {
                                        service.extractFolder(file)
                                    } label: {
                                        Label("Extract", systemImage: "archivebox")
                                    }
                                    .tint(Brand.violet)
                                    .disabled(service.extractingURL != nil)
                                }
                                if isImage(file.name) {
                                    Button {
                                        service.saveToPhotos(file)
                                    } label: {
                                        Label("Save to Photos", systemImage: "photo.badge.plus")
                                    }
                                    .tint(Brand.cyan)
                                }
                                if let kind = clipKinds[file.url] {
                                    Button {
                                        copyClip(kind)
                                    } label: {
                                        Label("Copy", systemImage: "doc.on.doc")
                                    }
                                    .tint(Brand.violet)
                                    if case .link(let link) = kind {
                                        Button {
                                            if let url = URL(string: link) { openURL(url) }
                                        } label: {
                                            Label("Open link", systemImage: "safari")
                                        }
                                        .tint(Brand.cyan)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    service.deleteReceived(file)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    } footer: {
                        if !service.filesStatus.isEmpty {
                            Text(service.filesStatus)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Received")
        .sheet(isPresented: Binding(
            get: { service.extractedFolder != nil },
            set: { shown in if !shown && service.extractedFolder != nil { service.finishExport(saved: false) } }
        )) {
            if let folder = service.extractedFolder {
                FolderExportPicker(url: folder) { saved in service.finishExport(saved: saved) }
                    .ignoresSafeArea()
            }
        }
    }

    private func isZip(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "zip"
    }

    /// The row's leading icon: a real thumbnail for images once decoded, else the type glyph.
    @ViewBuilder
    private func leading(for file: TransferRunner.ReceivedFileInfo) -> some View {
        if let thumb = thumbnails[file.url] {
            Image(uiImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } else {
            FileGlyph(systemName: glyph(for: file))
        }
    }

    /// Decode a small, orientation-correct thumbnail off the main thread, cached by URL. ImageIO
    /// downsamples straight from disk, so a large photo never fully decodes into memory.
    private func loadThumbnail(_ file: TransferRunner.ReceivedFileInfo) async {
        guard thumbnails[file.url] == nil, isImage(file.name) else { return }
        let url = file.url
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 120,
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
        if let image { thumbnails[file.url] = image }
    }

    /// Read and classify a candidate clip drop once. Non-candidates (wrong extension, too big,
    /// not UTF-8) simply never enter the cache and keep their plain file behavior.
    private func sniffIfClip(_ file: TransferRunner.ReceivedFileInfo) {
        guard clipKinds[file.url] == nil,
              file.url.pathExtension.lowercased() == "txt",
              file.size <= Int64(ClipDrop.maxSniffBytes),
              let data = try? Data(contentsOf: file.url) else { return }
        switch ClipDrop.sniff(data) {
        case .url(let link):
            clipKinds[file.url] = .link(link)
        case .text:
            clipKinds[file.url] = .text(String(decoding: data, as: UTF8.self))
        case .none:
            break
        }
    }

    private func copyClip(_ kind: ClipKind) {
        switch kind {
        case .text(let text): UIPasteboard.general.string = text
        case .link(let link): UIPasteboard.general.string = link
        }
        service.filesStatus = String(localized: "Copied to clipboard", bundle: .language)
        Haptics.success()
    }

    private func byteLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func isImage(_ name: String) -> Bool {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "bmp": return true
        default: return false
        }
    }

    private func glyph(for file: TransferRunner.ReceivedFileInfo) -> String {
        if case .some(.link) = clipKinds[file.url] { return "link" }
        switch (file.name as NSString).pathExtension.lowercased() {
        case "mov", "mp4", "m4v", "avi", "mkv": return "film"
        case "jpg", "jpeg", "png", "heic", "gif", "webp": return "photo"
        case "mp3", "m4a", "wav", "aac", "flac": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz", "7z": return "archivebox"
        case "txt", "md", "rtf": return "doc.text"
        default: return "doc"
        }
    }
}

/// "Save to Files" for an extracted folder: the system picker copies it wherever the user chooses.
struct FolderExportPicker: UIViewControllerRepresentable {
    let url: URL
    let onDone: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onDone: (Bool) -> Void
        private var reported = false

        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            report(true)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            report(false)
        }

        private func report(_ saved: Bool) {
            guard !reported else { return }
            reported = true
            onDone(saved)
        }
    }
}
