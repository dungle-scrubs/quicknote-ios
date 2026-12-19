# Quicknote receiver

Run this foreground service on a trusted Mac. It accepts a capture from the
owner's phone through Tailscale Serve and turns it into one Markdown note in
`~/Quicknote-iOS/Inbox`. The wire contract is [protocol/PROTOCOL.md](protocol/PROTOCOL.md).

```
phone --HTTPS--> tailscale serve --HTTP--> 127.0.0.1:<port> --> ffmpeg --> whisper-cli --> Inbox/<uuid>.md
```

It binds only to 127.0.0.1, serves no files, and processes one capture at a
time. It runs no background jobs and never deletes anything. It downloads no
model.

## Layout

| What | Where |
|---|---|
| Config | `$XDG_CONFIG_HOME/quicknote-ios/receiver.toml` (default `~/.config`) |
| State: capture records, per-attempt work files | `$XDG_STATE_HOME/quicknote-ios/` (default `~/.local/state`) |
| Received capture copies | `$XDG_DATA_HOME/quicknote-ios/captures/` (default `~/.local/share`) |
| Notes | `inbox` key, default `~/Quicknote-iOS/Inbox` |

The config file must be owned by the user and not writable by group or others.
State and data directories must be private (`0700`); `serve` creates them if
they are missing. The Inbox must already exist, must be a real directory (not a
symlink), and must not be writable by group or others.

Work files (WAV, transcript text, tool stderr) stay in the state directory for
local diagnosis. Responses carry only typed codes and the capture id. `serve`
turns off aiohttp's access log (it would print the request line, Referer and
User-Agent). It reduces aiohttp server error records to the exception type, and
logs typed outcomes such as `rejected: unauthenticated`. Stopping the receiver
kills and reaps a running ffmpeg or whisper-cli process group before the
request's cancellation completes.

## Config

Every key except `inbox` is required. Unknown keys are rejected. The values
below are invented examples:

```toml
owner_login = "owner@example.com"   # the Tailscale-User-Login allowed to send
port = 48123                        # loopback port, choose an unused port
ffmpeg = "/opt/homebrew/bin/ffmpeg"
whisper_cli = "/opt/homebrew/bin/whisper-cli"
model = "/Users/example/models/ggml-large-v3-turbo.bin"
# inbox = "/Users/example/Quicknote/Inbox"
```

The model is whatever file `model` names. The note's provenance line records
that file's name. The spoken language is detected automatically (`-l auto`),
with no translation.

## Commands from the repository root

```sh
uv run --frozen --project receiver quicknote-receiver preflight   # changes nothing; prints "preflight ok" or "preflight failed: <code>"
uv run --frozen --project receiver quicknote-receiver serve       # foreground, 127.0.0.1:<port>
```

Preflight codes: `home_missing`, `config_missing`, `config_unsafe`,
`config_invalid`, `inbox_missing`, `inbox_unsafe`, `state_unsafe`,
`data_unsafe`, `engine_unavailable`.
