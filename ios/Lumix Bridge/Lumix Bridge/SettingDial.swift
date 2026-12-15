//
//  SettingDial.swift
//  Lumix Bridge
//
//  A horizontal scrub ruler for one exposure setting, like the dial on a
//  camera body: drag or flick to move through the values, a detent (and a
//  haptic tick) per value, full stops labelled. The value is written to the
//  camera once, when the ruler comes to rest, not on every detent.
//
//  Built on a snapping horizontal ScrollView, so momentum, rubber-banding and
//  sharing touches with a vertical ScrollView all come from the system.
//

import SwiftUI

struct SettingDial: View {
    @Environment(BridgeModel.self) private var model
    let key: SettingKey

    /// Index of the value under the centre line. Moves while scrubbing.
    @State private var centered: Int?
    @State private var phase: ScrollPhase = .idle

    private var choices: [String] { model.choices(for: key) }

    /// Index of the value the camera has (or is being sent).
    private var committed: Int? {
        DialScale.index(of: model.displayRaw(key), in: choices, key: key)
    }

    private var enabled: Bool { model.settingsAvailable && !choices.isEmpty }

    var body: some View {
        VStack(spacing: 6) {
            header
            ruler
                .frame(height: 46)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.4)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: key.symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
            Text(key.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(liveLabel)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.15), value: liveLabel)
        }
    }

    /// What's under the centre line while scrubbing, else the camera's value.
    private var liveLabel: String {
        if phase != .idle, let i = centered, choices.indices.contains(i) {
            return SettingFormat.label(for: key, raw: choices[i])
        }
        return model.displayLabel(key)
    }

    // MARK: Ruler

    private var ruler: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let firstW = choices.first.map { DialScale.width(for: $0, key: key) } ?? 0
            let lastW = choices.last.map { DialScale.width(for: $0, key: key) } ?? 0

            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(choices.indices, id: \.self) { i in
                        tick(i)
                            .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
            .scrollPosition(id: $centered, anchor: .center)
            // Let the first and last values reach the centre line.
            .contentMargins(.leading, max(0, (w - firstW) / 2), for: .scrollContent)
            .contentMargins(.trailing, max(0, (w - lastW) / 2), for: .scrollContent)
            .onScrollPhaseChange { _, new in
                phase = new
                if new == .idle { commit() }
            }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.18),
                        .init(color: .black, location: 0.82),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing)
            }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(Color.yellow)
                    .frame(width: 3, height: 22)
                    .allowsHitTesting(false)
            }
        }
        .sensoryFeedback(.selection, trigger: centered) { _, _ in
            // Detents under the finger only, not when the dial follows the camera.
            model.hapticsEnabled && (phase == .interacting || phase == .decelerating)
        }
        .onAppear { centered = committed }
        .onChange(of: committed) { _, new in
            // The camera moved (or a refresh landed); follow it unless the
            // user has the dial in hand.
            guard phase == .idle, new != centered else { return }
            withAnimation(.snappy) { centered = new }
        }
        .onChange(of: choices) { _, _ in centered = committed }
        .accessibilityElement()
        .accessibilityLabel(key.title)
        .accessibilityValue(model.displayLabel(key))
        .accessibilityAdjustableAction { direction in
            guard enabled, let base = committed ?? centered else { return }
            let next = direction == .increment ? base + 1 : base - 1
            guard choices.indices.contains(next) else { return }
            centered = next
            model.apply(key, value: choices[next])
        }
    }

    private func tick(_ i: Int) -> some View {
        let raw = choices[i]
        let major = DialScale.isMajor(raw, key: key)
        let selected = i == centered
        return VStack(spacing: 4) {
            Capsule()
                .fill(selected ? Color.yellow : Color.primary.opacity(major ? 0.7 : 0.3))
                .frame(width: major ? 2 : 1.5, height: major ? 16 : 9)
                .frame(height: 16, alignment: .top)
            if major {
                Text(DialScale.tickLabel(raw, key: key))
                    .font(.caption2.weight(selected ? .bold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(selected ? Color.yellow : Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.top, 2)
        .frame(width: DialScale.width(for: raw, key: key), alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }

    private func commit() {
        guard let i = centered, choices.indices.contains(i), i != committed else { return }
        model.apply(key, value: choices[i])
    }
}

// MARK: - Scale

/// How each setting lays out on the ruler.
enum DialScale {

    /// Width of one detent. Thirds-of-a-stop scales are tight so a flick
    /// covers a few stops; white balance presets are wide enough to name.
    static func width(for raw: String, key: SettingKey) -> CGFloat {
        switch key {
        case .whiteBalance: 76
        case .iso where raw == "auto": 44
        default: 18
        }
    }

    /// Long ticks with a label: full stops, whole EV, every WB preset.
    static func isMajor(_ raw: String, key: SettingKey) -> Bool {
        switch key {
        case .shutter, .aperture:
            // A stop is 256 in both encodings; thirds sit ±85 off it.
            guard let n = SettingFormat.numerator(raw) else { return true }
            let r = ((n % 256) + 256) % 256
            return min(r, 256 - r) < 43
        case .iso:
            guard let v = Double(raw), v > 0 else { return true }   // AUTO
            let stops = log2(v / 100)
            return abs(stops - stops.rounded()) < 0.05
        case .exposure:
            let v = evValue(raw)
            return abs(v - v.rounded()) < 0.01
        case .whiteBalance:
            return true
        }
    }

    static func tickLabel(_ raw: String, key: SettingKey) -> String {
        switch key {
        case .exposure:
            let v = Int(evValue(raw).rounded())
            return v > 0 ? "+\(v)" : "\(v)"
        default:
            return SettingFormat.label(for: key, raw: raw)
        }
    }

    /// Where the camera's value sits among the choices. Exact match first;
    /// otherwise the nearest, since the camera's shutter and aperture
    /// numerators don't always land exactly on our 1/3-stop grid.
    static func index(of raw: String?, in choices: [String], key: SettingKey) -> Int? {
        guard let raw, !choices.isEmpty else { return nil }
        if let i = choices.firstIndex(of: raw) { return i }
        guard let v = numeric(raw, key: key) else { return nil }
        return choices.indices.min {
            abs((numeric(choices[$0], key: key) ?? .infinity) - v)
                < abs((numeric(choices[$1], key: key) ?? .infinity) - v)
        }
    }

    private static func numeric(_ raw: String, key: SettingKey) -> Double? {
        switch key {
        case .shutter, .aperture: SettingFormat.numerator(raw).map(Double.init)
        case .iso: Double(raw)
        case .exposure: evValue(raw)
        case .whiteBalance: nil
        }
    }

    /// "-8/3" -> -2.667, "+1/3" -> 0.333, "1" -> 1
    static func evValue(_ s: String) -> Double {
        let neg = s.hasPrefix("-")
        let body = s.drop { $0 == "-" || $0 == "+" }
        let parts = body.split(separator: "/").compactMap { Double($0) }
        let v = parts.count == 2 && parts[1] != 0 ? parts[0] / parts[1] : (parts.first ?? 0)
        return neg ? -v : v
    }
}
