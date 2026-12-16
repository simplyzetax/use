<img src="assets/icon.svg" width="64" height="64" alt="">

# Use

Use is a macOS desktop assistant. Press **Control + Space** to open the composer. The stacked-layers menu offers the tools below. Double Escape stops an active desktop run. Background research has its own Stop button.

## Try it

| Enter in the composer | What happens |
| --- | --- |
| `/fill` | Preview a batch of file renames locally. |
| `/column Add 19% VAT to these prices` | Select visible labels, preview a new column and pin results to the window. |
| `Recherchiere im Web die Öffnungszeiten des Louvre` | Let the agent choose a background lookup for an explicit research request. |
| `/web Compare https://swift.org and https://www.rust-lang.org` | Read up to three public HTTPS pages in the background. |
| `/skills` | Review previously verified navigation steps and saved rename patterns. |

### File Autofill

Choose up to 250 regular files. Enter an example for the first file without its extension, or choose **Show in Finder**, rename the highlighted file there and return to Use. Use checks that the original file was renamed in the same folder and leaves that example alone. Example recognition supports repeated source names, dates, known invoice fields and a trailing 01.

Drag the handle down or choose **Fill all**. Review the destination names and choose **Rename**. **Undo last rename** restores the last batch while Use is running, provided the files still match. If a batch fails midway, Use attempts to roll it back and reports conflicts.

Patterns support `{name}`, `{n}` (01, 02, …), `{date}` (file modification date), `{invoiceDate}`, `{company}` and `{amount}`. Invoice extraction uses unambiguous German or English labels on the first three pages of PDFs up to 30 MB. No OCR. Missing fields or conflicting names block the batch.

### Screen Autofill

Open the target window first. Select up to 24 labels by clicking or dragging over the list. **Preview** sends the selected text and rule to the configured model. **Pin results** places those answers on the original window. The answers are snapshots. Their positions track accessible controls and Use hides pins when it loses the target. Custom canvases, virtualized tables and app-specific accessibility trees can limit coverage. Clear pins from the composer or menu bar.

### Skills and voice

With auto-learning enabled, Use stores verified app launches, HTTPS routes without query strings, named controls and their checks in the local skill library. Typed content and raw mouse coordinates disqualify a route. A repeated matching request shows the exact steps for review. Choose **Run** to execute locally or **Use model instead** to re-plan. Only the recorded navigation is replayed. A failed check stops the run. Autofill patterns are also available from the Patterns menu.

Draft text and partial speech warm the accessibility snapshot, search local memory and match saved skills. Only a submitted prompt or completed utterance starts desktop actions. Speech recognition uses on-device recognition where available.

### Background research

Use loads pages in separate nonpersistent WebKit views without desktop input or your existing browser login. A question without explicit links goes to DuckDuckGo. Page text goes to your configured model. Use **Stop** in the research card to cancel. JavaScript-heavy sites, sign-ins and bot challenges can prevent reading. This mode does not provide an independent macOS login or control arbitrary desktop apps in the background.

The agent can issue `research QUERY` to answer on the card or `research_then QUERY` to reuse the findings in a subsequent step. Either ends its action burst. The desktop agent still observes the screen for normal prompts. Use `/web` for the standalone reader. For agent-initiated lookups, the query must appear verbatim in an explicit web request or be a provided HTTPS link. The local filter rejects some requests, including links containing query strings, and limits each run to three distinct queries. It is a heuristic. Avoid including private data in a web request.

### Timed input and learning during a task

Describe a game or keyboard practice task in the composer. The model reads the instructions and can plan an entire pattern. For instance, `rhythm 4 a:90 a+s:120 s:80 -:50` holds A, adds S, releases A, then releases S for the gap. It repeats four times on a local clock. The model can also use `release KEY` to lift one key.

With `practice` in place of `rhythm`, repeating a plan explores different durations around the best measured attempt. Optional `| score Points` and `| until Review` clauses select a numeric label to maximize and a visible stopping cue. Use reads accessibility labels and falls back to local OCR. It returns control to the model after the sequence, a matching cue or substantial changes to the controls. Restarting, changing the keys and judging success are model decisions. Each run allows ten timed trials of up to 45 seconds each. Input is bound to the target process. User input, a focus change or Stop interrupts it.

Ordinary desktop tasks also get feedback on new or missing controls and repeated transitions. The trial history belongs to this task. There is no model training or automatic playback of game controls in future sessions. Missing accessibility information, hard-to-read scores, variable rendering speed and incorrect model plans can limit success.

## Runtime and verification

Screen capture excludes Use by default. When its floating composer covers the target, Use directs its own synthetic clicks and scrolling to the underlying window. The Stop button remains available to physical input. Some apps may decline directed events.


`await app NAME`, `await window TITLE`, `await element LABEL` and `await focused LABEL` check a target for up to three seconds. `await changed` and `await settled` use the screen stream. Legacy `wait MS` uses the requested interval as a deadline capped at five seconds. A timeout ends the burst and requests a fresh observation. The interpreter supports `activate #ID`, `focus #ID`, `if_exists LABEL` / `else` / `end` and `pin #ID | TEXT`. Visual stability alone cannot establish task success.

Run `swift test` or `swift test -c release`. Run `scripts/build-app.sh --package-only` for a signed local bundle. Running the script without arguments also quits the existing app and installs it under Applications.

Run `swift run use-cli benchmark` to summarize completed local desktop traces. An optional folder argument accepts one session or a parent directory. Compare matched workloads and providers. The first-command metric starts at capture in new traces. Older traces started it after capture. Session status is reported by the agent and needs independent success verification. The individual timing stages may overlap. The new total measures elapsed time directly.

Desktop traces may contain screenshots, model outputs and user input. Review them before sharing. Standalone web research and local skill runs are separate from the desktop trace benchmark. Agent-initiated research and timed trials contribute to the elapsed time of the corresponding turn.
