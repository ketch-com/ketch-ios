//
//  NetworkShaper.swift
//  KetchSDK
//
//  An HTTP CONNECT proxy inside the app that the SDK's WebView is pointed at, so a load can be
//  measured under added latency and limited bandwidth. It runs on a real device as well as in
//  the simulator and needs no system network settings.
//
//  HTTPS goes through the proxy as an opaque tunnel, so individual requests are not visible.
//  Latency is modelled the way a slow link adds it: half of the added round trip on each chunk
//  sent toward the server and half on each chunk sent back. A request on an open connection
//  therefore takes one added round trip longer; opening a connection also pays it for the
//  CONNECT exchange and the TLS handshake. Bandwidth is one shared link per direction.
//

import Foundation
import Network
import WebKit

/// Network conditions a load runs under.
enum NetworkProfile: String, CaseIterable, Identifiable {
    case normal
    case slow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: return "Normal"
        case .slow: return "Slow"
        }
    }

    /// Added to every round trip.
    var addedRoundTripMs: Double {
        switch self {
        case .normal: return 0
        case .slow: return 300
        }
    }

    /// Link rate in each direction; nil is unlimited.
    var megabitsPerSecond: Double? {
        switch self {
        case .normal: return nil
        case .slow: return 10
        }
    }

    /// The device this profile is meant to run on, for the on-screen description.
    var intendedDevice: String {
        switch self {
        case .normal: return "Current iPhone (baseline: iPhone 16, iOS 18)"
        case .slow: return "Older iPhone (baseline: iPhone Xs, iOS 17)"
        }
    }

    var latencyDescription: String {
        addedRoundTripMs == 0 ? "None added" : String(format: "+%.0f ms per round trip", addedRoundTripMs)
    }

    var bandwidthDescription: String {
        megabitsPerSecond.map { String(format: "%g Mb/s each way", $0) } ?? "Unlimited"
    }

    /// `-KetchPerfNetwork normal|slow`, else the last profile picked in the app.
    static var launchDefault: NetworkProfile {
        UserDefaults.standard.string(forKey: NetworkShaper.defaultsKey).flatMap(NetworkProfile.init) ?? .normal
    }
}

final class NetworkShaper: ObservableObject {
    static let shared = NetworkShaper()
    static let defaultsKey = "KetchPerfNetwork"

    /// Applies to connections already open as well as new ones.
    @Published var profile: NetworkProfile = .launchDefault {
        didSet {
            UserDefaults.standard.set(profile.rawValue, forKey: Self.defaultsKey)
            let profile = profile
            queue.async { self.active = profile }
        }
    }

    /// Nil until `start()` has finished, or when the OS has no per-WebView proxy (before iOS 17).
    private(set) var port: UInt16?

    private let queue = DispatchQueue(label: "com.ketch.sample.network-shaper")
    private var listener: NWListener?
    /// Read and written on `queue` only.
    private var active: NetworkProfile = .launchDefault
    private var linkFreeAt: [Direction: DispatchTime] = [:]
    private var tunnels: [ObjectIdentifier: Tunnel] = [:]

    enum Direction { case up, down }

    var isSupported: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    /// Starts the proxy on a loopback port. Call before the SDK creates its WebView.
    func start() async {
        guard isSupported, listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else {
            print("[KetchPerf] network shaper: could not create listener")
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] client in self?.accept(client) }

