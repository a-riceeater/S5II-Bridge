//
//  LiveMonitor.swift
//  Lumix Bridge
//
//  State for the Live Monitor screen.
//
//  Isolation from the shutter path is the whole design:
//
//  - This is a SEPARATE @Observable from BridgeModel. Frames land here at up to
//    30 fps; nothing on the main screen observes this object, so the main
//    screen never re-renders because of them.
//  - Nothing here runs unless the monitor is on screen AND the app is active.
//    `activate()` installs the stream tap and decoder; `deactivate()` removes
//    both and frees the last frame. Inactive cost: zero.
//  - It adds NO requests to the session. The stream is already running (it's
//    what holds record mode). The only camera traffic the monitor causes is
//    one `setsetting liveviewsize` on open and one on close, and those are
//    gated by BridgeModel so they never land mid-take.
//

import SwiftUI
import Observation

@MainActor
@Observable
final class LiveMonitor {

    // MARK: - Feed

    private(set) var isActive = false
    private(set) var frame: CGImage?
    private(set) var histogram: [Float]?
    private(set) var fps: Double = 0
    /// Stream throughput over the last second, in kbit/s. Measured from the
    /// sink's byte counter, so it includes frames the decoder dropped.
    private(set) var kbps: Double = 0
    private(set) var feedStatus: FeedStatus = .idle

    enum FeedStatus: Equatable {
        case idle
        /// Waiting for the first frame.
        case waiting
        case live
        /// Datagrams are arriving but none decode — the framing assumption in
        /// LiveViewDecoder is wrong for this body.
        case undecodable
        /// Nothing arriving at all.
        case stalled

        var message: String? {
            switch self {
            case .idle, .live: nil
            case .waiting: "Waiting for live view…"
            case .undecodable: "Receiving the stream, but frames don't decode yet. The S5II's live-view packet format is unconfirmed — the developer log has a hex dump of the first packet."
            case .stalled: "No live-view data is arriving."
            }
        }
    }

    var frameSize: CGSize? { frame.map { CGSize(width: $0.width, height: $0.height) } }

    // MARK: - Options (persisted, client-side — no camera traffic)

    var quality: LiveViewSize {
        didSet {
            defaults.set(quality.rawValue, forKey: Keys.quality)
            if isActive || keepQualityReady { onQualityChange?() }
        }
    }

    /// Opt-in: hold the camera at `quality` even while the monitor is closed,
    /// so opening it mid-take shows full quality straight away.
    ///
    /// Exists because `liveviewsize` is never changed mid-take (untested — see
    /// ARCHITECTURE.md → "Open test: liveviewsize during a take"). The cost:
    /// the camera streams at the larger size the whole session. Frames are
    /// still discarded undecoded while the monitor is closed, so the phone's
    /// CPU is unaffected — only Wi-Fi airtime goes up.
    var keepQualityReady: Bool {
        didSet {
            defaults.set(keepQualityReady, forKey: Keys.keepReady)
            onQualityChange?()
        }
    }
    var showGrid: Bool { didSet { defaults.set(showGrid, forKey: Keys.grid) } }
    var showCenter: Bool { didSet { defaults.set(showCenter, forKey: Keys.center) } }
    var guide: FrameGuide { didSet { defaults.set(guide.rawValue, forKey: Keys.guide) } }
    var showHistogram: Bool {
        didSet {
            defaults.set(showHistogram, forKey: Keys.histogram)
            decoder?.setHistogramEnabled(showHistogram)
            if !showHistogram { histogram = nil }
        }
    }

    enum FrameGuide: String, CaseIterable, Identifiable {
        case off, scope = "2.39", flat = "1.85", vertical = "9:16", square = "1:1", portrait = "4:5"
        var id: String { rawValue }
        var label: String { self == .off ? "Off" : rawValue + (self == .scope || self == .flat ? ":1" : "") }
        /// width / height
        var ratio: CGFloat? {
            switch self {
            case .off: nil
            case .scope: 2.39
            case .flat: 1.85
            case .vertical: 9.0 / 16.0
            case .square: 1
            case .portrait: 4.0 / 5.0
            }
        }
    }

    // MARK: - Camera-side controls (placeholder backend for now)

    let controls: any MonitorControlBackend
    private(set) var focusPoint: CGPoint?
    private(set) var controlMessage: String?
    var focusPeaking = false
    var zebras = false

    // MARK: - Wiring

