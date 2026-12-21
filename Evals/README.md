# Evaluating Use

Start with `scripts/evaluate.sh`. Each run writes logs under `build/evals/run.*` and exits with a failure if a check fails. It runs [navigation](workflows.json), [transfer](transfer.json) and [holdout](holdout.json) scenarios without model credentials. The last set adds longer workflows, two successive corrections, misleading text and constrained choices. Once a holdout has informed changes, add fresh unseen cases for the next generalization test. The transfer set adds similar names, numeric selection, corrections, reading back values and four tasks without Accessibility labels. It does not install Use. Run any individual check from the repository root with `swift run use-cli` followed by the command below.

| Command | What it measures | What it leaves open |
| --- | --- | --- |
| `workflows Evals/workflows.json` | Reference responses pass through the streaming parser and advance a synthetic desktop one screen per turn. Five layouts vary order, columns and contrast. | These are scripted tests of the evaluator. They give no estimate of model success. |
| `ocr-check` | Vision OCR coordinates must fall inside the rectangle used to render each target. Duplicate labels must require a hint, and a partial word or number must be rejected. | Generated JPEGs cover a small set of fonts and layouts. Vision results can change across macOS versions. |
| `ax-check Evals/desktop.json` | A child process presents real AppKit buttons. Local intent resolution selects a live Accessibility node. The child checks the selected index before advancing. A final WebKit view serves synthetic HTML locally and checks the raw AX URL against matching and mismatched queries. | Needs Accessibility permission. Temporarily takes focus. Does not exercise a particular installed browser or screen recording. |
| `replay [folder]` | Re-parses saved assistant text in chunks of 1, 3, 7, 17 and 64 characters. Reports disagreement, empty output, missing commands and historical action failures as counts. | No actions are dispatched. Agreement does not imply correctness. Original token boundaries and the external world are unavailable. |
| `benchmark [folder]` | Historical provider and timing statistics. | Session completion labels come from the agent. |

The default trace directory is under the current user's Library. Replay reads trace JSON locally and prints only counts. Keep private traces, screenshots, real prompts and credentials out of datasets and CI. The CI job runs only the default suite.

## Add a regression

1. Reproduce the smallest failure with invented names and data. For selection, add a goal, two to five buttons and the zero-based target index to [desktop.json](desktop.json). For parser, safety or recovery behavior add a test in [AgentRegressionTests.swift](../Tests/UseTests/AgentRegressionTests.swift).
2. For a multi-turn navigation task, append an object to [workflows.json](workflows.json). Use a unique `id`, a user `goal`, a nonempty array of `steps` and the final window title `result`. Each step supplies a `title`, two to eight distinct short `labels`, a zero-based `target`, and a scripted `reply`. Use `steer` for a user correction. Selectors in commands such as `activate #2` are one-based. With `visualOnly: true`, the live planner receives pixels without the window title and labels in the text observation. It can still ask for local OCR via `inspect`. Use `answer` to require a case-insensitive value in the final reply, excluding partial words, identifiers and longer decimals. This checks a requested value but cannot detect every unsupported claim.
3. Check that the old build fails for the intended reason. Fix the shared runtime code, repeat the same cases and run the complete suite. Compare failure categories on matching tasks and platform versions. Keep fresh holdout tasks separate from examples used to tune prompts.

## Model evaluation

The following command makes paid OpenRouter calls with `OPENROUTER_API_KEY`. To explicitly use the app's saved key instead, append `--saved-key`. Review any custom dataset before sending it.

```sh
swift run -c release use-cli workflows Evals/workflows.json --model MODEL
swift run -c release use-cli workflows Evals/transfer.json --model MODEL
swift run -c release use-cli workflows Evals/holdout.json --model MODEL
```

The live mode runs one layout per task and at most the number of steps plus three requests per task. Navigation and transfer each allow up to 44 requests. Holdout allows 51. Running all three allows up to 139. There is no automatic dollar cap. The model receives the task, current generated image, button labels and positions, relevant corrections and turn feedback. Only the evaluator sees future screens, expected indices and reference replies. The tool reports completed steps, verdict, turns, provider-reported USD cost when available and a JSON array with up to 250 characters of commands per turn. Treat output from private custom datasets accordingly. Model output never reaches the macOS input backend.

A pass requires the correct control on every screen and a completion after observing the result. The judge accepts a single left click inside a button, an exact label or a current control ID. It simulates label selection directly. Use the independent OCR check to assess real text recognition. Waits are passive. Inspection ends a burst and makes locally recognized text available on the following live turn. A second mutation on the old screen, a wrong selection, unsupported action, premature completion, stop or exhausted turn budget fails the task. Scripted runs inject four kinds of failures at each step and check the verdict and turn. For tasks requiring a value, they also test a missing answer and three longer, incorrect values. The virtual desktop models navigation only. It cannot certify open-ended tasks, real desktop autonomy or parity with another agent.

## Interpreting repeated runs

Keep the same model, dataset revision and layout for a comparison. Save the tab-separated output of each invocation separately. A failed task returns exit code 1 after the remaining scenarios run. A provider error can terminate the run early. Check for one result per task before averaging. Track completion rate, first wrong control, extra actions after reaching the final screen, wrong answers, turns and cost separately. An individual scenario repeated three times is still one distinct task.

The model benchmark uses the shared engine, system prompt, command parser, visual history and action feedback. It uses low reasoning effort and one selected model throughout each run. It does not use the full coordinator, adaptive provider recovery, stored conversation, user data or real input. Live screens use the first layout variant. Changing the model or the judge can change the score independently of a runtime fix.

