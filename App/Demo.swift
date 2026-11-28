//
//  Demo.swift
//  RelayPony
//
//  Store-screenshot demo mode, debug builds only. tools/appstore-screenshots.sh launches the app
//  on a simulator with `-demoLang <code> -demoScreen <screen>`; UserDefaults reads those launch
//  arguments. `prepare` runs first thing in the App's init, before any state object exists: it
//  marks onboarding done, picks the language and tab, names this device and writes two paired
//  devices to the trust store. `apply` then puts the requested screen in front once the root view
//  is up. In release builds both are empty, so nothing demo-related ships.
//
//  Demo data: no real people, no real addresses. Device names are generic.
//

import Foundation
import Network
import SwiftUI
import UIKit
import RelayPonyKit

enum Demo {
    static let screens = ["home", "sendto", "transfer", "received", "pair", "word"]

    #if DEBUG
    static var lang: String? { UserDefaults.standard.string(forKey: "demoLang") }
    static var screen: String { UserDefaults.standard.string(forKey: "demoScreen") ?? "home" }
    static var active: Bool { lang != nil }

    private static let nearbyHandle = "age1demo0nearby0kitchen0ipad000000000000000000000000000000000"
    private static let farHandle = "age1demo0internet0work0phone00000000000000000000000000000000"
    private static let nearbyName = "Kitchen iPad"
    private static let farName = "Work phone"
    private static let wordCode = "23-harbor-tulip-ember"
    private static let relay = "https://relaypony.app"

    private static let folderZip: [String: String] = [
        "en": "Vacation 2026.zip", "de": "Urlaub 2026.zip", "es": "Vacaciones 2026.zip",
        "fr": "Vacances 2026.zip", "hi": "छुट्टियाँ 2026.zip", "ja": "旅行 2026.zip", "pt-BR": "Férias 2026.zip",
    ]
    private static let link = "https://relaypony.app/faq"

    private static let sendFiles: [(String, Int64)] = [
        ("IMG_4021.jpg", 3_145_728), ("IMG_4022.jpg", 2_936_012), ("VID_0147.mp4", 43_921_408),
    ]

    /// Seed persisted state from the launch arguments. Call before any state object is created.
    static func prepare() {
        guard let lang else { return }
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "onboardingCompleted")
        defaults.set(lang, forKey: "appLanguage")
        defaults.set(screen == "received" ? 1 : 0, forKey: "selectedTab4")
        defaults.set(UIDevice.current.userInterfaceIdiom == .pad ? "iPad Pro" : "iPhone 17 Pro", forKey: "deviceName")
        defaults.set(false, forKey: "acceptUnpaired")
        defaults.set(false, forKey: "autoCopyTextDrops")
        defaults.set(false, forKey: "autoSavePhotos")

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let devices = [
            PinnedDevice(recipientHandle: nearbyHandle, name: nearbyName, pinnedAtEpochMs: now - 9 * 86_400_000),
            PinnedDevice(recipientHandle: farHandle, name: farName, pinnedAtEpochMs: now - 40 * 86_400_000),
        ]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let trustURL = SharedContainer.trustStoreURL() ?? documents.appendingPathComponent("trust.json")
        if let data = try? JSONEncoder().encode(devices) {
            try? data.write(to: trustURL, options: .atomic)
        }
    }

    /// Put the requested screen in front. Call once the root view has appeared and the service is
    /// in the foreground, so what discovery and listening set up does not undo it.
    @MainActor
    static func apply(_ service: TransferService, pair: PairingModel) {
        guard let lang else { return }
        service.demoForceReady()
        switch screen {
        case "sendto":
            nearby(service)
            service.staged = stagedFiles()
            service.sendToOpen = true
        case "transfer":
            nearby(service)
            service.batch = OutgoingBatch(
                fileNames: sendFiles.map(\.0),
                totalBytes: sendFiles.reduce(0) { $0 + $1.1 },
                legs: [
                    SendLeg(handle: nearbyHandle, name: nearbyName, route: .nearby, state: .sending, progress: 0.62),
                    SendLeg(handle: farHandle, name: farName, route: .internetDirect, state: .sending, progress: 0.31),
                ]
            )
            service.transferVisible = true
        case "received":
            service.receivedFiles = receivedFiles(lang: lang)
        case "pair":
            pair.open(.qr)
        case "word":
            pair.open(.word)
            pair.demoShowWordCode(wordCode, relay: relay)
        default:
            break
        }
    }

    /// The nearby paired device, as Bonjour would have listed it. Browsing is stopped first so a
    /// later empty result from the simulator's network does not replace the list.
    @MainActor
    private static func nearby(_ service: TransferService) {
        service.stopBrowsing()
        let endpoint = NWEndpoint.hostPort(host: "192.0.2.24", port: 7070)
        service.discoveredPeers = [DiscoveredPeer(name: nearbyName, recipientHandle: nearbyHandle, endpoint: endpoint, maxWire: 2, pairCapable: true)]
    }

    private static func stagedFiles() -> [StagedFile] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("demo-send", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return sendFiles.map { name, size in
            let url = dir.appendingPathComponent(name)
            try? Data(count: 1024).write(to: url)
            return StagedFile(url: url, name: name, size: size)
        }
    }

    private static func receivedFiles(lang: String) -> [TransferRunner.ReceivedFileInfo] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("demo-received", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let photo = dir.appendingPathComponent("IMG_3310.jpg")
        try? demoPhoto().write(to: photo)
        let zip = dir.appendingPathComponent(folderZip[lang] ?? folderZip["en"]!)
        try? Data(count: 1024).write(to: zip)
        let clip = dir.appendingPathComponent("clip-20261015-091204.txt")
        let linkData = Data(link.utf8)
        try? linkData.write(to: clip)
        return [
            TransferRunner.ReceivedFileInfo(name: photo.lastPathComponent, url: photo, size: 2_516_582),
            TransferRunner.ReceivedFileInfo(name: zip.lastPathComponent, url: zip, size: 134_217_728),
            TransferRunner.ReceivedFileInfo(name: clip.lastPathComponent, url: clip, size: Int64(linkData.count)),
        ]
    }

    /// A real JPEG so the Received row gets a thumbnail: a soft brand-colored sky and hills.
    private static func demoPhoto() -> Data {
        let size = CGSize(width: 1200, height: 900)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            let colors = [UIColor(red: 0.35, green: 0.31, blue: 0.88, alpha: 1).cgColor,
                          UIColor(red: 0.12, green: 0.59, blue: 0.66, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            cg.setFillColor(UIColor(white: 1, alpha: 0.9).cgColor)
            cg.fillEllipse(in: CGRect(x: 880, y: 140, width: 140, height: 140))
            cg.setFillColor(UIColor(red: 0.08, green: 0.30, blue: 0.36, alpha: 1).cgColor)
            cg.move(to: CGPoint(x: 0, y: 900))
            cg.addLine(to: CGPoint(x: 0, y: 640))
            cg.addCurve(to: CGPoint(x: 600, y: 600), control1: CGPoint(x: 200, y: 520), control2: CGPoint(x: 400, y: 700))
            cg.addCurve(to: CGPoint(x: 1200, y: 660), control1: CGPoint(x: 800, y: 500), control2: CGPoint(x: 1000, y: 720))
            cg.addLine(to: CGPoint(x: 1200, y: 900))
            cg.closePath()
            cg.fillPath()
        }
        return image.jpegData(compressionQuality: 0.85) ?? Data()
    }
    #else
    static var active: Bool { false }
    static func prepare() {}
    @MainActor
    static func apply(_ service: TransferService, pair: PairingModel) {}
    #endif
}
