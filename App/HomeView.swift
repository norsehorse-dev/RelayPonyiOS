//
//  HomeView.swift
//  RelayPony
//
//  Home (plan section 4.2): whether this device can receive right now, then big buttons to pick
//  what to send. Picking opens the Send-to sheet. Receiving needs no tab of its own any more: the
//  app listens, polls its relay inbox and looks for nearby devices whenever it is open.
//

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import RelayPonyKit

struct HomeView: View {
    @ObservedObject var service: TransferService

    @State private var showImporter = false
    /// One file importer serves both buttons; SwiftUI does not reliably support two on a view.
    @State private var importingFolder = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var loadingPhotos = false
    @State private var showText = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                ReadyCard(service: service)
                activeSendCard
                stagedCard
                folderPrepCard

                Button {
                    importingFolder = false
                    showImporter = true
                } label: { bigLabel("Files", "doc.fill") }
                    .buttonStyle(.plain)
                PhotosPicker(selection: $photoItems, matching: .any(of: [.images, .videos])) {
                    bigLabel("Photos and videos", "photo.on.rectangle")
                }
                .buttonStyle(.plain)
                .disabled(loadingPhotos)
                Button {
                    importingFolder = true
                    showImporter = true
                } label: { bigLabel("Folder", "folder.fill") }
                    .buttonStyle(.plain)
                    .disabled(service.folderPrep != nil)
                Button { showText = true } label: { bigLabel("Text", "text.alignleft") }
                    .buttonStyle(.plain)

                if loadingPhotos {
                    HStack(spacing: 8) { ProgressView(); Text("Preparing…").foregroundStyle(.secondary) }
                }
                Text("Pick something to send, then choose who gets it. Nearby or over the internet, RelayPony works out the way there.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding()
        }
        .navigationTitle("Send")
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: importingFolder ? [.folder] : [.item],
            allowsMultipleSelection: !importingFolder
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            if importingFolder {
                service.stageFolder(urls[0])
            } else {
                service.stage(urls: urls)
            }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            loadPhotos(items)
        }
        .sheet(isPresented: $showText) { TextDropSheet(service: service) }
    }

    private func bigLabel(_ title: LocalizedStringKey, _ icon: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Brand.violet)
                .frame(width: 34)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 72)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }

    /// A send running behind Home, one tap from the transfer screen.
    @ViewBuilder
    private var activeSendCard: some View {
        if let batch = service.batch, !service.transferVisible {
            Button {
                service.transferVisible = true
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(LocalizedStringKey(batch.active ? "Sending in the background" : "Send finished"))
                        .font(.headline)
                    Text(batch.legs.map(\.name).joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if batch.active { ProgressView().progressViewStyle(.linear).tint(Brand.violet) }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.violet.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    /// A folder being zipped before it can be sent (PROTOCOL_v3 section 12.1).
    @ViewBuilder
    private var folderPrepCard: some View {
        if let name = service.folderPrep {
            VStack(alignment: .leading, spacing: 8) {
                Text("Preparing \(name)…")
                    .font(.headline)
                    .lineLimit(1)
                ProgressView().progressViewStyle(.linear).tint(Brand.violet)
                Button("Cancel") { service.cancelFolder() }
                    .font(.subheadline.weight(.semibold))
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    /// Content picked but not sent yet, for when the Send-to sheet was dismissed.
    @ViewBuilder
    private var stagedCard: some View {
        if !service.staged.isEmpty, !service.sendToOpen, service.batch == nil {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(service.staged.count) file(s) ready (\(service.stagedBytesLabel))")
                    .font(.headline)
                ForEach(service.staged.prefix(3)) { f in
                    Text("• \(f.name)").font(.footnote).lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    Button("Choose device") { service.sendToOpen = true }
                        .buttonStyle(.borderedProminent)
                        .tint(Brand.violet)
                    Button("Clear") { service.clearStaged() }
                }
                .padding(.top, 4)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        loadingPhotos = true
        Task {
            var urls: [URL] = []
            for item in items {
                if let picked = try? await item.loadTransferable(type: PickedFile.self) { urls.append(picked.url) }
            }
            await MainActor.run {
                loadingPhotos = false
                photoItems = []
                if urls.isEmpty {
                    service.notice = String(localized: "Couldn't read the selected items.", bundle: .language)
                } else {
                    service.stage(urls: urls)
                }
            }
        }
    }
}

/// A photo or video from the picker, copied into this app's temporary folder so it can be sent.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            PickedFile(url: try copy(received.file))
        }
        FileRepresentation(importedContentType: .image) { received in
            PickedFile(url: try copy(received.file))
        }
    }

    private static func copy(_ source: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("picked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var dest = dir.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(String(UUID().uuidString.prefix(8)) + "-" + source.lastPathComponent)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }
}

/// "Ready to receive", or why not (plan sections 9.1 and 10).
struct ReadyCard: View {
    @ObservedObject var service: TransferService

    var body: some View {
        let lan = service.isListening && service.wifiAvailable
        let internet = service.wan?.receiveActive ?? false
        let receiving = service.receiveProgress != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(lan || internet ? Brand.cyan : Color.secondary.opacity(0.4))
                    .frame(width: 12, height: 12)
                Text(LocalizedStringKey(
                    receiving ? "Receiving…"
                    : lan ? "Ready to receive"
                    : internet ? "Ready to receive over the internet"
                    : "Not ready to receive"))
                    .font(.headline)
                Spacer()
            }
            if let progress = service.receiveProgress {
                ProgressView(value: progress.fraction).tint(Brand.violet)
            } else if !lan && internet {
                Text("Wi-Fi is off or not connected, so nearby devices can't see this one.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("This device: \(service.myDeviceName)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Text to send as a ClipDrop .txt (plan section 5). PasteButton fills it from the clipboard
/// without the paste permission prompt.
struct TextDropSheet: View {
    @ObservedObject var service: TransferService
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var fromClipboard = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    PasteButton(payloadType: String.self) { strings in
                        if let s = strings.first {
                            text = s
                            fromClipboard = true
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    if fromClipboard {
                        Text("From your clipboard").font(.caption).foregroundStyle(.secondary)
                    }
                }
                TextEditor(text: $text)
                    .frame(minHeight: 180)
                    .padding(6)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.3)))
                Spacer()
            }
            .padding()
            .navigationTitle("Send text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") {
                        let t = text
                        dismiss()
                        service.stageText(t)
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
