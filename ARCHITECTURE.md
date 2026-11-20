# S5II control — architecture, and how it maps to iOS

Companion to `LUMIX_S5II_LAN_RECORD_CONTROL.md` (the wire protocol). This document
covers *structure*: why the code is split the way it is, and what changes when this
becomes an iOS app.

## The one design constraint that drives everything

**The S5II expects a single controller that stays connected.**

A short-lived process that pairs, fires `video_recstart`, and exits abandons the
session. The camera notices its controller vanished, displays *"connection failed"*,
and drops out of remote-control mode. Observed downstream symptoms:

- `req_acc_e` starts returning `err_critical` with a **frozen** `req_acc_g` nonce
- port 60606 still **accepts TCP** but the HTTP server **never responds** — a hung
  body looks "reachable" to a naive port scan
- recovery requires re-arming the camera by hand, sometimes a power cycle

So the correct shape is a long-lived object owning the session, with everything else
talking to *it* — never to the camera directly.

```
        ┌──────────────────────────────────────────────┐
        │  LumixBridge (long-lived, owns the session)  │
        │                                              │
        │  discover ─► pair ─► ensure rec ─► keepalive │
        │       ▲                                 │    │
        │       └──────── supervisor loop ◄───────┘    │
        └───────────────┬──────────────────────────────┘
                        │  start / stop / toggle / status
        ┌───────────────┴───────────────┐
        │  transport (swappable)        │
        │  CLI+HTTP today │ SwiftUI/    │
        │                 │ Shortcuts   │
        └───────────────────────────────┘
```

Keeping the session warm is also a **performance** decision, not just a stability one:
a warm session makes `recstart` ~10–70 ms. A cold one costs ~6.5 s, because the
`play → rec` transition (~5 s) is paid per session, not per take.

## Layers

| Layer | File | Responsibility | iOS equivalent |
|---|---|---|---|
| Discovery | `tools/discover.py` | Find cameras by UDN, cache addresses | `NWConnection` + `TaskGroup` |
| Protocol | `tools/lumix.py` | `cam.cgi` verbs, pairing, session, encodings | `URLSession` actor |
| Session owner | `tools/bridge.py` | Keepalive, supervision, reconnect, state | `@Observable` object / actor |
| Transport | `bridge.py` HTTP | Local JSON API | SwiftUI views, Shortcuts, Watch |

The split matters: **only the bridge layer is allowed to hold a session.** The CLI is a
client of the bridge, not of the camera.

## Discovery

No manual IP. Three strategies, cheapest first:

1. **Cached address** — verify the last known IP via `:60606/Lumix/Server0/ddd`. ~40 ms.
2. **Subnet sweep** — concurrent TCP probe of the local `/24` on port 60606, then an
   HTTP verify on hosts that answer. **Measured: 0.78 s for a full /24.**
3. **SSDP** — optional, off by default.

Cameras are keyed by **UDN**, not IP, so DHCP reassignment is transparent.

### Why the sweep is primary, not the fallback

This is the decision that most affects the iOS port:

- **SSDP/mDNS need multicast.** On iOS, SSDP requires the
  `com.apple.developer.networking.multicast` entitlement — Apple grants it only on
  request with written justification. That is a real shipping risk for a feature you
  can get without it.
- **A TCP sweep needs no entitlement**, only the standard local-network permission
  (`NSLocalNetworkUsageDescription`), which every LAN app already prompts for.
- It is fast enough that the optimisation is not worth the entitlement.

Bonjour/`NWBrowser` would avoid the entitlement too, but **it is unverified whether
the camera advertises any mDNS service** — do not design around it without testing.

### Validation gate

A host counts as a camera only if `ddd` parses **and** `manufacturer` contains
"Panasonic" **and** a `UDN` is present. This matters because of the hung-body failure
mode: TCP-open is not evidence of a working camera. Always require a parsed HTTP
response.

### Swift sketch

```swift
actor LumixDiscovery {
    struct Camera: Sendable { let ip: String; let udn: String; let model: String }

    func find(udn: String? = nil) async -> Camera? {
        if let c = cached, let hit = try? await verify(c.ip), udn == nil || hit.udn == udn {
            return hit                                   // ~40 ms
        }
        return await sweep(subnet: LocalInterface.current.subnet, matching: udn)
    }

    private func sweep(subnet: [String], matching udn: String?) async -> Camera? {
        await withTaskGroup(of: Camera?.self) { group in
            for host in subnet {                          // cap concurrency ~64 on iOS
                group.addTask { try? await self.verify(host, connectTimeout: .milliseconds(350)) }
            }
            for await case let c? in group where udn == nil || c.udn == udn {
                group.cancelAll()
                return c
            }
            return nil
        }
    }
}
```

