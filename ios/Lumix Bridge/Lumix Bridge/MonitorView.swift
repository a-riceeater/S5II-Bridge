//
//  MonitorView.swift
//  Lumix Bridge
//
//  Full-screen live monitor: camera feed, exposure settings, telemetry, record.
//
//  Everything that costs anything (stream decode, the 1 Hz watchdog, a larger
//  live-view size on the camera) starts in `activate()` when this appears with
//  the app in the foreground and stops in `deactivate()` when it disappears or
//  the app leaves the foreground. The main screen pays nothing for this
//  screen existing.
//

import SwiftUI
import UIKit

struct MonitorView: View {
    @Environment(BridgeModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var vSize

    @State private var editing: SettingKey?
    @State private var chromeHidden = false

    private var monitor: LiveMonitor { model.monitor }
    private var isLandscape: Bool { vSize == .compact }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            FeedView(monitor: monitor) { point in
                monitor.focus(at: point)
            } onToggleChrome: {
                withAnimation(.smooth(duration: 0.25)) { chromeHidden.toggle() }
            }
            .ignoresSafeArea()

            if let message = monitor.feedStatus.message ?? disconnectedMessage {
                StatusOverlay(message: message, waiting: monitor.feedStatus == .waiting)
            }

            if !chromeHidden {
                chrome
                    .transition(.opacity)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            if scenePhase == .active { start() }
        }
        .onDisappear { stop() }
        .onChange(of: model.settingsAvailable) { _, available in
            if !available { withAnimation(.smooth(duration: 0.25)) { editing = nil } }
        }
        .onChange(of: scenePhase) { _, phase in
            // .inactive (Control Center, a notification) keeps running: the
            // feed is still on screen, and bouncing liveviewsize for a glance
            // would cost two camera round-trips for nothing.
            switch phase {
            case .active: start()
            case .background: stop()
            default: break
            }
        }
    }

    private var disconnectedMessage: String? {
        model.phase.isReady ? nil : "Camera \(model.phase.label.lowercased()). The feed resumes when it reconnects."
    }

    private func start() {
        monitor.activate()
        UIApplication.shared.isIdleTimerDisabled = true   // it's a monitor
        if model.settings.fetchedAt == nil, model.settingsAvailable { model.loadSettings() }
    }

