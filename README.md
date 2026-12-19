# Quicknote

Record from your iPhone Lock Screen. Get Markdown on your Mac.

Press the Quicknote control, speak, then pause for three seconds. Your Mac transcribes the recording with Whisper and saves a note in your Inbox. Try the receiver first with a synthetic voice.

```console
$ uv run --frozen --project receiver python receiver/demo.py ggml-tiny.bin
Inbox/24b4f4e9-97c4-433d-87c1-400462a16a48.md
...
Remember to bring the blue notebook to the meeting tomorrow.
```

## Install

This is a self-built experiment. The Mac demo needs [uv](https://docs.astral.sh/uv/), Python 3.13 or later, [ffmpeg](https://ffmpeg.org/download.html), [whisper-cli](https://github.com/ggml-org/whisper.cpp) and the Samantha voice in macOS. Put both executables on your PATH.

```sh
git clone https://github.com/dungle-scrubs/quicknote-ios.git
cd quicknote-ios
curl -fL https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin -o ggml-tiny.bin
uv run --frozen --project receiver python receiver/demo.py ggml-tiny.bin
```

The demo sends synthesized audio to a temporary receiver on your Mac, prints the note and removes its temporary files. It leaves the model in place. Each run gets a new note ID.

## Usage

### Set up your Inbox

Create the folders below. Copy the [example settings](receiver/README.md#config) into `receiver.toml` in the configuration folder. Use your Tailscale login, an unused port and absolute paths to the two tools and the model.

```sh
mkdir -p -m 700 "${XDG_CONFIG_HOME:-$HOME/.config}/quicknote-ios" "$HOME/Quicknote-iOS/Inbox"
```

### Start the receiver

Run these commands from the repository root. Leave the receiver running after the checks pass.

```sh
uv run --frozen --project receiver quicknote-receiver preflight
uv run --frozen --project receiver quicknote-receiver serve
```

### Connect your phone

Join both devices to the same tailnet. Use an untagged iPhone signed in as the configured user. In another terminal, check existing [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) routes before using an available HTTPS endpoint. Match the port to your configuration.

```sh
tailscale serve status
tailscale serve 48123
```

Keep Serve running. Copy its HTTPS base URL. Use a trusted receiver Mac because local processes can supply the identity header directly. Keep the endpoint inside the tailnet and leave Funnel off.

### Build Quicknote in Xcode

Use a physical iPhone running iOS 26 or later and an Apple development team that supports [App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups). The simulator disables recording. The unsigned build was checked with Xcode 27.3.

```sh
python3 ios/scripts/generate_project.py
```

1. Open the generated `ios/QuicknoteProbe.xcodeproj` in Xcode. Regenerating it replaces local project settings.
2. In the project's Build Settings, set `QUICKNOTE_APP_ID` to a unique identifier such as `com.yourname.quicknote`. The extension adds `.controls`. On the **QuicknoteProbeApp** target, set `QUICKNOTE_RECEIVER_URL` to the Serve URL.
3. Under Signing & Capabilities, select your team and automatic signing for both targets. Register and select the same App Group on both, such as `group.com.yourname.quicknote`. Check that the group matches `group.` followed by your app ID.
4. [Run the QuicknoteProbeApp scheme on your iPhone](https://developer.apple.com/documentation/xcode/running-your-app-in-simulator-or-on-a-device). Tap **Set up microphone**, allow microphone access and enable Live Activities. Add Quicknote to a Lock Screen control slot.

### Record a thought

Press the control and speak when the recording indicator appears. Pause for three seconds or press again to finish. A recording stops after two minutes at the latest. If no speech starts within six seconds and the last second is quiet, Quicknote discards the recording.

Look in `~/Quicknote-iOS/Inbox` for the Markdown file. If delivery fails, iOS can retry in the background. You can also open **Captures** and tap **Retry**. Sending the same capture again keeps one note.

## Reference

- [Receiver settings and storage](receiver/README.md) cover the Inbox, original audio and transcription work files. Successful delivery keeps audio on the phone and Mac. Treat both copies as sensitive.
- [Delivery protocol](receiver/protocol/PROTOCOL.md) documents the 16 MiB upload limit and how the phone confirms that the note reached disk.
- The Lock Screen control can start a recording without unlocking. Once you enter your passcode after a restart, the app can read new recordings while the phone is locked.

## Contributing

Run the Swift package tests and the receiver checks from the repository root.

```sh
swift test --package-path ios/Core
swift test --package-path ios/Diagnostics
(cd receiver && uv run --frozen pytest -q && uv run --frozen mypy src tests demo.py)
```

## Status

On iOS 27.0.1, starting from a suspended app could leave the microphone unavailable. [Quicknote exits its own process](ios/App/IdleExit.swift) when idle in the background so the next press starts fresh. This workaround depends on iOS behavior. Test two consecutive recordings with the phone locked before relying on it.

## License

[MIT](LICENSE)