    private let sink: StreamSink
    private var decoder: LiveViewDecoder?
    private var watchdog: Task<Void, Never>?
    /// BridgeModel installs this to push the new size to the camera safely.
    var onQualityChange: (() -> Void)?
    var onActiveChange: ((Bool) -> Void)?

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let quality = "monitor.quality"
        static let grid = "monitor.grid"
        static let center = "monitor.center"
        static let guide = "monitor.guide"
        static let histogram = "monitor.histogram"
        static let keepReady = "monitor.keepQualityReady"
    }

    init(sink: StreamSink, controls: any MonitorControlBackend = PlaceholderMonitorBackend()) {
        self.sink = sink
        self.controls = controls
        let d = UserDefaults.standard
        self.quality = LiveViewSize(rawValue: d.string(forKey: Keys.quality) ?? "") ?? .vga
        self.showGrid = d.object(forKey: Keys.grid) as? Bool ?? false
        self.showCenter = d.object(forKey: Keys.center) as? Bool ?? false
        self.guide = FrameGuide(rawValue: d.string(forKey: Keys.guide) ?? "") ?? .off
        self.showHistogram = d.object(forKey: Keys.histogram) as? Bool ?? false
        self.keepQualityReady = d.object(forKey: Keys.keepReady) as? Bool ?? false
    }

    // MARK: - Lifecycle

    /// Call when the monitor becomes visible with the app in the foreground.
    func activate() {
        guard !isActive else { return }
        isActive = true
        feedStatus = .waiting

        let decoder = LiveViewDecoder(maxFPS: 30) { [weak self] frame in
            guard let monitor = self else { return }
            Task { @MainActor in monitor.receive(frame) }
        }
        decoder.setHistogramEnabled(showHistogram)
        self.decoder = decoder
        sink.setFrameTap { data in decoder.submit(data) }

        startWatchdog()
        onActiveChange?(true)
        logInfo(.app, "live monitor on (\(quality.rawValue))")
    }

    /// Call on disappear AND on leaving the foreground. Returns the stream sink
    /// to discard-only and releases the frame buffer.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        sink.setFrameTap(nil)
        decoder = nil
        watchdog?.cancel()
        watchdog = nil
        frame = nil
        histogram = nil
        fps = 0
        kbps = 0
        focusPoint = nil
        feedStatus = .idle
        frameTimes.removeAll()
        onActiveChange?(false)
        logInfo(.app, "live monitor off")
    }

    // MARK: - Frames

    private var frameTimes: [CFAbsoluteTime] = []
    private var lastFrameAt: CFAbsoluteTime = 0

    private func receive(_ f: LiveFrame) {
        guard isActive else { return }   // a frame can land just after deactivate
        frame = f.image
        if let h = f.histogram { histogram = h }
        if feedStatus != .live { feedStatus = .live }

        let now = CFAbsoluteTimeGetCurrent()
        lastFrameAt = now
        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > 1 }
    }

    /// 1 Hz, only while active: updates the fps readout and notices a dead or
    /// undecodable feed. Reads local counters only — no network.
    private func startWatchdog() {
        watchdog?.cancel()
        var lastDatagrams = sink.stats.datagrams
        var lastBytes = sink.stats.bytes
        var lastTick = CFAbsoluteTimeGetCurrent()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isActive else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.frameTimes.removeAll { now - $0 > 1 }
                self.fps = Double(self.frameTimes.count)

                let stats = self.sink.stats
                let arriving = stats.datagrams > lastDatagrams
                lastDatagrams = stats.datagrams
                let dt = max(now - lastTick, 0.001)
                self.kbps = Double(stats.bytes - lastBytes) * 8 / 1000 / dt
                lastBytes = stats.bytes
                lastTick = now

                if now - self.lastFrameAt > 2 {
                    let undecodable = (self.decoder?.stats.undecodable ?? 0) > 0
                    self.feedStatus = arriving
                        ? (undecodable ? .undecodable : .waiting)
                        : .stalled
                }
            }
        }
    }

    // MARK: - Controls

    /// `point` normalised 0...1 within the displayed frame.
    func focus(at point: CGPoint) {
        focusPoint = point
        run { try await $0.focus(at: point) }
    }

    func oneShotAF() { run { try await $0.oneShotAF() } }
    func zoom(_ d: ZoomDirection) { run { try await $0.zoom(d) } }

    func toggleFocusPeaking() {
        focusPeaking.toggle()
        let on = focusPeaking
        run(revert: { $0.focusPeaking = !on }) { try await $0.setFocusPeaking(on) }
    }

    func toggleZebras() {
        zebras.toggle()
        let on = zebras
        run(revert: { $0.zebras = !on }) { try await $0.setZebras(on) }
    }

    private var messageTask: Task<Void, Never>?

    private func run(revert: ((LiveMonitor) -> Void)? = nil,
                     _ op: @escaping @Sendable (any MonitorControlBackend) async throws -> Void) {
        let backend = controls
        Task {
            do {
                try await op(backend)
            } catch {
                revert?(self)
                flash(error.localizedDescription)
            }
        }
    }

    private func flash(_ message: String) {
        controlMessage = message
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            controlMessage = nil
        }
    }
}
