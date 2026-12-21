<img src="../assets/icon.svg" width="64" height="64" alt="">

# Use guide

Use is a macOS desktop assistant. Press **Control + Space** to open the composer. The stacked-layers menu offers the tools below. Double Escape stops an active desktop run. Background research has its own Stop button.

The composer keeps the original request and up to five recent exchanges in memory, including corrections and the outcome of each run. Follow-ups can continue after a stop or handoff. The configured model receives a bounded text history to decide whether the next request continues that conversation. A separate task starts fresh. Use the pencil button or `/new` while idle to start over explicitly. Restarting Use also clears this conversation. Saved traces and learned skills are separate.

After an open_url command, Use discards actions planned on the previous screen. It checks the active web document URL through Accessibility for up to four seconds. A missing or ambiguous document, or a redirect to a different host or path, can pause the task. This check also applies to direct links and saved visits. A real human verification step stays with the user.

## Try it

| Enter in the composer | What happens |
| --- | --- |
| `/page Find the visible invoice total` | Work on one visible web page. The model receives a masked image, page controls and page-only inspection. |
| `/fill` | Preview a batch of file renames locally. |
| `/column Add 19% VAT to these prices` | Select visible labels, preview a new column and pin results to the window. |
| `Recherchiere im Web die Öffnungszeiten des Louvre` | Let the agent choose a background lookup for an explicit research request. |
| `/web Compare https://swift.org and https://www.rust-lang.org` | Read up to three public HTTPS pages in the background. |
| `/skills` | Review previously verified navigation steps and saved rename patterns. |

### Page mode

Start a new request with `/page ` and keep the target browser window unobstructed. Use requires one identifiable web document and stops if its identity changes. The model starts with fresh context, without earlier chat, learned notes or custom instructions. Only the visible web document is retained in the Accessibility snapshot. Use masks the rest of the picture before recording, OCR and model input. The screenshot mask is rectangular. Anything visible over or within that rectangle may still appear, including popovers. The page itself may contain sensitive information. Local traces are still recorded.

Use keeps a short change history for the current page task. It summarizes up to 20 observations using control IDs, positions, focus and selection length when available. It excludes field values and labels. A wait for a requested page condition checks for changes in the visible Accessibility tree for up to 2.6 seconds. The model must verify the condition using the next observation.

Page mode permits a limited set of controls, clicks, scrolling at explicit coordinates, and editing inside a focused field. Model-directed searches, launching apps, menu commands, file access and general shortcuts are disabled. The page can still react to clicks, so only use trusted pages and supervise the run. Without the prefix, regular desktop sessions can still include the surrounding desktop and native controls.

### Parallel reads

Use automatically offers up to five independent reads in one turn on compatible OpenRouter vision models. The model can combine accessibility inspection (`inspect_ui`), text recognition (`ocr`), requested notes (`read_memory`), public searches (`web_search`) and public HTTPS pages (`read_page`). The session view shows each operation's status and duration. A slow read can hold up the next turn.

Screen reads share one observation. In `/page` mode only page inspection and OCR are available as read tools. A note read requires a matching request such as “Use my preferences” or “Read memory.md”. Public queries must come from the current request. Page URLs must appear in it verbatim, without credentials, query strings or fragments. Searches and pages share the three-lookup limit with regular research. Results go to the selected model.

Use waits for the full plan before acting. A mixed batch of reads and desktop actions is rejected. Clicks, typing and other actions stay in a single ordered `desktop_actions` call. A provider that rejects the extra tools can fall back to desktop-only calls. Codex and Claude subscriptions keep their existing command protocol.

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

The agent can issue `research QUERY` to answer on the card or `research_then QUERY` to reuse the findings in a subsequent step. Either ends its action burst. The desktop agent still observes the screen for normal prompts. Use `/web` for the standalone reader. For agent-initiated lookups, the query must come from an explicit web request, a supplied public HTTPS link, a product comparison or a direct benchmark search. For a request like “Suche nach LLM benchmarks”, the agent must use the entire topic from the latest request. Use rejects local contexts such as Mail or Finder on this path and does not add terms from memory. If a shopping query is reworded, only a contiguous sequence of matching words from the user’s request is searched. A failed lookup blocks desktop actions until a permitted retry or new instructions. The local filter rejects some requests, including links containing query strings, and limits each run to three distinct queries. It is a heuristic. Avoid including private data in a web request.