Cap concurrency around 64 on iOS — 128+ simultaneous `NWConnection`s will hit file
descriptor pressure on a phone.

## The client-name encoding

The camera **hex-decodes `value2` and renders the result as UTF-16.** Sending hex of
UTF-8 — what `liblumix` does — makes the on-screen connect prompt show CJK characters
or empty squares. This is why the prompt read as garbage.

```
name            "S5II Bridge"
utf-16-le hex   53003500490049002000420072006900640067006500   <- renders correctly
utf-8 hex       5335494920427269646765                          <- renders as squares
```

Proof by construction: our old UTF-8 bytes `7335696963746c` ("s5iictl"), re-read as
UTF-16LE, decode to `0x3573 0x6969 0x7463` — CJK codepoints, exactly the squares seen.

`value` (the UDN) stays **plain ASCII hex** — it is byte-compared, never displayed.

> **Status: still open.** `hex(utf-8)` demonstrably renders as CJK squares. A `hex(utf-16-le)`
> attempt displayed `-`, but that test was contaminated by the re-arm race (below), which
> blanks the pending request's name — so it is not a clean negative.
> `setsetting device_name` accepts plain, utf-8-hex, utf-16-le-hex and utf-16-be-hex all
> with `ok`, and `getsetting device_name` returns `err_non_support`, so there is **no
> programmatic read-back** to test against. Confirming this needs one clean pairing against
> an *unregistered* name with a human reading the screen.
> `Lumix.NAME_ENCODINGS` makes it a one-flag change.

### The re-arm race (fixed)

`ok_under_research` means a dialog is up and a human is being asked. Re-arming with
`req_acc_g` while it is displayed **replaces the pending request**, so the operator's
acceptance applies to a request the client already abandoned: the client hangs in
`CONNECTING` forever and the on-screen name can blank to `-`. `pair()` now extends its
deadline to 240 s on first seeing `ok_under_research` and never re-arms while it is up.

## Recording state settles asynchronously

`<rec>` is not a synchronous acknowledgement:

| Transition | Settle time |
|---|---|
| `recstart` → `<rec>on` | ~11 ms |
| `recstop` → `<rec>off` | **~1.95 s** (clip finalisation) |

A toggle that reads state immediately after `recstop` sees `on` and starts a new
recording instead of confirming the stop. `LumixBridge` polls until the expected value
appears (6 s cap) before returning, and `record_toggle` reads fresh state rather than
the cached keepalive sample. **Any iOS UI must do the same** — and should show a
"stopping…" state for those ~2 s rather than pretending it's instant.

## The main screen has no live view — but there is a stream

The shutter screen shows no preview and decodes no frames. It still runs `startstream`,
because the camera will not *stay* in record mode without one:

| | |
|---|---|
| `recmode`, keepalive only | `cammode` falls back to `play` (2 s / ~8 s) |
| `recmode`, then `startstream` | held `cammode=rec` for 45 s+ |
| `startstream` alone from `play` | stays in `play` — never enters `rec` |

So `recmode` **enters** record mode and `startstream` **holds** it. `StreamSink`
exists only to give the camera somewhere to send the datagrams: it binds the UDP
port, drains it, and discards every byte at the smallest frame size (`qvga`).

`StreamSink` is deliberately **not** `@MainActor` — Network framework delivers on
its own queue, and hopping to the main actor to throw bytes away is pure waste.

## Live Monitor

The monitor is the one screen that *does* look at the stream. It is built so the
shutter path cannot tell whether it exists:

| | Monitor closed | Monitor open |
|---|---|---|
| Stream datagrams | counted, discarded | handed to `LiveViewDecoder` |
| Decode work | none | own serial queue; drops a datagram if a decode is running |
| `liveviewsize` | `qvga` | user's choice (default `vga`) |
| Extra camera requests | none | one `setsetting liveviewsize` on open, one on close |
| Timers | none | 1 Hz local watchdog (fps / stall), no network |
| Observers | — | frames go to `LiveMonitor`, a separate `@Observable` the main screen never reads |

