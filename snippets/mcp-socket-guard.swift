// SnipSnap: who may talk to the app, and what an agent may do without asking
//
// What it is: the guards around SnipSnap's local agent interface. `SnipSnap mcp` is a tiny stdio
// bridge that forwards JSON-RPC lines to the running app over a Unix socket. The app accepts a
// connection only if the peer process is SnipSnap's own binary (same executable, or same bundle
// identifier and signing team). Switching MCP off also cuts connections that are already open.
//
// Why it is interesting: any process of the user can start the bridge, so the peer check is not
// the real boundary. The real boundary is the opt-in switch plus in-app confirmations for the
// actions an agent should never take silently (recording camera/mic/screen, moving a project
// to the Trash), and a strict policy for where exports may be written.
//
// Excerpt, trimmed for reading.

import Foundation
import AppKit
import Security

enum MCPSecurity {
    /// True if the socket peer runs the same executable as this app (`SnipSnap mcp` / `snipsnap`).
    static func isTrustedPeer(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return false }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        guard let raw = executablePath(of: pid),
              let own = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return false }
        let peer = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
        if peer.path == own { return true }
        // Another SnipSnap copy (e.g. the CLI of a development build talking to the installed app):
        // same bundle identifier and, when this app is team-signed, the same signing team.
        let peerBundle = peer.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard peerBundle.pathExtension == "app",
              Bundle(url: peerBundle)?.bundleIdentifier == Bundle.main.bundleIdentifier else { return false }
        if let team = teamIdentifier(of: Bundle.main.bundleURL) { return teamIdentifier(of: peerBundle) == team }
        return true
    }

    /// Resolves an agent-supplied output path. Allowed: the home folder (except ~/Library and hidden
    /// folders), external volumes and temporary folders. Existing files are only replaced with
    /// `overwrite: true`. Returns nil if no path was given (the caller then uses its default).
    static func outputURL(_ raw: Any?, overwrite: Bool, directory: Bool = false) throws -> URL? {
        guard let raw else { return nil }
        guard let path = raw as? String, path.hasPrefix("/") else { throw MCPError.invalid("output path must be an absolute path") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // Resolve symlinks of the existing part of the path, so a link cannot point elsewhere.
        var existing = url
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 { existing.deleteLastPathComponent() }
        let resolved = URL(fileURLWithPath: existing.resolvingSymlinksInPath().path + url.path.dropFirst(existing.path.count))
        guard isAllowed(resolved) else {
            throw MCPError.invalid("output path must be inside your home folder (not ~/Library or hidden folders), on an external volume or in a temporary folder")
        }
        // The App Sandbox only allows the app container and folders the user granted in a file dialog.
        var parent = directory ? resolved : resolved.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: parent.path), parent.pathComponents.count > 1 { parent.deleteLastPathComponent() }
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw MCPError.invalid("SnipSnap may not write there (App Sandbox). Omit the path to use the default export folder next to the project")
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), !directory {
            guard !isDirectory.boolValue else { throw MCPError.invalid("output_path is a folder") }
            guard overwrite else { throw MCPError.conflict("output_path exists; pass overwrite: true to replace it") }
        }
        return resolved
    }

    @MainActor private static var recordingApprovedUntilQuit = false

    /// Asks before an agent starts a camera/microphone/screen recording.
    /// "Allow until quit" keeps the approval for this app session only.
    @MainActor static func confirmRecording(project: String, sources: [ProjectSource]) -> Bool {
        if recordingApprovedUntilQuit { return true }
        let alert = NSAlert()
        alert.messageText = uiText("Eine KI-App möchte eine Aufnahme starten")        // "An AI app wants to start a recording"
        alert.informativeText = uiText("Projekt: ") + project + "\n" + uiText("Quellen: ") + sources.map(\.name).joined(separator: ", ")
            + "\n\n" + uiText("Erlaube das nur, wenn du die Aufnahme selbst angestoßen hast.")
        alert.addButton(withTitle: uiText("Einmal erlauben"))          // Allow once
        alert.addButton(withTitle: uiText("Bis zum Beenden erlauben")) // Allow until quit
        alert.addButton(withTitle: uiText("Ablehnen"))                 // Deny → `conflict` error for the agent
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: recordingApprovedUntilQuit = true; return true
        default: return false
        }
    }
}

// In the accept loop of the socket server:
//
//     let client = accept(fd, nil, nil)
//     guard MCPSecurity.isTrustedPeer(client) else {
//         Log.write("[mcp] rejected connection from untrusted process"); close(client); continue
//     }
//
// and the socket file itself is created with `chmod(path, S_IRUSR | S_IWUSR)`.
