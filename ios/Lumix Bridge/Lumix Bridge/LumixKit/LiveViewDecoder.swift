//
//  LiveViewDecoder.swift
//  Lumix Bridge
//
//  Turns stream datagrams into images for the Live Monitor screen.
//
//  ⚠️ UNVERIFIED ON DC-S5M2 fw 3.61. The datagram layout has never been
//  captured from this body (the original test host's firewall dropped all
//  inbound UDP — see LUMIX_S5II_LAN_RECORD_CONTROL.md §4a). Community clients
//  for older Lumix bodies describe each datagram as a short binary header
//  followed by ONE complete JPEG, so this scans for the JPEG SOI marker rather
//  than trusting a fixed header length. If the S5II fragments frames across
//  datagrams, `extractJPEG` is the single place that needs to change.
//
//  The first datagram's header is hex-dumped to the developer log once per
//  activation, so the real layout can be read off a device the first time the
//  camera is in range.
//
//  Performance contract:
//    - Runs entirely on its own serial queue; never touches the main actor
//      except to hand over a finished frame.
//    - Never queues work. If a decode is still running when the next datagram
//      arrives, that datagram is dropped. A slow phone shows a lower frame rate,
//      it never builds a backlog or delays anything else.
//    - Only exists while the monitor is visible. When it is torn down, the
//      stream sink goes back to discarding bytes.
//

import Foundation
import ImageIO
import CoreGraphics

/// A decoded frame. CGImage is immutable, so handing it across threads is safe.
nonisolated public struct LiveFrame: @unchecked Sendable {
    public let image: CGImage
    public let sequence: Int
    public let datagramBytes: Int
    /// 64-bin luma histogram, normalised so the tallest bin is 1. Only computed
    /// when the histogram overlay is on.
    public let histogram: [Float]?
}

nonisolated public final class LiveViewDecoder: @unchecked Sendable {

    public typealias FrameHandler = @Sendable (LiveFrame) -> Void

    private let queue = DispatchQueue(label: "lumix.liveview.decode", qos: .userInitiated)
    private let lock = NSLock()
    private let onFrame: FrameHandler

    // Guarded by `lock`.
    private var busy = false
    private var lastDelivered: CFAbsoluteTime = 0
    private var minInterval: CFTimeInterval
    private var wantsHistogram = false
    private var sequence = 0
    private var dropped = 0
    private var undecodable = 0
    private var dumpedHeader = false

    /// - Parameter maxFPS: hard cap on delivered frames. The camera may send
    ///   more; the rest are dropped before any decode work is done.
    public init(maxFPS: Double = 30, onFrame: @escaping FrameHandler) {
        self.minInterval = 1.0 / max(1, maxFPS)
        self.onFrame = onFrame
    }

    public var stats: (dropped: Int, undecodable: Int) {
        lock.lock(); defer { lock.unlock() }
        return (dropped, undecodable)
    }

    public func setHistogramEnabled(_ on: Bool) {
        lock.lock(); wantsHistogram = on; lock.unlock()
    }

    public func setMaxFPS(_ fps: Double) {
        lock.lock(); minInterval = 1.0 / max(1, fps); lock.unlock()
    }

    /// Called on the stream sink's network queue. Returns immediately.
    public func submit(_ datagram: Data) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if busy || now - lastDelivered < minInterval {
            dropped += 1
            lock.unlock()
            return
        }
        busy = true
        let histogram = wantsHistogram
        let dump = !dumpedHeader
        dumpedHeader = true
        lock.unlock()

        if dump { Self.logHeader(datagram) }

        queue.async { [weak self] in
            guard let self else { return }
            let frame = self.decode(datagram, histogram: histogram)
            self.lock.lock()
            self.busy = false
            if frame != nil { self.lastDelivered = CFAbsoluteTimeGetCurrent() }
            self.lock.unlock()
            if let frame { self.onFrame(frame) }
        }
    }

    // MARK: - Decode

    private func decode(_ datagram: Data, histogram: Bool) -> LiveFrame? {
        guard let jpeg = Self.extractJPEG(from: datagram),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              // Decode here, on this queue — not lazily at first draw on main.
              let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else {
            lock.lock(); undecodable += 1; lock.unlock()
            return nil
        }
        lock.lock()
        sequence += 1
        let seq = sequence
        lock.unlock()
        return LiveFrame(image: image, sequence: seq, datagramBytes: datagram.count,
                         histogram: histogram ? Self.lumaHistogram(image) : nil)
    }

    /// Finds the JPEG inside a datagram: from the first SOI (FF D8 FF) to the
    /// last EOI (FF D9). See the header comment — this is the unverified part.
    static func extractJPEG(from data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 4 else { return nil }
        // Headers on older bodies were well under 1 KB.
        let searchLimit = min(bytes.count - 3, 2048)
        var start: Int?
        for i in 0..<searchLimit where bytes[i] == 0xFF && bytes[i + 1] == 0xD8 && bytes[i + 2] == 0xFF {
            start = i
            break
        }
        guard let s = start else { return nil }
        var end = bytes.count
        var j = bytes.count - 2
        while j > s {
            if bytes[j] == 0xFF && bytes[j + 1] == 0xD9 { end = j + 2; break }
            j -= 1
        }
        return data.subdata(in: data.startIndex + s ..< data.startIndex + end)
    }

    /// Draws the frame into a tiny greyscale bitmap and bins it. ~3k pixels,
    /// so this is negligible next to the JPEG decode itself.
    static func lumaHistogram(_ image: CGImage, bins: Int = 64) -> [Float]? {
        let w = 64, h = 48
        var pixels = [UInt8](repeating: 0, count: w * h)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var counts = [Float](repeating: 0, count: bins)
        for p in pixels { counts[Int(p) * bins / 256] += 1 }
        let peak = counts.max() ?? 1
        return peak > 0 ? counts.map { $0 / peak } : counts
    }

    private static func logHeader(_ data: Data) {
        let prefix = data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
        let soi = extractJPEG(from: data).map { _ in "JPEG found" } ?? "NO JPEG SOI in first 2 KB"
        logInfo(.session, "live view: first datagram \(data.count) bytes — \(soi)",
                detail: "first 64 bytes: \(prefix)")
    }
}
