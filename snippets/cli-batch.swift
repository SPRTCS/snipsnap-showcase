// SnipSnap: the CLI's atomic batch with references between steps
//
// What it is: `snipsnap edit steps.json` runs a JSON list of MCP tool calls inside ONE transaction.
// A later step can use an earlier result through {"$ref": "0.media_id"} or {"$ref": "1.segment_ids.0"}.
// If any step fails, the whole transaction is aborted, which also deletes files the batch imported.
//
// Why it is interesting: it gives shell scripts and coding agents the same all-or-nothing
// semantics as a database transaction, without evaluating any code. References are plain
// path lookups into previous JSON results. The CLI is a client of the running app; it never
// writes project files itself, so the app's validation and Undo apply to every change.
//
// Exit codes: 0 ok, 1 app/operation error, 2 invalid CLI input, 3 timeout.
//
// Excerpt, trimmed for reading. Error messages translated from German.

import Foundation

extension CutterCLI.Client {   // "Cutter" is the internal module name from before the rename
    func batch(_ steps: [J], project: J) throws -> J {
        let tx = try call("begin_project_edit", project["project_id"].map { ["project_id": $0] } ?? [:])
        let id = tx["tx_id"] as! String
        var hash = tx["timeline_hash"]!, results: [J] = []
        do {
            for step in steps {
                guard let name = step["tool"] as? String,
                      let def = MCPTools.definitions.first(where: { $0["name"] as? String == name }),
                      let schema = def["inputSchema"] as? J else { throw CLIExit(code: 2, message: "Unknown action in batch") }
                // Only transactional writes and a few read/inspect actions may appear in a batch.
                let required = schema["required"] as? [String] ?? []
                let readOnly = ["get_scenes", "get_timeline", "get_project_overview", "inspect_timeline", "detect_speech"]
                guard required.contains("tx_id") || readOnly.contains(name),
                      !["commit_project_edit", "abort_project_edit"].contains(name) else {
                    throw CLIExit(code: 2, message: "\(name) is not a transactional batch action")
                }
                var args = try resolve(step["args"] as? J ?? [:], results: results) as! J
                args["tx_id"] = id
                if (schema["properties"] as? J)?["timeline_hash"] != nil { args["timeline_hash"] = hash }
                args["project_id"] = nil
                let result = try callAndWait(name, args)   // waits for async jobs such as imports
                results.append(result)
                if let h = result["timeline_hash"] { hash = h }
            }
            let commit = try call("commit_project_edit", ["tx_id": id, "change_summary": "CLI: \(steps.count) edit operation(s)"])
            return ["committed": true, "timeline_hash": commit["timeline_hash"] ?? NSNull(), "results": results]
        } catch {
            _ = try? call("abort_project_edit", ["tx_id": id])
            throw error
        }
    }

    /// Replaces {"$ref": "<step>.<key>.<index>…"} with a value from an earlier step's result.
    func resolve(_ value: Any, results: [J]) throws -> Any {
        if let obj = value as? J {
            if let ref = obj["$ref"] as? String {
                let path = ref.split(separator: ".").map(String.init)
                guard let first = path.first, let i = Int(first), results.indices.contains(i) else {
                    throw CLIExit(code: 2, message: "Invalid reference \(ref)")
                }
                var current: Any = results[i]
                for key in path.dropFirst() {
                    if let dict = current as? J, let next = dict[key] { current = next }
                    else if let array = current as? [Any], let index = Int(key), array.indices.contains(index) { current = array[index] }
                    else { throw CLIExit(code: 2, message: "Reference not found: \(ref)") }
                }
                return current
            }
            return try obj.mapValues { try resolve($0, results: results) }
        }
        if let array = value as? [Any] { return try array.map { try resolve($0, results: results) } }
        return value
    }
}

/* Example steps.json:
[
  {"tool": "import_media", "args": {"path": "/path/Clip.mp4"}},
  {"tool": "add_segments", "args": {"additions": [
    {"type": "take", "placement": {"at_ms": 0},
     "content": {"media_id": {"$ref": "0.media_id"}, "video_kind": "screen", "audio_kind": "system_sound"}}
  ]}},
  {"tool": "create_title_page", "args": {"at_index": 0, "template": "chapter", "duration_ms": 3000,
    "texts": [{"text": "CHAPTER 01"}, {"text": "A new section"}]}}
]
*/
