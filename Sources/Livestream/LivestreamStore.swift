import Foundation
import Combine
import SwiftUI
import EliaTopBarKit

@MainActor final class LivestreamStore: ObservableObject {
    static let shared = LivestreamStore()

    /// Not `@Published` on purpose: publishing per delta repainted every open panel for
    /// every agent's traffic (97% CPU with nine running). Views hold their own
    /// `AgentFeed`; the throttle window is what turns a delta into a repaint.
    struct AgentStream {
        var entries: [LivestreamEntry] = []
        var version: UInt64 = 0
        var cappedAt: Int = 0
    }

    private(set) var streams: [String: AgentStream] = [:]
    private(set) var todos: [String: [LivestreamTodoItem]] = [:]
    /// Latest session this agent's todos/stream were synced from. Used to drop
    /// stale per-session state (e.g. previous run's todo list) when a new run
    /// with a different sessionId arrives.
    private(set) var sessionForAgent: [String: String] = [:]
    /// Session whose output currently sits in `streams`. Nil after a run boundary,
    /// before anything has been recorded for the new run. This is what tells a new
    /// run's first `session_id` apart from a late one belonging to the run already
    /// on screen: the second must not wipe output that just streamed in.
    private var streamSession: [String: String] = [:]

    /// Which session each agent surface is showing, and the transcript of a session
    /// the user picked from the history list. Kept apart from `streams` so a live
    /// delta can never land on top of the session someone scrolled back to read.
    private(set) var selections: [String: SessionSelection] = [:]
    private var viewedEntries: [String: [LivestreamEntry]] = [:]
    private var viewedVersion: [String: UInt64] = [:]

    func sessionSelection(for agent: String) -> SessionSelection { selections[agent] ?? SessionSelection() }

    /// Entries the surface for `agent` should draw: the picked session when there is
    /// one, otherwise the live stream.
    func visibleEntries(for agent: String) -> (entries: [LivestreamEntry], version: UInt64) {
        let sel = sessionSelection(for: agent)
        if let viewing = sel.viewing, viewing != sel.live {
            return (viewedEntries[agent] ?? [], viewedVersion[agent] ?? 0)
        }
        return (streams[agent]?.entries ?? [], streams[agent]?.version ?? 0)
    }

    /// Called only from a history-list tap. Live events go through `observeLive`.
    func selectSession(agent: String, sessionId: String?) {
        var sel = selections[agent] ?? SessionSelection()
        if let sessionId { sel.select(sessionId) } else { sel.clear() }
        selections[agent] = sel
        if sessionId != nil { viewedVersion[agent] = (viewedVersion[agent] ?? 0) &+ 1 }
        throttled.send(agent)
    }

    /// Called from a live event. Never changes what the user picked.
    func observeLive(agent: String, sessionId: String) {
        var sel = selections[agent] ?? SessionSelection()
        guard sel.live != sessionId else { return }
        // A session id we have not recorded output for means the run on screen
        // belongs to the previous run. `streamSession == nil` means nothing has
        // streamed for this run yet, so there is nothing stale to drop — and
        // wiping there would throw away deltas that arrived before the first
        // event that carried the id.
        if let recorded = streamSession[agent], recorded != sessionId {
            dropStaleRunState(agent: agent)
        }
        sel.observeLive(sessionId)
        selections[agent] = sel
        throttled.send(agent)
    }

    /// Run boundary. Everything the previous run left in the live buckets is dead:
    /// its entries, its todo list, its subagent streams. Cleared here, on the
    /// `subworker_started` event, because the popup opens on that event — it must
    /// render an empty panel waiting for output rather than the previous run.
    func noteRunStarted(agent: String) {
        dropStaleRunState(agent: agent)
    }

    private func dropStaleRunState(agent: String) {
        streams[agent] = AgentStream()
        todos[agent] = nil
        sessionForAgent[agent] = nil
        streamSession[agent] = nil
        throttled.send(agent)
        let keys = subagentStreams.keys.filter { $0.parentAgent == agent }
        for k in keys { subagentStreams[k] = nil; subagentTodos[k] = nil; subagentThrottled.send(k) }
    }