        port = await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            // The handler clears itself after the first ready/failed, so the continuation resumes once.
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    print("[KetchPerf] network shaper: listener failed: \(error)")
                    continuation.resume(returning: nil)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        if let port { print("[KetchPerf] network shaper listening on 127.0.0.1:\(port), profile \(profile.rawValue)") }
    }

    /// Points a WebView configuration at the proxy. Pass from `KetchUI(…, webViewConfigurator:)`.
    func configure(_ configuration: WKWebViewConfiguration) {
        guard #available(iOS 17.0, *), let port else { return }
        // Set through the Objective-C property: the Swift overlay's `proxyConfigurations` setter
        // and `ProxyConfiguration` initializers are weak-linked to symbols that some runtimes
        // resolve to null, which crashes on first use.
        let endpoint = nw_endpoint_create_host("127.0.0.1", String(port))
        let proxy = nw_proxy_config_create_http_connect(endpoint, nil)
        let setter = NSSelectorFromString("setProxyConfigurations:")
        guard configuration.websiteDataStore.responds(to: setter) else { return }
        configuration.websiteDataStore.perform(setter, with: [proxy] as NSArray)
    }

    /// Closes every open proxied connection, so the next load opens new ones (TCP, TLS and all)
    /// the way a first launch does instead of reusing the ones WebKit keeps pooled.
    func closeConnections() {
        queue.async { [self] in
            let open = Array(tunnels.values)
            tunnels.removeAll()
            open.forEach { $0.cancel() }
            linkFreeAt.removeAll()
        }
    }

    // MARK: - Proxy

    private func accept(_ client: NWConnection) {
        client.start(queue: queue)
        readHeader(client, buffer: Data())
    }

    private func readHeader(_ client: NWConnection, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if error != nil || isComplete || buffer.count > 64 * 1024 { client.cancel() } else { self.readHeader(client, buffer: buffer) }
                return
            }
            let requestLine = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n").first ?? ""
            let leftover = Data(buffer[headerEnd.upperBound...])
            self.openTunnel(client, requestLine: requestLine, leftover: leftover)
        }
    }

    private func openTunnel(_ client: NWConnection, requestLine: String, leftover: Data) {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "CONNECT" else {
            reply(client, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n", close: true)
            return
        }
        let target = parts[1]
        guard let colon = target.lastIndex(of: ":"),
              let port = NWEndpoint.Port(String(target[target.index(after: colon)...])) else {
            reply(client, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n", close: true)
            return
        }
        let host = String(target[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let oneWay = active.addedRoundTripMs / 2

        // The CONNECT request travels toward the server before the upstream connection opens.
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(oneWay))) { [weak self] in
            guard let self else { return }
            let server = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            server.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    server.stateUpdateHandler = nil
                    let tunnel = Tunnel(client: client, server: server, shaper: self)
                    let id = ObjectIdentifier(tunnel)
                    self.tunnels[id] = tunnel
                    tunnel.onClosed = { [weak self] in self?.tunnels[id] = nil }
                    tunnel.start(established: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), leftover: leftover)
                case .failed, .waiting:
                    server.cancel()
                    self.reply(client, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n", close: true)
                default:
                    break
                }
            }
            server.start(queue: self.queue)
        }
    }

    private func reply(_ client: NWConnection, _ response: String, close: Bool) {
        client.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            if close { client.cancel() }
        })
    }

    /// When a chunk of `bytes` that arrives now should be delivered in `direction`.
    /// Called on `queue`.
    fileprivate func deliveryTime(bytes: Int, direction: Direction) -> DispatchTime {
        let profile = active
        let arrival = DispatchTime.now() + .microseconds(Int(profile.addedRoundTripMs / 2 * 1000))
        guard let mbps = profile.megabitsPerSecond else { return arrival }
        let start = max(arrival, linkFreeAt[direction] ?? arrival)
        let transmit = Double(bytes * 8) / (mbps * 1_000_000)
        let finish = start + .microseconds(Int(transmit * 1_000_000))
        linkFreeAt[direction] = finish
        return finish
    }
}

/// One proxied connection: two delayed pipes, client → server and server → client.
private final class Tunnel {
    private let client: NWConnection
    private let server: NWConnection
    private let up: DelayedPipe
    private let down: DelayedPipe
    private var closed = false
    var onClosed: (() -> Void)?

    init(client: NWConnection, server: NWConnection, shaper: NetworkShaper) {
        self.client = client
        self.server = server
        up = DelayedPipe(from: client, to: server, direction: .up, shaper: shaper)
        down = DelayedPipe(from: server, to: client, direction: .down, shaper: shaper)
    }

    func start(established: Data, leftover: Data) {
        let onClose: () -> Void = { [self] in close() }
        up.onFinished = onClose
        down.onFinished = onClose
        down.enqueue(established)
        if !leftover.isEmpty { up.enqueue(leftover) }
        up.pump()
        down.pump()
    }

    /// Either side finishing or failing ends the tunnel once both pipes have drained.
    private func close() {
        guard (up.isFinished && down.isFinished) || up.isFailed || down.isFailed else { return }
        cancel()
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        client.cancel()
        server.cancel()
        onClosed?()
    }
}

/// Reads from one connection and writes to the other, holding each chunk until the shaper
/// says it would have arrived. Order is preserved because delivery times only increase.
private final class DelayedPipe {
    private let from: NWConnection
    private let to: NWConnection
    private let direction: NetworkShaper.Direction
    private unowned let shaper: NetworkShaper
    private var pending: [(at: DispatchTime, data: Data?)] = []
    private var flushScheduled = false
    private(set) var isFinished = false
    private(set) var isFailed = false
    var onFinished: (() -> Void)?

    init(from: NWConnection, to: NWConnection, direction: NetworkShaper.Direction, shaper: NetworkShaper) {
        self.from = from
        self.to = to
        self.direction = direction
        self.shaper = shaper
    }

    func pump() {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty { enqueue(data) }
            if error != nil {
                isFailed = true
                onFinished?()
            } else if isComplete {
                // nil marks end of stream, delivered after the data before it.
                pending.append((at: shaper.deliveryTime(bytes: 0, direction: direction), data: nil))
                flush()
            } else {
                pump()
            }
        }
    }

    func enqueue(_ data: Data) {
        pending.append((at: shaper.deliveryTime(bytes: data.count, direction: direction), data: data))
        flush()
    }

    private func flush() {
        while let head = pending.first, head.at <= .now() {
            pending.removeFirst()
            if let data = head.data {
                to.send(content: data, completion: .contentProcessed { [self] error in
                    if error != nil { isFailed = true; onFinished?() }
                })
            } else {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in
                    isFinished = true
                    onFinished?()
                })
            }
        }
        if let head = pending.first, !flushScheduled {
            flushScheduled = true
            shaperQueue.asyncAfter(deadline: head.at) { [self] in
                flushScheduled = false
                flush()
            }
        }
    }

    private var shaperQueue: DispatchQueue { from.queue ?? .main }
}
