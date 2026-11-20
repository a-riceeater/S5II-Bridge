//
//  MonitorControls.swift
//  Lumix Bridge
//
//  Live Monitor controls that have NO confirmed wire protocol on DC-S5M2
//  fw 3.61 yet. The UI is built against this protocol; the shipped
//  implementation is a placeholder that sends nothing to the camera.
//
//  Why placeholders rather than best guesses: an unrecognised or ill-timed
//  command can come back `err_busy`, and the session latches a fault on that
//  (see LumixSession.command and §5bis of the protocol doc). Guessing verbs
//  against a real body is how it ends up hard-locked. Each stub below lists
//  the candidate from older Lumix documentation so it can be probed by hand
//  from the developer console first, then wired in here.
//

import Foundation
import CoreGraphics

nonisolated public enum MonitorFeature: String, Sendable, CaseIterable {
    case touchFocus
    case oneShotAF
    case zoom
    case focusPeaking
    case zebras
    case audioLevels

    public var title: String {
        switch self {
        case .touchFocus: "Touch focus"
        case .oneShotAF: "AF"
        case .zoom: "Power zoom"
        case .focusPeaking: "Focus peaking"
        case .zebras: "Zebras"
        case .audioLevels: "Audio levels"
        }
    }

    /// Candidate verbs from older bodies / the capability document. NONE of
    /// these are confirmed on the S5II. Probe from the developer console with
    /// the camera idle before wiring them in.
    public var candidate: String {
        switch self {
        case .touchFocus: "mode=camctrl&type=touch&value=<x>/<y>&value2=on"
        case .oneShotAF: "mode=camcmd&value=oneshot_af"
        case .zoom: "mode=camcmd&value=tele-normal | wide-normal | zoomstop "
            + "(tele-*/wide-* appear in camcmdlist)"
        case .focusPeaking: "unknown — possibly a curmenu item"
        case .zebras: "unknown — possibly a curmenu item"
        case .audioLevels: "unknown — may ride in the stream header"
        }
    }
}

nonisolated public enum ZoomDirection: String, Sendable {
    case tele, wide, stop
}

/// Everything the monitor can ask of the camera beyond exposure settings and
/// the shutter (those go through LumixSession, which is confirmed).
public protocol MonitorControlBackend: Sendable {
    func isSupported(_ feature: MonitorFeature) -> Bool
    /// `point` is normalised 0...1 in the frame, origin top-left.
    func focus(at point: CGPoint) async throws
    func oneShotAF() async throws
    func zoom(_ direction: ZoomDirection) async throws
    func setFocusPeaking(_ on: Bool) async throws
    func setZebras(_ on: Bool) async throws
    /// Left / right levels, 0...1. nil when unavailable.
    func audioLevels() async -> (left: Float, right: Float)?
}

nonisolated public enum MonitorControlError: LocalizedError, Sendable {
    case notImplemented(MonitorFeature)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let f):
            "\(f.title) isn't wired to the camera yet — the protocol for it hasn't been confirmed on the S5II."
        }
    }
}

/// Sends nothing. Logs what was asked so the UI can be exercised end to end.
nonisolated public struct PlaceholderMonitorBackend: MonitorControlBackend {
    public init() {}

    public func isSupported(_ feature: MonitorFeature) -> Bool { false }

    public func focus(at point: CGPoint) async throws {
        try stub(.touchFocus, String(format: "x=%.3f y=%.3f", point.x, point.y))
    }
    public func oneShotAF() async throws { try stub(.oneShotAF) }
    public func zoom(_ direction: ZoomDirection) async throws { try stub(.zoom, direction.rawValue) }
    public func setFocusPeaking(_ on: Bool) async throws { try stub(.focusPeaking, on ? "on" : "off") }
    public func setZebras(_ on: Bool) async throws { try stub(.zebras, on ? "on" : "off") }
    public func audioLevels() async -> (left: Float, right: Float)? { nil }

    private func stub(_ f: MonitorFeature, _ arg: String = "") throws {
        logDebug(.command, "monitor: \(f.title) \(arg) — not implemented, nothing sent",
                 detail: "candidate: \(f.candidate)")
        throw MonitorControlError.notImplemented(f)
    }
}
