<p align="center"><img src="docs/panda-hero.png" alt="PandaDive panda" width="256"></p>

<h1 align="center">PandaDive</h1>

<p align="center">Describe a task, press Return, and the panda gets it done.</p>

PandaDive is a Mac assistant with a cute 3D panda. Describe a task and press **Return**. PandaDive can answer directly, use Apple apps through built-in tools (Calendar, Reminders, Contacts, Notes, Mail, Music, Shortcuts, files, the clipboard and more), or operate the Mac itself with the mouse and keyboard, one screenshot-guided step at a time.

## Features

<table>
<tr><td width="50%" valign="top"><img src="docs/composer.png" alt="The floating composer: type a task and press Return."><br><sub>The floating composer: type a task and press Return.</sub></td><td width="50%" valign="top"><img src="docs/provider-picker.png" alt="Provider picker: Bambooed is marked Best, and every option says what it offers."><br><sub>Provider picker: Bambooed is marked Best, and every option says what it offers.</sub></td></tr>
<tr><td width="50%" valign="top"><img src="docs/settings.png" alt="Settings: choose a provider, sign in, and decide when PandaDive should ask first."><br><sub>Settings: choose a provider, sign in, and decide when PandaDive should ask first.</sub></td><td width="50%" valign="top"><img src="docs/tool-chips.png" alt="Tool chips with app icons stream in while the answer is written."><br><sub>Tool chips with app icons stream in while the answer is written.</sub></td></tr>
<tr><td width="50%" valign="top"><img src="docs/approval-calendar.png" alt="Approval card with a calendar timeline before an event is added."><br><sub>Approval card with a calendar timeline before an event is added.</sub></td><td width="50%" valign="top"><img src="docs/markdown.png" alt="Rich markdown answers: headings, checklists, tables and code blocks with Copy."><br><sub>Rich markdown answers: headings, checklists, tables and code blocks with Copy.</sub></td></tr>
<tr><td width="50%" valign="top"><img src="docs/activity.png" alt="Activity overlay with the live waiting countdown"><br><sub>Activity overlay with the live waiting countdown</sub></td><td width="50%" valign="top"><img src="docs/harness-picker.png" alt="CLI harness mode: use Claude Code, Codex, Gemini, OpenCode, Kimi, Antigravity or DSH."><br><sub>CLI harness mode: use Claude Code, Codex, Gemini, OpenCode, Kimi, Antigravity or DSH.</sub></td></tr>
<tr><td width="50%" valign="top"><img src="docs/local-model.png" alt="Local model: one-click install of a private, offline model."><br><sub>Local model: one-click install of a private, offline model.</sub></td><td width="50%" valign="top"><img src="docs/panda-moods.png" alt="Panda moods: idle, listening, thinking, running a tool, done and error."><br><sub>Panda moods: idle, listening, thinking, running a tool, done and error.</sub></td></tr>
</table>

Press **Ctrl + Option + Space** to show or hide the panel, or to stop a running task immediately. Stopping leaves completed actions in place. To use another key combination, open **Settings › Launch shortcut**, click the shortcut and press the new keys. **Reset** restores Ctrl + Option + Space.

## Download