`liveviewsize` changes go through `BridgeModel.syncLiveViewSize()`, which only sends
once `startstream` has succeeded, in `cammode=rec`, with no take rolling and no
shutter command in flight. A change that can't go yet stays pending and lands on the
next idle snapshot — so opening the monitor mid-take keeps `qvga` until the stop.
The monitor tears down on disappear and on `.background`, not on `.inactive`.

**Unverified on DC-S5M2 fw 3.61:**

- **Datagram framing.** `LiveViewDecoder.extractJPEG` assumes one complete JPEG per
  datagram after a short header (true on older bodies) and scans for `FF D8 FF`
  rather than trusting a header length. The first datagram of each session is
  hex-dumped to the developer log, and the monitor says "frames don't decode" if
  datagrams arrive but nothing parses — that is the cue to fix this one function.
- **Touch AF, one-shot AF, power zoom, focus peaking, zebras, audio levels.** These
  sit behind `MonitorControlBackend`; the shipped `PlaceholderMonitorBackend` sends
  nothing and just logs. Candidate verbs are listed in `MonitorFeature.candidate`.
  Probe them by hand from the developer console with the camera idle before wiring
  them in — an unknown verb that returns `err_busy` latches the session fault.

Grid, centre mark, frame guides and the histogram are computed on the phone and
need no protocol.

### "Keep quality ready" (opt-in)

Because `liveviewsize` is never changed mid-take, opening the monitor *during* a
recording shows the `qvga` feed until the stop. The **Keep monitor quality ready**
toggle (Settings, and the monitor's overlay menu) holds the camera at the monitor's
quality for the whole session instead. Frames are still discarded undecoded while the
monitor is closed, so phone CPU is unchanged — the cost is Wi-Fi airtime on the
camera's link, which is shared with the shutter's HTTP requests. Off by default.

The monitor's top bar shows resolution, decoded fps and **stream throughput** (bytes
arriving at the sink per second, including frames the decoder dropped) — use it to
replace the estimates below with measurements.

### Open test: `liveviewsize` during a take

If this passes, the toggle above becomes unnecessary: the monitor can raise the size
on open even mid-take, and `syncLiveViewSize()` can drop its recording gates **for
this one setting only**.

Why it's untested and gated: it is a `setsetting`, nobody has sent one mid-recording
on this body, and the two observed hard locks both started with a rejected command
followed by more traffic (§5bis of the protocol doc).

Procedure — on a body you're willing to power-cycle, with a scratch card:

1. Connect, start a throwaway recording, wait ~5 s.
2. Developer console: `mode=setsetting&type=liveviewsize&value=vga` — **send once.**
3. **Any reply other than `ok` → stop.** Send nothing else; stop the take on the body
   and check it's responsive. If `err_busy`, the session fault latches by design —
   leave it latched until the body is checked. Record the reply here as a negative.
4. If `ok`: confirm `<rec>on</rec>` and a decrementing `video_remaincapacity` on the
   next keepalives, and the monitor's resolution readout changing to 640×480.
5. Send `value=qvga` once, confirm the same, then stop the take and check the clip
   on the card is intact and unbroken.
6. Repeat 2–5 twice more. Only three clean passes count as confirmed.

Then remove `!isRecording`, `!isTransitioning` and `state?.isRecording == false` from
the guard in `syncLiveViewSize()` (keep `streamLive`, `phase.isReady` and the record-mode
check), and update §10 of the protocol doc.

### Bandwidth — estimates, not measurements

The stream has never been captured on this body, so these are bounded estimates. Only
`qvga` (320×240) and `vga` (640×480) are safe to name; `low` / `standard` / `fine`
resolutions are unknown — read them off the monitor's readout.

| Size | Frame (JPEG) | @ 30 fps |
|---|---|---|
| `qvga` 320×240 | ~8–15 KB | **~2–4 Mbit/s** |
| `vga` 640×480 | ~25–50 KB | **~6–12 Mbit/s** |
| hard ceiling | ≤ ~64 KB (one JPEG per UDP datagram) | ~15 Mbit/s |

The ceiling only holds if the one-JPEG-per-datagram assumption does.

## `recmode` never touches the shutter path

`recmode` is the command that freezes the camera. The subtle trap: a client wants
to check `cammode` before rolling and fix it if it reads `play` — but the cached
value is up to one keepalive old, so **it can read `play` while the camera is
already recording**, and `recmode` then freezes the body.

It is therefore sent exactly once, at connect. Drift recovery on the shutter path
re-issues `startstream` instead, which is harmless in every state.

## Releasing the camera