    private func stop() {
        monitor.deactivate()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - Chrome

    @ViewBuilder
    private var chrome: some View {
        if isLandscape {
            HStack(spacing: 12) {
                VStack(spacing: 12) {
                    TopBar(onClose: { dismiss() })
                    Spacer()
                    bottomLeft
                    dialPanel
                    SettingsStrip(editing: $editing)
                }
                SideControls(recordFirst: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } else {
            VStack(spacing: 12) {
                TopBar(onClose: { dismiss() })
                Spacer()
                bottomLeft
                dialPanel
                SettingsStrip(editing: $editing)
                SideControls(recordFirst: false)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    /// The dial for whichever chip is selected, right above the strip so the
    /// feed stays visible while you scrub.
    @ViewBuilder
    private var dialPanel: some View {
        if let key = editing {
            SettingDial(key: key)
                .id(key)   // fresh scroll position per setting
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 4)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: 560)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var bottomLeft: some View {
        HStack(alignment: .bottom, spacing: 10) {
            if monitor.showHistogram {
                HistogramView(bins: monitor.histogram)
                    .frame(width: 128, height: 56)
                    .padding(8)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            AudioMeterView(levels: nil)
            Spacer()
            if let msg = monitor.controlMessage {
                Text(msg)
                    .font(.caption)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                    .frame(maxWidth: 280, alignment: .trailing)
                    .transition(.opacity)
            }
        }
        .animation(.smooth, value: monitor.controlMessage)
    }
}

// MARK: - Feed

private struct FeedView: View {
    let monitor: LiveMonitor
    let onFocus: (CGPoint) -> Void
    let onToggleChrome: () -> Void

    var body: some View {
        GeometryReader { geo in
            let aspect = monitor.frameSize.map { $0.width / max($0.height, 1) } ?? (3.0 / 2.0)
            let fit = fitted(aspect: aspect, in: geo.size)

            ZStack {
                if let frame = monitor.frame {
                    Image(decorative: frame, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: fit.width, height: fit.height)
                } else {
                    Rectangle()
                        .fill(Color.white.opacity(0.04))
                        .frame(width: fit.width, height: fit.height)
                }

                GuidesOverlay(monitor: monitor)
                    .frame(width: fit.width, height: fit.height)
                    .allowsHitTesting(false)

                if let p = monitor.focusPoint {
                    FocusSquare()
                        .id("\(p.x),\(p.y)")   // replay the animation per tap
                        .position(x: p.x * fit.width, y: p.y * fit.height)
                        .frame(width: fit.width, height: fit.height)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: fit.width, height: fit.height)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { onToggleChrome() }
            .onTapGesture { location in
                onFocus(CGPoint(x: location.x / fit.width, y: location.y / fit.height))
            }
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }

    private func fitted(aspect: CGFloat, in size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        return size.width / size.height > aspect
            ? CGSize(width: size.height * aspect, height: size.height)
            : CGSize(width: size.width, height: size.width / aspect)
    }
}

private struct GuidesOverlay: View {
    let monitor: LiveMonitor

    var body: some View {
        Canvas { ctx, size in
            let line = GraphicsContext.Shading.color(.white.opacity(0.45))

            if let ratio = monitor.guide.ratio {
                let inner = Self.inset(ratio: ratio, in: size)
                var mask = Path(CGRect(origin: .zero, size: size))
                mask.addRect(inner)
                ctx.fill(mask, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                ctx.stroke(Path(inner), with: line, lineWidth: 1)
            }

            if monitor.showGrid {
                var grid = Path()
                for i in 1...2 {
                    let x = size.width * CGFloat(i) / 3, y = size.height * CGFloat(i) / 3
                    grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height))
                    grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                ctx.stroke(grid, with: .color(.white.opacity(0.3)), lineWidth: 0.75)
            }

            if monitor.showCenter {
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                var cross = Path()
                cross.move(to: CGPoint(x: c.x - 12, y: c.y)); cross.addLine(to: CGPoint(x: c.x + 12, y: c.y))
                cross.move(to: CGPoint(x: c.x, y: c.y - 12)); cross.addLine(to: CGPoint(x: c.x, y: c.y + 12))
                ctx.stroke(cross, with: line, lineWidth: 1.5)
            }
        }
    }

    static func inset(ratio: CGFloat, in size: CGSize) -> CGRect {
        let current = size.width / max(size.height, 1)
        if current > ratio {
            let w = size.height * ratio
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        }
        let h = size.width / ratio
        return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
    }
}

private struct FocusSquare: View {
    @State private var appeared = false
    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 64, height: 64)
            .scaleEffect(appeared ? 1 : 1.4)
            .opacity(appeared ? 1 : 0)
            .onAppear { withAnimation(.snappy(duration: 0.25)) { appeared = true } }
    }
}

private struct StatusOverlay: View {
    let message: String
    let waiting: Bool

    var body: some View {
        VStack(spacing: 10) {
            if waiting { ProgressView().tint(.white) }
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: 320)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .allowsHitTesting(false)
    }
}

// MARK: - Top bar

private struct TopBar: View {
    @Environment(BridgeModel.self) private var model
    let onClose: () -> Void

    private var monitor: LiveMonitor { model.monitor }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Close monitor")

                RecIndicator()

                Spacer(minLength: 0)

                HStack(spacing: 12) {
                    stat("battery.100", model.state?.battery ?? "—")
                    stat("clock", model.state?.remainingTimeString ?? "—")
                    if let t = model.state?.temperature, t != "low", t != "?" {
                        stat("thermometer.medium", t)
                    }
                    stat("dot.radiowaves.up.forward", feedLabel)
                }
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(height: 40)
                .glassEffect(.regular, in: Capsule())

                OverlayMenu()
            }
        }
    }

    private var feedLabel: String {
        let rate = monitor.kbps >= 1000
            ? String(format: "%.1f Mb/s", monitor.kbps / 1000)
            : "\(Int(monitor.kbps)) kb/s"
        guard let s = monitor.frameSize else { return monitor.kbps > 0 ? rate : "—" }
        return "\(Int(s.width))×\(Int(s.height)) · \(Int(monitor.fps)) fps · \(rate)"
    }

    private func stat(_ symbol: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(value).lineLimit(1)
        }
    }
}

private struct RecIndicator: View {
    @Environment(BridgeModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.isRecording ? Color.red : Color.secondary)
                .frame(width: 8, height: 8)
            if model.isRecording, let since = model.recordingSince {
                TimelineView(.periodic(from: since, by: 1)) { ctx in
                    Text(RecordingClock.string(from: since, to: ctx.date))
                        .monospacedDigit()
                }
            } else {
                Text(model.phase.isReady ? "STBY" : model.phase.label)
            }
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 12)
        .frame(height: 40)
        .glassEffect(model.isRecording ? .regular.tint(.red.opacity(0.35)) : .regular, in: Capsule())
        .animation(.smooth, value: model.isRecording)
    }
}

private struct OverlayMenu: View {
    @Environment(BridgeModel.self) private var model