Get the latest `PandaDive.dmg` from [Releases](https://github.com/aicodeking/PandaDive/releases). Open it and drag **PandaDive** onto **Applications**. Builds from 0.13.1 are signed with a Developer ID and notarized by Apple, so they open normally.

PandaDive updates itself from GitHub Releases. It checks shortly after launch and every 6 hours, verifies that the new build carries the same Developer ID signature, and installs it when no task is running. Only official signed builds update; ad-hoc or self-signed builds don't. Turn off **Install updates automatically** in **Settings** to stop this, or click **Check now**.

Coming from 0.12.x? Those versions have no updater, so install 0.13.0 from the DMG by hand once. Later versions arrive automatically.

Requirements: Apple silicon and macOS 26 or later.

## Providers

Pick a provider in **Settings** or in the picker beside the request field. New installs start on Bambooed; a saved choice is kept.

### Bambooed (Recommended, marked "Best")

[Bambooed](https://bambooed.ai) is a paid hosted service and the recommended way to run PandaDive:

- Fastest and smartest computer-use model for PandaDive.
- Web search, memory, drag and system tools.
- No setup, no download, no GPU needed on your Mac.
- Long tasks: up to 75 steps per task.

Click **Sign in** to connect your Bambooed account. PandaDive stores the key in `~/Library/Application Support/PandaDive/secrets.json`, readable only by your user (mode 0600). Bambooed receives screenshots and task instructions for inference. Plans include 1,800 (Plus), 6,000 (Pro) or 18,000 (Studio) steps per month; see [bambooed.ai](https://bambooed.ai) for pricing.

The Bambooed server is not part of this repository. This repo contains only the app's client for it.

### Local model

Private and offline. Free, about a 4 GB download, slower than Bambooed.

The local model is [GUI-Owl 1.5 2B](https://huggingface.co/mPLUG/GUI-Owl-1.5-2B-Instruct) plus a small LoRA adapter trained for PandaDive (`owl_lora.safetensors`). In the app, pick **Local model** and click **Install**. Setup goes into `~/Library/Application Support/PandaDive/LocalModel`, never uses sudo, and needs about 5 GB free plus `uv` or Python 3. PandaDive starts the server whenever Local is selected and stops it on quit.

From a checkout you can also run it yourself:

```sh
./setup-local-model.sh --start          # create .venv-local, download weights, start on 127.0.0.1:8788
./setup-local-model.sh --skip-download --start   # restart from the Hugging Face cache
curl -fsS http://127.0.0.1:8788/healthz
```

`local_vmodel.py` runs on MPS (Apple silicon), CUDA or CPU. It can also forward to another local OpenAI-compatible vision server: `--openai-upstream http://127.0.0.1:8000/v1 --openai-model MODEL`. `--mock` returns a fixed reply and only needs Pillow. Python dependencies are listed in `requirements.txt`.

### CLI harness

Use a coding CLI you already have and are signed in to: Claude Code (`claude`), Codex (`codex`), Gemini CLI (`gemini`), OpenCode (`opencode`), Kimi Code (`kimi`), Antigravity (`agy`) or DSH for DeepSeek (`dsh`). Choose the CLI and model with the picker beside the request field.

PandaDive gives the CLI its tools through a built-in MCP server (the app binary relays over a local socket). PandaDive sends the request, up to six previous turns and relevant tool results to that CLI, and its provider may process this data remotely. Changes such as creating an event, preparing a Mail draft, replacing the clipboard or running a shortcut show an approval card first; the Mail tool never sends for you. When no direct tool fits, the CLI can ask for **computer use**, which runs the screenshot-guided loop after you approve it.

## Dictation

Click the microphone, speak, and click it again: PandaDive transcribes on your Mac and puts the words in the request field for you to review. The default model is **Parakeet TDT 0.6B v3** (25 languages, runs on the Apple Neural Engine). Pick another in **Settings › Dictation**: Parakeet TDT 0.6B v2 (English), Whisper Large v3 Turbo, Small, Base or Tiny, any other WhisperKit model name, or Apple's built-in recognizer. Models download on first use (about 650 MB for Parakeet) into `~/Library/Application Support/PandaDive/SpeechModels`; Settings can download or delete them ahead of time. Audio never leaves the Mac.

Transcription runs in a bundled helper, `PandaDive.app/Contents/Helpers/pandadive-transcribe`, built from `transcriber/` (a Swift package). `PandaDive --check-transcribe <16 kHz wav> [model]` runs the app's own client against it; `PANDADIVE_SPEECH_MODELS` overrides the models folder.

## Permissions

In **System Settings → Privacy & Security**, grant PandaDive:

- **Screen Recording**, to see the screen.
- **Accessibility**, to control the keyboard and mouse.

macOS may also ask for access to Calendar, Reminders, Contacts or other data, and for permission to automate apps such as Mail, Music or Notes, the first time a tool needs them. Watch computer-use tasks closely and stop them with the shortcut or **Esc**.

## Build

You need Apple silicon, Xcode or the Command Line Tools with the macOS 26 SDK. Pass a fresh output directory:

```sh
./make-app.sh dist-next
open dist-next/PandaDive.app
```

This writes `PandaDive.app` and `PandaDive.dmg`. Signing:

- By default `make-app.sh` uses the first **Developer ID Application** identity in your keychain. A stable Developer ID keeps the privacy permissions across rebuilds.
- Set `PANDADIVE_SIGN_IDENTITY` to choose another identity (name or SHA-1), or to `-` for ad-hoc.
- With no Developer ID, it signs ad-hoc and warns. Ad-hoc builds need the permissions granted again after each rebuild.
- It signs with the hardened runtime and the entitlements in `packaging/PandaDive.entitlements`. With a Developer ID and a `notarytool` keychain profile (`PANDADIVE_NOTARY_PROFILE`, default `pandadive-notary`), it notarizes and staples the app and the DMG; otherwise it skips notarization and says so.

If a keychain prompt blocks `codesign`, the build stops after 120 seconds; click **Always Allow** and rebuild.

## Tests

```sh
./test-native.sh                                     # Swift test suites + speech helper protocol
(cd transcriber && ./test.sh)                        # + real Parakeet/Whisper smoke test (downloads models)
app=dist-next/PandaDive.app/Contents/MacOS/PandaDive
"$app" --self-test                                   # end-to-end checks in the built app
"$app" --update-from dist-next/PandaDive.dmg --install-to /tmp/x/PandaDive.app  # updater verify + install, no relaunch
.venv-local/bin/python -B -m unittest test_local_vmodel   # local model server (after setup)
```

## License

PandaDive is released under the **MIT License with Attribution Requirement**; see [LICENSE](LICENSE). It is the MIT License plus one condition: any use, copy, fork or derivative, including binaries, apps and hosted services, must give visible credit to **"PandaDive by AICodeKing"** with a link to <https://github.com/aicodeking/PandaDive>, in its documentation and in its about or credits screen. Because of this condition it is not an OSI-approved license.

Harness logos in `native/Logos` come from Simple Icons under CC0 (see `native/Logos/LICENSE.md`). GUI-Owl weights are downloaded from Hugging Face under their own license.

Dictation uses [NVIDIA Parakeet TDT](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) models (CC-BY-4.0), [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0) and [WhisperKit](https://github.com/argmaxinc/WhisperKit) (MIT); models are downloaded on first use.
