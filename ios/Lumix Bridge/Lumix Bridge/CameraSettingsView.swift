//
//  CameraSettingsView.swift
//  Lumix Bridge
//
//  Exposure controls. Everything here is on demand: values load when the sheet
//  opens and on an explicit refresh, never on a timer. The keepalive that holds
//  the shutter session is untouched.
//

import SwiftUI

struct CameraSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BridgeModel.self) private var model

    var body: some View {
        NavigationStack {
            Group {
                if let reason = model.settingsUnavailableReason {
                    ContentUnavailableView {
                        Label("Settings unavailable", systemImage: "camera.badge.ellipsis")
                    } description: {
                        Text(reason)
                    } actions: {
                        if !model.isRecording {
                            Button("Try again") { model.loadSettings() }
                                .buttonStyle(.glassProminent)
                        }
                    }
                } else {
                    content
                }
            }
            .navigationTitle("Exposure")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.loadSettings(refreshOptions: true)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isLoadingSettings)
                }
            }
        }
        .task {
            // Only fires when the sheet appears.
            if model.settings.fetchedAt == nil { model.loadSettings() }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let err = model.settingsError {
                    Label(err, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                GlassEffectContainer(spacing: 12) {
                    VStack(spacing: 10) {
                        ForEach(SettingKey.allCases, id: \.self) { key in
                            SettingDial(key: key)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                                .padding(.bottom, 6)
                                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                }

                if let lens = model.settings.lens {
                    Text(lens.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }

                Text("Drag or flick a dial; the camera is set when it comes to rest. Values are read when you open this sheet or tap Refresh. Nothing polls in the background — the connection stays reserved for the shutter.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
            }
            .padding(16)
        }
        .overlay {
            if model.isLoadingSettings && model.settings.fetchedAt == nil {
                ProgressView().controlSize(.large)
            }
        }
    }
}

#Preview {
    CameraSettingsView().environment(BridgeModel())
}
