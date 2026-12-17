import Foundation

/// Read only the IDE's cached user-status record. No Google credentials or network calls.
enum Antigravity {
    static func databases(in home: URL) -> [URL] {
        ["Antigravity IDE", "Antigravity"].map {
            home.appendingPathComponent("Library/Application Support/\($0)/User/globalStorage/state.vscdb")
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Locate Antigravity conversation transcripts without walking artifact/media trees or double-counting transcript_full.jsonl.
    static func transcripts(in home: URL) -> [URL] {
        let brain = home.appendingPathComponent(".gemini/antigravity/brain")
        guard let conversations = try? FileManager.default.contentsOfDirectory(
            at: brain, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return conversations.compactMap { conversation in
            guard (try? conversation.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let transcript = conversation.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            return FileManager.default.fileExists(atPath: transcript.path) ? transcript : nil
        }
    }

    static func sessionID(for transcriptURL: URL) -> String? {
        let logs = transcriptURL.deletingLastPathComponent()
        let generated = logs.deletingLastPathComponent()
        guard logs.lastPathComponent == "logs", generated.lastPathComponent == ".system_generated" else { return nil }
        let id = generated.deletingLastPathComponent().lastPathComponent
        return id.isEmpty ? nil : id
    }

    static func read(in home: URL, now: Date = Date()) async throws -> T3Limits {
        for database in databases(in: home) {
            let query = "SELECT value FROM ItemTable WHERE key='antigravityUnifiedStateSync.userStatus' AND length(value)<1000000 LIMIT 1"
            guard let data = try? await Command.run("/usr/bin/sqlite3", ["-readonly", database.path, query]),
                  let record = Data(base64Encoded: data, options: .ignoreUnknownCharacters),
                  let windows = try? parse(record, now: now), !windows.isEmpty else { continue }
            return T3Limits(checkedAt: T3Date.iso(now), windows: windows)
        }
        throw UsageFailure("Open Antigravity IDE to refresh model limits.")
    }

    static func parse(_ record: Data, now: Date) throws -> [T3Window] {
        // StateSync entry → value → base64 UserStatus → model config → models.
        guard let entry = try Proto(record).bytes[1]?.first,
              let value = try Proto(entry).bytes[2]?.first,
              let encoded = try Proto(value).bytes[1]?.first,
              let status = Data(base64Encoded: encoded),
              let config = try Proto(status).bytes[33]?.first,
              let models = try Proto(config).bytes[1] else { return [] }
        var seen = Set<String>()
        return models.compactMap { data in
            guard let model = try? Proto(data), let label = model.bytes[1]?.first,
                  let name = String(data: label, encoding: .utf8), !name.isEmpty, name.count < 128,
                  let quotaData = model.bytes[15]?.first, let quota = try? Proto(quotaData),
                  let remaining = quota.floats[1], (0...1).contains(remaining),
                  let timestamp = quota.bytes[2]?.first, let seconds = (try? Proto(timestamp))?.integers[1],
                  Double(seconds) > now.timeIntervalSince1970, seconds < 253402300800,
                  seen.insert(name).inserted else { return nil }
            return T3Window(id: name.lowercased().replacingOccurrences(of: " ", with: "-") + "-quota",
                            kind: "other", label: name, usedPercent: 100 * (1 - Double(remaining)),
                            resetsAt: T3Date.iso(Date(timeIntervalSince1970: Double(seconds))), windowDurationMins: nil)
        }
    }

    // Decode one protobuf level at a time, only descending known field paths.
    private struct Proto {
        var bytes: [Int: [Data]] = [:]
        var floats: [Int: Float] = [:]
        var integers: [Int: UInt64] = [:]

        init(_ data: Data) throws {
            var input = data[...]
            let invalid = UsageFailure("Invalid Antigravity status.")
            func varint() throws -> UInt64 {
                var value: UInt64 = 0
                for shift in stride(from: 0, through: 63, by: 7) {
                    guard let byte = input.popFirst(), shift < 63 || byte <= 1 else { throw invalid }
                    value |= UInt64(byte & 127) << shift
                    if byte < 128 { return value }
                }
                throw invalid
            }
            while !input.isEmpty {
                let tag = try varint()
                guard tag >= 8, tag <= UInt32.max else { throw invalid }
                let key = Int(tag >> 3)
                switch tag & 7 {
                case 0: integers[key] = try varint()
                case 1:
                    guard input.count >= 8 else { throw invalid }
                    input = input.dropFirst(8)
                case 2:
                    guard let length = Int(exactly: try varint()), length <= input.count else { throw invalid }
                    bytes[key, default: []].append(input.prefix(length))
                    input = input.dropFirst(length)
                case 5:
                    guard input.count >= 4 else { throw invalid }
                    let bits = input.prefix(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                    floats[key] = Float(bitPattern: bits)
                    input = input.dropFirst(4)
                default: throw invalid
                }
            }
        }
    }
}
