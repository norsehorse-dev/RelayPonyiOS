//
//  TransferRunner.swift
//  RelayPonyKit
//
//  High-level send and receive over a live connection. The public API takes only Sendable values
//  (endpoints, strings, Data, URLs) and runs the blocking session on a background queue, so the app
//  layer stays free of Network framework and concurrency plumbing. All the non-Sendable wiring
//  (building recipients, the transport, the session) happens inside here, where `swift test`
//  compile-checks it.
//

import Foundation
import Network
import AgePonyCore

public enum TransferRunner {

    public struct ReceivedFileInfo: Sendable, Equatable {
        public let name: String
        public let url: URL
        public let size: Int64

        /// Public so the app can build one (the debug screenshot demo fills the Received list).
        public init(name: String, url: URL, size: Int64) {
            self.name = name
            self.url = url
            self.size = size
        }
    }

    public struct ReceiveSummary: Sendable, Equatable {
        public let senderName: String
        public let senderHandle: String
        public let files: [ReceivedFileInfo]
    }

    /// One file queued to send: where it is on disk plus the metadata that goes in the manifest.
    public struct OutgoingFileSpec: Sendable {
        public let url: URL
        public let name: String
        public let mime: String
        public let size: Int64
        public init(url: URL, name: String, mime: String, size: Int64) {
            self.url = url
            self.name = name
            self.mime = mime
            self.size = size
        }
    }

    /// Connect to `endpoint` and send one file, encrypted to `peerRecipientHandle`.
    public static func send(
        to endpoint: NWEndpoint,
        peerRecipientHandle: String,
        senderDeviceName: String,
        senderRecipientHandle: String,
        fileName: String,
        mime: String,
        fileURL: URL,
        fileSize: Int64,
        peerMaxWire: Int = 1,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        send(
            to: endpoint,
            peerRecipientHandle: peerRecipientHandle,
            senderDeviceName: senderDeviceName,
            senderRecipientHandle: senderRecipientHandle,
            files: [OutgoingFileSpec(url: fileURL, name: fileName, mime: mime, size: fileSize)],
            peerMaxWire: peerMaxWire,
            onProgress: onProgress,
            completion: completion
        )
    }

    /// Connect to `endpoint` and send a batch of files in one session, encrypted to
    /// `peerRecipientHandle`. The session carries them as a single manifest with one age stream per
    /// file, so the receiver gets them all in one transfer.
    public static func send(
        to endpoint: NWEndpoint,
        peerRecipientHandle: String,
        senderDeviceName: String,
        senderRecipientHandle: String,
        files: [OutgoingFileSpec],
        peerMaxWire: Int = 1,
        canceller: SendCanceller? = nil,
        helloAuth: (@Sendable (Data) -> Data)? = nil,
        /// 5.0: the peer's hybrid public key, when the pair is post-quantum. The files are then
        /// sealed to it and not to the handle (PROTOCOL_v4.md section 6).
        peerPqPublicKey: Data? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let recipient: any AgeRecipient
                if let peerPqPublicKey {
                    recipient = try PqPair.recipient(pqPublicKey: peerPqPublicKey)
                } else {
                    recipient = try X25519Recipient(ageRecipient: peerRecipientHandle)
                }
                let connection = NWConnection(to: endpoint, using: RelayPonyNetwork.parameters())
                let transport = NWConnectionTransport(connection: connection)
                defer { transport.cancel() }  // runs even if start() throws, so the connection never leaks
                canceller?.attach { transport.cancel() }
                defer { canceller?.detach() }
                try transport.start()

                let outgoing = files.map {
                    OutgoingFile(name: $0.name, mime: $0.mime, size: $0.size, url: $0.url)
                }
                try Session.send(
                    recipients: [recipient],
                    deviceName: senderDeviceName,
                    senderRecipientHandle: senderRecipientHandle,
                    files: outgoing,
                    out: transport,
                    peerMaxWire: peerMaxWire,
                    reverseIn: transport,   // same bidirectional connection carries the peer's HELLO back
                    helloAuth: helloAuth,
                    onProgress: onProgress
                )
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Receive one session over an already-accepted `connection`, decrypting with our identity and
    /// writing files into `saveDirectory`.
    public static func receive(
        on connection: NWConnection,
        identitySecretKey: String,
        pqIdentitySecret: String? = nil,
        saveDirectory: URL,
        deviceName: String = "",
        recipientHandle: String = "",
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil,
        completion: @escaping @Sendable (Result<ReceiveSummary, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let identity = try DeviceOpenIdentity(identitySecretKey: identitySecretKey, pqIdentitySecret: pqIdentitySecret)
                let transport = NWConnectionTransport(connection: connection)
                defer { transport.cancel() }  // runs even if start() throws, so the connection never leaks
                try transport.start()

                let sink = DiskFileSink(directory: saveDirectory)
                let result = try Session.receive(
                    identity: identity,
                    input: transport,
                    sink: sink,
                    reverseOut: transport,   // answer a v2 sender's HELLO over the same connection
                    deviceName: deviceName,
                    recipientHandle: recipientHandle,
                    limits: .forDevice(directory: saveDirectory),   // audit 2.5
                    onProgress: onProgress
                )
                let summary = ReceiveSummary(
                    senderName: result.senderName,
                    senderHandle: result.senderHandle,
                    files: sink.written
                )
                completion(.success(summary))
            } catch {
                completion(.failure(error))
            }
        }
    }
}

