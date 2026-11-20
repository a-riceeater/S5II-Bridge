//
//  ContentView.swift
//  Lumix Bridge
//
//  The shutter screen. Deliberately plain: a flat background, one status card,
//  the record button, one telemetry strip. Liquid Glass is used only for
//  controls and the few surfaces that float above the background.
//
//  The Live Monitor is a separate full-screen view. Nothing it does runs while
//  this screen is showing.
//

import SwiftUI

struct ContentView: View {
    @Environment(BridgeModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    @State private var showLogs = false
    @State private var showSettings = false
    @State private var showExposure = false
    @State private var showMonitor = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                StatusCard()
                Spacer(minLength: 0)
                RecordButton()
                Spacer(minLength: 0)
                TelemetryStrip()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            .navigationTitle("Lumix Bridge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showExposure = true } label: {
                        Label("Exposure", systemImage: "camera.aperture")
                    }
                    .disabled(!model.canRecord)
                    Button { showLogs = true } label: {
                        Label("Developer log", systemImage: "terminal")
                    }
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button { showMonitor = true } label: {
                        Label("Live Monitor", systemImage: "play.rectangle")
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 6)
                    }
                    .disabled(!model.canRecord)
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
            }
            .sheet(isPresented: $showLogs) { DevLogView() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showExposure) { CameraSettingsView() }
            .fullScreenCover(isPresented: $showMonitor) { MonitorView() }
        }
        .onChange(of: scenePhase) { _, phase in
            model.handleScenePhase(phase)
        }
        .task {
            if model.shouldAutoConnect { model.connect() }
        }
    }
}

// MARK: - Record button

private struct RecordButton: View {
    @Environment(BridgeModel.self) private var model

    private var enabled: Bool { model.canRecord }

    var body: some View {
        VStack(spacing: 20) {
            Button {
                model.toggleRecording()
            } label: {
                ZStack {
                    // Circle -> rounded square is the universal "rolling" affordance.
                    RoundedRectangle(cornerRadius: model.isRecording ? 28 : 84,
                                     style: .continuous)
                        .fill(enabled ? Color.red : Color.gray.opacity(0.6))
                        .frame(width: model.isRecording ? 88 : 168,
                               height: model.isRecording ? 88 : 168)

                    if model.isTransitioning {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                    }
                }
                .frame(width: 216, height: 216)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .glassEffect(
                .regular.tint(model.isRecording ? .red.opacity(0.3) : .clear).interactive(),
                in: Circle()
            )
            .animation(.bouncy(duration: 0.35), value: model.isRecording)
            .animation(.smooth, value: enabled)
            .accessibilityLabel(model.isRecording ? "Stop recording" : "Start recording")

            caption
                .font(.subheadline.weight(.medium))
                .foregroundStyle(model.isRecording ? Color.red : .secondary)
                .monospacedDigit()
                .contentTransition(.opacity)
        }
    }

    @ViewBuilder
    private var caption: some View {
        if !enabled {
            Text(model.phase.label)
        } else if model.isTransitioning && !model.isRecording {
            Text("Stopping…")
        } else if model.isRecording, let since = model.recordingSince {
            // 1 Hz, and only exists while rolling.
            TimelineView(.periodic(from: since, by: 1)) { ctx in
                Text("REC  \(RecordingClock.string(from: since, to: ctx.date))")
            }
        } else {
            Text("Tap to record")
        }
    }
}

// MARK: - Status

private struct StatusCard: View {
    @Environment(BridgeModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                Text(model.camera?.friendlyName ?? "No camera")
                    .font(.headline)
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
            }

            Text(model.statusLine)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if hasActions {
                HStack(spacing: 8) {
                    if needsAction {
                        Button("Retry") { model.reconnect() }
                            .buttonStyle(.glassProminent)
                    }
                    // "Give me my camera back": a Lumix under remote control
                    // disables its physical buttons, so releasing needs to be
                    // one obvious tap rather than buried in Settings.
                    if model.phase.isReady {
                        Button("Release camera") { model.disconnect() }
                            .buttonStyle(.glass)
                    }
                    if model.userDisconnected {
                        Button("Connect") { model.connect() }
                            .buttonStyle(.glassProminent)
                    }
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var isBusy: Bool {
        switch model.phase {
        case .searching, .connecting: true
        default: false
        }
    }

    private var needsAction: Bool {
        switch model.phase {
        case .refused, .failed: true
        // After an explicit release, "Connect" is the one action — not both.
        case .disconnected: !model.userDisconnected
        default: false
        }
    }

    private var hasActions: Bool {
        needsAction || model.phase.isReady || model.userDisconnected
    }

    private var dotColor: Color {
        switch model.phase {
        case .ready: model.isRecording ? .red : .green
        case .searching, .connecting: .yellow
        case .refused, .failed: .orange
        case .disconnected: .gray
        }
    }
}

// MARK: - Telemetry

private struct TelemetryStrip: View {
    @Environment(BridgeModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            item("battery.100", model.state?.battery ?? "—", "Battery")
            Divider().frame(height: 32)
            item("clock", model.state?.remainingTimeString ?? "—", "Remaining")
            Divider().frame(height: 32)
            item("sdcard", sdLabel, "Card")
        }
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var sdLabel: String {
        switch model.state?.sdCardStatus {
        case "write_enable": "OK"
        case .none: "—"
        case .some(let s): s
        }
    }

    private func item(_ symbol: String, _ value: String, _ label: String) -> some View {
        VStack(spacing: 3) {
            Label(value, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .labelStyle(.titleAndIcon)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    ContentView()
        .environment(BridgeModel())
}
