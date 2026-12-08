import Foundation

enum ReadingTimeSync {
    static func sanitizedSeconds(_ value: Double) -> Double {
        value.isFinite && value > 0 ? min(value, 86400) : 0
    }

    static func totals(_ snapshots: [[String: Double]]) -> [String: Double] {
        var totals: [String: Double] = [:]
        for snapshot in snapshots {
            for (day, seconds) in snapshot where day.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil {
                totals[day] = sanitizedSeconds((totals[day] ?? 0) + sanitizedSeconds(seconds))
            }
        }
        return totals
    }

    static func mergeDevice(previous: [String: Double], current: [String: Double]) -> [String: Double] {
        totals([previous]).merging(totals([current]), uniquingKeysWith: max)
    }

    static func run(settings: ServerSettings, password: String, id: String, days: [String: Double]) async throws -> [String: Double] {
        let client = SMBClient(settings: settings, password: password)
        let directory = SMBClient.normalizedPath(settings.folderPath + "/.bookself/reading-time-v1")
        try await client.createDirectory(directory)
        let name = id + ".json"
        let path = directory + "/" + name
        let previous: [String: Double]
        do {
            previous = try JSONDecoder().decode([String: Double].self, from: await client.data(at: path))
        } catch SMBClientError.notFound {
            previous = [:]
        }
        let snapshot = mergeDevice(previous: previous, current: days)
        try await client.write(JSONEncoder().encode(snapshot), to: path)
        var peers: [[String: Double]] = []
        for entry in try await client.list(directory) where !entry.isDirectory && entry.name != name && entry.name.hasSuffix(".json") {
            peers.append(try JSONDecoder().decode([String: Double].self, from: await client.data(at: entry.path)))
        }
        return totals(peers)
    }
}
