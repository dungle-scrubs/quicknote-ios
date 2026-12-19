# Quicknote capture delivery protocol, version 1

This file is the single definition of the wire contract between the iPhone app
and the receiver. `fixtures.json` beside it holds the concrete examples; the
Swift (`ios/Core/Tests/CoreTests/DeliveryProtocolTests.swift`) and Python
(`receiver/tests/test_protocol_fixtures.py`) test suites both check against it.
Change the contract here and in the fixtures together, never in one side only.

## Path

```
Phone --HTTPS--> Tailscale Serve (tailnet only) --HTTP--> 127.0.0.1:<port> receiver
```

The receiver binds only to `127.0.0.1` and serves no files. Tailscale Serve
strips client-supplied identity headers and adds `Tailscale-User-Login`. The
receiver accepts a request only when that header equals the configured owner
login. A request without it is rejected. Processes on the receiver Mac can reach the
loopback port directly and supply that header. Use a trusted Mac.

## Request

```
PUT /v1/captures/{captureId}
Content-Type: audio/mp4
Content-Length: <1 .. 16777216>
Quicknote-Protocol: 1
Quicknote-Capture-Time: <YYYY-MM-DDTHH:MM:SSZ>
Quicknote-Content-SHA256: <64 lowercase hex>
<body: the finalized capture file bytes>
```

- `captureId` is the recording UUID in canonical lowercase 8-4-4-4-12 form.
  Any other spelling is rejected, not normalized.
- The capture time is the UTC wall-clock start of the recording, whole seconds.
- The digest is SHA-256 of the exact body. The receiver verifies it before
  storing anything.
- A chunked body without `Content-Length` is rejected.
- The body is sent raw. A request with any `Content-Encoding` header is rejected
  before its body is read; the receiver never decompresses a request.

## Responses

Every response is `application/json` with `"protocol": 1`.

Completed, HTTP 200, and only once the Markdown note is published:

```json
{"protocol": 1, "status": "completed", "captureId": "<id>",
 "contentSHA256": "<digest>", "note": "<id>.md"}
```

The client accepts completion only when the status code is 200, `status` is
`completed`, and `captureId`, `contentSHA256` and `note` equal the values it
expects for the capture it sent. Anything else, including any other 2xx
status, leaves the capture pending. A received upload is not completed.

Failure:

```json
{"protocol": 1, "status": "failed", "captureId": "<id or null>",
 "error": "<code>", "retryable": <bool>}
```

| HTTP | error | retryable | Meaning |
|---|---|---|---|
| 400 | `invalid_request` | false | Path, header or body length is malformed |
| 401 | `unauthenticated` | false | No Tailscale user identity |
| 403 | `forbidden` | false | Identity is not the configured owner |
| 409 | `conflict` | false | Same capture id with different bytes or capture time |
| 409 | `note_collision` | false | A file the receiver did not publish holds the note name |
| 411 | `length_required` | false | No `Content-Length` |
| 413 | `too_large` | false | Declared body exceeds the limit |
| 415 | `unsupported_media_type` | false | Content type is not `audio/mp4`, or any `Content-Encoding` is present |
| 422 | `digest_mismatch` | true | Body does not match its digest; nothing was stored |
| 500 | `internal_error` | true | State or publication could not be written |
| 500 | `state_corrupt` | false | Stored state for the capture is unreadable; needs the owner |
| 502 | `processing_failed` | true | Conversion or transcription failed; retry reprocesses the stored upload |
| 503 | `busy` | true | Another capture is being processed |
| 503 | `engine_unavailable` | true | Configured ffmpeg, whisper-cli or model is missing |

No response carries transcript text, file paths, tool output or error detail.

## Idempotency

The capture id is the identity. A repeat of a completed capture with the same
digest and capture time returns the same completed body without processing
again. A repeat after a failure reprocesses the stored upload. A crash after
the note is published but before completion is recorded is recovered on the
next request by finding the receiver's own note under the capture's name.

## Note

`<Inbox>/<captureId>.md`, published by linking a temporary file in the Inbox
to the final name, which fails rather than overwrites:

```
---
quicknote_capture_id: <id>
captured_at: <capture time>
audio_sha256: <digest>
transcription_engine: whisper.cpp whisper-cli
transcription_model: <configured model file name>
transcription_language: auto
---

<transcript>
```