For a recognized follow-up such as “Dann schau doch im Browser nach”, Use keeps the most recent user request for up to five minutes in the running process. It asks for a search term if the context is missing or looks private. Otherwise it sends the preceding question to Google in your default browser. It checks the browser and query and restricts the agent to reading and scrolling the results. This mode excludes saved notes and history tools. Variants with an explicit new topic use the normal agent.

### Timed input and learning during a task

Describe a game or keyboard practice task in the composer. The model reads the instructions and can plan an entire pattern. For instance, `rhythm 4 a:90 a+s:120 s:80 -:50` holds A, adds S, releases A, then releases S for the gap. It repeats four times on a local clock. The model can also use `release KEY` to lift one key.

With `practice` in place of `rhythm`, repeating a plan explores different durations around the best measured attempt. Optional `| score Points` and `| until Review` clauses select a numeric label to maximize and a visible stopping cue. Use reads accessibility labels and falls back to local OCR. It returns control to the model after the sequence, a matching cue or substantial changes to the controls. Restarting, changing the keys and judging success are model decisions. Each trial can last up to 45 seconds, including all phases and repetitions. A run has 450 seconds of total timed input and the desktop turn limit. Non-game practice also has a ten-trial limit. Input is bound to the target process. User input, a focus change or Stop interrupts it.

For explicit gameplay, a bare key hold becomes a bounded probe. Consecutive phases with the same key generate one key-down and one key-up. The runtime samples motion on a 96 × 60 luminance grid in the target window. A responsive input can be held longer on the next attempt. Two trials without reliable motion require a different key set unless the score or stop cue indicates progress. The agent can compare the previous and current frame during play. Consecutive compatible timed sequences are combined. After a focus click, the runtime rechecks the application, window, page origin, focus and user input before pressing any keys. The runtime also compares named numerical readings from Accessibility and OCR before and after the action. It flags overshoot and estimates correction times for simple inputs. Screen motion alone cannot establish progress.

Ordinary desktop tasks also get feedback on new or missing controls and repeated transitions. The trial history belongs to this task. There is no model training or automatic playback of game controls in future sessions. Missing accessibility information, hard-to-read scores, variable rendering speed and incorrect model plans can limit success.

### App and document boundaries

For model-driven tasks in apps hosting web content, Use first asks the configured model to identify the intended target from the request alone. This extra text request adds latency and can misclassify ambiguous requests. Direct single-step commands and reviewed local skills have separate paths.

When the target is the host app, the planner receives native controls and actual app menu dialogs. It gets no new screenshot in this mode. Raw mouse and keyboard commands are blocked. A control must have a unique match and a live Accessibility parent chain to the focused native window outside web content. Web-rendered settings can therefore be unavailable. For tasks inside a document, Use stops on a detected change of app or web origin. Human verification is handed back to the user. Repeated failed or idle recovery turns are bounded.

### Interactive routing

- Exact single-step requests for supported shortcuts, scrolling, installed apps, public HTTPS links and unique controls can run locally. For multi-step app launches Use prepares app notes and possible next controls while waiting. It rechecks the app, user input, role and label before focusing a field or selecting a tab. Late predictions are discarded.
- OpenRouter defaults to DeepSeek Flash 1214 for new settings. Use keeps your saved model. Automatic routing increases reasoning on difficult steps and can send the task and current screen to the recovery model (default Claude Haiku 5.5) after three failures on automatic latency routing. Clear the recovery model or disable automatic routing in Settings to opt out. Settings also control lookahead and native vs. text commands.
- Use reads the public OpenRouter model catalog for image, tool and reasoning support. A model switch starts with a fresh screen, the user goal and recent actions. Ordinary tasks send at most one full image and one cumulative crop at a time. Motion comparison can send two consecutive frames. Identical frames reuse the last image in the request history. Traces record the selected model, route, upstream, bytes, image mode, token counts, reported cost and elapsed time.

### Codex and Claude Code

