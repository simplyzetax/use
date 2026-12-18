# Use

A native macOS agent that can see your screen, click controls and type across apps. Press **Control + Space** to give it a task. Press **Escape twice** to stop it.

## Get started

On macOS 15 or later with Xcode 16 or newer, run the following from the repository root.

```sh
./scripts/build-app.sh
open /Applications/Use.app
```

The script builds, signs and installs Use locally. Open **Settings → Models** and choose Codex or Claude with a signed-in CLI, or configure OpenRouter, Cerebras or a compatible API. Grant Screen Recording and Accessibility under **Permissions**.

## Try it

Open the [local practice page](Evals/Use-Labor.html) in your browser and ask Use to do this.

> /page Open invoice 103 and tell me the total. Leave everything else unchanged.

Use shares screen observations with your selected provider and stores session traces locally. Page mode masks the area outside the page. Keep sensitive windows and pop-ups out of view. Review traces before sharing them.

[User guide](docs/guide.md) · [Settings preview](docs/settings.png) · [Tests and evaluations](Evals/README.md)