    func setViewedEntries(agent: String, _ entries: [LivestreamEntry]) {
        viewedEntries[agent] = entries
        viewedVersion[agent] = (viewedVersion[agent] ?? 0) &+ 1
        throttled.send(agent)
    }

    struct SubagentKey: Hashable {
        let parentAgent: String
        let sessionId: String
        let description: String
        let agent: String
        let kind: String
        let teamRunId: String?
        var id: String { "\(parentAgent):\(sessionId)" }
        init(parentAgent: String, sessionId: String, description: String, agent: String, kind: String = "subagent", teamRunId: String? = nil) {
            self.parentAgent = parentAgent; self.sessionId = sessionId; self.description = description; self.agent = agent; self.kind = kind; self.teamRunId = teamRunId
        }
    }
    private(set) var subagentStreams: [SubagentKey: AgentStream] = [:]
    private(set) var subagentTodos: [SubagentKey: [LivestreamTodoItem]] = [:]
    let subagentThrottled = PassthroughSubject<SubagentKey, Never>()
    private var subagentThrottleWork: [SubagentKey: DispatchWorkItem] = [:]

    let throttled = PassthroughSubject<String, Never>()
    private var throttleWork: [String: DispatchWorkItem] = [:]

    private let textCap = 12000
    private let textKeep = 8000
    private let toolCap = 80

    func stream(for agent: String) -> [LivestreamEntry] { streams[agent]?.entries ?? [] }
    func todo(for agent: String) -> [LivestreamTodoItem] { todos[agent] ?? [] }

    /// `sessionId` is the run this delta belongs to. Recorded so the next run's
    /// session id can be told apart from a late event for the run already on screen.
    func appendDelta(agent: String, field: String, delta: String, sessionId: String? = nil) {
        if delta.isEmpty { return }
        if streams[agent] == nil { streams[agent] = AgentStream() }
        if let sessionId { streamSession[agent] = sessionId }
        var entries = streams[agent]!.entries

        switch field {
        case "reasoning":
            if let last = entries.last, case .reasoning(let id, let cur) = last {
                if delta == cur || cur.hasSuffix(delta) || (cur.contains(delta) && delta.count < 40) { return }
                var next: String
                if delta.hasPrefix(cur) { next = delta }
                else if cur.isEmpty { next = delta }
                else { next = cur + delta }
                if next.count > textCap { next = String(next.suffix(textKeep)) }
                entries[entries.count - 1] = .reasoning(id: id, text: next)
            } else {
                let capped = delta.count > textCap ? String(delta.suffix(textKeep)) : delta
                entries.append(.reasoning(id: UUID().uuidString, text: capped))
            }
        case "tool":
            let parsed: (String, String?, String?) = {
                if let data = delta.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let tool = (obj["tool"] as? String ?? obj["name"] as? String ?? "tool")
                    if let s = obj["input"] as? String { return (tool, s, obj["output"] as? String) }
                    if let d = obj["input"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return (tool, s, obj["output"] as? String) }
                    if obj["filePath"] != nil || obj["oldString"] != nil || obj["content"] != nil { return (tool, delta, obj["output"] as? String) }
                    if obj["todos"] != nil { return (tool, delta, obj["output"] as? String) }
                    return (tool, obj["input"] as? String, obj["output"] as? String)
                }
                return (delta.isEmpty ? "tool" : delta, nil, nil)
            }()
            if let last = entries.last, case .tool(let lid, let ln, let li, let lo) = last, ln == parsed.0 && li == parsed.1 && lo == parsed.2 { return }
            entries.append(.tool(id: UUID().uuidString, name: parsed.0, input: parsed.1, output: parsed.2))
            if entries.count > toolCap {
                let drop = entries.count - toolCap
                entries.removeFirst(drop)
                streams[agent]?.cappedAt += drop
            }
            if let extracted = LivestreamParsing.extractTodos(input: parsed.1, output: parsed.2, delta: delta), !extracted.isEmpty {
                todos[agent] = extracted
            } else if delta.lowercased().contains("todos") {
                if let extracted = LivestreamParsing.extractTodos(input: parsed.1, output: parsed.2, delta: delta), !extracted.isEmpty { todos[agent] = extracted }
            }
            streams[agent]?.entries = entries
            streams[agent]?.version += 1
            throttle(agent)
            return
        default:
            let lower = delta.lowercased()
            if lower.contains("todos"), let extracted = LivestreamParsing.extractTodos(input: nil, output: nil, delta: delta), !extracted.isEmpty {
                todos[agent] = extracted
                entries.append(.tool(id: UUID().uuidString, name: "todowrite", input: delta, output: nil))
                if entries.count > toolCap { entries.removeFirst(entries.count - toolCap) }
                streams[agent]?.entries = entries
                streams[agent]?.version += 1
                throttle(agent)
                return
            }
            if let last = entries.last, case .tool(let lid, let lname, let li, let lo) = last,
               ["bash", "shell", "interactive_bash", "background_output"].contains(lname.lowercased()) {
                let tlines = delta.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                let tjoined = tlines.prefix(6).joined(separator: "\n")
                let slashy = tlines.filter { $0.contains("/") || $0.hasSuffix(".swift") || $0.hasSuffix(".md") || $0.hasSuffix(".json") || $0.hasSuffix(".ts") || $0.hasSuffix(".py") }.count
                let isTermOut = tlines.count >= 2 && !tjoined.contains("```") && !tjoined.contains("##") && (slashy >= 2 || (tlines.count >= 4 && tlines.allSatisfy { $0.count < 80 }))
                if isTermOut {
                    let merged = ((lo ?? "").isEmpty ? "" : (lo! + "\n")) + delta
                    entries[entries.count - 1] = .tool(id: lid, name: lname, input: li, output: String(merged.suffix(textKeep)))
                    streams[agent]?.entries = entries
                    streams[agent]?.version += 1
                    throttle(agent)
                    return
                }
            }
            if let last = entries.last, case .text(let id, let cur) = last {
                if delta.count < 80 && cur.contains(delta) { return }
                if cur.hasSuffix(delta) { return }
                var next: String
                if delta.hasPrefix(cur) { next = delta } else { next = cur + delta }
                if next.count > textCap { next = String(next.suffix(textKeep)) }
                entries[entries.count - 1] = .text(id: id, text: next)
            } else {
                let capped = delta.count > textCap ? String(delta.suffix(textKeep)) : delta
                entries.append(.text(id: UUID().uuidString, text: capped))
            }
        }