    var body: some View {
        @Bindable var monitor = model.monitor
        Menu {
            Section("Overlays") {
                Toggle("Grid", systemImage: "grid", isOn: $monitor.showGrid)
                Toggle("Center mark", systemImage: "plus", isOn: $monitor.showCenter)
                Toggle("Histogram", systemImage: "chart.bar.fill", isOn: $monitor.showHistogram)
                Picker("Frame guide", systemImage: "rectangle.dashed", selection: $monitor.guide) {
                    ForEach(LiveMonitor.FrameGuide.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Section {
                Picker("Feed quality", systemImage: "rectangle.stack", selection: $monitor.quality) {
                    ForEach(LiveViewSize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
                Toggle("Keep quality ready", systemImage: "bolt.horizontal", isOn: $monitor.keepQualityReady)
            } footer: {
                Text(monitor.keepQualityReady
                     ? "The camera streams at this quality all session, so opening mid-take is sharp. Uses more Wi-Fi."
                     : "Changes apply when the camera is idle. Back to the smallest size when you close the monitor.")
            }
            Section("On camera — not yet supported") {
                Toggle("Focus peaking", isOn: Binding(
                    get: { monitor.focusPeaking }, set: { _ in monitor.toggleFocusPeaking() }))
                Toggle("Zebras", isOn: Binding(
                    get: { monitor.zebras }, set: { _ in monitor.toggleZebras() }))
            }
        } label: {
            Image(systemName: "square.on.square.dashed")
                .font(.body.weight(.semibold))
                .frame(width: 40, height: 40)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Overlays")
    }
}

// MARK: - Settings strip

private struct SettingsStrip: View {
    @Environment(BridgeModel.self) private var model
    @Binding var editing: SettingKey?

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(SettingKey.allCases, id: \.self) { key in
                    chip(key)
                }
            }
        }
        .overlay(alignment: .top) {
            if let reason = model.settingsUnavailableReason, model.phase.isReady {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .offset(y: -18)
            }
        }
    }

    private func chip(_ key: SettingKey) -> some View {
        let enabled = model.settingsAvailable && !model.choices(for: key).isEmpty
        let selected = editing == key
        return Button {
            withAnimation(.smooth(duration: 0.25)) {
                editing = selected ? nil : key
            }
        } label: {
            VStack(spacing: 2) {
                Text(short(key))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(selected ? Color.yellow : Color.secondary)
                Text(model.displayLabel(key))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .glassEffect(selected ? .regular.tint(.yellow.opacity(0.25)).interactive() : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func short(_ key: SettingKey) -> String {
        switch key {
        case .shutter: "SHUTTER"
        case .aperture: "IRIS"
        case .iso: "ISO"
        case .exposure: "EV"
        case .whiteBalance: "WB"
        }
    }
}

// MARK: - Side controls (record, AF, zoom)

private struct SideControls: View {
    @Environment(BridgeModel.self) private var model
    let recordFirst: Bool

    private var monitor: LiveMonitor { model.monitor }

    var body: some View {
        let layout = recordFirst
            ? AnyLayout(VStackLayout(spacing: 14))
            : AnyLayout(HStackLayout(spacing: 14))

        GlassEffectContainer(spacing: 10) {
            // Two controls either side of the shutter, so it sits dead centre.
            layout {
                Spacer(minLength: 0)
                smallButton("W", label: "Zoom out") { monitor.zoom(.wide) }
                smallButton("T", label: "Zoom in") { monitor.zoom(.tele) }
                Spacer(minLength: 0)
                RecordButtonSmall()
                Spacer(minLength: 0)
                smallButton("AF", label: "Autofocus") { monitor.oneShotAF() }
                Color.clear.frame(width: 44, height: 44)
                Spacer(minLength: 0)
            }
        }
    }

    private func smallButton(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.bold))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .disabled(!model.phase.isReady)
        .accessibilityLabel(label)
    }
}

private struct RecordButtonSmall: View {
    @Environment(BridgeModel.self) private var model

    var body: some View {
        Button { model.toggleRecording() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: model.isRecording ? 8 : 26, style: .continuous)
                    .fill(model.canRecord ? Color.red : Color.gray)
                    .frame(width: model.isRecording ? 28 : 52, height: model.isRecording ? 28 : 52)
                if model.isTransitioning { ProgressView().tint(.white) }
            }
            .frame(width: 72, height: 72)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(model.isRecording ? .red.opacity(0.35) : .clear).interactive(),
                     in: Circle())
        .disabled(!model.canRecord)
        .animation(.bouncy(duration: 0.3), value: model.isRecording)
        .accessibilityLabel(model.isRecording ? "Stop recording" : "Start recording")
    }
}

// MARK: - Histogram / audio

private struct HistogramView: View {
    let bins: [Float]?

    var body: some View {
        Canvas { ctx, size in
            guard let bins, !bins.isEmpty else { return }
            let w = size.width / CGFloat(bins.count)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            for (i, v) in bins.enumerated() {
                path.addLine(to: CGPoint(x: CGFloat(i) * w, y: size.height * (1 - CGFloat(v))))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            ctx.fill(path, with: .color(.white.opacity(0.75)))
        }
        .overlay {
            if bins == nil {
                Text("Histogram").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }
}

/// Placeholder: the S5II's audio-level source is unknown (see MonitorFeature).
/// Once MonitorControlBackend.audioLevels returns real values, poll it from
/// LiveMonitor while active and pass them in here.
private struct AudioMeterView: View {
    let levels: (left: Float, right: Float)?

    var body: some View {
        HStack(spacing: 3) {
            bar(levels?.left)
            bar(levels?.right)
        }
        .frame(width: 22, height: 56)
        .padding(8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(levels == nil ? 0.5 : 1)
        .accessibilityLabel(levels == nil ? "Audio levels unavailable" : "Audio levels")
    }

    private func bar(_ v: Float?) -> some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Rectangle()
                    .fill(Color.green)
                    .frame(height: geo.size.height * CGFloat(v ?? 0))
            }
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 2))
        }
    }
}

// MARK: - Clock

enum RecordingClock {
    static func string(from start: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, sec)
            : String(format: "%02d:%02d", m, sec)
    }
}

#Preview {
    MonitorView().environment(BridgeModel())
}
