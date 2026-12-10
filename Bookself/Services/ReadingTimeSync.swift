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

    /// 单台设备的快照解码：文件缺失（nil）或内容损坏都当作「这台设备没有数据」。
    /// 一个坏文件不能让整次「同步阅读时长」永久失败——那样功能坏掉且没有自愈入口。
    static func decodedSnapshot(_ data: Data?) -> [String: Double] {
        guard let data, !data.isEmpty,
              let snapshot = try? JSONDecoder().decode([String: Double].self, from: data) else {
            return [:]
        }
        return totals([snapshot])
    }

    static func run(settings: ServerSettings, password: String, id: String, days: [String: Double]) async throws -> [String: Double] {
        let client = SMBClient(settings: settings, password: password)
        let directory = SMBClient.normalizedPath(settings.folderPath + "/.bookself/reading-time-v1")
        try await client.createDirectory(directory)
        let name = id + ".json"
        let path = directory + "/" + name
        let previous = decodedSnapshot(try? await client.data(at: path))
        let snapshot = mergeDevice(previous: previous, current: days)
        // 原子写：截断的时长文件会让这台设备的统计整份错乱（读方只能当坏文件跳过）。
        try await client.writeAtomically(JSONEncoder().encode(snapshot), to: path)
        var peers: [[String: Double]] = []
        for entry in try await client.list(directory) where !entry.isDirectory && entry.name != name && entry.name.hasSuffix(".json") {
            let snapshot = decodedSnapshot(try? await client.data(at: entry.path))
            guard !snapshot.isEmpty else {
                NSLog("Bookself: 跳过无法解析的阅读时长文件 \(entry.name)")
                continue
            }
            peers.append(snapshot)
        }
        return totals(peers)
    }
}
