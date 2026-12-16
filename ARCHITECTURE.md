# SnipSnap architecture

SnipSnap is one macOS app process. The editor UI, the recorder, the preview, the exporter and the agent interface all live in it and share one in-memory project per open document. There is no server and no account. The only network use is optional OpenAI transcription with the user's own key.

## Modules

| Folder | Responsibility |
|---|---|
| `Core` | Codable project model, timeline operations (trim, ripple, joins, moves, keyframes), project bundle persistence and version snapshots. No UI imports. |
| `Recording` | ScreenCaptureKit for display, window or region plus system audio; AVCaptureSession for camera and microphone; cursor tracking; `MediaWriter` on AVAssetWriter; free-space and silence watchdogs. |
| `Render` | `FrameComposer` (Core Image on Metal) builds one frame from canvas, layout, zooms, cursor, overlays, captions, blur and highlights. `PlaybackEngine` and `PreviewFrameWorker` drive the live preview. |
| `AI` | Apple Speech and optional OpenAI transcription, speech/silence detection, Vision face tracking, person segmentation and eye-contact correction (beta). |
| `Export` | `OfflineRenderer` for video, `AudioMixer` (voice enhancement, noise gate, limiter), transcript and SRT export, FCPXML 1.11, xmeml v5 and CMX 3600 EDL writers. |
| `MCP` | Socket server, stdio bridge, `MCPSession` (tool dispatch, transactions, jobs), JSON schema validation, guides and the CLI client. |
| `App` | SwiftUI and AppKit views, `AppState`, `ProjectDocument` (undo/redo, save, recovery). |

The project is a package folder, `Name.cutterproj/`, with `project.json`, `medias/<uuid>.<ext>`, cursor tracks, `transcripts/` and `versions/`. ("Cutter" is the internal name from before the app was renamed; the format kept it for compatibility.)

## Data flow

1. **Script.** Scenes carry Markdown. The teleprompter reads it during recording.
2. **Record.** Each source writes its own fragmented `.mov` into `medias/`, against a shared host-clock start time. A `recording-in-progress.json` marker lists the files. When the take is saved, the marker is removed.
3. **Edit.** Every UI edit goes through `ProjectDocument.commit`, which pushes the previous project value onto an undo stack (200 steps) and marks the document dirty. Saves are atomic; snapshots go to `versions/` (60 kept).
4. **Preview.** A snapshot of the project and the playhead goes to `LatestPreviewWork`: one render in flight, one replaceable request waiting. The worker composes and rasterizes; the main thread only swaps a `CGImage` into a layer. Audio runs as one continuous AVFoundation timeline, and video follows the audio clock.
5. **Export.** `OfflineRenderer` calls the same `FrameComposer` frame by frame and the `AudioMixer` builds the final mix. NLE export writes XML timelines and a `Media/` folder; screen effects can be baked into a rendered clip.

## The agent interface

```
agent ──stdio──▶ SnipSnap mcp ──Unix socket──▶ app: MCPSocketServer ─▶ MCPSession ─▶ ProjectDocument
shell ─────────▶ snipsnap CLI ──Unix socket──┘
```

- The socket is created with mode `0600`. On `accept`, the app reads the peer's PID with `LOCAL_PEERPID` and accepts only its own executable, or another copy with the same bundle identifier and signing team.
- `MCPSession` is per connection. It enforces `get_guides` as the first call, validates arguments against each tool's JSON schema (unknown fields are errors), and runs all tools that touch documents on the main actor.
- Content edits require a transaction. Reads can target the live project or a transaction's copy. Each write validates the whole candidate project before it replaces the copy. Commit checks a SHA-256 hash of the live project against the hash taken at `begin_project_edit`.
- Long work returns IDs: `job_id` for imports, speech detection and device queries; `export_id` for exports. Transcript corrections are immediate, separately persisted writes and deliberately take no `tx_id`.
- Recording, exports, settings and transcription jobs are outside content transactions.

## Failure modes and what happens

| Failure | Behaviour |
|---|---|
| App crashes or is killed while recording | Files are playable up to the last 5 s fragment. On next open the marker turns them into a "Recovered recording" take (undoable). |
| `project.json` is damaged | The newest readable snapshot opens; the damaged file is kept as `project.damaged-<time>.json`. A file from a newer app version is refused, not "repaired". |
| Disk fills during recording | Below 400 MB free the recording stops and is saved. Below 2 GB it does not start. A writer failure is reported once and shown after stopping. |
| macOS ends the screen stream | Microphone and camera continue; the screen restarts into the same file and the gap shows the last frame. |
| Microphone delivers nothing for 5 s, or a minute of digital silence | Warning in the recording panel. |
| Agent commits after the user edited | Commit is refused with `conflict`; nothing is overwritten. |
| Agent connection drops | Open transactions are discarded, their pending jobs cancelled and files they imported deleted. Existing files are never deleted. |
| Agent asks for an output path in `~/Library` or a hidden folder, or an existing file | Rejected unless the path is allowed and `overwrite: true` is set. |
| Save fails (for example, the folder became read-only) | The document keeps retrying, shows a red warning and explains that closing would lose changes. |
| A take is deleted | Files stay until the project closes, so Undo works. Then only files no project version references are moved to the Trash; if a snapshot is unreadable, nothing is deleted. |

## Security model

- **Opt-in.** MCP is off by default (`mcpEnabled = false`). Turning it off stops the listener and shuts down connected sockets.
- **Who can connect.** Only processes of the same user (socket mode) running SnipSnap's own binary (peer check). Any process of the user can still start that binary, so the peer check is defence in depth, not the boundary.
- **What needs a person.** Starting a recording (allow once, allow until quit, deny) and moving a project to the Trash. A denial returns a `conflict` error to the agent.
- **Where files go.** The App Sandbox limits reads and writes to the container, folders the user granted in a file dialog (kept as security-scoped bookmarks) and the temp folder. On top, output paths must be absolute, are symlink-resolved, may not be in `~/Library` or hidden folders, and never overwrite without `overwrite: true`.
- **Secrets.** The OpenAI key lives in the Keychain. No tool returns it; `get_settings` only reports whether one is configured, without triggering a Keychain prompt. The docs tell users never to pass keys as CLI arguments.
- **No code execution.** CLI batches resolve `$ref` paths into earlier JSON results. Nothing is evaluated.
