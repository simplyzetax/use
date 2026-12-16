# Project `use` — Native macOS Skydive-Class Agent Plan (Powered by Cerebras `inkling-2-small`)

> **Core Product Requirement:** This must **feel as good to use as OpenAI Skydive**—instant invocation, liquid-smooth macOS-native visuals, blazing-fast streaming actions, zero fighting with your mouse/keyboard, seamless voice + text steering, and rock-solid human control.
> **Core Engineering Rule:** Copy every technique from Skydive that makes the UX fast and delightful; adapt the media/transport layer cleanly for **Cerebras `inkling-2-small`**; ruthlessly scrap everything that exists only for OpenAI's private WebRTC/ChatGPT infrastructure.

---

## 0. The Copy / Adapt / Scrap Matrix

| Category | Decision | What & Why |
| :--- | :---: | :--- |
| **Native arm64 Swift + SwiftUI + AppKit + Metal app** | **COPY** | Zero Electron overhead; direct access to `ScreenCaptureKit`, `VideoToolbox`, `CGEvent`, `IOHIDPostEvent`, `AXUIElement`, `CADisplayLink`, and macOS 26/27 Liquid Glass materials. |
| **`ScreenCaptureKit` with self-window exclusion** | **COPY** | Exclude our own floating composer, cursor overlay, and annotations from `SCContentFilter` so the model never confuses our UI with the user's desktop. |
| **Multi-monitor single-frame compositing** | **COPY** | Composite a single image: large active display + clickable thumbnail strip with a red border marking the cursor's display, so the model can "peek" across displays without moving the user's cursor. |
| **Compact line-oriented Action DSL** | **COPY** | Ultra-terse syntax (`move X,Y [SPEED]`, `click`, `drag`, `scroll DY,DX`, `press`, `hold`, `release`, `text ...`, `hotkey ...`, `wait`, `inspect`, `confirm`, vector annotations) instead of verbose JSON tool calls—dramatically fewer tokens and trivially stream-parseable. |
| **Speculative / Streaming Command Execution (`begin` → `delta` → `ready` → `cancelled`)** | **COPY** | Parse Cerebras SSE tokens as they arrive (~2,000 tok/s): start typing characters (`0.25 ms` delay) and pre-moving/previewing the cursor *while the model is still decoding*, rather than waiting for end-of-turn. |
| **Tagged `CGEvent` + `IOHIDPostEvent` fallback** | **COPY** | Tag every synthetic `CGEvent` via `CGEventSourceSetUserData` + `CGEventSourceSetLocalEventsSuppressionInterval` so physical human input is 100% distinguishable from AI input. Use `CGEventKeyboardSetUnicodeString` for layout-independent typing and `IOHIDPostEvent` for pointer-locked 3D/game apps. |
| **Instant Human Takeover & Quiet Periods (`UserInputInterruption`)** | **COPY** | Independent physical `pointer`, `keyboard`, and `click` monitors with per-modality quiet periods, automatic release of held AI keys/buttons, `pictureRequiredAfter` NACK fence (AI cannot click again until it sees a fresh post-human frame), and **double-`Escape`** instant emergency stop. |
| **Logarithmic Fitts-Calibrated Cursor Motion & Ripple Overlay** | **COPY** | Three speed presets (`deliberate`, `balanced` calibrated at 600 pts/s with logarithmic Fitts timing, and `fast` = 0 ms instant teleport), client-side straight-drag interpolation, plus a `CADisplayLink` animated cursor/ripple overlay. |
| **On-Demand `AXUIElement` `inspect` + 9-Stage Tree Pruning** | **COPY** | Vision stays primary (fast); when exact text, deep menus, or selected content are needed, `inspect` runs a transactional `AXUIElement` snapshot through Skydive's 9 semantic pruning/flattening passes + URL shortening. |
| **Local SQLite Task Memory VFS (`memory.md`, `preferences.md`) + Context Rollover** | **COPY** | Persist tasks, notes, and history locally in SQLite (with FTS5). Roll over context cleanly when approaching `contextResetPercent` to keep sessions running indefinitely without degrading speed. |
| **On-Screen `ClickPacing` Confirmation Pills (`confirm`)** | **COPY** | Interactive floating countdown pill right next to `(X,Y)` for risky actions (`Tab` to approve immediately, move mouse / `Esc` to cancel). |
| **Per-Stage Latency Telemetry (`AVASTiming` equivalent)** | **COPY** | Measure every hop (`capture_ms`, `jpeg_ms`, `ttft_ms`, `tbt_ms`, `decode_ms`, `exec_ms`, `cached_tokens` ratio) in a toggleable developer HUD. |
| **Session Recorder (`DesktopRecording`)** | **COPY** | Optional recording of video + prompts + DSL commands for debugging regressions (and future LoRA fine-tuning if desired). |
| **HTTP/2 + Hardware-Scaled Delta JPEG Pipeline** | **ADAPT** | Replaces WebRTC H.264. Keep a persistent `URLSession` HTTP/2 connection to Cerebras (`api.cerebras.ai/v1/chat/completions`), use `VTPixelTransferSession` / Metal to scale frames (e.g. 1280px long edge, ~50–90 KB JPEG), use fast GPU tile-diffing to detect UI settle after actions, and pre-encode frames in parallel with execution. |
| **Cerebras `inkling-2-small` Adaptive `reasoning_effort` + `prompt_cache_key`** | **ADAPT** | Default `reasoning_effort: "none"` for ultra-fast ~200–400 ms UI reflexes (leveraging `inkling-2-small`'s 83.8% ScreenSpot Pro grounding + 2,000 tok/s decode), auto-escalating to `"low"`/`"medium"` on Turn 1 planning or error/loop recovery. Use sticky `prompt_cache_key` + strict append-only message history to hit Cerebras's 128-token block cache (~95–100% cache hits). |
| **On-Device Voice (`SpeechAnalyzer` / `AVAudioEngine` + VAD Barge-In)** | **ADAPT** | Replaces WebRTC 10ms Opus audio streaming. macOS 26/27 on-device live transcription streams words locally with near-zero latency, triggers instant barge-in interruption when you speak, and injects spoken steering straight into the next Cerebras turn. |
| **Deterministic Client Safety Guardrails** | **ADAPT** | Replaces GPU residual-stream activation probes. Client inspects pending commands + focused `AXUIElement` / Secure Input / destructive patterns (sending mail/messages, deleting files, shell `rm`, payment/auth forms) and auto-triggers a `ClickPacing` confirmation pill before execution. |
| **`LiveKitWebRTC`, DTLS 1.3, SCTP-SNAP, H.264 SEI, `rtc_reservation`** | **SCRAP** | Useless without a custom GPU WebRTC server; adds 12 MB+ and complexity while giving zero latency gain against Cerebras HTTP/2. |
| **`SoftLink` 512-bit Hashed Private Apple SPIs** | **SCRAP** | Brittle across macOS updates; public `ScreenCaptureKit` + `CGEvent` + `AXUIElement` + `NSPanel` floating overlays deliver 98% of the experience cleanly. |
| **Inkwash 11-Brush Raster Paint Engine** | **SCRAP** | Fun demo, low utility; keep crisp vector + Liquid Glass overlays (`box`, `rect`, `circle`, `line`, `label`, `platter`) instead. |
| **Electron IPC, `Statsig`, `SwiftProtobuf` Analytics, `RemoteDesktop` MP4 Peer** | **SCRAP** | OpenAI internal infrastructure—zero value for a standalone native Mac app. |

---

## Target Swift Workspace Layout

We will structure the project cleanly as a Swift Package / Xcode macOS app (`LSMinimumSystemVersion = 26.0`, arm64) mirroring Skydive's modular separation:

```text
use/
├── Package.swift
├── Sources/
│   ├── CaptureCore/          # ScreenCaptureKit stream, self-window exclusion, multi-monitor compositor, GPU tile-diff, HW JPEG encoder
│   ├── InputCore/            # Tagged CGEvent, IOHIDPostEvent, CursorSpeed (Fitts), drag interpolation, SymbolicHotKey, PhysicalInputMonitor, UserInputInterruption
│   ├── AccessibilityCore/    # AXUIElement transactional snapshot + 9-stage semantic pruning + URL shortener + Secure Input detector
│   ├── ActionDSL/            # Streaming line parser (begin/delta/ready/cancelled), 25+ command primitives, ClickPacing safety gating
│   ├── CerebrasEngine/       # HTTP/2 SSE client for inkling-2-small, prompt_cache_key manager, adaptive reasoning_effort, append-only history + rollover, pluggable Provider protocol
│   ├── MemoryStore/          # SQLite + FTS5 local VFS (tasks, memory.md, preferences.md, session history, optional DesktopRecording)
│   ├── VoiceCore/            # On-device macOS SpeechAnalyzer / AVAudioEngine streaming STT, VAD barge-in, 48 kHz UI sound cues
│   ├── OverlayUI/            # Floating Liquid Glass composer, Metal animated orb, CADisplayLink spring cursor + ripples, vector/platter annotations, ClickPausePill, AVASTiming HUD
│   └── UseApp/               # App lifecycle, Carbon global shortcut (Ctrl+Space), Menu Bar, TCC onboarding, Settings
└── Tests/
    ├── ActionDSLTests/
    ├── AccessibilityCoreTests/
    └── InputCoreTests/
```

---

## Milestone 1: The Ultra-Fast macOS Engine & Core Reflex Loop

**Goal:** Build the rock-solid native Swift foundation—screen capture, tagged input execution, instant human interruption, pruned Accessibility `inspect`, and the streaming Action DSL executor—verified end-to-end before adding polish UI or voice.

### 1.1 `CaptureCore` — Sub-15 ms Capture & Multi-Monitor Compositor
- **`ScreenStreamManager` (`SCStream`):**
  - Continuously runs a lightweight `ScreenCaptureKit` stream at display refresh / capped frame rate (keeping the latest `IOSurface` hot in GPU memory so "taking a screenshot" takes **<2 ms**, never cold-starting capture!).
  - Builds an `SCContentFilter` excluding our own app's PID/windows (`excludingApplications: [currentApp]`) with a dev toggle to include UI when debugging.
  - Optional composite cursor arrow drawn onto the frame so the model always knows exact pointer position.
- **Hardware Scaling & Fast JPEG Encoding:**
  - Use `VTPixelTransferSession` / `CIContext(mtlDevice:)` to scale directly from the `IOSurface` into target picture dimensions (e.g. `1280px` or `1440px` long edge, exact coordinate mapping preserved between *picture pixels* ↔ *macOS desktop points*!) and encode JPEG at quality `0.78–0.85` (~50–90 KB, **<10 ms** on Apple Silicon).
- **GPU Tile-Diff Settle Detector:**
  - Tiny Metal compute kernel (or `vImage` block hash) comparing consecutive frames in a `16×16` grid to detect:
    1. When a UI transition/animation has *settled* after a click (so we capture immediately at 80–150 ms instead of sleeping a hardcoded 500 ms!).
    2. Whether the screen changed meaningfully during idle/wait periods.
- **Multi-Monitor Compositor (`DisplayCompositor`):**
  - When >1 display is connected, renders a single composite image: large primary view (active/peeked display) + bottom/side thumbnail strip of all displays with a crisp red outline on the cursor's display, plus exact coordinate translation tables.

### 1.2 `InputCore` — Skydive-Grade Input & Zero-Fight Human Takeover
- **Synthetic Event Tagging (`TaggedEventSource`):**
  - Create a dedicated `CGEventSource` with a unique `Int64` magic marker via `CGEventSourceSetUserData(source, MAGIC_TAG)` and `CGEventSourceSetLocalEventsSuppressionInterval(source, 0.0)`.
  - Every `CGEvent` we post carries `MAGIC_TAG`, making synthetic vs. physical input separation **100% deterministic**.
- **Mouse, Keyboard, Drag & Hotkey Execution (`DesktopExecutor`):**
  - **Cursor Motion (`CursorSpeed`):**
    - `deliberate` (e.g. ~900 pts/s @ 600 pt calibration) and `balanced` (~1800 pts/s @ 600 pt calibration) using **logarithmic Fitts-like timing** interpolated smoothly at display refresh rate (`CADisplayLink`).
    - `fast` = **0 ms immediate warp/move** (matching Skydive's Fastest mode!).
    - Explicit `move X,Y SPEED` override and smooth local interpolation for straight drags (`hold` → interpolated `move` → `release`).
  - **Unicode Typing (`DesktopText`):**
    - Uses `CGEventKeyboardSetUnicodeString` with a default **`0.25 ms`** inter-event delay (matching Skydive/Sky!), immune to keyboard layout mismatches.
  - **Symbolic Hotkeys (`SymbolicHotKey`):**
    - Maps 25+ semantic actions (`spotlight`, `mission_control`, `space_left`, `space_right`, `focus_menu_bar`, `focus_dock`, `screenshot`, etc.) to the user's actual macOS shortcut bindings.
  - **Pointer-Locked Fallback:**
    - Optional `IOHIDPostEvent` relative movement path for 3D viewports/games when enabled.
- **Instant Human Interruption (`PhysicalInputMonitor` + `UserInputInterruption`):**
  - Global `CGEventTap` (listen-only) ignoring events with `MAGIC_TAG`.
  - Tracks physical `pointer` movement (>threshold px), `keyboard` presses, and `click`/`scroll` independently.
  - **Immediate Reflex on Human Input:**
    1. Instantly cancels in-flight cursor travel/typing and releases any held AI mouse buttons/modifiers (`HeldInputRelease`).
    2. Starts per-modality **quiet period** timers (configurable defaults: pointer ~400 ms, keyboard ~600 ms, click ~800 ms).
    3. Advances `interruptionRevision` and sets **`pictureRequiredAfter = now`**—a hard fence preventing any queued or stale AI command from executing until a fresh post-human screenshot has been sent to Cerebras and acknowledged!
  - **Emergency Stop:** Double-tapping `Escape` (within 400 ms) immediately aborts the active session and releases all input.

### 1.3 `AccessibilityCore` — Surgical `inspect` + 9-Stage Tree Pruning
- **Transactional Snapshot:** Captures the frontmost app's `AXUIElement` tree (with per-call `AXUIElementSetMessagingTimeout` so hung apps never stall the loop), focused element, and currently selected text.
- **9-Stage Semantic Compression Pipeline (copied from Skydive's `UIElementTreeTransformation`):**
  1. `associateTitleUIElements`
  2. `flattenIntoSelectableAncestor`
  3. `pruneNonDescriptiveSubtrees`
  4. `pruneEmptyDisabledElements`
  5. `mergeSingleItemGroups`
  6. `flattenRedundantHierarchy`
  7. `flattenRepetitiveStaticText`
  8. `flattenLinksIntoMarkdownText`
  9. `mergeTextOnlySiblings`
- **URL Shortener & Token Budget Cap:** Compacts noisy query strings/tracking URLs and outputs clean, compact element lines with exact picture-pixel bounding boxes so `inkling-2-small` can click off-the-cuff or read dense tables/text effortlessly.
- **Secure Input Detection:** Detects macOS Secure Input (password fields, 1Password, Touch ID dialogs) to automatically pause typing and protect credentials.

### 1.4 `ActionDSL` — Streaming Line Parser & Command Primitives
- **Ultra-Terse Line Grammar** (one command per line inside an `<actions>` block or plain lines, zero JSON quoting overhead):
  ```text
  move 642,318
  click left
  text Hello from Cerebras!
  press cmd+return
  scroll -400,0
  hotkey spotlight
  inspect
  confirm 3000 820,640 "Send email to Alex?"
  box 100,120,400,200 #3B82F6 id=target
  label 100,90 #FFFFFF style=headline : Click here
  clear_annotations
  wait 400
  done "Sent the email."
  ```
- **Streaming State Machine (`begin` → `delta` → `ready` → `cancelled`):**
  - As SSE chunks stream in from Cerebras:
    - The moment `text ` is recognized → emits `begin(text)` and streams every character chunk immediately as `delta(append: ...)` straight to `CGEventKeyboardSetUnicodeString`!
    - The moment `move X,Y` finishes its digits → begins moving/previewing immediately before the rest of the multi-action burst finishes decoding!
    - If safety gating or human interruption fires → emits `cancelled` and halts the remaining commands in the burst.

### Milestone 1 Deliverable & Verification Gate
- A runnable Swift CLI/headless runner (`use-cli`) + unit test suite that can capture the screen in <15 ms, execute a streamed burst of DSL commands (`move`, `click`, `text`, `hotkey`, `inspect`), yield within **<10 ms** the instant you touch your mouse/keyboard, and print a clean `inspect` tree of any macOS app.

---

## Milestone 2: Skydive-Class Feel — Floating UI, Overlays, Safety Pills & Live Voice

**Goal:** Make the app *feel* like an Apple/Skydive native masterpiece—effortless to invoke, calm and legible to watch, transparent about what it's doing, and steerable by voice or text at any moment.

### 2.1 Global Invocation & Focus Management (`UseApp`)
- **Carbon Global Hotkey (`Control + Space` default, customizable):** Registered cleanly (with optional `SMAppService` helper agent so it stays alive in the background without cluttering the Dock).
- **Non-Stealing Floating Panel (`NSPanel` with `.nonactivatingPanel`):**
  - Opening the composer floats smoothly near the top of the active display (12 pt below the menu bar, matching Skydive's `composerTopOffset = 12`) using macOS 26/27 **Liquid Glass** (`NSGlassEffectView` / SwiftUI `.glassEffect()`).
  - **"Keep Focus in Composer" vs. "Return Focus to Task":** Lets you type follow-up steering while the AI keeps clicking background apps, or dismiss/minimize cleanly while returning keyboard focus to the target app.
- **Guided TCC Onboarding:** Crisp native setup flow for Screen Recording, Accessibility, and Microphone with live permission polling and clean relaunch recovery.

### 2.2 Metal Orb, Animated Cursor & Screen Annotations (`OverlayUI`)
- **Animated Liquid Orb (Metal Shader):**
  - Custom `MTKView` shader reacting dynamically to microphone RMS voice levels, model thinking/streaming state, active clicking, and safety pauses—giving instant peripheral awareness without stealing focus.
- **Animated Agent Cursor & Click Ripples (`AgentCursorOverlay`):**
  - Click-through full-screen transparent `NSPanel` (`ignoresMouseEvents = true`, excluded from `ScreenCaptureKit`).
  - Driven by `CADisplayLink` spring physics showing smooth pointer trails, gentle click ripples, and a subtle status pill (`"Clicking Save…"`, `"Inspecting Safari…"`, `"Paused — you have control"`).
- **Vector & Liquid Glass Annotations (`DrawingOverlay`):**
  - Renders model-emitted `box`, `rect`, `circle`, `line`, `polyline`, `label` (with macOS Dynamic Type styles + inline SF Symbols), and frosted `platter` callouts—individually dismissible or cleared via `clear_annotations`.
- **Interactive Safety Confirmation Pill (`ClickPausePill`):**
  - Triggered either by the model's `confirm` command or by our **deterministic client-side safety rules** (destructive clicks/commands, sending messages/emails, terminal `rm`/`sudo`, password/payment fields).
  - Anchors right next to `(X, Y)` with a clean progress ring: press **`Tab`** to approve immediately, let countdown expire (optional for low-risk), or move mouse / hit **`Esc`** to cancel.

### 2.3 On-Device Live Voice Steering & Barge-In (`VoiceCore`)
- **Zero-Latency Local Streaming STT:**
  - Uses Apple's native macOS 26/27 **`SpeechAnalyzer` / `SpeechTranscriber`** (or fallback local `whisper.cpp` / Apple `SFSpeechRecognizer` on-device) fed by `AVAudioEngine` at 48 kHz.
  - **Full-Duplex Barge-In:** Lightweight energy + speech VAD detects when you start speaking while the agent is acting:
    - Immediately softens/pauses pending non-safe clicks if you say *"wait" / "stop" / "no"* or issue a redirection.
    - Streams live partial transcript directly into the floating composer pill so you see your words in real time.
    - As soon as a clause completes (~250–350 ms endpointing), injects your spoken steering straight into the Cerebras loop (cancelling any stale in-flight request via `URLSessionTask.cancel()`!).
- **Tactile Audio Cues:** Short, subtle 48 kHz voice start/end chimes (`SystemSound`) so voice toggling feels physical and immediate.

### Milestone 2 Deliverable & Verification Gate
- Launch via `Ctrl+Space` from any app → floating Liquid Glass composer appears in <50 ms → speak or type a command → watch smooth cursor motion, ripples, and vector annotations → move your physical mouse or say *"wait, stop"* and verify instant pause with zero cursor fighting.

---

## Milestone 3: Cerebras `inkling-2-small` Engine, Prompt-Cache Optimization, Memory VFS & Telemetry

**Goal:** Wire up **Cerebras `inkling-2-small`** with every latency, caching, grounding, and reliability trick needed to approach Skydive's speed and accuracy—while keeping the provider interface cleanly swappable.

### 3.1 `CerebrasEngine` — Maximizing `inkling-2-small`'s 2,000 tok/s Speed
- **Persistent HTTP/2 SSE Client:**
  - Single warm `URLSession` (`httpMaximumConnectionsPerHost`, HTTP/2 multiplexing, TLS session resumption) to `https://api.cerebras.ai/v1/chat/completions`.
  - Pre-warms TCP+TLS connection the instant the user presses `Ctrl+Space` (before they finish typing/speaking—our HTTP/2 equivalent of Skydive's `WebRTCReservation`!).
- **Strict Prompt-Cache Architecture (`prompt_cache_key`):**
  - Pass a stable `prompt_cache_key` per session/window so Cerebras routes consecutive turns to the same warm cache shard.
  - Keep message prefixes **100% byte-identical and append-only** across turns:
    - System prompt (static rules, DSL grammar, display dimensions, symbolic hotkeys) stays fixed at index 0.
    - Each turn appends a compact `user`/`tool` message containing: monotonic timestamp, cursor `(x, y)`, active app/window title, any human-interruption NACK or `inspect` output, and the hardware-scaled base64 JPEG.
  - Monitor `usage.prompt_tokens_details.cached_tokens` on every turn to verify **>90% cache hit rates**.
- **Adaptive `reasoning_effort` Controller (The Speed Secret):**
  - **Turn 1 (new user goal) & Complex Recovery:** `reasoning_effort: "low"` (or `"medium"` if stuck after 2 failed actions) — at 2,000 tok/s, 200 tokens of planning costs only **~100 ms** and prevents dumb misclicks.
  - **Routine Visual Reflex Turns:** **`reasoning_effort: "none"`** — zero thinking tokens, straight into compact DSL action bursts (`move` + `click` + `text` + `press`) decoded in **5–30 ms**!
  - User-selectable speed tier in Settings (mirroring Skydive): **Fastest** (`reasoning_effort: "none"` + `CursorSpeed.fast`), **Balanced** (`"low"` + `CursorSpeed.balanced`), **Careful** (`"medium"` + `CursorSpeed.deliberate` + stricter `ClickPacing`).
- **Pipelined Execution + Capture Overlap:**
  - As soon as a command burst starts executing locally, `CaptureCore` monitors the GPU tile-diff stream; the moment the UI settles after the final action (or immediately after a fast click), the next JPEG is encoded and fired to Cerebras with zero artificial sleep!
- **Pluggable `ModelProvider` Protocol:**
  - Default implementation: `CerebrasInklingProvider` (`inkling-2-small`, OpenAI-compatible SSE).
  - Cleanly swappable with OpenAI (`gpt-6.1-terra`), Anthropic, Gemini, or a future self-hosted persistent-KV `inkling-2-small` server with zero changes to `CaptureCore`, `InputCore`, `ActionDSL`, or `OverlayUI`.

### 3.2 `MemoryStore` — Local SQLite VFS & Seamless Context Rollover
- **SQLite + FTS5 Database (`use.sqlite3`):**
  - Stores `tasks` (`active`, `queued`, `done`), virtual note files (`memory.md`, `preferences.md`, per-task scratchpad notes bounded by word limits), and searchable session history.
  - Exposes compact `vfs` DSL commands (`vfs_read`, `vfs_write`, `vfs_patch`, `vfs_search`) so the model can track multi-step workflows across apps.
- **Automatic Context Window Rollover (`contextResetPercent`):**
  - After ~20–25 image turns (or when token count hits e.g. 60% of the active context budget), cleanly starts a fresh `prompt_cache_key` window seeded with:
    1. Static system prompt
    2. Compact task state + `memory.md` + recent action summary
    3. Fresh full-resolution screenshot
  - Keeps TTFT flat and cache-friendly even during 30-minute sessions!

### 3.3 `AVASTiming` Developer HUD & Optional Session Recorder
- **Live Per-Turn Latency Breakdown HUD (toggleable):**
  - `Capture → JPEG` (ms + KB)
  - `Cerebras TTFT` (ms) + **`Prompt Cache Hit %`** (`cached_tokens / prompt_tokens`)
  - `Decode` (ms + live **tok/s** + `reasoning_effort`)
  - `Local Execution` (ms)
  - `Total Glass-to-Action` (ms)
- **Optional `DesktopRecording` Mode:**
  - Saves segmented MP4 (`AVAssetWriter`) + JSONL log of prompts, DSL actions, `AXUIElement` snapshots, and timings for debugging edge cases or building a dataset later.

### Milestone 3 Deliverable & Verification Gate
- Full end-to-end live desktop control on macOS powered by Cerebras `inkling-2-small`:
  - **Target metrics:** <15 ms capture+JPEG, >90% prompt cache hit rate on turns 2+, 1,500–2,000+ tok/s decode, **~250–450 ms** per visual action (and <100 ms per action inside multi-step bursts), <10 ms human interruption yield, and smooth multi-step task completion across Safari/Chrome, Finder, Notes, Mail, and Terminal.

---

## Latency Budget Summary (Target Feel)

| User Experience Moment | Target Latency | How We Hit It |
| :--- | :---: | :--- |
| Press `Ctrl+Space` → Composer ready | **< 40 ms** | Native SwiftUI `NSPanel` + pre-warmed Carbon hotkey + TLS pre-connect |
| Touch mouse / press key → AI yields | **< 10 ms** | Tagged `CGEvent` tap + atomic cancellation + `pictureRequiredAfter` fence |
| Routine UI click / navigate turn | **~250–400 ms** | Hot `SCStream` `IOSurface` → HW JPEG + HTTP/2 + Cerebras block cache + `reasoning_effort: "none"` + 2,000 tok/s |
| Multi-action burst (e.g. click + type + Enter) | **~50–120 ms / action** | Streaming `begin`/`delta` execution overlapping with 2,000 tok/s decode (`0.25 ms`/char typing) |
| Voice steering barge-in | **< 300 ms** | On-device macOS `SpeechAnalyzer` + local VAD + in-flight HTTP cancel |
