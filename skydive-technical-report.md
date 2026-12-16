# OpenAI Skydive — Ultra-Detailed Technical & Reverse-Engineering Report

> **Sources & Evidence Basis**
> - **Direct binary & bundle inspection** of the installed macOS ChatGPT desktop app (`/Applications/ChatGPT.app`, version `26.1212.41233`, build `42490`) and its embedded native Skydive bundle (`/Applications/ChatGPT.app/Contents/Resources/Skydive.app`, `com.openai.sky.dive`, version `26.1214.1002552`, build `1002552`, commit `9e02b9abfd07fe04508ab8e1376fb203496cfede`), plus `SkydiveHelper.app` and ChatGPT's Electron host (`app.asar`).
> - **Public OpenAI disclosures** from the December 14, 2026 launch and the *GPT-6.1 Terra System Card Addendum* (model tiering, OSWorld 2.1 benchmarks, two-tier synchronous activation probes, privacy/retention guarantees).

---

## 1. Executive Summary: What Skydive Actually Is

**Skydive** (internally codenamed **Hyperdrive** right up to launch — `/Applications/ChatGPT.app/Contents/Resources/Hyperdrive.app` is still a symlink to `Skydive.app`, and `app.asar` contains runtime string patches rewriting `"Open Hyperdrive"` → `"Open Skydive"`) is **not** an Electron webview or a traditional screenshot-loop computer-use agent.

Instead, it is a **standalone, native arm64 macOS Swift/SwiftUI/Metal application** (`18.3 MB` Mach-O binary, minimum OS macOS 26.0) bundled inside `ChatGPT.app` and descended from Software Applications Inc.'s `Sky` / `Tinysky` codebase (it still migrates legacy defaults from `com.openai.Tinysky`, and its default `0.25 ms` typing delay comment explicitly says *"matching Sky"*).

### The Core Reason Skydive Is 17×–26× Faster

Legacy computer-use agents pay a massive serial tax on every single action:
```
Capture PNG/JPEG → Base64/HTTP Upload → Full Prompt Prefill → JSON Tool-Call Decode → Wait for End-of-Turn → Execute Click → Sleep/Wait → Capture Next Screenshot
```
That loop typically costs **1.5–4.0+ seconds per action**.

Skydive destroys **every single stage of that latency pipeline** simultaneously across **7 cooperating layers**:

1. **Continuous Hardware-Encoded WebRTC Video Stream (`ScreenCaptureKit` → `VideoToolbox` H.264 → `LiveKitWebRTC`)** instead of turn-based static screenshots, with Apple Silicon low-latency rate control (`EnableLowLatencyRateControl`) and zero B-frame reordering (`AllowFrameReordering = false`).
2. **Continuous Full-Duplex Audio Streaming (`DirectAudioDevice` → 48 kHz PCM / 10 ms Opus frames)** over the same WebRTC peer connection so the model sees video and hears microphone audio tokens continuously in parallel, reacting *while you are still speaking*.
3. **Zero-RTT / Sub-RTT WebRTC Startup Stack**:
   - **Pre-warmed WebRTC Reservations** (`WebRTCReservation` + encrypted `ReservedOffer.Ticket` cached in SQLite `rtc_reservation` table) and **pre-warmed H.264 encoder** (`PreparedScreenEncoder` fed a synthetic `WarmupPicture`).
   - Bleeding-edge WebRTC field trials: **DTLS 1.3**, **ICE-piggybacked DTLS**, **SCTP-SNAP** (0-RTT DataChannel), **pre-negotiated DataChannel ID 0**, **2.0 Mbps initial BWE**, and aggressive **screenshare BWE probing**.
4. **In-Band H.264 Annex-B SEI Metadata Stamping** (`FrameMetadata.sei`): Each video frame carries exact capture NTP timestamps (`input_video_capture_ntp_ms`) and display/cursor metadata embedded directly inside H.264 SEI NAL units, allowing the server and client to correlate frames to commands with millisecond precision without extra round-trips.
5. **Speculative / Incremental Streaming Command Execution (`begin` → `delta` → `ready` → `cancelled`)**: Over the WebRTC DataChannel, the server streams partial command updates *as tokens decode*. The client begins typing (`beginsTyping`, `append`), previewing pointer targets (`preview`), and rendering ink strokes (`inkPreview`, `points`) *before the model even finishes generating the command*.
6. **Compact Text-Like Action DSL & Client-Side Interpolation**: Commands are ultra-terse primitives (`move X,Y [SPEED]`, `click`, `scrollDY,DX`, `text`, `hotkey`, `ink`, `inspect`), and straight drags / smooth cursor paths are interpolated locally at display refresh rate (`CADisplayLink`) rather than emitting dense coordinate sequences from the model.
7. **Synchronous Model-Side Execution (`GPT-6.1 Terra`, Default & `ultrafast` / Fastest tiers) + Synchronous Two-Tier Activation Probe Safety**: Instead of calling a slow external LLM moderation judge on every click, Layer 1 activation probes inspect model internals synchronously at streaming speed, escalating to a Layer 2 reasoning monitor (`computer.safety.started` / `computer.safety.finished`) only when flagged.

Resulting published performance:
- **17× faster** than legacy ChatGPT computer use on **Default**, and **26× faster** on **Fastest** (`ultrafast`, Pro 500 tier), sustaining up to **~300 clicks/minute (~200 ms per click)**.
- **OSWorld 2.1**: compresses average task completion time from **~11 minutes down to ~2 minutes** at comparable accuracy.

---

## 2. Bundle Anatomy & Process Architecture

Skydive runs as a **three-process architecture** on macOS:

