# S5II Bridge

Remote video record start/stop for the **Panasonic Lumix S5II** over Wi-Fi/LAN, with
**no live-view stream** — a low-bandwidth shutter instead of the multi-Mbit/s MJPEG feed
the Lumix Sync app opens.

Reverse-engineered against a real `DC-S5M2` on firmware `3.61`.

```bash
python tools/bridge.py --name "S5II Bridge"     # discovers, pairs, holds the session

curl        localhost:8777/status
curl -X POST localhost:8777/record/start
curl -X POST localhost:8777/record/stop
curl -X POST localhost:8777/record/toggle
```

## What it does

- **Finds the camera itself** — no hardcoded IP. Concurrent sweep of the local /24 on
  port 60606, ~0.78 s cold, ~40 ms from cache. Cameras are keyed by UDN, so DHCP
  reassignment is transparent.
- **Holds one long-lived session.** The camera drops an idle session after ~12 s; a 3 s
  keepalive holds it open indefinitely.
- **Sub-100 ms shutter.** `recstart` 12–70 ms, `recstop` 10–45 ms on a warm session.
- **Recovers by itself** from session expiry, and refuses to retry the one failure mode
  that can lock the camera out.

## Why a long-lived bridge, not a one-shot CLI

The S5II expects a single controller that stays connected. A short-lived process that
pairs, fires a command and exits abandons the session — the camera reports
*"connection failed"*, drops out of remote mode, and afterwards accepts TCP on port 60606
while never answering HTTP. Recovering needs a manual re-arm, sometimes a power cycle.

So exactly one component holds the session, and everything else talks to it.

## ⚠️ The one destructive failure mode

`err_user_refused` means the camera is not armed to accept a new remote device. **Never
retry it.** The firmware counts refused attempts and after a handful shows *"An invalid
login occurred. Please turn the power off and then on again"*, drops off the network, and
needs a physical power cycle.

To arm the camera for a new client:

> `MENU` → Setup → IN/OUT → LAN/Wi-Fi → **Wi-Fi Function** → **New Connection** →
> **Remote Shooting & View** → Via Network

Once a client name has been accepted the camera remembers it and later connections are
silent.

## Layout

| Path | What |
|---|---|
| `tools/bridge.py` | Long-lived session owner + local JSON API. **Use this.** |
| `tools/lumix.py` | Protocol layer: `cam.cgi` verbs, pairing, session, keepalive |
| `tools/discover.py` | UDN-keyed discovery with address caching |
| `tools/probe.py` | Port scan / SSDP / device-description dump for diagnostics |
| `ios/Lumix Bridge/` | Native iOS app (SwiftUI, Liquid Glass) built on the same protocol |
| [`LUMIX_S5II_LAN_RECORD_CONTROL.md`](LUMIX_S5II_LAN_RECORD_CONTROL.md) | The wire protocol, with exact requests and what's confirmed vs inferred |
| [`ARCHITECTURE.md`](ARCHITECTURE.md) | Structure, and how it maps onto a planned iOS client |

`tools/lumix.py` also works standalone (`python tools/lumix.py cycle --seconds 5`) but is
meant for protocol poking — it has the abandoned-session problem by construction.

## iOS app

`ios/Lumix Bridge` is a native SwiftUI client. It holds the session exactly the way
`bridge.py` does — one long-lived `LumixSession` actor for the app's lifetime.

- **Finds the camera itself** — subnet sweep, no IP entry, no multicast entitlement
- **Optimistic shutter** — the button flips instantly and reconciles against the camera;
  `stop` shows a real "Stopping…" state for the ~2 s the camera takes to finalise a clip
- **Live Monitor** — an optional full-screen view with the camera feed, exposure
  settings, telemetry and the shutter. It costs nothing until it is opened; see
  `ARCHITECTURE.md` → *Live Monitor*. The feed decoder and the AF / zoom / peaking /
  zebra / audio controls are **unverified placeholders** on the S5II
- **Developer console** — every request/response with level and category filters, search,
  export, plus a raw `cam.cgi` prompt that runs against the live session

| | |
|---|---|
| `LumixKit/LumixTransport.swift` | HTTP with per-request timeouts |
| `LumixKit/CamCGI.swift` | Wire format, pairing codec, state parsing |
| `LumixKit/LumixDiscovery.swift` | Subnet sweep, UDN-keyed |
| `LumixKit/LumixSession.swift` | Pairing, keepalive, recovery, record verbs |
| `LumixKit/DevLog.swift` | In-memory ring buffer behind the developer view |
| `LumixKit/StreamSink.swift` | UDP sink holding record mode; optional frame tap for the monitor |
| `LumixKit/LiveViewDecoder.swift` | Datagram → JPEG → image, off-main, drop-don't-queue (**unverified framing**) |
| `LumixKit/MonitorControls.swift` | Protocol + placeholder backend for monitor controls with no confirmed verbs |
| `LiveMonitor.swift` / `MonitorView.swift` | Monitor state (separate observable) and UI |

Requires iOS 26.5 (built with Xcode 26.6 / iOS 26.5 SDK). Two Info.plist keys are wired up already and are both mandatory:
`NSLocalNetworkUsageDescription` (subnet sweep) and `NSAppTransportSecurity →
NSAllowsLocalNetworking` (the camera speaks plain HTTP on a private address).

## Protocol in one block

```
GET :60606/Lumix/Server0/ddd                                  -> UDN
GET /cam.cgi?mode=accctrl&type=req_acc_g                      -> ok,<nonce>
GET /cam.cgi?mode=accctrl&type=req_acc_e&value=<hex UDN>&value2=<hex name>
                                                              -> ok,...,<SESSION_ID>
GET /cam.cgi?mode=camcmd&value=recmode        + X-SESSION_ID  (~5 s, once per session)
GET /cam.cgi?mode=camcmd&value=video_recstart + X-SESSION_ID
GET /cam.cgi?mode=camcmd&value=video_recstop  + X-SESSION_ID
```

Every request after the handshake carries `X-SESSION_ID`; without it everything returns
`err_critical`. Note `mode=camcmd&value=…`, **not** `type=` — the `type=` form returns
`err_param`.

## Requirements

Python 3.8+. Standard library only.

## Status

Record start/stop, discovery, session management and recovery are all confirmed working
on `DC-S5M2` / fw `3.61`. Known open item: the `value2` encoding that makes the client
name render correctly on the camera's connect prompt — see `ARCHITECTURE.md`.

Not tested on S5IIX, GH6, G9II or other firmware.