/// Stops a LAN send from another thread by cancelling its connection, so the send fails at its
/// next read or write. Cancelling before the connection exists stops it as soon as it does.
public final class SendCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    public init() {}

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    public func cancel() {
        lock.lock()
        cancelled = true
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }

    func attach(_ action: @escaping () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); action(); return }
        onCancel = action
        lock.unlock()
    }

    func detach() { lock.lock(); onCancel = nil; lock.unlock() }
}

extension TransferRunner {

    /// 4.0 listener entry point. Accepts whichever kind of connection this is: a one-shot PAIR frame
    /// goes to `onPair` and the completion gets `nil`; anything else is a transfer session, received
    /// exactly as `receive(on:)` does. The first frame must arrive within
    /// `LanPair.firstFrameTimeout`; the session itself has no read timeout, as in 3.x.
    public static func receiveOrPair(
        on connection: NWConnection,
        identitySecretKey: String,
        /// 5.0: this device's hybrid identity, so a transfer sealed to the hybrid key opens too.
        pqIdentitySecret: String? = nil,
        saveDirectory: URL,
        deviceName: String = "",
        recipientHandle: String = "",
        gate: (@Sendable (WireProtocol.Hello) -> String?)? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil,
        onPair: @escaping @Sendable (Data) -> Void,
        completion: @escaping @Sendable (Result<ReceiveSummary?, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let identity = try DeviceOpenIdentity(identitySecretKey: identitySecretKey, pqIdentitySecret: pqIdentitySecret)
                let transport = NWConnectionTransport(connection: connection)
                defer { transport.cancel() }
                try transport.start()

                // A connection that stays silent past the limit is closed like one that connects
                // and leaves: neither is a failed transfer worth reporting.
                transport.readTimeout = LanPair.firstFrameTimeout
                let inbound: LanPair.Inbound
                do {
                    inbound = try LanPair.classify(transport)
                } catch TransportError.timeout {
                    inbound = .closed
                }
                transport.readTimeout = nil

                switch inbound {
                case .closed:
                    completion(.success(nil))
                case .pair(let sealed):
                    onPair(sealed)
                    completion(.success(nil))
                case .session(let reader):
                    let sink = DiskFileSink(directory: saveDirectory)
                    let result = try Session.receive(
                        identity: identity,
                        input: reader,
                        sink: sink,
                        reverseOut: transport,
                        deviceName: deviceName,
                        recipientHandle: recipientHandle,
                        limits: .forDevice(directory: saveDirectory),
                        gate: gate,
                        onProgress: onProgress
                    )
                    completion(.success(ReceiveSummary(
                        senderName: result.senderName,
                        senderHandle: result.senderHandle,
                        files: sink.written
                    )))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }
}

/// A FileSink that writes each received file into a directory, sanitising the name and de-duping
/// collisions with a numeric suffix.
final class DiskFileSink: FileSink {

    private let directory: URL
    private(set) var written: [TransferRunner.ReceivedFileInfo] = []

    init(directory: URL) {
        self.directory = directory
    }

    func makeDestinationURL(for entry: FileEntry) throws -> URL {
        let fm = FileManager.default

        // Ensure the target directory exists (it normally does: Documents). Only create it if missing.
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } else if !isDirectory.boolValue {
            try? fm.removeItem(at: directory)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        return uniqueURL(for: FileNames.sanitize(entry.name), in: directory)
    }

    func didReceive(_ entry: FileEntry, at url: URL) throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? entry.size
        written.append(.init(name: url.lastPathComponent, url: url, size: size))
    }

    private func uniqueURL(for name: String, in dir: URL) -> URL {
        let manager = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        if !manager.fileExists(atPath: candidate.path) { return candidate }

        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 1
        repeat {
            let suffix = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = dir.appendingPathComponent(suffix)
            index += 1
        } while manager.fileExists(atPath: candidate.path)
        return candidate
    }
}