```mermaid
flowchart LR
    subgraph ChatGPT["ChatGPT.app (Electron / com.openai.codex)"]
        EHost["Electron Main Process<br/>(app.asar)"]
        SkyNode["native/sky.node<br/>(CUA PiP & Modifier Capture)"]
    end

    subgraph SkydiveApp["Skydive.app (Native Swift / com.openai.sky.dive)"]
        Core["Skydive Binary (18.3 MB arm64)<br/>SwiftUI + Metal + ScreenCaptureKit + CGEvent/IOHID"]
        LK["LiveKitWebRTC.framework (12.4 MB)"]
        DB["skydive.sqlite3<br/>(Tasks, Notes VFS, History, rtc_reservation)"]
    end

    subgraph Helper["SkydiveHelper.app (Sandboxed LaunchAgent)"]
        Agent["com.openai.sky.dive.agent<br/>Carbon Global HotKeys (Ctrl+Space)"]
    end

    subgraph OpenAI["OpenAI Cloud"]
        TBO["chatgpt.com/backend-api/tbo/primary<br/>('dot' routing / session metadata)"]
        SD["https+skydive-v1://chatgpt.com/realtime/sd<br/>(Transceiver SDP Signaling + WebRTC Media/Data)"]
        Terra["GPT-6.1 Terra Engine<br/>+ 2-Tier Activation Probe Safety"]
    end

    EHost <-->|"Unix Socket /tmp/codex-skydive-*/settings.sock<br/>32-byte hex SKYDIVE_SETTINGS_TOKEN"| Core
    Agent <-->|"NSXPCConnection (MachService)<br/>com.openai.sky.dive.agent"| Core
    Core <--> LK
    Core <--> DB
    Core -->|"HTTPS Auth & Routing"| TBO
    LK <-->|"WebRTC: H.264+SEI Video, Opus Audio,<br/>SCTP-SNAP DataChannel (ID 0)"| SD
    SD <--> Terra
```

### 2.1 Bundle Layout

| Path | Role | Key Details |
| :--- | :--- | :--- |
| `/Applications/ChatGPT.app/Contents/Resources/Skydive.app` | Native macOS app (`com.openai.sky.dive`) | `18.3 MB` arm64 Swift Mach-O, `LSMinimumSystemVersion = 26.0`, App Group `2DC432GLL2.com.openai.sky.Skydive`, entitlements: `automation.apple-events`, `device.audio-input`. **Not sandboxed** (requires Accessibility & Screen Recording TCC grants). |
| `/Applications/ChatGPT.app/Contents/Resources/Hyperdrive.app` | Symlink → `Skydive.app` | Legacy internal codename preserved for compatibility. |
| `.../Skydive.app/Contents/Frameworks/LiveKitWebRTC.framework` | WebRTC media & SCTP stack (`12.4 MB`) | Custom LiveKit-packaged WebRTC (`LKRTC*` ObjC classes), configured directly via `LKRTCPeerConnectionFactory` (not LiveKit Room/Signal JSON — OpenAI speaks its own signaling protocol to `/realtime/sd`). |
| `.../Skydive.app/Contents/SharedSupport/SkydiveHelper.app` | Sandboxed Login LaunchAgent (`com.openai.sky.dive.agent`) | `LSUIElement = true`, `KeepAlive` on crash, registers MachService `com.openai.sky.dive.agent`. Holds the global Carbon hotkey (`Control + Space` by default) even when Skydive/ChatGPT is quit, and launches/focuses Skydive via `NSXPCConnection` (`SkydiveShortcutAgent` / `SkydiveShortcutClient`). |
| `.../Skydive.app/Contents/Resources/Skydive_Skydive.bundle` | Media & Metal shaders | `BlossomSurface.metal` (275-line custom animated liquid-glass/blossom voice orb shader), `DockMotionBlur.metal` (21-tap shutter blur), `CUACursor.tiff`, `LauncherCursor.png`, `VoiceSounds/{start,end}.caf` (48 kHz AAC cues), onboarding videos (`SkydiveWelcome.mov`, `PracticeVideo.mp4`). |
| `.../Skydive.app/Contents/Resources/SubmittedInk.metallib` | Compiled Metal shader library | GPU-accelerated ink & paper-fold submission animation (`Inkwash` MIT license, 2026 Jonathan Whitaker). |
| `.../Skydive.app/Contents/Resources/Package_SkyPermissions.bundle` | Permissions UI assets | Guides macOS Accessibility, Screen Recording, and Microphone TCC grants (with `--skydive-after-tcc-restart` recovery). |
| `/Applications/ChatGPT.app/Contents/Resources/app.asar` | Electron host coordinator | Launches `Skydive.app`, verifies code-signature `CDHash`, spawns Unix socket `/tmp/codex-skydive-*/settings.sock`, passes auth/login tokens (`CompanionLogin`), mirrors Skydive's native settings UI inside ChatGPT Settings, and handles hotkey conflict handoff with ChatGPT Mini (`remove-mini-shortcut`). |

### 2.2 Internal Swift Module Architecture (2,158 Swift Types)

Parsing the Mach-O `__swift5_types` and `__swift5_fieldmd` sections reveals a remarkably clean, modular Swift package architecture compiled into the `Skydive` binary:

| Module | Type Count | Responsibility |
| :--- | ---: | :--- |
| **`Skydive`** | 738 | App lifecycle, Composer UI, Blossom Metal renderer, `SkydiveAppSession`, `AVASTiming`, `UserInputInterruption`, `VirtualInput`/`VirtualInputRouter`, `SystemCursor`, `ThumbnailBatch`, SQLite stores, onboarding, usage limits. |
| **`DesktopControl`** | 153 | Action DSL parser & executor (`DesktopInput`), `CursorSpeed`, `ClickPacing`, `RelativeMouseMethod` (`CGEvent` / `IOHIDPostEvent`), `SymbolicHotKey`, `DesktopDrawingOverlay`, `RasterInkSurface` (Inkwash), `TaskCommand`, `VFSCommand` (in-session virtual filesystem). |
| **`SkydiveTransceiver`** | 134 | WebRTC transport (`LocalPeer`, `TransceiverPeer`), `CallSdpExchangeClient`, `WebRTCReservation` & `ReservedOffer`, `ExternalScreenEncoder` & `PreparedScreenEncoder`, `DirectAudioDevice`, `SkydiveAppEvent` streaming command decoder, `TaskStateSnapshot`/`TaskStateMutation`, telemetry batching. |
| **`AccessibilitySupport`** | 99 | macOS `AXUIElement` observer/crawler, `KeyWindowTracker`, `UIElementTreeTransaction`, app-specific quirks (Spotify, Arc, Dia, OpenAI Atlas, Excel, VoiceOver). |
| **`SkyPermissions`** | 64 | TCC status checks and guided permission prompts. |
| **`ComputerUseCore`** | 45 | Semantic `UIElementTree` & `UIElementRenderTree` pipeline with 9 tree-pruning/flattening transformations for `inspect` snapshots. |
| **`DesktopCapture`** | 24 | `ScreenCaptureKit` capture, `ScreenVideoEncoder` (VideoToolbox H.264/HEVC/JPEG), `H264AnnexBSamples`, `ScreenAudioMixer`, `ScreenAudioEncoder` (Opus), segmented `DesktopRecording`. |
| **`SystemSoftware`** | 24 | Private SPI wrappers (`WindowServerSPI`, `AccessibilitySPI`, `ApplicationRegistrySPI`), `CGEventAPI`, `CGWindow`, `PowerAssertion`, `CodexCLIExecutableLocator`, `PrivateBrowsingIndicators`. |
| **`RemoteDesktop`** | 12 | TLS-paired remote Mac streaming & playback (`RemoteDesktopPeer`, `RemoteDesktopPairing`, `RemoteMediaFragment` fragmented MP4 over custom transport). |
| **`SoftLink`** | 7 | Dynamic private-framework loader that scans `__LINKEDIT` symbol tables and matches symbols by **512-bit hashes** (`SipHashState` / hex digests) so private Apple SPI symbol names never appear in plaintext! |
| **`SkydiveProtocol`** | 6 | Engine credential handling, `ReasoningEffort` enum (`none`, `xlow`, `low`, `medium`, `high`, `xhigh`, `twoXHigh`, `threeXHigh`, `max`), `SkydiveHistoryID`. |
| **`SkydiveSupport`** | 14 | Shared library with `SkydiveHelper`: `CarbonHotKey`, `GlobalShortcut`, `CompanionLogin`, shortcut borrowing/restoration (Spotlight, Previous Input Source, Raycast, Claude Desktop config awareness!). |
| **`SkydiveAnalytics`** / **`SwiftProtobuf`** | 216 | Protobuf-encoded analytics (`openai.buf.dev/openai/protobuf-analytics-events/`) sent to `https://chatgpt.com/ces/v1/rgstr`. |
| **`Statsig`** | 109 | On-device feature flag & dynamic config evaluation (`https://ab.chatgpt.com`, `featureassets.org`). |

---

## 3. Deep Dive: How the Real-Time Transport & Media Stack Works

This is the heart of Skydive's speed. Rather than bolting screenshots onto HTTP/SSE or standard WebSockets, Skydive treats desktop control as a **real-time interactive video+audio+control call** to an OpenAI edge service called **Transceiver** (`TC`).

### 3.1 Signaling, Authentication & "Dot" Routing

1. **Auth & Usage Admission**:
   - Skydive receives session credentials from ChatGPT (`CompanionLogin`: `userID`, `accountID`, `sdkKey`) or falls back to the Codex CLI helper (`codex app-server`), hitting `https://api.openai.com/auth`, `https://api.openai.com/profile`, and `https://chatgpt.com/backend-api/wham/usage` (with header `x-openai-codex-pricing-chooser`).
   - Account/plan gating enforces Pro / Business Premium entitlements and weekly usage windows (`SkydiveUsageMonitor`, `SkydiveUsageLimit`).
2. **Primary "Dot" Lookup (`tbo/primary`)**:
   - Before or during session bootstrap, Skydive queries `https://chatgpt.com/backend-api/tbo/primary` (`dot_lookup_ms`, `dot_blocking_ms`, `dot_attached`), which resolves the user's sticky backend session/recap node (`dotID`, error states `main_dot_unavailable`, `main_dot_recap_unavailable`).
3. **Custom SDP Exchange (`https+skydive-v1://chatgpt.com/realtime/sd`)**:
   - `CallSdpExchangeClient` POSTs a JSON bootstrap payload (`{"session": ..., "transport": ...}`, up to `10 MiB` offer / `8 MiB` bootstrap session limit, `Content-Type: application/json`, `User-Agent: Skydive/1.0 (macOS) SkydiveEvents/1`, optional `X-Skydive-Preview` header) directly to `https://chatgpt.com/realtime/sd`.
   - The `SkydiveAppBootstrap` request configures the entire session in a single HTTP round-trip:
     - `model` (optional override; `"ultrafast"` selects the Fastest tier via `skydive.modelSpeed.`)
     - `reasoning_effort` (`none`, `xlow`, `low`, `medium`, `high`, `xhigh`, `2xhigh`, `3xhigh`, `max`)
     - `context` (application/system context, capped at `32,768` bytes)
     - `messages`, `submission_id`
     - Capability flags: `elapsed_credit`, `symbolic_hotkeys`, `previews`, `canvases`, `ink`, `inspect`, `frame_telemetry`, `reserving`, `command_extensions`, `client_action_freshness`, `client_monotonic`
     - State resume: `state_snapshot` (up to `7 MiB`), `state_checkpoint` (`revision`, `last_update_id`), and `history` (`HistorySession`)
   - The server replies with `SkydiveAppBootstrap.Answer`: `session.id` + `transport.type` + `transport.sdp` (and `OpenAI-Cache-Expires-At` header when reserving!).

### 3.2 Zero-RTT WebRTC Optimization Stack

Disassembly of `SkydiveTransceiver.TransceiverPeer` (`0x100be01d0`–`0x100be3600`) reveals an **extraordinarily aggressive WebRTC latency-engineering stack**:

#### A. Six Custom WebRTC Field Trials
Passed verbatim to `LiveKitWebRTC`:
```
WebRTC-ForceDtls13/Enabled/
WebRTC-Sctp-Snap/Enabled/
WebRTC-IceHandshakeDtls/Enabled/
WebRTC-ProbingScreenshareBwe/2.0,2875,80,40,-60,3/
WebRTC-Pacer-PadInSilence/Enabled/
WebRTC-Bwe-ProbingBehavior/min_packet_size:0/
```

| Field Trial | What It Eliminates / Why It Matters |
| :--- | :--- |
| `WebRTC-ForceDtls13/Enabled` | Forces **DTLS 1.3** (1-RTT TLS handshake instead of DTLS 1.2's 2-RTT). |
| `WebRTC-IceHandshakeDtls/Enabled` | **Piggybacks DTLS handshake messages inside ICE STUN packets**, overlapping ICE connectivity checks with DTLS key exchange to shave another full RTT. |
| `WebRTC-Sctp-Snap/Enabled` | **SCTP-SNAP (RFC draft)**: negotiates SCTP INIT/INIT-ACK parameters inside SDP, eliminating the 4-way SCTP association handshake so the DataChannel can send immediately when DTLS finishes. |
| `WebRTC-ProbingScreenshareBwe/2.0,2875,80,40,-60,3` | Aggressive screenshare bandwidth estimator probing so crisp H.264 desktop text doesn't start blurry while waiting for slow congestion-control ramp-up. |
| `WebRTC-Pacer-PadInSilence/Enabled` + `WebRTC-Bwe-ProbingBehavior/min_packet_size:0` | Keeps bandwidth estimation warm during static screens or voice silence so the next sudden screen transition encodes at full bitrate immediately. |

#### B. Pre-Negotiated DataChannel ID 0 & 2.0 Mbps Initial BWE
- At `0x100be0d14`–`0x100be0d58`, Skydive creates a **pre-negotiated** DataChannel with `isNegotiated = true`, `channelId = 0`, label `""` — zero DCEP open-message round-trip.
- At `0x100be3508`–`0x100be352c`, Skydive calls `setBweMinBitrateBps(nil, currentBitrateBps: 2_000_000, maxBitrateBps: nil)` — starting the connection straight at **2.0 Mbps** instead of WebRTC's conservative ~300 kbps default!

#### C. Pre-Warmed WebRTC Reservations (`rtc_reservation`) & Encoder Warmup
Skydive doesn't even wait for you to press Enter or speak to start setting up WebRTC:
- **`WebRTCReservation` & `ReservedOffer.Ticket`**: In the background (`SkydiveAppBootstrap.reserving = true`), Skydive pre-exchanges an SDP offer/answer and stores an **encrypted ticket** (`sdp`, `key`, `cert`, `answer`, `sessionID`, `expiry`, `dotID`, `historyID`, `digest`) in SQLite:
  ```sql
  CREATE TABLE IF NOT EXISTS rtc_reservation (
      singleton INTEGER PRIMARY KEY, id TEXT, pid INTEGER, encrypted BLOB
  )
  ```
  When you open Skydive, it reuses the reserved WebRTC answer immediately (`"Used the reserved WebRTC answer."`), falling back to a fresh offer only if the server refuses via STUN or the reservation expires.
- **`PreparedScreenEncoder` (`Skydive.PrepareH264`)**: Pre-initializes the hardware VideoToolbox H.264 encoder before the session starts and feeds it a synthetic **`ExternalScreenEncoder.WarmupPicture`** so the very first real desktop frame incurs zero cold-start codec spin-up latency!

### 3.3 Video Capture, Multi-Monitor Compositing & In-Band SEI Stamping

1. **Capture (`ScreenCaptureKit`)**:
   - Uses macOS `SCStream` + `SCContentFilter` + `SCStreamConfiguration` (`NSScreenCaptureUsageDescription`).
   - By default, **excludes Skydive's own windows** from the capture filter (`"ScreenCaptureKit could not identify Skydive to hide its windows."`, developer toggle `skydive.includeSkydiveUI` / *"Let the model see Skydive’s UI"*), preventing feedback loops where the model sees its own floating composer pill or annotations unless explicitly enabled.
   - Optionally composites the macOS cursor onto the video frame (`skydive.compositeVideoCursor`: *"Draw an arrow at the Mac pointer position in the video sent to the model."*).
   - Supports **Match Display** frame rate (adapting to the monitor refresh rate, configurable via `skydive.displayFrameRate` or Fixed Frame Rate) and hardware-accelerated scaling via `VTPixelTransferSession` (`kVTScalingMode_Letterbox`, `DesktopScale`: `division`, `powerOfTwo`, `videoLines`).

2. **Multi-Monitor Picture-in-Picture Canvas (`ThumbnailBatch`)**:
   - Rather than opening N separate WebRTC video tracks for multi-monitor setups, Skydive composites a **single video frame** containing:
     - A **large primary view** following the mouse display by default.
     - A **thumbnail strip** (`ThumbnailBatch.Tile`) of all displays with a **red outline** marking the display where the physical/model mouse resides.
   - The system instructions explicitly teach the model how to use this composite canvas:
     > *"The large view follows the mouse by default. The red thumbnail outline marks the mouse’s display. The user may be looking elsewhere. Peek to find relevant windows. Thumbnails may be stale or gray. Click a thumbnail (moveX,Y then click) to peek. Wait for a fresh picture. Peek or draw without moving the mouse. When you start working on another display, move the mouse there with moveX,Y inside the large view. Drawings persist per display. Do not mention this internal view to the user."*

3. **Hardware H.264 Encoding (`ExternalScreenEncoder` & `ScreenVideoEncoder`)**:
   - Codec negotiation forces **H.264 + Opus** (`"Cannot negotiate Opus and H.264."`) with RTX (`rtx`) enabled for fast packet-loss recovery.
   - SDP parameters (`0x100bc8ee0`):
     - `profile-level-id = 42e01f` (Constrained Baseline, Level 3.1)
     - `packetization-mode = 1`
     - `level-asymmetry-allowed = 1`
   - VideoToolbox session properties (`DesktopCapture.ScreenVideoEncoder`):
     - `EnableHardwareAcceleratedVideoEncoder = true`
     - `EnableLowLatencyRateControl = true`
     - `RealTime = true`
     - `AllowFrameReordering = false` (no B-frames → zero reorder buffer latency)
     - `AllowTemporalCompression = true` (P-frames keep bandwidth tiny when the desktop is mostly static!)
     - `ForceKeyFrame` supported on demand (`ExternalScreenFrame.forceKeyFrame`, `FrameMetadata.keyframeRequest`, and automatic IDR on `displayGeneration` changes or `resetModelStream(warmupPicture:newConversation:)`).
     - Encoder modes: `lowLatency`, `realtime`, `software`, `archive` (H.264, HEVC/H.265, and JPEG supported for local archive/remote desktop).

4. **In-Band H.264 Annex-B SEI Frame Stamping (`FrameMetadata.sei`)**:
   - Every `ExternalScreenFrame` carries a raw `sei: Data` payload injected directly into the H.264 Annex-B bitstream (`H264AnnexBSamples`, `annex_b_start_code_lengths`) alongside `pixels` and `displayGeneration`.
   - Why? Because RTP video packets and SCTP DataChannel messages travel on independent transport paths and experience different jitter. By stamping capture metadata (notably `input_video_capture_ntp_ms` and `DisplaySnapshot` cursor/view state) **directly into the H.264 frame's SEI NAL unit**, the server knows the exact client NTP capture time and display state of the exact decoded frame fed into GPT-6.1 Terra's vision encoder—and echoes `input_video_capture_ntp_ms` back on every emitted command!

### 3.4 Full-Duplex Low-Latency Audio Pipeline

- **`DirectAudioDevice`** (`LKRTCAudioDeviceDelegate`): Skydive implements a **custom WebRTC Audio Device Module** instead of WebRTC's stock ADM, feeding **48 kHz stereo PCM** (`"Skydive audio requires 48 kHz stereo PCM."`) directly into the WebRTC audio sender with explicit `muted` / `enabled` / `closed` states and zero unnecessary resampling hops.
- **10 ms Opus Frames**: Default `opusPacketMilliseconds = 10.0 ms` (verified at `0x10076c510`, half the typical 20 ms WebRTC Opus frame) and `24000 Hz` default for `ScreenAudioEncoder` (`0x10076c518`), minimizing microphone-to-model voice latency.
- **System Audio Mixing (`ScreenAudioMixer`)**: Optional system audio capture (`skydive.sendSystemAudio`, `skydive.systemAudioVolume`, `skydive.saveSystemAudio`) mixed with microphone audio for both live model awareness and local recordings.
- **Voice Session Events**: Explicit `voice.startPrompt` / `voice.stopPrompt` markers (`TransceiverAudioSubmission`, `TransceiverAudioSpan`) coordinate spoken steering with text commands (`bidi_voice_ms`, `bidi_voice_invocation_count`).

---

## 4. Wire Protocol & Streaming Command Execution

All control messages, streaming actions, safety checks, accessibility inspections, memory updates, and latency telemetry flow as UTF-8 JSON frames (max `65,536` bytes per DataChannel message) over the pre-negotiated SCTP DataChannel (`SkydiveDataChannel`).

### 4.1 Complete Event Catalogue (Extracted from `SkydiveTransceiver`)

| Direction | Event `type` | Purpose |
| :--- | :--- | :--- |
| Server → Client | `session.created` | Confirms session ID, restored `state_revision`, and `history` window index. |
| Server → Client | *(accepted receipt)* | Acknowledges client submission (`submission_id`, `client_event_id`, `delivery`). |
| Server → Client | **`computer.commands`** | Batched (`batch_seq`) stream of incremental command `Update` objects (`op`: `begin` \| `delta` \| `ready` \| `cancelled`) with `input_video_capture_ntp_ms`. |
| Server → Client | `computer.label.updated` | Live status label / activity platter update (`label_id`, `title`). |
| Server → Client | **`computer.safety.started`** | Signals Layer 2 guardian safety evaluation has begun for `check_id`. |
| Server → Client | **`computer.safety.finished`** | Guardian outcome for `check_id`: `allowed` \| `blocked` \| `cancelled` \| `unavailable` + `explanation`. |
| Server → Client | **`computer.inspect.started`** | Server/model requested an Accessibility (`AXUIElement`) tree snapshot (`call_id`). |
| Server → Client | `tool.call` | Auxiliary tool invocation. |
| Server → Client | `memory.update` / chunk | Incremental `TaskStateMutation` (`upsert_tasks`, `delete_task_ids`, `upsert_files`, `delete_file_ids`, `upsert_items`, `delete_item_ids`) chunked if large. |
| Server → Client | `memory.history.request` | Server requests older encrypted history pages from client's local SQLite store. |
| Server → Client | `memory.attachment.request` | Server requests JPEG/WAV attachment chunks (`64 KiB` cap) from client's local archive. |
| Server → Client | *(frame telemetry)* | Per-frame server/engine pipeline timestamps + `frame_token_totals` (`input_tokens`, `output_tokens`). |
| Server → Client | `session.close` / `error` | Close reason (`client_closed`, `expired`, `protocol_error`, `server_closed`) or error (`model_busy`, `service_unavailable_error`, etc.). |
| Client → Server | `input.text.append` | User typed prompt / steering mid-session. |
| Client → Server | `computer.command.results` | Execution result, observation, NACK (if human interrupted!), or `inspect` AX tree output. |
| Client → Server | `tool.result.submit` | Tool call response. |
| Client → Server | `voice.startPrompt` / `voice.stopPrompt` | Voice utterance boundary cues. |
| Client → Server | `memory.history.page` / `memory.attachment.chunk` / `memory.attachment.unavailable` | Client serves local encrypted history/attachments on demand. |
| Client → Server | `telemetry.report` | Batched `TelemetryRecord`s (`startup`, `first_accepted_token`, `command`, `guardian`) + `TransceiverClientError`. |

### 4.2 Speculative / Streaming Command Execution (`begin` → `delta` → `ready` → `cancelled`)

This is one of Skydive's cleverest engineering tricks (visible in `SkydiveAppEvent.Update`):

```swift
enum Operation {
    case begin      // Command started decoding in the model
    case delta      // Streaming incremental characters (typing) or ink points
    case ready      // Command finalized and ready for commit/execution
    case cancelled  // Model or safety probe aborted the speculative command
}
```

- **Streaming Typing**: When the model emits a `text` command, the server sends `op: "begin"` with `beginsTyping: true`, followed by `op: "delta"` chunks carrying `append: String` *as tokens are generated*. Skydive types characters directly into the target macOS app in real time with a **0.25 ms** inter-event delay (`skydive.textEventMilliseconds = 0.25`), instead of waiting for a 50-word paragraph to finish generating before typing the first character!
- **Streaming Ink & Previews**: Similarly, `inkPreview` + `points` stream live brush strokes to the `RasterInkSurface` while the model is still generating coordinates, and `preview` allows UI/cursor preparation before `ready`.
- **Freshness & Cancellation**: Every update carries `input_video_capture_ntp_ms` and `client_action_freshness`. If the user moves the mouse, clicks, or types before the action executes, Skydive cancels/NACKs stale commands (`UserInputInterruption`) rather than blindly clicking the wrong thing!

### 4.3 Complete Action Vocabulary (`SkydiveAppEvent.Command.Kind`)

Skydive exposes **33 command primitives** spanning OS input, accessibility inspection, safety confirmation, task/VFS management, and visual overlays:

1. **Pointer & Mouse**: `move` (`move X,Y [SPEED]` or relative `+dx,-dy`), `click` (`left`/`right`/`middle`), `drag` (interpolated or multi-waypoint), `scroll` (`scrollDY,DX` in integer pixels), `hold`, `release`, `angle` (rotates local model cursor `-360..360°`).
2. **Keyboard**: `press`, `hold`, `release`, `text` (literal Unicode string injection via `CGEventKeyboardSetUnicodeString`, bypassing keyboard layout limitations), `hotkey` (32+ macOS `SymbolicHotKey` abstractions: Spotlight, Mission Control, Spaces Left/Right, Focus Menu Bar, Focus Dock, Focus Next Window, Screenshot, Character Viewer, VoiceOver, etc. — automatically mapped to the user's actual macOS shortcut bindings!).
3. **Timing & Flow**: `sleep` (`sleepMILLISECONDS`), `wait` (`wait TIMESTAMP` against client monotonic clock), `stop`, `hangup`.
4. **Safety Confirmation (`ClickPacing`)**: `confirm` (`confirm MILLISECONDS X,Y` — displays an on-screen `ClickPausePill` review countdown at `(X,Y)` where the user can press `Tab` to continue immediately, let the review interval elapse, or intervene), `confirm.cancel`.
5. **Accessibility Inspection**: `inspect` — triggers a local macOS `AXUIElement` tree capture & semantic compression!
6. **Vector & Glass Overlays (`DesktopDrawingOverlay`)**: `box`, `fill`, `rect`, `line`, `circle`, `arc`, `polyline`, `label` (supports macOS Dynamic Type styles `largeTitle`..`caption2` and inline SF Symbols `[[sf:symbol.name]]`!), `platter` (macOS 26 Liquid Glass floating panels), `canvas` / `canvas.list` (dedicated floating canvas windows), `annotations.clear`.
7. **Freehand Metal Ink Engine (`RasterInkSurface` / Inkwash)**: `ink` with 11 tools (`pen`, `pen2`..`pen7`, `bg`, `eraser`, `selection`, `text1`), gestures (`stroke`, `hold`, `lift`, `move`, `down`, `on`, `off`, `copy`, `cut`, `paste`), speed `@1..@10000` (default `4×` playback multiplier), and stroke smoothing.
8. **Task & Memory VFS (`TaskCommand` / `VFSCommand`)**: `task.activate`, `task.dismiss`, `task.finish`, plus a virtual filesystem (`list`, `read`, `write`, `append`, `search`, `patch`) backed by `skydive.sqlite3` (`memory.md`, `preferences.md`, per-task notes).

---

## 5. End-to-End Latency Telemetry (`AVASTiming`)

Skydive instruments **every single hop** of the loop (internally named **`AVASTiming`** — Audio-Video-Action Streaming Timing) so OpenAI can measure and optimize end-to-end responsiveness down to the millisecond:

```
[ScreenCaptureKit Frame Captured @ input_video_capture_ntp_ms]
   │  ├── video_queue_to_send_ms        (client render + H.264 encode + WebRTC send queue)
   ▼
[Transceiver Edge Receives Frame @ input_frame_received_ts]
   │  ├── input_frame_enqueued_ts       (polling_for_input_frame_ms)
   │  ├── input_frame_injected_ts       (vision embeddings injected: n_input_embeddings)
   │  ├── engine_request_start_ts
   │  ├── engine_first_token_received_ts (sendToFirstToken / firstToken)
   │  ├── betweenTokens / time_to_decode_ms
   │  ├── frame_completed_ts            (received_to_completed_ms, injected_to_completed_ms)
   ▼
[Client Receives Command Ready]
   │  ├── capture_to_ready_ms           (total glass-to-command latency from video capture!)
   │  ├── ready_to_start_ms             (client queue / pacing / quiet-period wait)
   │  ├── execution_ms                  (actual CGEvent / cursor travel / typing duration)
   ▼
[Action Complete on macOS]
```

Additionally, `TransceiverPeer` continuously monitors WebRTC `RTCStats` (`currentRoundTripTime`, `availableOutgoingBitrate`, `retransmittedPacketsSent`, `totalPacketSendDelay`) via `SlowConnectionDetector` and reports `GuardianWait` (`check_id`, `client_wait_ms`) whenever Layer 2 safety checks pause execution.

---

## 6. macOS Low-Level Internals: Input Injection, Cursors, Focus & Private SPIs

Because Skydive was built by former Apple UI/systems veterans (Software Applications Inc.), its macOS integration goes far beyond standard accessibility bots:

### 6.1 Dual Input Injection Backends (`CGEvent` + `IOHIDPostEvent`)
- **Standard UI Actions**: Uses `CGEventCreateMouseEvent`, `CGEventCreateKeyboardEvent`, `CGEventKeyboardSetUnicodeString`, `CGEventCreateScrollWheelEvent2`, `CGEventPost`, and `CGEventPostToPid`.
- **Event Tagging (`CGEventSourceSetUserData`)**: Skydive stamps its synthetic `CGEvent`s with a distinct user-data signature and manages `CGEventSourceSetLocalEventsSuppressionInterval`, allowing `PhysicalInputMonitor` to tell **human physical input** apart from **Skydive synthetic input** with zero false positives.
- **Games & Pointer-Locked 3D Apps (`RelativeMouseMethod`)**: Supports four modes — `cgEvent`, `cgEventPointerLock`, `ioHIDPostEvent`, and `ioHIDManager` — directly opening `IOHIDSystem` and calling `IOHIDPostEvent` (even reading macOS pointer acceleration curves: `IOHIDPointerAccelerator`, `IOHIDParametricAcceleration`, `IOHIDTableAcceleration`, `IOHIDSimpleAccelerator`) so Skydive can control 3D viewports and games!

### 6.2 Cursor Speed, Fitts-Like Motion & Dual-Cursor Modes
- **Three Cursor Speed Presets (`DesktopControl.CursorSpeed`)**:
  - **`deliberate`** & **`balanced`**: Use **logarithmic timing calibrated to desktop points/sec at 600 points** (mimicking natural human Fitts's Law cursor acceleration so users can comfortably follow the pointer visually).
  - **`fast`**: Moves **immediately** (0 ms travel time, enabling up to ~300 clicks/min).
  - Explicit per-command override: `move X,Y SPEED` uses linear `distance / speed` (with immediate teleport above the threshold rate), and straight drags are interpolated locally by Skydive along the path.
- **Takeover vs. Parked User Cursor (`SystemCursor` & `VirtualInput`)**:
  - **System Cursor (Takeover)**: Warps and drives the real macOS cursor (`CGWarpMouseCursorPosition`), using `SystemCursor.NativeHide` (`CGDisplayHideCursor` / private WindowServer SPIs) and a custom animated `BlossomCursor` / `SkydiveCursorView` overlay (`CADisplayLink` springs + click ripples).
  - **Parked / Virtual Input (`VirtualInput` & `VirtualInputRouter`)**: Keeps the user's cursor parked while Skydive works, and supports *"Keep focus in Skydive"* (typing stays in Skydive's composer while Skydive controls background apps, tracking Secure Input owner PID and borrowed key focus via `kCPSNotifyKeyFocusTaken` / `kCPSNotifyKeyFocusReturned` / `kCPSNotifyTypingFocusChanged`).

### 6.3 Instant Human Interruption & Quiet Periods (`UserInputInterruption`)
- Monitors physical `pointer`, `keyboard`, and `click` activity independently via `PhysicalInputMonitor`.
- Maintains per-modality **quiet periods** (`skydive.pointerQuietPeriodMilliseconds`, `skydive.keyboardQuietPeriodMilliseconds`, `skydive.clickQuietPeriodMilliseconds`) and tracks `pressedButtons`, `physicalModifierFlags`, and `hasConflictingHold`.
- If the human moves the mouse, clicks, or types:
  1. Skydive immediately releases held synthetic mouse buttons/keys (`HeldInputRelease`) and pauses conflicting commands.
  2. Advances `revision` and records `pictureRequiredAfter` so the model **cannot execute another click until it has seen a fresh video frame** reflecting what the human changed (`nack` + `advertisedNackTimes`).
  3. Double-pressing `Escape` (`"Escape pressed twice"`) or the global stop shortcut immediately halts the entire session.

### 6.4 Hybrid Vision + Accessibility (`inspect` & `ComputerUseCore`)
Although Skydive's primary sense is **continuous live video**, it retains a surgical, on-demand **Accessibility (`AXUIElement`) inspection channel** (`inspect` command → `computer.inspect.started`).
When invoked, `AccessibilitySupport` + `ComputerUseCore` captures a transactional `AXUIElement` tree (`UIElementTreeTransaction`) and runs a **9-stage semantic compression pipeline** (`UIElementTreeTransformation`):
1. `associateTitleUIElements`
2. `flattenIntoSelectableAncestor`
3. `pruneNonDescriptiveSubtrees`
4. `pruneEmptyDisabledElements`
5. `mergeSingleItemGroups`
6. `flattenRedundantHierarchy`
7. `flattenRepetitiveStaticText`
8. `flattenLinksIntoMarkdownText`
9. `mergeTextOnlySiblings`

It also trims/shortens URLs (`UIElementURLShortener`), extracts currently selected text and focused elements, and handles browser/app-specific edge cases (Arc, Dia, OpenAI Atlas, Spotify, Excel, VoiceOver). This gives GPT-6.1 Terra exact text/DOM/selection fidelity when pixel vision alone isn't enough—without paying AX-tree crawling overhead on every frame.

### 6.5 Stealth Private SPI Resolution (`SoftLink`)
To integrate deeply with macOS WindowServer (`SkyLight`), `HIServices`, and `CoreServices` (window occlusion/creation/workspace events in `WindowServerEvent`, background cursor hiding, borrowed focus notifications `kCPSNotify*`, per-bundle AX checks), Skydive uses a custom **`SoftLink`** module:
- Locates loaded Mach-O images in `/System/Library/PrivateFrameworks/`, `/System/Library/Frameworks/`, and `/usr/lib/system/`.
- Parses `__LINKEDIT` symbol tables directly in memory.
- Matches private symbol names against **hardcoded 128-hex-character (512-bit) digests** rather than storing private Apple symbol names as plaintext strings in the binary.

---

## 7. Local Persistence, Encrypted Memory VFS & Privacy Model

### 7.1 Local SQLite Store (`skydive.sqlite3`) & Encrypted Cloud Sync
- Skydive maintains a local SQLite database (`skydive.sqlite3`, with FTS5 full-text search) storing:
  - **`tasks` & `note_files`**: Per-task state (`active`, `queued`, `done`), `memory.md`, `preferences.md`, and notes bounded by `TaskMemoryLimits` (`notesPerTask`, `wordsPerNote`, `memoryWords`).
  - **Session History (`HistoryItem`)**: Structured items (`user_text`, `assistant_text`, `reasoning`, `command`, `command_result`, `observation`, `image_header`, `system_prompt`) with retention TTL (`expires_at`, `skydive.taskRetentionDays`).
  - **`rtc_reservation`**: Single-row encrypted pre-warmed WebRTC ticket.
- Notably, both `TaskStateFile` and `HistoryItem` carry **`ciphertext`** fields! When resuming a session, the client sends a `TaskStateCheckpoint` or `TaskStateSnapshot` (up to `7 MiB`), and the server can pull older history pages (`memory.history.request` → `memory.history.page`) or binary JPEG/WAV attachments (`memory.attachment.request` → `memory.attachment.chunk`) from the client on demand.
- Local task recordings (opt-in, saved to `~/Documents/Skydive` or `~/Movies/Skydive`) use segmented `AVAssetWriter` MP4 files (`RecordingPart`, rotating on keyframes) plus a JSON session log, keeping a trailing buffer (`recordingTrailingSeconds = 0.5 s`).

### 7.2 Model-Side Safety & Retention (GPT-6.1 Terra System Card)
- **Model**: Powered by **GPT-6.1 Terra** (mid-tier multimodal model trained natively for real-time continuous video + raw audio token streams and desktop action emission).
  - **Default tier**: 17× faster than legacy CUA (higher weekly quota, e.g., up to 25 hrs/week on Pro 500).
  - **Fastest tier (`ultrafast`)**: 26× faster than legacy CUA, up to ~300 clicks/min (smaller weekly quota, e.g., ~2.7 hrs/week on Pro 500).
- **Two-Tier Synchronous Safety Stack**:
  - **Layer 1 (Activation Probes)**: Lightweight linear/neural probes reading GPT-6.1 Terra's internal activations synchronously on every streaming step to detect high-risk intent (cyber/bio/chem misuse, prompt injection, destructive actions, policy violations) with virtually zero added latency.
  - **Layer 2 (Reasoning Safety Monitor)**: Triggered asynchronously/synchronously only when Layer 1 fires (`computer.safety.started` → `computer.safety.finished` with `allowed` / `blocked` / `cancelled` / `unavailable`), pausing or cancelling risky commands before they reach `CGEventPost`.
  - **Client-Side Confirmation (`confirm` / `ClickPacing`)**: High-impact actions (deleting files, sending emails/messages) trigger an interactive on-screen confirmation pause.
- **Privacy**: Per OpenAI's launch disclosures and diagnostic notices in the binary (*"No video or audio is attached to the feedback."*), raw live screen video and microphone audio streams are processed ephemerally and **not retained**, while text transcripts/action histories follow account memory/retention settings.

---

## 8. Bonus Discovery: Built-In Remote Desktop Mode (`RemoteDesktop`)

Buried inside `Skydive.app` (`RemoteDesktop` module + `skydive.remotes.v1` / `skydive.selectedRemote` developer settings) is a complete **TLS-paired Remote Desktop client/server pipeline**:
- `RemoteDesktopPairing` (`tls`, `sourceDigest`) + `RemoteDesktopPeer` (`Hostname or IP address`)
- Streams fragmented MP4 (`RemoteMediaFragment`, `tfhd`/moof/mdat atoms) decoded via `AVSampleBufferVideoRenderer` + `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer`
- Forwards pointer/keyboard actions and overlays remote ink (`"Ink appears only in the user's remote desktop window. It is invisible in your video."`).
- This is almost certainly used internally by OpenAI for **evaluating Skydive against remote macOS / VM test harnesses (like OSWorld)** and potentially for future cross-machine control!

---

## 9. Summary Blueprint: If You Wanted to Build a Skydive-Class Agent

To replicate Skydive's speed and feel in your own computer-use system, the binary shows the exact 8 architectural decisions that matter most:

1. **Ditch screenshot-per-turn HTTP loops** → Stream `ScreenCaptureKit` → hardware `VideoToolbox` H.264 (`EnableLowLatencyRateControl`, `AllowFrameReordering = false`, Constrained Baseline `42e01f`) over WebRTC.
2. **Eliminate WebRTC cold-start** → Enable `DTLS 1.3`, `ICE-piggybacked DTLS`, `SCTP-SNAP`, pre-negotiated DataChannel ID 0, high initial BWE (`2 Mbps`), and pre-warm both the SDP reservation and H.264 encoder before the user hits Enter.
3. **Stamp capture NTP timestamps into H.264 SEI NALUs** → Gives exact frame-to-action causality and lets you reject stale clicks after human movement or UI shifts.
4. **Stream partial commands (`begin` / `delta` / `ready` / `cancelled`)** → Start typing (`0.25 ms` per key) and rendering overlays while the model is still decoding tokens.
5. **Keep vision primary, Accessibility surgical** → Don't crawl the AX tree every frame; expose an explicit on-demand `inspect` tool backed by aggressive semantic tree pruning.
6. **Use a single composited multi-monitor video frame** → Main display + thumbnail strip with active-display border avoids multi-track complexity and lets the model "peek" without moving the user's mouse.
7. **Interpolate motion locally + tag synthetic `CGEvent`s** → Use `CGEventSourceSetUserData` so physical human input always wins instantly, enforce per-modality quiet periods, and require a fresh frame before resuming after interruption.
8. **Move safety probes inside the model forward pass** → External LLM-as-a-judge calls destroy real-time latency; synchronous activation probes + selective Layer 2 escalation + UI confirmation pills preserve both speed and control.