A Lumix under remote control disables its physical buttons. That is normal, but a
client that auto-connects makes it inescapable: freeing the camera on the body is
instantly undone by the client re-pairing. Disconnect is therefore **sticky** —
`userDisconnected` suppresses auto-connect on both launch and foreground until an
explicit Connect — and surfaced as a "Release camera" button on the main screen.

## Session lifecycle

```
DISCONNECTED ──► SEARCHING ──► CONNECTING ──► READY
      ▲                             │            │
      └──── keepalive failure ◄─────┘            │
                                                 │
                            REFUSED ◄────────────┘   (terminal until a human acts)
```

- **Keepalive**: `mode=getstate` every **3 s** (session dies at ~12 s of silence).
  It doubles as the state feed, so it costs nothing extra — parse `<rec>` from it for a
  free tally light.
- **Reconnect**: exponential backoff 2 s → 30 s on failure.
- **`REFUSED` is terminal by design.** `err_user_refused` means the body is not armed.
  Retrying is what trips the camera's "invalid login" lockout, which needs a physical
  power cycle. The supervisor parks in `REFUSED` and waits for an explicit `/reconnect`.

On iOS this maps to an actor with a `Task` running the supervisor loop. Two extra
concerns that do not exist on desktop:

- **Backgrounding kills the session.** iOS suspends timers, the keepalive stops, the
  session dies within ~12 s. Re-pair on `willEnterForeground` rather than trying to
  keep it alive in the background — reconnect is only ~650 ms plus the mode switch.
- **Wi-Fi association changes** (leaving the AP, moving to cellular) invalidate the IP.
  Watch `NWPathMonitor` and force rediscovery on path change.

## Answering "how do I stop it entering the critical state"

`err_critical` has two distinct causes; only one is preventable in software.

| Cause | Prevention |
|---|---|
| Session expired (>12 s idle) | **Solved** — 3 s keepalive, plus auto re-pair on `err_critical` |
| Body left remote mode | Not preventable in software. Caused by abandoning the session, and by the hung-HTTP state. Mitigated by never letting a short-lived process own a session, and by graceful teardown. |

Practical rules, in priority order:

1. **One long-lived owner.** Never pair from a process that is about to exit.
2. **Keepalive at 3 s.** Never let the session lapse while you intend to keep control.
3. **Never retry `err_user_refused`.** This is the only truly destructive failure.
4. **Stop recording on teardown.** Don't leave the camera rolling with no controller.
5. **Treat "TCP open, no HTTP" as hung**, not as reachable. Fail fast (≤2.5 s) rather
   than blocking on long timeouts.

There is **no confirmed "release session" verb.** Probing for one would mean guessing
`accctrl` type strings, which risks the lockout, so it was not attempted. If one exists
it would make teardown cleaner and likely reduce the "connection failed" occurrences.

## Measured results

| | |
|---|---|
| Discovery, cold /24 sweep | **0.78 s** |
| Discovery, cached | 40–134 ms |
| Bridge cold start → READY | **~2 s** (camera already in rec mode) |
| Session held by 3 s keepalive | 53 s+ observed, same session id, **0 reconnects** |
| `recstart` / `recstop` warm | 12–70 ms / 10–45 ms |

Three consecutive start/stop cycles plus a toggle pair all returned correct state.

## Running it

```bash
python tools/bridge.py --name "S5II Bridge"      # holds the session; leave running
curl localhost:8777/status
curl -X POST localhost:8777/record/start
curl -X POST localhost:8777/record/stop
curl -X POST localhost:8777/record/toggle
```

`tools/lumix.py` remains a standalone one-shot CLI for protocol poking and debugging.
It is deliberately *not* the recommended way to drive recording — it has the
abandoned-session problem by construction. Use the bridge for anything real.

## Suggested iOS module layout

```
LumixKit/
  Discovery/   LumixDiscovery.swift      NWConnection sweep, UDN cache
  Protocol/    CamCGI.swift              verb builders, XML/CSV parsing
               PairingCodec.swift        UTF-16 hex for value2, ASCII hex for value
  Session/     LumixSession.swift        actor: pair, keepalive, auto-recovery
               SessionState.swift        the state machine above
  Control/     RecordController.swift    start/stop/toggle + observable state
App/
  BridgeViewModel.swift                  @Observable wrapper
  ShortcutsIntents.swift                 AppIntent for a hardware trigger
```

Keep `LumixKit` free of UI and of `URLSession` convenience APIs that don't let you set
per-request timeouts — the hung-camera case makes tight timeouts essential.