In **Settings → Models**, choose **Codex** or **Claude**, select a model, and save. Use looks for the official CLI in `~/.local/bin`, Homebrew, `/usr/local/bin` or the Codex app. Sign in with `codex login` or `claude auth login` in Terminal first. Use checks for a ChatGPT or Claude account before calling the CLI. Keep the CLI current. A missing login or unsupported CLI version stops the request. The app does not import account credentials or silently retry through a paid API.

**Desktop mode can operate your Mac.** Each step shares your task, relevant history, memory and screen observations with the selected service through its CLI. Each turn consumes subscription usage and may take several seconds. The CLI returns proposed Use commands. Use validates the whole reply before handing those commands to the desktop executor and its usual safeguards. Voice transcription is configured independently. Double Escape stops the run.

Open **Settings → Sessions → Steps…** to inspect commands, outcomes, timings and optional model feedback locally. **Review…** opens a separate diagnostic prompt with selected event categories. Inspect it before sending it to either reviewer. You can try **Harness Review** with a synthetic example. Advice is displayed as text only. See [the evaluation guide](../Evals/README.md) to compare models on generated windows without letting them control the desktop.

### Updating the signed app

`scripts/build-app.sh --package-only` creates a signed build without replacing the installation. For a locally signed installation the build reuses the certificate identified by the installed app. Before replacing an app the installer verifies both signing requirements. A missing local identity or incompatible requirement stops the replacement. To check the installed app's existing permissions without requesting them, use the app process itself.

```sh
report="$(mktemp)"
open -n -W -g --stdout "$report" /Applications/Use.app --args --check-permissions
cat "$report"
rm "$report"
```

## Agent evaluations

Run `scripts/evaluate.sh` from a macOS checkout. It runs the release tests, scores 24 scripted workflows in five layouts, injects errors into the workflows, and checks Vision OCR on generated screens. Reports go to a fresh directory under `build/evals/`. The pull request workflow runs this same command. Use `--debug` for a faster development build.

For a local run with private trace replay and real Accessibility actions use `scripts/evaluate.sh --traces --desktop`. The desktop check briefly activates a disposable test window. It needs Accessibility permission and an unlocked desktop. No paid model calls run in either command. See [the evaluation guide](../Evals/README.md) for the datasets, scoring rules and an opt-in model run.

## Runtime and verification

Screen capture excludes Use by default. When its floating composer covers the target, Use directs its own synthetic clicks and scrolling to the underlying window. The Stop button remains available to physical input. Some apps may decline directed events.


`await app NAME`, `await window TITLE`, `await element LABEL` and `await focused LABEL` check a target for up to three seconds. `await changed` and `await settled` use the screen stream. Legacy `wait MS` uses the requested interval as a deadline capped at five seconds. A timeout ends the burst and requests a fresh observation. The interpreter supports `activate #ID`, `focus #ID`, `if_exists LABEL` / `else` / `end` and `pin #ID | TEXT`. Visual stability alone cannot establish task success. An `inspect` ends the current burst. The next observation includes an Accessibility tree and, when available, OCR text from the same frame cropped to the window. OCR for inspection and text clicks has a 1.2 second deadline. Ambiguous text targets require a clear position hint or a unique control ID.

Run `swift test` or `swift test -c release`. Run `scripts/build-app.sh --package-only` for a signed local bundle. Running the script without arguments also quits the existing app and installs it under Applications.

Run `swift run use-cli model-check 50 deepseek/deepseek-v4.1-flash-1214:nitro thinkingmachines/inkling-2-small anthropic/claude-haiku-5.5 meta/muse-ember-1.1` to compare synthetic first-click tasks. This uses paid OpenRouter requests with `OPENROUTER_API_KEY` or the explicit `--saved-key` option. The command prints tab-separated fixture number, model, milliseconds to first correct click (or miss/error), first token time, cost, provider and output. It sends generated images only and executes no returned commands.

Run `swift run use-cli benchmark` to summarize completed local desktop traces. An optional folder argument accepts one session or a parent directory. Compare matched workloads and providers. The first-command metric starts at capture in new traces. Older traces started it after capture. Session status is reported by the agent and needs independent success verification. The individual timing stages may overlap. The new total measures elapsed time directly.

Desktop traces may contain screenshots, model outputs and user input. Review them before sharing. Standalone web research and local skill runs are separate from the desktop trace benchmark. Agent-initiated research and timed trials contribute to the elapsed time of the corresponding turn.
