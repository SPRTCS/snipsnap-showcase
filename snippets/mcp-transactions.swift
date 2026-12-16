// SnipSnap: connection-bound edit transactions for MCP and CLI clients
//
// What it is: the part of the MCP session that lets an AI agent edit a video project.
// An agent never touches the live project directly. It opens a transaction, edits a private
// copy, and commits. The commit is refused if anything changed the live project in between
// (the user, another agent). A successful commit is one Undo step in the app.
//
// Why it is interesting: optimistic concurrency with a content hash instead of locks, schema
// validation before every call, a "read the guide first" gate for agents, and cleanup of
// imported files when a transaction is abandoned or the connection drops.
//
// Excerpt, trimmed for reading. Comments translated from German where needed.

import Foundation
import CryptoKit

final class MCPSession {
    typealias J = [String: Any]
    private var guidesRetrieved = false
    var transactions: [String: Transaction] = [:]

    final class Transaction {
        let id = UUID().uuidString
        let docId: UUID
        var project: Project          // private copy; value type, so edits never leak
        let baseHash: String          // hash of the live project when the transaction began
        var importedFiles: [URL] = [] // removed again if the transaction is aborted
        var pendingJobs: Set<String> = []
        init(docId: UUID, project: Project) {
            self.docId = docId; self.project = project; self.baseHash = MCPSession.projectHash(project)
        }
    }

    private func call(_ name: String, _ a: J) throws -> J {
        // Agents must load the usage guide before anything else.
        if name != "get_guides", !guidesRetrieved { throw MCPError.guideRequired }
        // Every argument is checked against the advertised JSON schema, unknown fields included.
        try MCPValidation.arguments(a, tool: name)
        switch name {
        case "begin_project_edit": return try onMain {
            let d = try self.doc(a)
            guard d.recordingSession.state == .idle else { throw MCPError.conflict("Finish recording before editing") }
            let tx = Transaction(docId: d.id, project: d.project)
            self.transactions[tx.id] = tx
            return ["tx_id": tx.id, "timeline_hash": self.hash(tx.project)]
        }
        case "commit_project_edit": return try onMain {
            guard let id = a["tx_id"] as? String, let tx = self.transactions[id] else { throw MCPError.notFound("tx") }
            guard let d = AppState.shared.documents.first(where: { $0.id == tx.docId }) else { throw MCPError.notFound("project") }
            guard d.recordingSession.state == .idle else { throw MCPError.conflict("Finish recording before committing") }
            guard tx.pendingJobs.isEmpty else { throw MCPError.conflict("Wait for pending jobs before committing") }
            guard self.hash(d.project) == tx.baseHash else {
                throw MCPError.conflict("Project changed since begin_project_edit. Abort, reread and retry; no changes were overwritten.")
            }
            let summary = a["change_summary"] as? String ?? "MCP edit"
            let activeTool = d.project.activeTool
            d.commit(summary) { $0 = tx.project; $0.activeTool = activeTool } // one Undo step
            d.saveNow(snapshot: true)                                          // plus a restorable version
            if case .error(let message) = d.saveState { throw MCPError.invalid(message) }
            self.transactions[id] = nil
            return ["committed": true, "timeline_hash": self.hash(d.project)]
        }
        case "abort_project_edit":
            guard let id = a["tx_id"] as? String else { throw MCPError.invalid("tx_id") }
            return try onMain { self.discardTransaction(id); return ["aborted": true] }
        // … about 100 tools in total (projects, scenes, segments, recording, transcripts, export)
        default: throw MCPError.invalid("Unknown tool \(name)")
        }
    }

    /// Mutation inside a transaction (required), with an optional stale-read check.
    /// The candidate is validated as a whole before it replaces the transaction's copy,
    /// so a failing step leaves the transaction exactly as it was.
    @MainActor func mutate(_ a: J, checkHash: Bool = false, _ body: (inout Project) throws -> J) throws -> J {
        guard let id = a["tx_id"] as? String, let tx = transactions[id] else {
            throw MCPError.invalid("tx_id required – call begin_project_edit first")
        }
        if checkHash, let h = a["timeline_hash"] as? String, h != hash(tx.project) {
            throw MCPError.conflict("timeline_hash is stale; reread the transaction")
        }
        guard tx.pendingJobs.isEmpty else { throw MCPError.conflict("Wait for pending transaction jobs") }
        var candidate = tx.project
        var r = try body(&candidate)
        try MCPValidation.project(candidate)   // IDs unique, times finite and below 1000 h, crops inside source …
        tx.project = candidate
        r["timeline_hash"] = hash(tx.project)
        return r
    }

    static func projectHash(_ p: Project) -> String {
        // Hash all editable properties at full precision. UI navigation / timestamps are not edits.
        var p = p; p.activeTool = .edit; p.modifiedAt = Date(timeIntervalSince1970: 0)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? encoder.encode(p)) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
    func hash(_ p: Project) -> String { Self.projectHash(p) }

    @MainActor func discardTransaction(_ id: String) {
        guard let tx = transactions.removeValue(forKey: id) else { return }
        for job in tx.pendingJobs { _ = try? MCPWorkJobs.cancel(job) }
        for file in tx.importedFiles { try? FileManager.default.removeItem(at: file) }
    }

    /// Called when the socket closes: open transactions never outlive their connection.
    func close() { try? onMain { for id in Array(self.transactions.keys) { self.discardTransaction(id) } } }
}
