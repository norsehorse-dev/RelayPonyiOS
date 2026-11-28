//
//  BonjourTransport.swift
//  RelayPonyKit
//
//  mDNS / DNS-SD advertisement and discovery over `_relaypony._tcp`, the shared-Wi-Fi interop path.
//  The receiver advertises with an NWListener carrying the `name`, `rcpt`, and `mw` TXT records and
//  binds an ephemeral port; the sender browses with an NWBrowser and resolves peers from those TXT
//  records. This matches the Android NsdDiscovery, so iPhone and Android find each other.
//
//  Phase 16 (wire v2 prep): the TXT record now carries `mw`, the highest wire version this build
//  speaks — which is `WireProtocol.wireVersion`, so the advertisement is honest by construction
//  and flips to 2 in the same commit that teaches the session to speak 2. Discovered peers expose
//  the peer's value as `maxWire` (absent → 1, so a v1.x peer reads as exactly what it is). Nothing
//  acts on it yet; this is the negotiation base the v2 handshake will stand on.
//

import Foundation
import Network

public let relayPonyServiceType = "_relaypony._tcp"

/// Network parameters shared by the listener, browser, and outbound connection. Peer-to-peer is on,
/// so two iPhones can connect over Apple's peer-to-peer Wi-Fi with no shared router, the way AirDrop
/// does, while ordinary infrastructure Wi-Fi (including Android over the same service) keeps working
/// as the fallback. Enabling this is purely additive: it adds a path, it does not remove one.
public enum RelayPonyNetwork {
    public static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }
}

/// The discovery TXT record: the keys both platforms share, and the codec for the `mw` (max wire
/// version) value. Pure dictionary helpers so they are unit-testable without a network.
public enum DiscoveryTXT {
    public static let nameKey = "name"
    public static let recipientKey = "rcpt"
    public static let maxWireKey = "mw"
    /// 4.0: "1" when this listener accepts a PAIR frame (PROTOCOL_v3 section 4.5).
    public static let pairKey = "pr"

    /// The record this device advertises. `mw` is always the version this build actually speaks.
    public static func record(deviceName: String, recipientHandle: String, pairCapable: Bool = false) -> [String: String] {
        var r = [
            nameKey: deviceName,
            recipientKey: recipientHandle,
            maxWireKey: String(WireProtocol.maxWireVersion),
        ]
        if pairCapable { r[pairKey] = "1" }
        return r
    }

    /// Whether the peer accepts a PAIR frame. False for every 3.x build, which never sets the key.
    public static func pairCapable(from dictionary: [String: String]) -> Bool {
        dictionary[pairKey] == "1"
    }

    /// The peer's advertised max wire version. Absent or malformed reads as 1, which is exactly
    /// right for every v1.x build out there.
    public static func maxWire(from dictionary: [String: String]) -> Int {
        guard let raw = dictionary[maxWireKey], let value = Int(raw), value >= 1 else { return 1 }
        return value
    }
}

/// A discovered peer: its display name, its recipient handle (`age1...` from the `rcpt` TXT record),
/// the endpoint to connect to, and the highest wire version it advertised (`mw`; 1 when absent).
public struct DiscoveredPeer: Identifiable, Sendable, Equatable {
    public let name: String
    public let recipientHandle: String
    public let endpoint: NWEndpoint
    public let maxWire: Int
    /// The peer accepts a PAIR frame (`pr=1`, 4.0).
    public var pairCapable: Bool = false
    public var id: String { recipientHandle }

    /// Public so the app can build one (the debug screenshot demo lists a peer without Bonjour).
    public init(name: String, recipientHandle: String, endpoint: NWEndpoint, maxWire: Int, pairCapable: Bool = false) {
        self.name = name
        self.recipientHandle = recipientHandle
        self.endpoint = endpoint
        self.maxWire = maxWire
        self.pairCapable = pairCapable
    }
}

/// Receiver side: advertises the service and hands each inbound connection to a callback.
public final class BonjourListener: @unchecked Sendable {

    private let deviceName: String
    private let recipientHandle: String
    private let pairCapable: Bool
    private let queue = DispatchQueue(label: "relaypony.listener")
    private var listener: NWListener?

    /// `pairCapable`: advertise `pr=1`. Pass true only when inbound connections go through
    /// `TransferRunner.receiveOrPair`, which understands a PAIR frame.
    public init(deviceName: String, recipientHandle: String, pairCapable: Bool = false) {
        self.deviceName = deviceName
        self.recipientHandle = recipientHandle
        self.pairCapable = pairCapable
    }

    public func start(
        onConnection: @escaping @Sendable (NWConnection) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        do {
            let listener = try NWListener(using: RelayPonyNetwork.parameters())
            let txt = NWTXTRecord(DiscoveryTXT.record(deviceName: deviceName, recipientHandle: recipientHandle, pairCapable: pairCapable))
            listener.service = NWListener.Service(
                name: nil,
                type: relayPonyServiceType,
                domain: nil,
                txtRecord: txt.data
            )
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state { onError(error) }
            }
            listener.newConnectionHandler = { connection in
                onConnection(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onError(error)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// Sender side: browses for peers and reports the current set whenever it changes.
public final class BonjourBrowser: @unchecked Sendable {

    private let queue = DispatchQueue(label: "relaypony.browser")
    private var browser: NWBrowser?

    public init() {}

    public func start(onPeers: @escaping @Sendable ([DiscoveredPeer]) -> Void) {
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: relayPonyServiceType, domain: nil)
        let browser = NWBrowser(for: descriptor, using: RelayPonyNetwork.parameters())
        browser.browseResultsChangedHandler = { results, _ in
            let peers: [DiscoveredPeer] = results.compactMap { result in
                guard case let .bonjour(txtRecord) = result.metadata else { return nil }
                let dictionary = txtRecord.dictionary
                guard let handle = dictionary[DiscoveryTXT.recipientKey], !handle.isEmpty else { return nil }
                let name = dictionary[DiscoveryTXT.nameKey] ?? Self.serviceName(from: result.endpoint) ?? handle
                return DiscoveredPeer(
                    name: name,
                    recipientHandle: handle,
                    endpoint: result.endpoint,
                    maxWire: DiscoveryTXT.maxWire(from: dictionary),
                    pairCapable: DiscoveryTXT.pairCapable(from: dictionary)
                )
            }
            onPeers(peers)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    private static func serviceName(from endpoint: NWEndpoint) -> String? {
        if case let .service(name, _, _, _) = endpoint { return name }
        return nil
    }
}
