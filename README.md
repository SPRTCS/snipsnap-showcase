# SnipSnap

![SnipSnap: from script to finished video, in one native Mac app. The editor shows a screen recording with a camera bubble above a multi-track timeline.](assets/hero.png)

SnipSnap is a native macOS app that takes a screen tutorial from script to recording to edited video, and lets AI agents edit the same project through a built-in MCP server and CLI.

[![Mac App Store](https://img.shields.io/badge/Mac_App_Store-live-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://apps.apple.com/us/app/snipsnap-video-editor/id6816453949)
![Platform](https://img.shields.io/badge/platform-macOS_15+-111111?style=flat-square)
![Swift](https://img.shields.io/badge/Swift-SwiftUI_+_AppKit-F05138?style=flat-square&logo=swift&logoColor=white)
![Tests](https://img.shields.io/badge/tests-330_XCTest_cases-2EA44F?style=flat-square)
![MCP](https://img.shields.io/badge/MCP-stdio_server-6E56CF?style=flat-square)

## At a glance

<table>
<tr><td width="150"><strong>Status</strong></td><td>Live on the Mac App Store, version 1.3.2 (first release October 2026). Paid, one-time purchase.</td></tr>
<tr><td width="150"><strong>Role</strong></td><td>Designed and built by Arman Samary: product, macOS engineering, agent interface, release.</td></tr>
<tr><td width="150"><strong>Stack</strong></td><td>Swift, SwiftUI with AppKit, ScreenCaptureKit, AVFoundation, Core Image on Metal, Vision, Speech. No third-party packages.</td></tr>
<tr><td width="150"><strong>Size</strong></td><td>About 25k lines of Swift, 330 XCTest cases, 95 commits (December 2026).</td></tr>
<tr><td width="150"><strong>Interesting for</strong></td><td>Agent tooling with real safety rails (MCP, transactions, confirmations), media pipelines, crash-safe recording, keeping a native editor responsive.</td></tr>
</table>

## What it does

- **Script, record, edit in one place.** Scenes hold a Markdown script. A teleprompter sits above the camera image while recording. Each take lands on a multi-track timeline.
- **Records screen, camera, microphone and system audio** through ScreenCaptureKit and AVFoundation, built for hour-long sessions: the Mac stays awake, the app warns on a silent microphone or low disk space.
- **Edits like a document.** Cut, trim and arrange clips across rows. Delete words in the transcript to cut the video. Detected pauses are shown as a list to review before anything is removed.
- **Designs the frame.** Layouts for screen and camera, zooms, highlights, blur, text, stickers, keyframe animation and a transition library. Preview and export use the same compositor.
- **Transcribes on the device** with Apple Speech and turns transcripts into word-highlighted captions. OpenAI transcription is optional, with the user's own key.
- **Exports** video up to 4K, audio, SRT, and timelines for Final Cut Pro (FCPXML 1.11), DaVinci Resolve and Premiere Pro (xmeml v5), plus CMX 3600 EDL.
- **Can be driven by an AI agent.** About 100 MCP tools cover projects, scenes, segments, recording, transcripts and export. The same actions are available as a `snipsnap` CLI. The interface is off by default.

<table>
<tr><td><img src="assets/script.png" alt="Script view with three scene cards, each holding a Markdown script for one part of the video."></td><td><img src="assets/captions-transcript.png" alt="Captions panel with caption styles, and the transcript on the right with a search hit highlighted."></td></tr>
<tr><td><img src="assets/keyframes.png" alt="Keyframe editor for a sticker: two keyframes with position and opacity, and easing presets."></td><td><img src="assets/transitions.png" alt="Transition library with crossfade, wipe, slide, zoom and blur options for the selected cut."></td></tr>
</table>

## The hard parts

### 1. Letting an agent edit a project without stepping on the user

**Problem.** An agent calls tools one at a time, while the user keeps editing in the same window. A naive tool API applies each call to the live project. A half-finished agent plan then shows up on screen, and two writers silently overwrite each other.

**Decision.** Agents edit inside a transaction. `begin_project_edit` copies the project (a Swift value type) and records a SHA-256 hash of all editable fields, encoded with sorted keys at full time precision. Every write runs on that copy and is validated as a whole project before it replaces the copy, so a failing step leaves the transaction untouched. `commit_project_edit` compares the live project's hash with the base hash and refuses if anything changed: "no changes were overwritten". A commit becomes one Undo step and a restorable version snapshot. Transactions belong to one connection and are discarded, including the files they imported, when it closes.

**Trade-off.** Optimistic concurrency means an agent sometimes has to reread and retry. Locks would avoid that but would freeze the user's editor while an agent thinks. A regression test runs two sessions against one project and checks that the second, stale commit fails and the first one survives on disk. See [`snippets/mcp-transactions.swift`](snippets/mcp-transactions.swift).

```swift
guard self.hash(d.project) == tx.baseHash else {
    throw MCPError.conflict("Project changed since begin_project_edit. Abort, reread and retry; no changes were overwritten.")
}
d.commit(summary) { $0 = tx.project; $0.activeTool = activeTool }   // one Undo step
d.saveNow(snapshot: true)                                             // plus a restorable version
```

### 2. One app process, two front ends, clear limits

**Problem.** The agent interface had to work from Claude Code, Codex and a shell, without a second, headless renderer that could drift from what the user sees.

**Decision.** `SnipSnap mcp` is a small stdio bridge that forwards newline-delimited JSON-RPC to the running app over a Unix socket that only the user can read and write. The CLI is a client of the same socket and never writes project files itself. The app accepts a connection only from its own binary (checked by peer PID, bundle identifier and signing team). Since any process of the user can launch that binary, the real boundary is elsewhere: MCP is off until the user turns it on, turning it off cuts open connections, starting a recording or trashing a project needs a confirmation in the app, and export paths are checked (absolute, symlinks resolved, no `~/Library` or hidden folders, no overwrite without `overwrite: true`). API keys are never returned by any tool.

**Trade-off.** Agents cannot record unattended. That is intended: a camera and microphone are not something an agent should switch on silently. See [`snippets/mcp-socket-guard.swift`](snippets/mcp-socket-guard.swift).

### 3. An API designed for models, not only for programs

**Problem.** Models guess field names, pass strings where numbers belong, and retry writes after a timeout.

**Decision.** The first call of every connection must be `get_guides`; other tools fail until the agent has read the usage guide. Every call is validated against its advertised JSON schema, and unknown fields are errors rather than silently ignored. Long work (import, speech detection, export) returns a job ID to poll. Writes carry a `timeline_hash`, so a stale read fails loudly. The CLI adds an atomic batch: a JSON list of steps runs in one transaction, and a step can use an earlier result with `{"$ref": "0.media_id"}`. Nothing is evaluated as code. The docs tell clients never to treat a dropped connection as "not executed" or to repeat writes blindly.

**Trade-off.** Strict validation makes the first attempts of a new agent fail more often. The error text names the bad field and the expected type, so the next call can fix it. See [`snippets/cli-batch.swift`](snippets/cli-batch.swift).

### 4. Recordings that survive crashes, full disks and broken files

**Problem.** A lost hour-long recording is the worst thing a recorder can do.

**Decision.** Every track is written as fragmented QuickTime, so the file is playable up to the last 5-second fragment. Microphone audio goes into a `.mov` with uncompressed PCM instead of WAV, which keeps timestamps after a dropout. A marker file lists the files of the recording in progress; if the app finds it when a project opens, it rebuilds the files into a "Recovered recording" take and only removes the marker once that take is saved. A damaged `project.json` falls back to the newest readable snapshot of up to 60 kept versions. Recording refuses to start below 2 GB free and stops cleanly below 400 MB. If macOS ends the screen stream (for example on a display change), microphone and camera keep recording and the screen restarts into the same file.

**Trade-off.** Fragmented files are slightly larger and need a probe on recovery. Deleted takes keep their files until the project closes, so Undo still works. See [`snippets/crash-safe-recording.swift`](snippets/crash-safe-recording.swift).

### 5. A preview that keeps up with the mouse

**Problem.** Scrubbing a 4K timeline asks for frames far faster than Core Image can compose them. An early version rendered on the main thread and stalled the timeline.

**Decision.** A worker queue owns all players, frame extraction and composition. Between it and the main actor sits a two-slot scheduler: one render runs, at most one request waits, and a newer request replaces the waiting one. Core Image renders fully on the worker (`deferred: false`), and the view only swaps a finished `CGImage` into a layer. On delivery, images that belong to an older edit, seek or gesture are dropped. High-resolution sources get a 720p preview proxy; export always uses the originals. The timeline draws from cached 512-point bitmap tiles.

**Trade-off.** Dropping stale frames means the preview can skip ahead while scrubbing. The engine exposes counters for completed, replaced and discarded renders through `get_preview_state`, which are work counters, not a display-FPS claim. See [`snippets/latest-preview-work.swift`](snippets/latest-preview-work.swift).

## Architecture

```mermaid
flowchart TB
    Agent["AI agent<br/>via stdio MCP bridge"]
    CLI["snipsnap CLI"]
    Session["MCPSession<br/>guide gate · schema check · transactions"]
    UI["SwiftUI + AppKit editor"]
    Rec["RecordingSession<br/>screen · camera · mic"]
    Doc["ProjectDocument<br/>undo · versions · save"]
    Store[("Project bundle<br/>on disk")]
    Preview["Preview worker"]
    Export["Export<br/>video · audio · NLE"]
    Composer["FrameComposer<br/>Core Image on Metal"]

    Agent -->|"Unix socket"| Session
    CLI -->|"Unix socket"| Session
    Session -->|"commit = one undo step"| Doc
    UI --> Doc
    Rec -->|"fragmented .mov + marker"| Store
    Doc --> Store
    Doc --> Preview --> Composer
    Doc --> Export --> Composer
```

Module boundaries, data flow, failure modes and the security model are in [ARCHITECTURE.md](ARCHITECTURE.md).

## Quality

- **330 XCTest cases** in 44 suites: timeline editing (trim, ripple, joins, moves), keyframes, captions, silence detection and removal, speech timing, transcription resume, NLE export, offline export, recording estimates and permissions, preview worker, data safety.
- **MCP regression tests** drive `MCPSession` through JSON-RPC: the guide gate and schema errors, concurrent commits, rollback of a failed multi-step mutation, hash sensitivity to sub-millisecond timing, isolated async imports whose abort removes only their own file, and speech jobs that must not block the main actor.
- **`cli_smoke.py`** runs against the real app: it generates synthetic video and audio with FFmpeg, runs an atomic CLI batch, renders a preview PNG, exports video, audio and transcript, and checks error cases. The exported video is decoded in full.
- **`check_strings.py`** fails if any UI string lacks a German or English entry in the String Catalog.
- **Release path:** the project is generated with XcodeGen and committed. Xcode Cloud archives every push to `main` and delivers it to internal TestFlight; App Store releases are a separate manual step. The app runs in the App Sandbox with hardened runtime.

## Limits and next steps

- Agents cannot start a recording or trash a project without a person clicking "Allow". This is by design, and it means fully unattended pipelines stop at that step.
- The automated tests cover editing, export and the agent interface, but a real new screen, camera and microphone recording needs macOS permissions and is still checked by hand.
- Effects in NLE exports depend on the target editor. Zooms and layout map to transform keyframes; blur and highlights can be baked into a rendered screen clip.
- Eye-contact correction for camera clips (local Vision analysis) ships as a beta toggle. It can slow preview and export, and strong settings can look unnatural.

## In this repo

| File | Why it is worth reading |
|---|---|
| [`snippets/mcp-transactions.swift`](snippets/mcp-transactions.swift) | Hash-checked optimistic transactions that turn an agent's edit into one Undo step. |
| [`snippets/mcp-socket-guard.swift`](snippets/mcp-socket-guard.swift) | Peer check on a Unix socket, export path policy and in-app confirmations for agent actions. |
| [`snippets/cli-batch.swift`](snippets/cli-batch.swift) | All-or-nothing CLI batches with `$ref` links between steps, no code evaluation. |
| [`snippets/latest-preview-work.swift`](snippets/latest-preview-work.swift) | A two-slot render scheduler and the stale-frame check that keep scrubbing smooth. |
| [`snippets/crash-safe-recording.swift`](snippets/crash-safe-recording.swift) | Fragmented writing, an in-progress marker and snapshot fallback for recovery. |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Modules, data flow, failure modes and the agent security model. |

---

The production source is private. I'm happy to walk through it or grant read-only access for interviews:
[armansamary@gmail.com](mailto:armansamary@gmail.com)

More work: [github.com/SPRTCS](https://github.com/SPRTCS)

The code excerpts in `snippets/` are MIT-licensed. SnipSnap's name, icon, screenshots and the app itself are not. See [LICENSE](LICENSE).