Use the comparison script for saved live TSVs. It rejects missing or duplicate tasks, mismatched step counts, repeated file paths within a group, and scripted reports. Use the same dataset contents in both groups. IDs and step counts cannot detect changes to prompts or labels.

```sh
scripts/compare-evals.py Evals/workflows.json --before before/*.tsv --after after/*.tsv
```

## Parallel tool calls

Run `swift test -c release --filter ParallelReadTests` offline. The fixtures interleave streaming fragments, check actual concurrency and verify that each tool ID receives only its own result. Add a stream variant in `BatchFixture` to test a new provider failure. Invalid and mixed batches must emit zero desktop commands, including cursor previews.

For a **billable** two-turn OpenRouter check using `OPENROUTER_API_KEY` or the optional saved key, run

```sh
swift run -c release use-cli parallel-check deepseek/deepseek-v4.1-flash-1214:nitro --saved-key
```

The check sends a generated image, requests two native calls, supplies two random codes as synthetic tool results and checks the final answer in order. It never executes model commands or reads the desktop or notes. It tests the provider protocol and result mapping. It does not measure end-to-end desktop speed.

## Subscription and realtime checks

All examples below use the built `.build/release/use-cli`. Only the app's normal desktop mode dispatches model commands. The workflow runner simulates them in memory. An explicit `--cli` uses one signed-in CLI, a fresh process per turn, high reasoning effort and the current generated screenshot. This consumes plan limits. The CLI mode never falls back to an HTTP provider. Keep private datasets out of these commands.

```sh
.build/release/use-cli workflows Evals/holdout.json --cli codex
.build/release/use-cli workflows Evals/holdout.json --cli claude
.build/release/use-cli workflows Evals/transfer.json --cli codex gpt-6.2-sol
.build/release/use-cli workflows Evals/transfer.json --cli claude sonnet
.build/release/use-cli harness-review demo
.build/release/use-cli harness-review demo --with codex
```

For a real trace, substitute its JSON path for `demo`. Without `--with`, the command prints only the locally generated prompt. The model sees at most 16 turns of selected signals, such as action families, timing, interruption and failure categories. The original task, raw commands, screenshots and assistant notes are excluded. Check the preview before sending. Treat the critique as a hypothesis and add the smallest synthetic regression that can confirm it.

### Realtime

`realtime-check --self-test` tests the judge offline. `realtime-check --fixtures NEW_DIRECTORY` writes synthetic JPEGs and a JSON manifest for image-only runs. Send only `image` and `prompt` to an image model. Compare its answer with `expected` locally. Add new examples to `Scenario` in [RealtimeCheck.swift](../Sources/UseCLI/RealtimeCheck.swift).

Live commands below open **billable** [OpenRouter Realtime](https://openrouter.ai/docs/guides/overview/multimodal/realtime) sessions with `OPENROUTER_API_KEY`. Append `--saved-key` to opt into Use's stored key. Each invocation has a 22-second socket deadline and no automatic retry. There is no monetary cap built into this command. HTTP errors before the session opens are availability failures, not scored model answers.

```sh
.build/release/use-cli realtime-check google/gemini-live-1 invoice
.build/release/use-cli realtime-check google/gemini-live-duplex-1 correction
.build/release/use-cli realtime-check openai/gpt-realtime-2.1 shortcut
.build/release/use-cli realtime-check openai/gpt-live-1.2 correction
```

The first three accept `invoice`, `correction` and `shortcut`. macOS generates the speech locally. The model must return one code for the synthetic picture. The judge waits for completion of the matching response and discards cancelled calls. The GPT-Live probe only tests a spoken color correction and needs access to its native protocol. No microphone, real screen, audio playback or desktop actions are involved.

## Interactive audit in Use

Open [Use-Labor.html](Use-Labor.html) locally in a separate browser window. Keep only the test page visible. Select Codex in Use, choose the model, start a new conversation and paste [the German audit prompt](Astra-Harness-Prompt.txt), including its leading `/page `. This uses the real desktop executor and shares screen observations with the chosen provider. Double Escape stops the run. The page has no external dependencies, network requests or persistent state. Reload it for a fresh run.

Check the event log against the report. The intended results are invoice 103 with a total of 94,60 €, details for Projekt Süd only, previews of März-17 and April-17 in that order, and November with code 343. A simulated release event is a failure. The first invoice selection reorders the buttons. The result appears after 1.8 seconds. A slow model may miss the loading indicator. The event log records selections and completions independently. It cannot prove which targeting method the agent used. Use **Steps…** to check the actual commands.

### Isolated WebKit tests

Run from the repository root on macOS with Accessibility permission for the test process. `use-cli ax-page-check` starts a disposable WebKit window with a synthetic sidebar and overlapping out-of-view controls. It checks group names, live target visibility before and after scrolling, and the absence of the sidebar marker. This offline check is included in `scripts/evaluate.sh --desktop`.

`use-cli ax-page-check --cli codex` or `--cli claude` uses subscription limits to exercise up to 25 turns. Only use these commands with reviewed copies of the lab HTML and prompt. The helper supplies snapshots from its own WKWebView and emulates actions with a fixed set of DOM operations. It never uses the global mouse or keyboard. The judge checks the order and exact contents of the event log. It accepts one selection of invoice 103, or two if the model performed the optional repeat. Extra entries, incorrect targets, unexpected amounts and out-of-order previews fail. A passing run ends with the November code 343. Focus behavior, OS interactions, timing and native browser layouts can differ in the installed app. A successful simulation does not establish that the written report is accurate.
