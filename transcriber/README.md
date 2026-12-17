# pandadive-transcribe

Long-running speech-to-text helper for PandaDive. It wraps
[FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.6 (NVIDIA Parakeet TDT v2/v3, CoreML on the ANE,
Apache-2.0) and [WhisperKit](https://github.com/argmaxinc/WhisperKit) 1.1.1 (Whisper CoreML, MIT). Parakeet weights
are CC-BY-4.0. The app talks to it in newline-delimited JSON over stdin/stdout. The protocol is in the team note
`spec-speech-models`.

## Build and test

```sh
swift build -c release
"$(swift build -c release --show-bin-path)/pandadive-transcribe" --models <dir>
./test.sh                # protocol tests plus the real model smoke test (needs network, about 640 MB download)
SKIP_MODELS=1 ./test.sh  # protocol tests only, offline
```

The result is one self-contained arm64 Mach-O. It needs no `.bundle`, framework or resource files at runtime and
links only system frameworks and libraries. FluidAudio's TTS, diarizer and NeMo traits are disabled, so no resource
bundle is built.

## Protocol notes

- Requests run one at a time, in order. `status` only reads the filesystem, so it is answered at once, even while a
  download is running. Match responses by `id`, not by order.
- `download` downloads the model if needed and then loads it. Afterwards that model is the one loaded model.
- `transcribe` downloads and loads the model if needed, emitting `progress`. Only one model is loaded at a time;
  switching models unloads the previous one.
- Progress is emitted only when a download happens. It starts at `0`, rises monotonically and ends at `1`.
- Input audio is any format AVAudioFile can read. It is converted to 16 kHz mono Float32 with AVAudioConverter. Long
  audio is chunked by the libraries: Parakeet uses its own windows, Whisper uses `chunkingStrategy: .vad`.
- Logs go to stderr. At startup, fd 1 is redirected to stderr, so a stray `print` in a library cannot corrupt the
  JSON stream.
- EOF on stdin: queued requests finish, then the process exits 0.

## Storage layout (`--models <dir>`)

Each model lives in its own directory, `<dir>/<engine>/<model>/`. `delete` removes that directory, and `bytes` is
its size on disk.

- Parakeet: `<dir>/parakeet/<id>/parakeet-tdt-0.6b-v{2,3}-coreml/` (compiled `.mlmodelc` files and the vocab JSON).
  This path comes from FluidAudio's `AsrModels.download(to:)`.
- Whisper: `<dir>/whisper/<name>/hub/models/argmaxinc/whisperkit-coreml/<name>/`. The tokenizer, if one is fetched,
  goes under `<dir>/whisper/<name>/hub/models/openai/...`. Both use WhisperKit's `HubApiWrapper(downloadBase:)`.
- A model counts as `downloaded` only after `<dir>/<engine>/<model>/.pandadive-complete` is written, which
  happens after a successful download and load. An interrupted download therefore reports `downloaded:false`, and
  the next attempt resumes it.
- Nothing is written to FluidAudio's default `~/Library/Application Support/FluidAudio` or to WhisperKit's
  default `~/Documents/huggingface`. Temporary `.partial` files use the system temp dir. CoreML keeps its own
  compiled and ANE-specialization cache in system-managed locations. That cache is not model data, and the OS
  evicts it.
- Whisper names must match a folder in `argmaxinc/whisperkit-coreml` exactly (no fuzzy matching). Unknown names
  return an error.