        if entries.count > toolCap + 20 {
            let drop = entries.count - toolCap
            entries.removeFirst(drop)
            streams[agent]?.cappedAt += drop
        }
        streams[agent]?.entries = entries
        streams[agent]?.version += 1
        throttle(agent)
    }

    func mergeHistory(agent: String, sessionId: String, rawMessages: [[String: Any]]) {
        if sessionForAgent[agent] != sessionId {
            sessionForAgent[agent] = sessionId
            todos[agent] = nil
        }
        if rawMessages.isEmpty { throttle(agent); return }
        if streams[agent] == nil { streams[agent] = AgentStream() }
        var historyEntries: [LivestreamEntry] = []
        var latestTodos: [LivestreamTodoItem]? = nil
        for raw in rawMessages {
            guard let parts = raw["parts"] as? [[String: Any]] else { continue }
            let mid = (raw["info"] as? [String: Any])?["id"] as? String ?? UUID().uuidString
            for (pi, part) in parts.enumerated() {
                guard let type = part["type"] as? String else { continue }
                // Row identity has to survive a re-fetch of the same message. A fresh
                // UUID per load makes SwiftUI rebuild the whole list on every poll, which
                // is what threw the scroll position away when paging older messages.
                let rid = "\(mid)#\(pi)"
                switch type {
                case "text":
                    if let t = part["text"] as? String, !t.isEmpty { historyEntries.append(.text(id: rid, text: t)) }
                case "reasoning":
                    if let t = part["text"] as? String, !t.isEmpty { historyEntries.append(.reasoning(id: rid, text: t)) }
                case "tool":
                    let toolName = part["tool"] as? String ?? "tool"
                    let inputStr: String? = {
                        if let s = part["input"] as? String { return s }
                        if let d = part["input"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                        if let n = part["input"] as? NSNumber { return n.stringValue }
                        return nil
                    }()
                    let outputStr: String? = {
                        if let s = part["output"] as? String { return s }
                        if let n = part["output"] as? NSNumber { return n.stringValue }
                        if let d = part["output"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                        if let a = part["output"] as? [Any], let jd = try? JSONSerialization.data(withJSONObject: a), let s = String(data: jd, encoding: .utf8) { return s }
                        return nil
                    }()
                    historyEntries.append(.tool(id: rid, name: toolName, input: inputStr, output: outputStr))
                    if toolName.lowercased().contains("todo") {
                        if let todos = LivestreamParsing.extractTodos(input: inputStr, output: outputStr, delta: inputStr ?? ""), !todos.isEmpty { latestTodos = todos }
                    }
                default: break
                }
            }
        }
        if latestTodos == nil {
            for raw in rawMessages.reversed() {
                guard let parts = raw["parts"] as? [[String: Any]] else { continue }
                for part in parts where (part["tool"] as? String)?.lowercased().contains("todo") == true {
                    let inputStr: String? = {
                        if let s = part["input"] as? String { return s }
                        if let d = part["input"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                        return nil
                    }()
                    let outputStr = part["output"] as? String
                    if let todos = LivestreamParsing.extractTodos(input: inputStr, output: outputStr, delta: inputStr ?? ""), !todos.isEmpty { latestTodos = todos; break }
                }
                if latestTodos != nil { break }
            }
        }
        if let extracted = latestTodos, !extracted.isEmpty {
            todos[agent] = extracted
        } else if latestTodos == nil && todos[agent] == nil {
            todos[agent] = []
        }
        if historyEntries.isEmpty { throttle(agent); return }

        // A transcript for a session the user picked from the history list replaces the
        // view outright. Merging it into the live bucket is what made opening an old
        // session snap back to the running one: the next delta re-rendered the live
        // entries over the top of what was just loaded.
        let sel = sessionSelection(for: agent)
        if let viewing = sel.viewing, viewing == sessionId, viewing != sel.live {
            setViewedEntries(agent: agent, historyEntries)
            return
        }

        // A Devin run has no bridge transcript, so anything arriving here is a
        // previous session's. Merging it into the live bucket is what spliced
        // last week's tool cards on top of a run that just started.
        if DevinRunner.shared.isRunning(agent) { return }

        var current = streams[agent]!.entries
        streamSession[agent] = sessionId
        if current.isEmpty {
            let capped = historyEntries.count > 80 ? Array(historyEntries.suffix(80)) : historyEntries
            streams[agent]!.entries = capped
            streams[agent]!.version += 1
            throttled.send(agent)
            return
        }

        let existingFingerprints = Set(current.map { entryFingerprint($0) })
        var toInsert: [LivestreamEntry] = []
        for h in historyEntries {
            let fp = entryFingerprint(h)
            if !existingFingerprints.contains(fp) { toInsert.append(h) }
        }
        if toInsert.isEmpty { return }
        let merged = toInsert + current
        let capped = merged.count > 120 ? Array(merged.suffix(120)) : merged
        streams[agent]!.entries = capped
        streams[agent]!.version += 1
        throttled.send(agent)
    }

    private func entryFingerprint(_ e: LivestreamEntry) -> String {
        switch e {
        case .reasoning(_, let t): return "r:\(t.prefix(120))"
        case .text(_, let t): return "t:\(t.prefix(120))"
        case .tool(_, let n, let i, let o): return "tool:\(n):\(i?.prefix(80) ?? ""):\(o?.prefix(80) ?? "")"
        }
    }

    func clear(agent: String, reason: String) {
        streams[agent] = AgentStream()
        todos[agent] = nil
        sessionForAgent[agent] = nil
        streamSession[agent] = nil
        throttled.send(agent)
        let keys = subagentStreams.keys.filter { $0.parentAgent == agent }
        for k in keys { subagentStreams[k] = nil; subagentTodos[k] = nil; subagentThrottled.send(k) }
    }

    func subagentStream(for key: SubagentKey) -> [LivestreamEntry] { subagentStreams[key]?.entries ?? [] }
    func subagentTodo(for key: SubagentKey) -> [LivestreamTodoItem] { subagentTodos[key] ?? [] }

    func extractSubagents(parentAgent: String, rawMessages: [[String: Any]]) -> [SubagentKey] {
        var seen: Set<String> = []
        var out: [SubagentKey] = []
        AppLog.d("extractSubagents parent=\(parentAgent) rawCount=\(rawMessages.count)")
        AppLog.d("extractSubagents tools seen=\(Set(rawMessages.flatMap { ($0["parts"] as? [[String: Any]] ?? []).compactMap { p -> String? in guard (p["type"] as? String) == "tool" else { return nil }; let t = (p["tool"] as? String ?? "?"); let hasIn = p["input"] != nil; let hasOut = (p["output"] as? String ?? "").isEmpty == false; return "\(t){in:\(hasIn),out:\(hasOut)}" } }))")
        for raw in rawMessages {
            guard let parts = raw["parts"] as? [[String: Any]] else { continue }
            for part in parts where part["type"] as? String == "tool" {
                let tool = (part["tool"] as? String ?? "").lowercased()
                if tool == "team_create" {
                    let outStr = part["output"] as? String ?? ""
                    var teamId: String? = nil
                    if let data = outStr.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        teamId = obj["teamRunId"] as? String
                        if let rt = obj["runtimeState"] as? [String: Any], let members = rt["members"] as? [[String: Any]] {
                            for m in members {
                                guard let sid = m["sessionId"] as? String, !sid.isEmpty, !seen.contains(sid) else { continue }
                                seen.insert(sid)
                                let name = m["name"] as? String ?? "team-member"
                                let agent = m["subagent_type"] as? String ?? m["agentType"] as? String ?? "member"
                                out.append(SubagentKey(parentAgent: parentAgent, sessionId: sid, description: name, agent: agent, kind: "team", teamRunId: teamId))
                            }
                        }
                    }
                    if out.isEmpty {
                        if let outDict = part["output"] as? [String: Any], let rt = outDict["runtimeState"] as? [String: Any], let members = rt["members"] as? [[String: Any]] {
                            if teamId == nil { teamId = outDict["teamRunId"] as? String }
                            for m in members {
                                guard let sid = m["sessionId"] as? String, !sid.isEmpty, !seen.contains(sid) else { continue }
                                seen.insert(sid)
                                let name = m["name"] as? String ?? "team-member"
                                let agent = m["subagent_type"] as? String ?? "member"
                                out.append(SubagentKey(parentAgent: parentAgent, sessionId: sid, description: name, agent: agent, kind: "team", teamRunId: teamId))
                            }
                        }
                    }
                    if out.isEmpty {
                        var pendingDesc = "Team creating…"
                        let input = part["input"]
                        if let d = input as? [String: Any], let n = d["name"] as? String { pendingDesc = n }
                        else if let s = input as? String, let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            if let n = obj["name"] as? String { pendingDesc = n }
                            else if let inline = obj["inline_spec"] as? String, let idata = inline.data(using: .utf8), let iobj = try? JSONSerialization.jsonObject(with: idata) as? [String: Any], let n = iobj["name"] as? String { pendingDesc = n }
                        } else if let inline = (input as? [String: Any])?["inline_spec"] as? String, let data = inline.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let n = obj["name"] as? String {
                            pendingDesc = n
                        }
                        let pendingId = "pending:team:\(parentAgent):\(pendingDesc)"
                        if !seen.contains(pendingId) {
                            seen.insert(pendingId)
                            out.append(SubagentKey(parentAgent: parentAgent, sessionId: pendingId, description: pendingDesc, agent: "team", kind: "team"))
                        }
                    }
                    continue
                }
                guard ["call_omo_agent", "task", "subtask", "hub"].contains(tool) else { continue }
                let input = part["input"]
                var desc = ""
                var agent = "explore"
                if let d = input as? [String: Any] {
                    desc = d["description"] as? String ?? d["prompt"] as? String ?? ""
                    agent = d["subagent_type"] as? String ?? d["agent"] as? String ?? "explore"
                    if desc.isEmpty, let p = d["prompt"] as? String { desc = String(p.prefix(60)) }
                } else if let s = input as? String, let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    desc = obj["description"] as? String ?? obj["prompt"] as? String ?? ""
                    agent = obj["subagent_type"] as? String ?? obj["agent"] as? String ?? "explore"
                }
                let outStr = part["output"] as? String ?? ""
                let sessId: String? = {
                    if let m = outStr.range(of: #"Session ID:\s*(ses_[A-Za-z0-9]+)"#, options: .regularExpression) {
                        let sub = String(outStr[m]); if let r = sub.range(of: #"ses_[A-Za-z0-9]+"#, options: .regularExpression) { return String(sub[r]) }
                    }
                    if let d = part["input"] as? [String: Any], let sid = d["sessionId"] as? String { return sid }
                    return nil
                }()
                guard let sid = sessId, !sid.isEmpty, !seen.contains(sid) else { continue }
                seen.insert(sid)
                let cleanDesc = desc.isEmpty ? tool : String(desc.prefix(80))
                let k: String = tool == "call_omo_agent" ? "call_omo" : (tool == "team_create" ? "team" : "task")
                out.append(SubagentKey(parentAgent: parentAgent, sessionId: sid, description: cleanDesc, agent: agent, kind: k))
            }
        }
        if out.contains(where: { $0.sessionId.hasPrefix("ses_") }) {
            out.removeAll { $0.sessionId.hasPrefix("pending:team") }
        }
        for raw in rawMessages {
            guard let parts = raw["parts"] as? [[String: Any]] else { continue }
            for part in parts where (part["tool"] as? String ?? "").lowercased() == "team_task_create" {
                var teamId: String? = nil
                if let d = part["input"] as? [String: Any] { teamId = d["teamRunId"] as? String }
                else if let s = part["input"] as? String, let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { teamId = obj["teamRunId"] as? String }
                let outStr = part["output"] as? String ?? ""
                var subject = ""
                var tid = ""
                if let data = outStr.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let task = obj["task"] as? [String: Any] {
                    subject = task["subject"] as? String ?? task["description"] as? String ?? ""
                    tid = task["id"] as? String ?? ""
                    if teamId == nil { teamId = obj["teamRunId"] as? String ?? task["teamRunId"] as? String }
                }
                if subject.isEmpty {
                    if let d = part["input"] as? [String: Any] { subject = d["subject"] as? String ?? d["description"] as? String ?? "" }
                    else if let s = part["input"] as? String, let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { subject = obj["subject"] as? String ?? obj["description"] as? String ?? "" }
                }
                if tid.isEmpty { tid = subject }
                if subject.isEmpty { subject = "task" }
                let keyId = "task:\(parentAgent):\(teamId ?? ""):\(tid)"
                if seen.contains(keyId) { continue }
                seen.insert(keyId)
                out.append(SubagentKey(parentAgent: parentAgent, sessionId: keyId, description: String(subject.prefix(60)), agent: "task", kind: "team_task", teamRunId: teamId))
            }
        }
        if !out.isEmpty { AppLog.d("extractSubagents found \(out.count) for \(parentAgent): \(out.map{$0.sessionId})") }
        return out
    }

    private static let maxSubagentStreams = 400

    private func evictSubagentStreamsIfNeeded() {
        guard subagentStreams.count > Self.maxSubagentStreams else { return }
        let overflow = subagentStreams.count - Self.maxSubagentStreams
        // Session ids are time-ordered, so lexical order is oldest-first.
        for key in subagentStreams.keys.sorted(by: { $0.sessionId < $1.sessionId }).prefix(overflow) {
            subagentStreams[key] = nil
            subagentTodos[key] = nil
        }
    }

func mergeSubagentHistory(key: SubagentKey, rawMessages: [[String: Any]]) {
        if rawMessages.isEmpty { return }
        if subagentStreams[key] == nil { subagentStreams[key] = AgentStream() }
        evictSubagentStreamsIfNeeded()
        var history: [LivestreamEntry] = []
        var latest: [LivestreamTodoItem]? = nil
        for raw in rawMessages {
            guard let parts = raw["parts"] as? [[String: Any]] else { continue }
            for part in parts {
                guard let type = part["type"] as? String else { continue }
                switch type {
                case "text": if let t = part["text"] as? String, !t.isEmpty { history.append(.text(id: UUID().uuidString, text: t)) }
                case "reasoning": if let t = part["text"] as? String, !t.isEmpty { history.append(.reasoning(id: UUID().uuidString, text: t)) }
                case "tool":
                    let n = part["tool"] as? String ?? "tool"
                    let iStr: String? = {
                        if let s = part["input"] as? String { return s }
                        if let d = part["input"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                        return nil
                    }()
                    let oStr = part["output"] as? String
                    history.append(.tool(id: UUID().uuidString, name: n, input: iStr, output: oStr))
                    if n.lowercased().contains("todo"), let todos = LivestreamParsing.extractTodos(input: iStr, output: oStr, delta: iStr ?? ""), !todos.isEmpty { latest = todos }
                default: break
                }
            }
        }
        if let ex = latest, !ex.isEmpty { subagentTodos[key] = ex }
        if history.isEmpty { return }
        var cur = subagentStreams[key]!.entries
        if cur.isEmpty {
            subagentStreams[key]!.entries = history.count > 60 ? Array(history.suffix(60)) : history
            subagentStreams[key]!.version += 1
            subagentThrottled.send(key)
            return
        }
        let fps = Set(cur.map { entryFingerprint($0) })
        var toInsert: [LivestreamEntry] = []
        for h in history { if !fps.contains(entryFingerprint(h)) { toInsert.append(h) } }
        if toInsert.isEmpty { return }
        let merged = toInsert + cur
        subagentStreams[key]!.entries = merged.count > 100 ? Array(merged.suffix(100)) : merged
        subagentStreams[key]!.version += 1
        subagentThrottled.send(key)
    }

    private func throttle(_ agent: String) {
        throttleWork[agent]?.cancel()
        let work = DispatchWorkItem { self.throttled.send(agent) }
        throttleWork[agent] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

/// Per-agent render trigger. A panel observes only its own feed, so one agent's
/// traffic repaints one panel instead of every panel that happens to be open.
@MainActor final class AgentFeed: ObservableObject {
    let agent: String
    private var bag: AnyCancellable?
    @Published private(set) var entries: [LivestreamEntry] = []
    @Published private(set) var todos: [LivestreamTodoItem] = []
    @Published private(set) var subagentTick: UInt64 = 0
    private var subagentVersions: [LivestreamStore.SubagentKey: UInt64] = [:]
    private var subBag: AnyCancellable?
    private var lastVersion: UInt64 = .max

    init(agent: String) {
        self.agent = agent
        bag = LivestreamStore.shared.throttled
            .filter { $0 == agent }
            .sink { [weak self] _ in self?.reload() }
        subBag = LivestreamStore.shared.subagentThrottled
            .filter { $0.parentAgent == agent }
            .sink { [weak self] key in
                guard let self else { return }
                self.subagentVersions[key] = LivestreamStore.shared.subagentStreams[key]?.version ?? 0
                self.subagentTick &+= 1
            }
    }

    func reload() {
        let store = LivestreamStore.shared
        let (current, version) = store.visibleEntries(for: agent)
        if version != lastVersion || current.count != entries.count {
            lastVersion = version
            entries = current
        }
        todos = store.todos[agent] ?? []
    }
}

@MainActor final class SubagentFeed: ObservableObject {
    let key: LivestreamStore.SubagentKey
    private var bag: AnyCancellable?
    @Published private(set) var entries: [LivestreamEntry] = []
    @Published private(set) var todos: [LivestreamTodoItem] = []
    private var lastVersion: UInt64 = .max

    init(key: LivestreamStore.SubagentKey) {
        self.key = key
        bag = LivestreamStore.shared.subagentThrottled
            .filter { $0 == key }
            .sink { [weak self] _ in self?.reload() }
    }

    func reload() {
        let store = LivestreamStore.shared
        let version = store.subagentStreams[key]?.version ?? 0
        if version != lastVersion {
            lastVersion = version
            entries = store.subagentStreams[key]?.entries ?? []
        }
        todos = store.subagentTodos[key] ?? []
    }
}
}
