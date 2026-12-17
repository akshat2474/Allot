import Foundation

actor T3History {
    private var files: [String: [String: Any]] = [:]
    private let source: T3Source
    private var latest: Date?
    private var engine: T3Engine?
    private var cacheSignature: String?
    private var hasOpenCode = false
    private var scannedDays: Int?
    private var summaries: [String: (Date, T3Summary, Date?, [String])] = [:]
    private var bundledRates: [String: Any]?
    init(source: T3Source) { self.source = source }
    func summary(days: Int, provider: String? = nil, scan: Bool = false) throws -> (T3Summary, Date?, [String]) {
        let needsWiderScan = scannedDays == nil || (scannedDays != 0 && (days == 0 || days > scannedDays!))
        let key = "\(days):\(provider ?? "all"):\(TimeZone.current.identifier)"
        if !scan && !needsWiderScan, let cached = summaries[key], Date().timeIntervalSince(cached.0) < 30 {
            return (cached.1, cached.2, cached.3)
        }
        if scan || needsWiderScan { summaries.removeAll(keepingCapacity: true) }
        let engine = try self.engine ?? T3Engine()
        self.engine = engine
        var notices: [String] = []
        let root = source.directory
        let candidates = (4...18).reversed().map { "usage-scan-cache-v\($0).json" } + ["usage-scan-cache.json"]
        if (scan || files.isEmpty), let name = candidates.first(where: { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) {
            let url = root.appendingPathComponent(name)
            let attributes = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let signature = "\(url.path):\(attributes.contentModificationDate?.timeIntervalSince1970 ?? 0):\(attributes.fileSize ?? 0)"
            if signature != cacheSignature {
                let decoded = try engine.call("loadHistoryCacheJSON", json: Data(contentsOf: url))
                guard let list = try JSONSerialization.jsonObject(with: decoded) as? [[String: Any]] else { throw UsageFailure("Could not read saved history.") }
                for file in list {
                    guard let path = file["path"] as? String else { continue }
                    files[path] = file
                }
                cacheSignature = signature
            }
            latest = attributes.contentModificationDate
        }
        if scan || needsWiderScan {
            let cutoff = days == 0 ? -Double.infinity : Date().addingTimeInterval(-Double(days + 2) * 86400).timeIntervalSince1970 * 1000
            let userHome = source.homeDirectory
            let database = userHome.appendingPathComponent(".local/share/opencode/opencode.db")
            if FileManager.default.fileExists(atPath: database.path) || hasOpenCode {
                do {
                    let rows = FileManager.default.fileExists(atPath: database.path) ? try OpenCodeHistory.rows(database) : Data("[]".utf8)
                    let count = try engine.call("loadOpenCodeJSON", json: rows)
                    hasOpenCode = count != Data("0".utf8)
                } catch { notices.append("Could not refresh OpenCode history.") }
            }
            var roots: [(String, URL)] = [("codex", userHome.appendingPathComponent(".codex/sessions")), ("codex", userHome.appendingPathComponent(".codex/archived_sessions")), ("claude", userHome.appendingPathComponent(".claude/projects"))]
            for account in source.accounts() {
                if let home = account.home, [T3Provider.codex, .claude].contains(account.provider) {
                    roots.append((account.provider.rawValue, URL(fileURLWithPath: home).appendingPathComponent(account.provider == .claude ? "projects" : "sessions")))
                }
            }
            for (provider, root) in roots {
                guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
                for case let url as URL in iterator where url.pathExtension == "jsonl" && files[url.path] == nil {
                    guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), info.isRegularFile == true,
                          let modified = info.contentModificationDate, modified.timeIntervalSince1970 * 1000 >= cutoff else { continue }
                    files[url.path] = ["path": url.path, "provider": provider, "size": -1, "mtimeMs": 0.0]
                }
            }
            for url in Antigravity.transcripts(in: userHome) where files[url.path] == nil {
                guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), info.isRegularFile == true,
                      let modified = info.contentModificationDate, modified.timeIntervalSince1970 * 1000 >= cutoff else { continue }
                files[url.path] = ["path": url.path, "provider": "antigravity", "size": -1, "mtimeMs": 0.0]
            }
            for (path, cached) in files {
                guard let provider = cached["provider"] as? String, ["claude", "codex", "antigravity"].contains(provider),
                      let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                      let modified = attributes[.modificationDate] as? Date, modified.timeIntervalSince1970 * 1000 >= cutoff,
                      let size = attributes[.size] as? Int else { continue }
                let stamp = modified.timeIntervalSince1970 * 1000
                guard abs(stamp - (cached["mtimeMs"] as? Double ?? 0)) > 1 || size != cached["size"] as? Int else { continue }
                do {
                    let lines = try Self.projectedLines(path: path, provider: provider)
                    _ = try engine.call("updateHistoryTranscriptJSON", object: ["path": path, "provider": provider, "lines": lines, "size": size, "mtimeMs": stamp])
                    files[path] = ["path": path, "provider": provider, "size": size, "mtimeMs": stamp]
                } catch { notices.append("Some history could not refresh. Saved records were kept.") }
            }
        }
        if scan || needsWiderScan { scannedDays = days == 0 || scannedDays == 0 ? 0 : max(scannedDays ?? 0, days) }
        let settings = source.settings()
        let ratesURL = root.appendingPathComponent("usage-model-rates.json")
        if bundledRates == nil { bundledRates = QuotaResources.bundle.url(forResource: "ModelRates", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
        let importedRates = (try? Data(contentsOf: ratesURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["document"] as? [String: Any] ?? [:]
        let document = (bundledRates ?? [:]).merging(importedRates) { _, imported in imported }
        let cursorURL = ["usage-cursor-account-cache-v2.json", "usage-cursor-account-cache-v1.json"].map { root.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) } ?? root.appendingPathComponent("usage-cursor-account-cache-v2.json")
        let cursor = (try? Data(contentsOf: cursorURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull()
        guard hasOpenCode || !files.isEmpty || !(cursor is NSNull) else { throw UsageFailure("No usage history found on this Mac.") }
        let now = Date(), calendar = Calendar.current
        let start = days == 0 ? Date(timeIntervalSince1970: 0) : days == 1 ? now.addingTimeInterval(-86400) : calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now))!
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_CA"); formatter.dateFormat = "yyyy-MM-dd"
        var input: [String: Any] = ["rates": document, "cursorCache": cursor,
            "settings": ["usagePriceOverrides": settings["usagePriceOverrides"] ?? [:], "usageModelAliases": settings["usageModelAliases"] ?? [:], "usageModelFilter": settings["usageModelFilter"] ?? NSNull()],
            "timeZone": TimeZone.current.identifier, "sinceDay": formatter.string(from: start), "untilDay": formatter.string(from: now), "now": now.timeIntervalSince1970 * 1000]
        if days == 1 { input["sinceTimeMs"] = start.timeIntervalSince1970 * 1000 }
        if let provider { input["provider"] = provider }
        let data = try engine.call("summaryJSON", object: input)
        let result = (try JSONDecoder().decode(T3Summary.self, from: data), latest ?? Date(), Array(Set(notices)))
        summaries[key] = (Date(), result.0, result.1, result.2)
        return result
    }
    private nonisolated static func markers(for provider: String) -> [Data] {
        switch provider {
        case "claude": ["\"usage\""].map { Data($0.utf8) }
        case "antigravity": ["\"input_tokens\"", "\"output_tokens\"", "\"cache_read_tokens\""].map { Data($0.utf8) }
        default: ["\"token_count\"", "\"token_usage_record\"", "\"turn_context\"", "\"thread_settings_applied\"", "\"session_meta\""].map { Data($0.utf8) }
        }
    }

    private nonisolated static func projectLine(_ object: [String: Any], provider: String, path: String) -> [String: Any] {
        if provider == "antigravity" {
            var projected = object.filter {
                ["step_index", "type", "created_at", "model", "input_tokens", "output_tokens", "cache_read_tokens", "session_id"].contains($0.key)
            }
            if projected["session_id"] == nil, let sessionID = Antigravity.sessionID(for: URL(fileURLWithPath: path)) {
                projected["session_id"] = sessionID
            }
            return projected
        }
        var projected = object.filter { ["type", "timestamp", "requestId", "sessionId", "costUSD"].contains($0.key) }
        if provider == "claude", let message = object["message"] as? [String: Any] {
            projected["message"] = message.filter { ["id", "model", "usage"].contains($0.key) }
        } else if let payload = object["payload"] as? [String: Any] {
            projected["payload"] = payload.filter { ["type", "id", "session_id", "model_provider", "turn_id", "response_id", "model", "thread_settings", "forked_from_id", "source", "info", "usage"].contains($0.key) }
        }
        return projected
    }

    nonisolated static func projectedLines(path: String, provider: String) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var pending = Data(), lines: [String] = []
        let markers = Self.markers(for: provider)
        let newline = Data([10])
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try autoreleasepool {
                pending.append(chunk)
                guard pending.count <= 32 * 1024 * 1024 else { throw UsageFailure("A transcript record exceeded the reader's memory bound.") }
                var cursor = pending.startIndex
                while let separator = pending.range(of: newline, in: cursor..<pending.endIndex) {
                    let data = pending[cursor..<separator.lowerBound]
                    cursor = separator.upperBound
                    guard markers.contains(where: { data.range(of: $0) != nil }),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    let projected = Self.projectLine(object, provider: provider, path: path)
                    lines.append(String(decoding: try JSONSerialization.data(withJSONObject: projected), as: UTF8.self))
                }
                pending.removeSubrange(..<cursor)
            }
        }
        // Keep the prior snapshot while an active transcript has an unfinished record.
        guard pending.isEmpty else { throw UsageFailure("Transcript writer has an unfinished record.") }
        return lines
    }
}
