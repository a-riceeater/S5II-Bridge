//
//  StreamSink.swift
//  Lumix Bridge
//
//  Primarily NOT a live-view feature: the main screen shows no preview.
//
//  The camera will not STAY in record mode without a stream running. Measured on
//  DC-S5M2 fw 3.61:
//
//      recmode, keepalive only     -> cammode falls back to play (2s / ~8s)
//      recmode, then startstream   -> held cammode=rec for 45s+
//      startstream alone from play -> stays in play (never enters rec)
//
//  So `startstream` is part of the shutter path. This class exists only to give
//  the camera somewhere to send those datagrams: it binds the UDP port, drains
//  it, and throws every byte away. Nothing is decoded and nothing is displayed.
//  The frame size is set to the smallest the camera offers.
//
//  The one exception is the Live Monitor screen. While it is on screen it
//  installs a frame tap (`setFrameTap`) and datagrams are handed to it instead
//  of being dropped. With no tap installed the receive path is byte-for-byte
//  what it always was: count, discard, re-arm.
//
//  Explicitly nonisolated: the project defaults to MainActor isolation, but the
//  Network framework delivers on its own queue, and hopping to the main actor
//  to discard bytes would be pure waste.
//

import Foundation
import Network

nonisolated public enum LiveViewSize: String, Sendable, CaseIterable {
    /// Smallest first. When nobody is watching, smallest is always right.
    case qvga, vga, low, standard, fine

    public var label: String {
        switch self {
        case .qvga: "QVGA"
        case .vga: "VGA"
        case .low: "Low"
        case .standard: "Standard"
        case .fine: "Fine"
        }
    }
}

nonisolated public final class StreamSink: @unchecked Sendable {

    /// Receives raw datagrams on the sink's network queue. Must not block.
    public typealias FrameTap = @Sendable (Data) -> Void

    public let port: UInt16

    private let queue = DispatchQueue(label: "lumix.stream.sink", qos: .utility)
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var _datagrams = 0
    private var _bytes = 0
    private var tap: FrameTap?

    public init(port: UInt16 = 49199) {
        self.port = port
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return listener != nil
    }

    /// Counters, for the developer log only.
    public var stats: (datagrams: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_datagrams, _bytes)
    }

    /// Installs (or with nil, removes) the live-monitor frame tap. Only the
    /// Live Monitor screen does this, and only while it is visible.
    public func setFrameTap(_ tap: FrameTap?) {
        lock.lock()
        self.tap = tap
        lock.unlock()
    }

    /// Bind BEFORE asking the camera to stream, so the first datagrams are not
    /// answered with ICMP port-unreachable.
    public func start() throws {
        lock.lock()
        let alreadyRunning = listener != nil
        lock.unlock()
        guard !alreadyRunning else { return }

        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LumixError.transport("bad stream port \(port)")
        }

        let listener = try NWListener(using: params, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.lock.lock()
            self.connections.append(connection)
            self.lock.unlock()
            self.drain(connection)
        }
        listener.start(queue: queue)

        lock.lock()
        self.listener = listener
        lock.unlock()
        logInfo(.session, "stream sink listening on udp/\(port) (frames discarded)")
    }

    public func stop() {
        lock.lock()
        let l = listener
        let conns = connections
        listener = nil
        connections = []
        lock.unlock()

        l?.cancel()
        conns.forEach { $0.cancel() }
        logInfo(.session, "stream sink closed")
    }

    /// Read and discard — or, while the monitor is open, forward to its tap.
    /// Nonisolated so it can recurse straight from the Network framework's
    /// callback without hopping actors.
    private func drain(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                self._datagrams += 1
                self._bytes += data.count
                let tap = self.tap
                self.lock.unlock()
                tap?(data)
            }
            if error == nil {
                self.drain(connection)
            }
        }
    }
}
