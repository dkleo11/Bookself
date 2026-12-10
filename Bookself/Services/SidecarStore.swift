import CryptoKit
import Foundation

/// Persistent per-book reading record. Stored inside the chosen server folder
/// (`.bookself/records/<bookKey>.json`) so any device can read and write it.
struct BookRecord: Codable, Equatable {
    var bookKey: String
    var relativePath: String
    var title: String
    var progress: Double = 0
    var locator: String? = nil
    var page: Int? = nil
    var bookmarks: [BookBookmark] = []
    var notes: [BookNote] = []
    var highlights: [BookHighlight] = []
    var updatedAt: Date = Date()
    var deviceName: String = ""

    /// 删除墓碑（书签 / 笔记 / 标注）。旧客户端不认识这个字段会忽略它；
    /// 新客户端合并时按 id + 时间抵消被删条目，避免「并集合并把删除复活」。
    /// 用 Optional 保持向后兼容：旧侧车 JSON 没有这个 key，合成 Decodable
    /// 对非 Optional 缺键会直接失败。
    var deletions: [RecordDeletion]? = nil

    /// 章内偏移迁移版本（`fffc-1`）：图标型脚注标记补 U+FFFC 占位符那一次改动
    /// 让修复前写下的 `ep:` 偏移整体漂移，迁移过一次后写这个值。
    ///
    /// 它只是跨设备的**快路径提示**：Android 的 `BookRecord` 没有这个字段，
    /// 旧客户端也会忽略未知键，所以「不重复修正」不能只靠它——真正的硬保证是
    /// 「记录里的校验片段是否就是当前文本在该偏移处的片段」（见
    /// `FootnoteOffsetMigration`）。Optional + 默认 nil 保持旧侧车可解码。
    var footnoteOffsetVersion: String? = nil

    var allDeletions: [RecordDeletion] { deletions ?? [] }

    /// 记一条删除墓碑。时间取「删除时刻」与条目自身时间戳的较大者，
    /// 这样即使设备时钟略慢，也能压过被删的那一版。
    mutating func addDeletion(id: UUID, kind: RecordDeletion.Kind, at date: Date) {
        let tombstone = RecordDeletion(id: id, kind: kind, deletedAt: date)
        deletions = SidecarStore.mergeDeletions(allDeletions, [tombstone])
    }
}

/// 一条删除墓碑：`id` 是被删条目（书签 / 笔记 / 标注）的 id。
struct RecordDeletion: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, Sendable {
        case bookmark, note, highlight
    }

    var id: UUID
    var kind: Kind
    var deletedAt: Date = Date()
}

// MARK: - Home shelf record (cross-device "recent reading")

/// One entry of the home shelf record: which book, when it was last opened on
/// any device, the progress at that moment, and the cross-device "已读完" state.
///
/// Stored both on the server (`<books folder>/.bookself/home.json`) and in an
/// offline mirror under `Documents/Records/Home/`. Dates are ISO-8601 without
/// fractional seconds — the same wire format as the per-book sidecars, so
/// Android reads/writes byte-compatible JSON.
///
/// `isFinished` 是后加的字段：旧 home.json 没有这个键 → 解码为未读完；
/// 新端写出的 JSON 旧端当作未知键忽略，两端向前/向后都兼容。
/// `updatedAt` 是「已读完状态」的修改时间：普通翻页只刷新 `lastOpened`/`progress`，
/// 不改 `updatedAt`，这样另一台设备较新的完成状态不会被普通阅读覆盖。
struct HomeIndexEntry: Codable, Equatable {
    var bookKey: String
    var relativePath: String
    var title: String = ""
    var lastOpened: String
    var progress: Double = 0
    var updatedAt: String
    var deviceName: String = ""
    var isFinished: Bool = false

    enum CodingKeys: String, CodingKey {
        case bookKey, relativePath, title, lastOpened, progress, updatedAt, deviceName, isFinished
    }

    init(
        bookKey: String,
        relativePath: String,
        title: String = "",
        lastOpened: String,
        progress: Double = 0,
        updatedAt: String,
        deviceName: String = "",
        isFinished: Bool = false
    ) {
        self.bookKey = bookKey
        self.relativePath = relativePath
        self.title = title
        self.lastOpened = lastOpened
        self.progress = progress
        self.updatedAt = updatedAt
        self.deviceName = deviceName
        self.isFinished = isFinished
    }

    /// 手写解码：Swift 合成的 Decodable 对缺键会直接抛错，不会用默认值，
    /// 所以旧 home.json（没有 `isFinished`）必须用 `decodeIfPresent` 兜底，
    /// 否则整份首页记录都解不出来。其余字段也一并容忍缺失，抗旧数据。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookKey = try container.decodeIfPresent(String.self, forKey: .bookKey) ?? ""
        relativePath = try container.decodeIfPresent(String.self, forKey: .relativePath) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        lastOpened = try container.decodeIfPresent(String.self, forKey: .lastOpened) ?? ""
        progress = try container.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        isFinished = try container.decodeIfPresent(Bool.self, forKey: .isFinished) ?? false
    }
}

struct HomeIndex: Codable, Equatable {
    var version: Int = 1
    var books: [HomeIndexEntry] = []
    var updatedAt: String = HomeIndex.stamp(Date())

    static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func date(_ string: String?) -> Date {
        guard let string else { return .distantPast }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string) ?? .distantPast
    }

    /// 正确合并最近阅读，两个字段族各自独立决胜（与 Android `HomeIndex.combine` 逐条一致）：
    ///
    /// 1. 阅读位置（`lastOpened` / `progress` / `deviceName`）：取 `lastOpened` 更晚的
    ///    一条；时间相同再比 `updatedAt`、进度，仍相同取前者（确定性）。
    /// 2. 已读完状态（`isFinished` + `updatedAt`）：取 `updatedAt` 更晚的一条，即
    ///    「最后一次改状态」的设备获胜；时间相同时未读完获胜，所以同步可以取消已读，
    ///    不会被另一端残留的 true 钉住。
    ///
    /// 两者互不影响：普通翻页刷新 `lastOpened` 不会冲掉另一台设备更晚的完成状态，
    /// 完成状态也不会改写最近打开排序（排序只看 `lastOpened`）。
    static func merged(_ local: HomeIndex?, _ remote: HomeIndex?) -> HomeIndex {
        var byKey: [String: HomeIndexEntry] = [:]
        for entry in (local?.books ?? []) + (remote?.books ?? []) {
            let key = entry.bookKey
            guard !key.isEmpty else { continue }
            if let existing = byKey[key] {
                byKey[key] = combine(existing, entry)
            } else {
                byKey[key] = entry
            }
        }
        let books = byKey.values
            .sorted { a, b in
                let la = date(a.lastOpened), lb = date(b.lastOpened)
                if la != lb { return la > lb }
                if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
                return a.bookKey < b.bookKey
            }
            .prefix(300)
        return HomeIndex(version: 1, books: Array(books), updatedAt: stamp(Date()))
    }

    /// 同一 bookKey 的两条记录合成一条；结果与参数顺序无关。
    static func combine(_ a: HomeIndexEntry, _ b: HomeIndexEntry) -> HomeIndexEntry {
        let aWinsPosition = isNewerPosition(a, b)
        let position = aWinsPosition ? a : b
        let other = aWinsPosition ? b : a
        let state = isNewerState(a, b) ? a : b
        var entry = position
        // 完成状态与其时间来自状态胜者，覆盖位置胜者自带的旧值。
        entry.updatedAt = state.updatedAt
        entry.isFinished = state.isFinished
        if entry.relativePath.isEmpty { entry.relativePath = other.relativePath }
        if entry.title.isEmpty { entry.title = other.title }
        if entry.bookKey.isEmpty { entry.bookKey = other.bookKey }
        entry.progress = entry.progress.isFinite ? min(max(entry.progress, 0), 1) : 0
        return entry
    }

    private static func isNewerPosition(_ a: HomeIndexEntry, _ b: HomeIndexEntry) -> Bool {
        let da = date(a.lastOpened), db = date(b.lastOpened)
        if da != db { return da > db }
        let ua = date(a.updatedAt), ub = date(b.updatedAt)
        if ua != ub { return ua > ub }
        return a.progress > b.progress
    }

    /// `updatedAt` 更晚者获胜；同一时刻「未读完」获胜（取消已读优先，两端一致）。
    private static func isNewerState(_ a: HomeIndexEntry, _ b: HomeIndexEntry) -> Bool {
        let ua = date(a.updatedAt), ub = date(b.updatedAt)
        if ua != ub { return ua > ub }
        if a.isFinished != b.isFinished { return !a.isFinished }
        return true
    }

    /// 只比较书籍条目（忽略合并时刷新的 `updatedAt`），避免无变化也反复写服务器。
    static func sameEntries(_ a: [HomeIndexEntry], _ b: [HomeIndexEntry]) -> Bool {
        a == b
    }
}


// MARK: - Reading plan (daily goal + per-day reading time)

/// 阅读计划侧车（跨端共享）：每日目标 + 按「天 × 设备」记录的阅读秒数。
///
/// 与书籍记录分离成一份独立文件 `<图书文件夹>/.bookself/reading-plan.json`：
///  - 不进每本书的 `records/<bookKey>.json`，bookKey / locator / deletions 契约完全不动；
///  - 老客户端不认识这个文件，直接忽略，互不影响；
///  - 新字段一律 `decodeIfPresent` 兜底：旧 / 半份 JSON 缺字段时按默认值处理。
///
/// 字段与 Android `ReadingPlanRecord` 同名同义，日期是 ISO-8601 无小数秒字符串。
/// 合并规则见 `merged(local:remote:)`：目标取 `goalUpdatedAt` 更晚的一方；
/// 每天每台设备取 `max(秒数)`（与既有 `ReadingTimeSync.mergeDevice` 语义一致，
/// 重试 / 重复同步永远不会把时长翻倍或回退）。
struct ReadingPlanRecord: Codable, Equatable {
    var version: Int = 1
    var dailyGoalMinutes: Int = 30
    /// 目标最后一次被修改的时间；空串表示「本机从未同步过目标」（视为远古）。
    var goalUpdatedAt: String = ""
    /// 日期 `yyyy-MM-dd` → 设备 ID → 当天累计秒数（0...86400）。
    var days: [String: [String: Double]] = [:]
    var updatedAt: String = ""
    var deviceName: String = ""

    enum CodingKeys: String, CodingKey {
        case version, dailyGoalMinutes, goalUpdatedAt, days, updatedAt, deviceName
    }

    static let goalRange: ClosedRange<Int> = 5...180
    static let defaultGoalMinutes = 30
    static let dayLimit: Double = 86400

    init(
        version: Int = 1,
        dailyGoalMinutes: Int = ReadingPlanRecord.defaultGoalMinutes,
        goalUpdatedAt: String = "",
        days: [String: [String: Double]] = [:],
        updatedAt: String = "",
        deviceName: String = ""
    ) {
        self.version = version
        self.dailyGoalMinutes = dailyGoalMinutes
        self.goalUpdatedAt = goalUpdatedAt
        self.days = days
        self.updatedAt = updatedAt
        self.deviceName = deviceName
    }

    /// 缺字段 / 类型不符都退回默认值，绝不因为一个可选字段把整份计划解不出来。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        dailyGoalMinutes = Self.normalizedGoal(
            (try? container.decodeIfPresent(Int.self, forKey: .dailyGoalMinutes)) ?? Self.defaultGoalMinutes
        )
        goalUpdatedAt = (try? container.decodeIfPresent(String.self, forKey: .goalUpdatedAt)) ?? ""
        days = Self.sanitizedDays(
            (try? container.decodeIfPresent([String: [String: Double]].self, forKey: .days)) ?? [:]
        )
        updatedAt = (try? container.decodeIfPresent(String.self, forKey: .updatedAt)) ?? ""
        deviceName = (try? container.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
    }

    static func normalizedGoal(_ value: Int) -> Int {
        goalRange.contains(value) ? value : defaultGoalMinutes
    }

    static func sanitizedSeconds(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), dayLimit) : 0
    }

    static func isDayKey(_ key: String) -> Bool {
        key.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// 清洗「天 → 设备 → 秒」：丢掉非法日期 / 空设备 ID / 非正数。
    static func sanitizedDays(_ input: [String: [String: Double]]) -> [String: [String: Double]] {
        var output: [String: [String: Double]] = [:]
        for (day, devices) in input where isDayKey(day) {
            var cleaned: [String: Double] = [:]
            for (device, seconds) in devices {
                let id = device.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = sanitizedSeconds(seconds)
                guard !id.isEmpty, value > 0 else { continue }
                cleaned[id] = max(cleaned[id] ?? 0, value)
            }
            if !cleaned.isEmpty { output[day] = cleaned }
        }
        return output
    }

    /// 合并（结果与参数顺序无关）：目标按修改时间取较晚；每天每台设备取较大秒数。
    static func merged(local: ReadingPlanRecord, remote: ReadingPlanRecord) -> ReadingPlanRecord {
        var result = ReadingPlanRecord()
        result.version = max(local.version, remote.version)

        let localTime = ReadingPlanStamp.date(local.goalUpdatedAt)
        let remoteTime = ReadingPlanStamp.date(remote.goalUpdatedAt)
        if localTime != remoteTime {
            let source = localTime > remoteTime ? local : remote
            result.dailyGoalMinutes = normalizedGoal(source.dailyGoalMinutes)
            result.goalUpdatedAt = source.goalUpdatedAt
        } else if local.dailyGoalMinutes != remote.dailyGoalMinutes {
            // 同一秒两端都改了目标：取较大的分钟数做确定性裁决（两端收敛到同一份）。
            let source = local.dailyGoalMinutes > remote.dailyGoalMinutes ? local : remote
            result.dailyGoalMinutes = normalizedGoal(source.dailyGoalMinutes)
            result.goalUpdatedAt = source.goalUpdatedAt
        } else {
            result.dailyGoalMinutes = normalizedGoal(local.dailyGoalMinutes)
            // 数值相同但时间串格式不同时仍要收敛：取字典序较大者。
            result.goalUpdatedAt = max(local.goalUpdatedAt, remote.goalUpdatedAt)
        }

        result.days = sanitizedDays(
            local.days.reduce(into: [:]) { partial, entry in
                var devices = partial[entry.key] ?? [:]
                for (device, seconds) in entry.value {
                    devices[device] = max(devices[device] ?? 0, sanitizedSeconds(seconds))
                }
                partial[entry.key] = devices
            }.merging(remote.days) { localDevices, remoteDevices in
                remoteDevices.reduce(into: localDevices) { devices, entry in
                    devices[entry.key] = max(devices[entry.key] ?? 0, sanitizedSeconds(entry.value))
                }
            }
        )
        result.updatedAt = ReadingPlanStamp.later(local.updatedAt, remote.updatedAt)
        return result
    }

    /// 各设备当天秒数求和 = 当天总阅读秒数（按 86400 封顶）。
    static func totals(_ plan: ReadingPlanRecord) -> [String: Double] {
        var totals: [String: Double] = [:]
        for (day, devices) in plan.days {
            let sum = devices.values.reduce(0) { $0 + sanitizedSeconds($1) }
            totals[day] = sanitizedSeconds(sum)
        }
        return totals
    }

    /// 除本机外的其他设备当天秒数合计（写回本机「peer 快照」，供首页 / 设置页显示）。
    static func peerTotals(_ plan: ReadingPlanRecord, excluding deviceID: String) -> [String: Double] {
        var totals: [String: Double] = [:]
        for (day, devices) in plan.days {
            let sum = devices.reduce(0.0) { total, entry in
                entry.key == deviceID ? total : total + sanitizedSeconds(entry.value)
            }
            let clamped = sanitizedSeconds(sum)
            if clamped > 0 { totals[day] = clamped }
        }
        return totals
    }

    /// 由本机 UserDefaults 构造待同步记录。
    ///
    /// 目标编辑时间：本地目标与上次成功同步的基线一致 → 沿用基线的 `goalUpdatedAt`
    /// （没有改动）；不一致 → 本次同步时刻算作修改时间；从未同步过（无基线）→ 空串，
    /// 让服务器上已有的目标优先，避免新装设备用默认 30 分钟盖掉别人的设置。
    static func makeLocal(
        goalMinutes: Int,
        ownDays: [String: Double],
        deviceID: String,
        baseline: ReadingPlanRecord?,
        now: Date
    ) -> ReadingPlanRecord {
        let goal = normalizedGoal(goalMinutes)
        let stamp: String
        if let baseline {
            // 目标与基线一致 = 本机没改过：原样沿用基线时间（哪怕它是空串），
            // 不能每次同步都刷新成 now，否则两台设备会互相「较晚」。
            stamp = baseline.dailyGoalMinutes == goal ? baseline.goalUpdatedAt : ReadingPlanStamp.format(now)
        } else {
            stamp = ""
        }
        var days: [String: [String: Double]] = [:]
        for (day, seconds) in ownDays where isDayKey(day) {
            let value = sanitizedSeconds(seconds)
            guard value > 0 else { continue }
            days[day] = [deviceID: value]
        }
        return ReadingPlanRecord(
            version: 1,
            dailyGoalMinutes: goal,
            goalUpdatedAt: stamp,
            days: days,
            updatedAt: ReadingPlanStamp.format(now)
        )
    }

    /// 旧阅读时长快照（`deviceID → day → seconds`）转成计划里的「天 → 设备 → 秒」。
    /// 旧文件没有版本 / 目标字段，只贡献 days，缺失字段按默认值处理。
    static func daysFromDeviceSegments(_ segments: [String: [String: Double]]) -> [String: [String: Double]] {
        var days: [String: [String: Double]] = [:]
        for (device, snapshot) in segments {
            let id = device.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            for (day, seconds) in snapshot where isDayKey(day) {
                let value = sanitizedSeconds(seconds)
                guard value > 0 else { continue }
                var devices = days[day] ?? [:]
                devices[id] = max(devices[id] ?? 0, value)
                days[day] = devices
            }
        }
        return days
    }

    /// 从计划里取出某台设备自己的「天 → 秒」（写回旧快照用）。
    static func ownDays(_ plan: ReadingPlanRecord, deviceID: String) -> [String: Double] {
        var days: [String: Double] = [:]
        for (day, devices) in plan.days {
            guard let seconds = devices[deviceID] else { continue }
            let value = sanitizedSeconds(seconds)
            if value > 0 { days[day] = value }
        }
        return days
    }

    /// 除 `updatedAt` / `deviceName` 外的内容是否一致（避免无改动也反复写服务器）。
    static func sameContent(_ a: ReadingPlanRecord, _ b: ReadingPlanRecord) -> Bool {
        a.dailyGoalMinutes == b.dailyGoalMinutes
            && a.goalUpdatedAt == b.goalUpdatedAt
            && a.days == b.days
    }
}

/// 阅读计划的时间戳：ISO-8601 无小数秒（与书籍侧车、home.json 同一口径）。
enum ReadingPlanStamp {
    static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    static func format(_ date: Date) -> String {
        formatter().string(from: date)
    }

    static func date(_ string: String?) -> Date {
        guard let string, !string.isEmpty else { return .distantPast }
        return formatter().date(from: string) ?? .distantPast
    }

    /// 两个时间串里更晚的一个；解析相等时取字典序较大者（确定性）。
    static func later(_ a: String, _ b: String) -> String {
        let da = date(a), db = date(b)
        if da != db { return da > db ? a : b }
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return max(a, b)
    }
}

struct BookBookmark: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var page: Int? = nil
    var label: String = ""
    var createdAt: Date = Date()
}

struct BookNote: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var text: String
    var quote: String? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

struct BookHighlight: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var text: String
    var colorHex: String = "#FFD54A"
    var note: String? = nil
    var createdAt: Date = Date()
}

/// 侧车 JSON 损坏：绝不当成「这本书没有记录」。
///
/// 把「解析失败」和「文件不存在」合成 nil，下一次保存就会用当前页 + 空集合写回去，
/// 服务器上原有的书签 / 笔记 / 标注永久丢失。所以主文件损坏且 `.bak` 也救不回来时
/// 抛这个错误：上层（`saveRecord` / `BookRecordSyncer`）看到它会中止写入，
/// 阅读器看到它会保留 pending 并在下次重试。
struct CorruptSidecarError: LocalizedError, Equatable {
    let path: String
    let reason: String

    var errorDescription: String? {
        "服务器上的记录文件已损坏（\(path)）：\(reason)"
    }
}

/// Reads/writes records over SMB. Records live in the books folder so that
/// other devices pointing at the same folder see the same progress/notes.
///
/// 容器：<folderPath>/.bookself/records 。folderPath 是 share 内相对路径，
/// "/" 表示 share 根目录。SMBClient 会把路径规范化成以 "/" 开头。
actor SidecarStore: SidecarRemote {
    static let containerName = ".bookself"
    static let recordsFolderName = "records"

    let client: SMBClient
    let folderPath: String

    init(client: SMBClient = .shared, folderPath: String) {
        self.client = client
        self.folderPath = folderPath
    }

    /// 写进记录里的设备名，方便用户看出某条进度是从哪台设备同步来的。
    static var deviceName: String {
        ProcessInfo.processInfo.hostName
    }

    var containerPath: String {
        Self.join(folderPath, Self.containerName)
    }

    var recordsPath: String {
        Self.join(containerPath, Self.recordsFolderName)
    }

    // MARK: - Book key

    /// 跨设备稳定：只由相对路径的 SHA256 前 24 个 hex 字符决定。
    /// 不用 `Hasher`——Swift 的 Hasher 每个进程随机加盐，换设备/重启就对不上，
    /// 笔记会散落到不同的记录文件里。
    ///
    /// 路径先按 `SMBClient.normalizedPath` 归一（反斜杠、`.`/`..`、重复斜杠、
    /// 首尾斜杠）。否则同一本书配「根目录」和配「/Books」、或调用方漏了前导 `/`
    /// 时会算出两个 key，同一本书出现两套记录、跨设备静默对不上。
    /// 空串保持空串（本机书的 relativePath 为空，不能折成根目录）。
    static func bookKey(forRelativePath path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.isEmpty ? "" : SMBClient.normalizedPath(trimmed)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Container

    /// 目录已存在就跳过；不存在才建。createDirectory 失败后再查一次：
    /// 另一台设备/另一个并发调用可能刚好抢先建好了，这种情况当作成功。
    func ensureContainer() async throws {
        try await ensureDirectory(containerPath)
        try await ensureDirectory(recordsPath)
    }

    private func ensureDirectory(_ path: String) async throws {
        if (try? await client.exists(path)) == true { return }
        do {
            try await client.createDirectory(path)
        } catch {
            if (try? await client.exists(path)) == true { return }
            throw error
        }
    }

    // MARK: - Records

    /// 读 records/<bookKey>.json。文件不存在 → nil（空文件同理，是删除墓碑）。
    ///
    /// 损坏**绝不**当成「这本书没有记录」：先尝试同目录 `<name>.json.bak`（每次原子写
    /// 前留下的上一份），能解出来就顺手恢复主文件并返回；`.bak` 也救不回来就归档一份
    /// 本机副本并抛 `CorruptSidecarError`，让保存路径中止写入 —— 否则下一次保存会用
    /// 当前页 + 空集合把服务器上原有的书签 / 笔记全部抹掉。
    /// 只有连不上服务器 / 读文件失败这类 IO 问题才会抛出，交给调用方决定怎么提示。
    func loadRecord(bookKey: String) async throws -> BookRecord? {
        let path = recordPath(for: bookKey)
        // 不先 exists 再读（那是两次 SMB 往返，中间还可能被别的设备删掉）；
        // 直接读，文件不存在就当没有记录。
        let data: Data
        do {
            data = try await client.data(at: path)
        } catch let error as SMBClientError {
            if case .notFound = error { return nil }
            throw error
        }
        guard !data.isEmpty else { return nil }

        do {
            return try Self.decodeRecord(data)
        } catch {
            // 主文件坏了：先试上一次写入前留下的备份。
            if let backup = try? await client.data(at: path + Self.backupSuffix),
               let recovered = try? Self.decodeRecord(backup) {
                NSLog("Bookself: 侧车主文件损坏，已从 .bak 恢复：\(path)")
                // keepPrevious = false：不能把坏文件又写成 .bak，覆盖掉刚恢复的那份。
                try? await client.writeAtomically(
                    Self.encodeRecord(recovered), to: path, keepPrevious: false
                )
                return recovered
            }
            let url = Self.corruptArchiveURL(bookKey: bookKey)
            try? data.write(to: url)
            NSLog("Bookself: 侧车记录损坏，副本已保存到 \(url.path)：\(error.localizedDescription)")
            throw CorruptSidecarError(path: path, reason: error.localizedDescription)
        }
    }

    /// `.bak` 后缀：`SMBClient.writeAtomically` 写前把旧内容留在这里。
    static let backupSuffix = ".bak"

    /// 解码一条记录。空数据是删除墓碑 → nil；损坏 → 抛错（见 `CorruptSidecarError`）。
    /// 抽成纯函数，测试可以直接覆盖「损坏不等于没有记录」这条语义。
    static func decodeRecord(_ data: Data) throws -> BookRecord? {
        guard !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(BookRecord.self, from: data)
        } catch {
            throw CorruptSidecarError(path: "records", reason: error.localizedDescription)
        }
    }

    /// 侧车 JSON 的唯一编码口径（prettyPrinted + sortedKeys + ISO8601，无小数秒）。
    /// 所有远端写路径都走它，保证磁盘上的字段与日期格式逐字节不变。
    static func encodeRecord(_ record: BookRecord) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // BookRecord 全是可编码字段，编码失败只可能是内存问题；返回空数据让写路径报错。
        return (try? encoder.encode(record)) ?? Data()
    }

    /// 损坏侧车的本机归档位置（Documents/CorruptSidecars/<bookKey>-<时间戳>.json）。
    private static func corruptArchiveURL(bookKey: String) -> URL {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CorruptSidecars", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        return directory.appendingPathComponent("\(bookKey)-\(stamp).json")
    }

    /// 写 records/<bookKey>.json（prettyPrinted + sortedKeys，日期用 ISO8601，
    /// 方便在服务器上直接打开看/手动备份）。
    ///
    /// 冲突策略是整条记录的 last-write-wins：写之前先读一遍服务器上的版本，
    /// 如果它的 updatedAt 比这次要写的还新（另一台设备刚同步过），就保留服务器上的、
    /// 不覆盖。设备间时钟有偏差时以写入方时间为准，这里只做“明显更旧的不覆盖更新的”这一层保护。
    func saveRecord(_ record: BookRecord) async throws {
        var record = record
        if record.bookKey.isEmpty {
            record.bookKey = Self.bookKey(forRelativePath: record.relativePath)
        }
        if record.deviceName.isEmpty {
            record.deviceName = Self.deviceName
        }
        // 外部输入清洗：NaN/超范围进度、负页码都不许落盘（否则列表里会出现
        // 「Int(NaN)」崩溃或负数页码）。
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }

        try await ensureContainer()

        // 远端有记录且内容不同就先做一次集合 / 墓碑合并。原实现只在远端 `updatedAt`
        // **严格大于**本地时才合并：远端 JSON 的 ISO8601 没有小数秒、本地是带亚秒的
        // `Date()`，同秒写入时 `remote > record` 为假，整条覆盖会把另一台设备刚加的
        // 书签 / 笔记抹掉（直写路径 `ServerRecordStore` 根本没有 syncer 兜底）。
        //
        // 读失败**绝不能**当成「远端没有记录」继续写：超时、连接重建、权限抖动时
        // 远端可能刚好有另一台设备新加的书签 / 笔记，直接覆盖且没有任何提示。
        // 抛出去交给上层——`BookRecordSyncer` 会转成 pending 重试，直写路径给用户提示。
        let remote: BookRecord?
        do {
            remote = try await loadRecord(bookKey: record.bookKey)
        } catch {
            NSLog("Bookself: 读远端记录失败，本次不写：\(error.localizedDescription)")
            throw error
        }
        if let remote {
            record = Self.recordForSave(local: record, remote: remote)
        }

        record.updatedAt = Date()
        record.deviceName = Self.deviceName
        let data = Self.encodeRecord(record)
        // 原子写：临时文件 + rename，SMB 中途断线不会留下半份 JSON。
        try await client.writeAtomically(data, to: recordPath(for: record.bookKey))
    }

    /// 写前合并（`saveRecord` 用）：远端没有记录就原样写本地；有记录就至少把两端的
    /// 集合 / 墓碑并起来，标量按 `updatedAt` 决胜——远端不更新时保留本地标量
    /// （本次写入方），但绝不丢远端集合。
    static func recordForSave(local: BookRecord, remote: BookRecord) -> BookRecord {
        guard remote != local else { return local }
        let union = merged(local: local, remote: remote)
        if local.updatedAt >= remote.updatedAt {
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
        }
        return union
    }

    /// 冲突合并：标量字段取服务器（较新）版本，集合字段按 id 并集，
    /// 删除墓碑按 id 取最晚一次并压掉被删条目（不会把删除复活）。
    static func merged(local: BookRecord, remote: BookRecord) -> BookRecord {
        var merged = remote
        if merged.bookKey.isEmpty { merged.bookKey = local.bookKey }
        if merged.relativePath.isEmpty { merged.relativePath = local.relativePath }
        if merged.title.isEmpty { merged.title = local.title }
        let deletions = mergeDeletions(local.allDeletions, remote.allDeletions)
        merged.deletions = deletions.isEmpty ? nil : deletions
        // 版本标记只在两端一致时保留：任一端缺失或不同就清空，让「重新锚定」按坐标判据
        // 再跑一遍（幂等），避免「一端已迁移、另一端未迁移」的合并结果被当成全部已迁移。
        if local.footnoteOffsetVersion != remote.footnoteOffsetVersion {
            merged.footnoteOffsetVersion = nil
        }
        merged.bookmarks = applyingDeletions(
            mergeByID(local.bookmarks, remote.bookmarks,
                      newer: { $0.createdAt > $1.createdAt },
                      tieBreak: { "\($0.label)|\($0.locator)|\($0.page ?? 0)" }),
            kind: .bookmark, deletions: deletions, stamp: { $0.createdAt }
        )
        merged.notes = applyingDeletions(
            mergeByID(local.notes, remote.notes,
                      newer: { $0.updatedAt > $1.updatedAt },
                      tieBreak: { "\($0.text)|\($0.quote ?? "")" }),
            kind: .note, deletions: deletions, stamp: { $0.updatedAt }
        )
        merged.highlights = applyingDeletions(
            mergeByID(local.highlights, remote.highlights,
                      newer: { $0.createdAt > $1.createdAt },
                      tieBreak: { "\($0.colorHex)|\($0.note ?? "")|\($0.text)" }),
            kind: .highlight, deletions: deletions, stamp: { $0.createdAt }
        )
        return merged
    }

    /// 墓碑并集：同 kind + id 只保留 `deletedAt` 最晚的一条；排序保证序列化稳定。
    static func mergeDeletions(_ a: [RecordDeletion], _ b: [RecordDeletion]) -> [RecordDeletion] {
        var newest: [String: RecordDeletion] = [:]
        for tombstone in a + b {
            let key = "\(tombstone.kind.rawValue)|\(tombstone.id.uuidString)"
            if let existing = newest[key], existing.deletedAt >= tombstone.deletedAt { continue }
            newest[key] = tombstone
        }
        return newest.values.sorted { lhs, rhs in
            if lhs.deletedAt != rhs.deletedAt { return lhs.deletedAt > rhs.deletedAt }
            if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// 墓碑晚于（或等于）条目自身版本 → 该条目已被删除；更晚创建的「同 id
    /// 新条目」不会被旧墓碑误删。老数据没有墓碑，行为与旧的并集合并一致。
    private static func applyingDeletions<T: Identifiable & Equatable>(
        _ items: [T], kind: RecordDeletion.Kind, deletions: [RecordDeletion],
        stamp: (T) -> Date
    ) -> [T] where T.ID == UUID {
        guard !deletions.isEmpty else { return items }
        return items.filter { item in
            !deletions.contains { tombstone in
                tombstone.kind == kind && tombstone.id == item.id && tombstone.deletedAt >= stamp(item)
            }
        }
    }

    /// 同 id 条目取「更新的那份」。时间戳相同时（同秒内两端各改一次）**必须**按
    /// 内容做确定性裁决：只用 `newer` 的话，`merged(A,B)` 选 A、`merged(B,A)` 选 B，
    /// 两台设备各留各的，每次同步都把自己的版本推回去，形成无限互相覆盖。
    private static func mergeByID<T: Identifiable & Equatable>(
        _ local: [T], _ remote: [T],
        newer: (T, T) -> Bool,
        tieBreak: (T) -> String
    ) -> [T] where T.ID == UUID {
        var result = remote
        for item in local {
            if let index = result.firstIndex(where: { $0.id == item.id }) {
                result[index] = preferred(item, result[index], newer: newer, tieBreak: tieBreak)
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// 对称地比较两份：一方严格更新就用它；时间相同则按 `tieBreak` 字典序取大者，
    /// 结果与参数顺序无关（两端、任意同步方向都收敛到同一条）。
    private static func preferred<T>(
        _ a: T, _ b: T, newer: (T, T) -> Bool, tieBreak: (T) -> String
    ) -> T {
        let aWins = newer(a, b)
        let bWins = newer(b, a)
        if aWins != bWins { return aWins ? a : b }
        return tieBreak(a) >= tieBreak(b) ? a : b
    }

    /// SMBClient 没有删除 API，所以这里写一个空文件当墓碑：`loadRecord` 见到空数据
    /// 就返回 nil，等价于“没有记录”。尽力而为——离线、没权限都不往外抛，
    /// 调用方不需要为删除失败兜底（下次保存会重新写回完整记录）。
    func deleteRecord(bookKey: String) async throws {
        do {
            // 空文件也走原子写：半份墓碑会让别的设备读到损坏内容而不是「已删除」。
            try await client.writeAtomically(Data(), to: recordPath(for: bookKey))
        } catch {
            // 尽力而为：墓碑写不上不阻塞调用方（下次保存会重新写回完整记录），
            // 但留下日志，避免「删了又回来」完全无线索。
            NSLog("Bookself: 记录墓碑写入失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Home shelf record

    /// 首页内容记录文件：与侧车同一容器，放在共享文件夹里，任何设备连同一个
    /// 文件夹都能读到「最近阅读」顺序；本机另有一份离线镜像，断网仍保留。
    var homeIndexPath: String {
        Self.join(containerPath, "home.json")
    }

    func loadHomeIndex() async throws -> HomeIndex? {
        let data: Data
        do {
            data = try await client.data(at: homeIndexPath)
        } catch let error as SMBClientError {
            if case .notFound = error { return nil }
            throw error
        }
        guard !data.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(HomeIndex.self, from: data)
        } catch {
            // 主文件损坏：读上一份 `.bak`，绝不当成「没有最近阅读」再整份覆盖。
            if let backup = try? await client.data(at: homeIndexPath + Self.backupSuffix),
               let recovered = try? JSONDecoder().decode(HomeIndex.self, from: backup) {
                NSLog("Bookself: home.json 损坏，已从 .bak 读取：\(homeIndexPath)")
                return recovered
            }
            NSLog("Bookself: home.json 损坏且没有可用备份：\(error.localizedDescription)")
            throw CorruptSidecarError(path: homeIndexPath, reason: error.localizedDescription)
        }
    }

    /// Write the merged home index. Before writing, re-read the server copy and
    /// merge once more: SMB has no compare-and-swap, so this narrows the window
    /// where another device's newer "last opened" could be overwritten.
    /// 写用原子写：截断的 home.json 会让另一台设备上的「最近阅读」整份消失。
    func saveHomeIndex(_ index: HomeIndex) async throws {
        try await ensureContainer()
        let latest = try await loadHomeIndex()
        let merged = HomeIndex.merged(index, latest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(merged)
        try await client.writeAtomically(data, to: homeIndexPath)
    }

    // MARK: - Reading plan record

    /// 阅读计划文件：`.bookself/reading-plan.json`（与书籍记录同一容器，但不碰 bookKey 契约）。
    var readingPlanPath: String {
        Self.join(containerPath, "reading-plan.json")
    }

    /// 读阅读计划；不存在 / 空文件 → nil；坏 JSON 先试 `.bak`，都没有就抛错——
    /// 不能当成「服务器没有计划」再整份覆盖（另一台设备的每日时长会一起消失）。
    func loadReadingPlan() async throws -> ReadingPlanRecord? {
        let data: Data
        do {
            data = try await client.data(at: readingPlanPath)
        } catch let error as SMBClientError {
            if case .notFound = error { return nil }
            throw error
        }
        guard !data.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(ReadingPlanRecord.self, from: data)
        } catch {
            if let backup = try? await client.data(at: readingPlanPath + Self.backupSuffix),
               let recovered = try? JSONDecoder().decode(ReadingPlanRecord.self, from: backup) {
                NSLog("Bookself: 阅读计划损坏，已从 .bak 读取：\(readingPlanPath)")
                return recovered
            }
            NSLog("Bookself: 阅读计划侧车损坏且没有可用备份：\(error.localizedDescription)")
            throw CorruptSidecarError(path: readingPlanPath, reason: error.localizedDescription)
        }
    }

    /// 写阅读计划：写前再读一次服务器副本并合并（SMB 没有 CAS，尽量缩小与另一台设备的
    /// 覆盖窗口）。日期是 ISO-8601 无小数秒字符串，不经过 Date 编码策略。
    func saveReadingPlan(_ plan: ReadingPlanRecord) async throws {
        var output = plan
        if output.version <= 0 { output.version = 1 }
        output.dailyGoalMinutes = ReadingPlanRecord.normalizedGoal(output.dailyGoalMinutes)
        output.days = ReadingPlanRecord.sanitizedDays(output.days)
        try await ensureContainer()
        if let latest = try await loadReadingPlan() {
            output = ReadingPlanRecord.merged(local: output, remote: latest)
        }
        output.updatedAt = ReadingPlanStamp.format(Date())
        if output.deviceName.isEmpty { output.deviceName = Self.deviceName }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(output)
        try await client.writeAtomically(data, to: readingPlanPath)
    }

    // MARK: - Legacy reading-time snapshots (read-compat)

    /// 旧版阅读时长目录：`.bookself/reading-time-v1`（每台设备一个 `<deviceID>.json`）。
    /// 新版计划文件不替代它，只把它吸收进合并结果，并在同步成功后把本机快照写回，
    /// 这样「旧客户端 + 新客户端」混用时双方统计都不丢历史。
    var legacyReadingTimePath: String {
        Self.join(containerPath, "reading-time-v1")
    }

    /// 读旧快照：`设备 ID → 天 → 秒`；坏文件 / 读失败的文件跳过，不影响计划同步。
    func loadLegacyReadingTimeSegments() async throws -> [String: [String: Double]] {
        let entries: [RemoteEntry]
        do {
            entries = try await client.list(legacyReadingTimePath)
        } catch let error as SMBClientError {
            if case .notFound = error { return [:] }
            throw error
        }
        var segments: [String: [String: Double]] = [:]
        for entry in entries where !entry.isDirectory && entry.name.hasSuffix(".json") {
            guard let data = try? await client.data(at: entry.path),
                  let snapshot = try? JSONDecoder().decode([String: Double].self, from: data) else { continue }
            let id = String(entry.name.dropLast(5))
            if !id.isEmpty { segments[id] = snapshot }
        }
        return segments
    }

    /// 把本机当天秒数写进旧快照（同设备取 max，与旧版 `ReadingTimeSync.run` 语义一致）。
    /// 尽力而为：旧目录写失败不影响新计划文件。
    func writeLegacyReadingTimeSnapshot(deviceID: String, days: [String: Double]) async throws {
        let name = deviceID + ".json"
        let path = Self.join(legacyReadingTimePath, name)
        let previous: [String: Double]
        do {
            let data = try await client.data(at: path)
            previous = (try? JSONDecoder().decode([String: Double].self, from: data)) ?? [:]
        } catch let error as SMBClientError {
            if case .notFound = error { previous = [:] } else { throw error }
        }
        try await ensureDirectory(legacyReadingTimePath)
        let merged = ReadingTimeSync.mergeDevice(previous: previous, current: days)
        try await client.writeAtomically(JSONEncoder().encode(merged), to: path)
    }

    // MARK: - Paths

    private func recordPath(for bookKey: String) -> String {
        Self.join(recordsPath, Self.fileName(forBookKey: bookKey))
    }

    /// bookKey 正常是纯 hex，但调用方/旧数据可能传来任意字符串：过滤成文件名安全字符，
    /// 一个都不剩就退回用 key 自己的哈希，避免拼出 ../ 之类的路径。
    private static func fileName(forBookKey bookKey: String) -> String {
        let trimmed = bookKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.filter { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        let base = safe.isEmpty ? Self.bookKey(forRelativePath: trimmed) : String(safe)
        return base + ".json"
    }

    /// 拼 share 内路径：" / " 与空串都当根目录，结果一定以 "/" 开头、不带尾斜杠。
    private static func join(_ base: String, _ component: String) -> String {
        var head = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while head.count > 1, head.hasSuffix("/") {
            head.removeLast()
        }
        if head == "/" { head = "" }
        return head + "/" + component
    }
}

/// 本机阅读计划状态（UserDefaults）与侧车记录之间的适配层。
///
/// 存储仍是原来的键，不改动 `ReadingPlan`（首页 / 设置页共用）：
/// - `bookself.readingPlan.dailyGoalMinutes`：每日目标；
/// - `bookself.readingPlan.<yyyy-MM-dd>`：本机当天累计秒数（不含其他设备）；
/// - `bookself.readingTime.deviceID`：本机设备 ID（与旧阅读时长同步共用）；
/// - `bookself.readingTime.peers.<serverURL|folder>`：其他设备当天秒数合计（显示用快照）。
enum ReadingPlanLocal {
    static let goalKey = "bookself.readingPlan.dailyGoalMinutes"
    static let dayPrefix = "bookself.readingPlan."
    static let deviceIDKey = "bookself.readingTime.deviceID"
    static let peersKeyPrefix = "bookself.readingTime.peers"

    static func deviceID(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: deviceIDKey), !existing.isEmpty { return existing }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: deviceIDKey)
        return created
    }

    static func goalMinutes(defaults: UserDefaults = .standard) -> Int {
        let stored = defaults.object(forKey: goalKey) as? Int ?? ReadingPlanRecord.defaultGoalMinutes
        return ReadingPlanRecord.normalizedGoal(stored)
    }

    /// 本机各天秒数（只包含本机设备，不含 peers）。
    static func ownDays(defaults: UserDefaults = .standard) -> [String: Double] {
        var days: [String: Double] = [:]
        for (key, value) in defaults.dictionaryRepresentation() {
            guard key.hasPrefix(dayPrefix) else { continue }
            let day = String(key.dropFirst(dayPrefix.count))
            guard ReadingPlanRecord.isDayKey(day), let number = value as? NSNumber else { continue }
            days[day] = ReadingPlanRecord.sanitizedSeconds(number.doubleValue)
        }
        return days
    }

    static func peerStorageKey(settings: ServerSettings) -> String {
        peersKeyPrefix + "." + settings.serverURLText + "|" + SMBClient.normalizedPath(settings.folderPath)
    }

    /// 把同步结果写回本机：目标变化时更新 `ReadingPlan.shared`（UI 立即刷新），
    /// peers 快照按服务器身份覆盖（与旧阅读时长同步共用同一个键，不会双份相加）。
    @MainActor
    static func apply(
        _ plan: ReadingPlanRecord,
        settings: ServerSettings,
        defaults: UserDefaults = .standard
    ) {
        let goal = ReadingPlanRecord.normalizedGoal(plan.dailyGoalMinutes)
        if ReadingPlan.shared.dailyGoalMinutes != goal {
            ReadingPlan.shared.dailyGoalMinutes = goal
        } else if defaults.object(forKey: goalKey) == nil {
            defaults.set(goal, forKey: goalKey)
        }
        let device = deviceID(defaults: defaults)
        defaults.set(
            ReadingPlanRecord.peerTotals(plan, excluding: device),
            forKey: peerStorageKey(settings: settings)
        )
        ReadingPlan.shared.refreshForToday()
    }
}

// =====================================================================
// 阅读记录同步核心：手动同步 / 不同步 / 进行中状态 / 失败暂存 / 冲突选择
//
// 与 Android `BookRecordSyncPlanner` / `BookRecordSyncer` 同源（同一套状态与决策），
// 保证双端冲突判定与暂存语义一致。全部纯 Swift、零 UI 依赖；侧车 JSON 格式与旧
// `loadRecord` / `saveRecord` 签名保持不变，这里只新增同步入口由阅读器 / 书库接线。
// =====================================================================

/// 同步状态，UI 直接映射「手动同步 / 不同步 / 进行中 / 已同步 / 待重试 / 冲突 / 失败」。
enum SyncState: Equatable {
    case notSyncable // 不同步：本机书或服务器未配置
    case notSynced   // 尚未同步 / 需要重试（含陈旧放弃）
    case inProgress  // 进行中
    case upToDate    // 已同步
    case pending     // 失败已暂存本机，待重试
    case conflict    // 两端都改，等待用户选择
    case failed      // 硬失败
}

/// 冲突时用户选择：保留本机 / 服务器进度。集合永远取并集。
enum ConflictChoice { case keepLocal, keepRemote }

/// 冲突快照：两份完整记录，集合已并集，仅标量不同。
struct SyncConflict {
    let local: BookRecord
    let remote: BookRecord
}

/// 网络失败暂存的一条待重试记录（落本机文件，重启后仍可重放）。
struct PendingEdit: Codable {
    let record: BookRecord
    let reason: String
    let stagedAt: Date
}

/// 远端（sidecar）读写端口。SidecarStore 已实现，测试用内存假实现。
protocol SidecarRemote: Sendable {
    func loadRecord(bookKey: String) async throws -> BookRecord?
    func saveRecord(_ record: BookRecord) async throws
}

/// 本机同步元数据端口：基线 + 待重试。实现见 LocalRecordStore.swift 的 FileSyncMetaStore。
/// 读取失败一律当作「没有基线 / 没有暂存」，不影响正文与侧车记录；写入返回是否真的
/// 落盘——UI 的「已暂存在本机」必须以此为准，磁盘满 / 目录不可写时不能谎报。
protocol SyncMetaStore: Sendable {
    func readBaseline(_ bookKey: String) -> BookRecord?
    @discardableResult func writeBaseline(_ bookKey: String, _ record: BookRecord) -> Bool
    func clearBaseline(_ bookKey: String)
    func readPending(_ bookKey: String) -> PendingEdit?
    @discardableResult func writePending(_ bookKey: String, _ edit: PendingEdit) -> Bool
    func clearPending(_ bookKey: String)
}

/// 纯决策结果。
enum SyncPlan {
    case upToDate(BookRecord)
    case push(BookRecord)
    case pull(BookRecord)
    case conflict(local: BookRecord, remote: BookRecord)
}

/// 执行结果，`state` 映射 UI 状态。
enum SyncOutcome {
    case synchronized(record: BookRecord, wroteRemote: Bool)
    case conflict(local: BookRecord, remote: BookRecord)
    case pending(record: BookRecord, reason: String)
    case stale(record: BookRecord?)
    case failed(reason: String)
    case notSyncable(reason: String)

    var state: SyncState {
        switch self {
        case .synchronized: return .upToDate
        case .conflict: return .conflict
        case .pending: return .pending
        case .stale: return .notSynced
        case .failed: return .failed
        case .notSyncable: return .notSyncable
        }
    }
}

/// 纯同步决策（与 Android `BookRecordSyncPlanner` 对齐）。
enum BookRecordSyncPlanner {

    static func plan(local: BookRecord, remote: BookRecord?, base: BookRecord?) -> SyncPlan {
        guard let remote else { return .push(local) }

        guard let base else {
            let chosen = isBodyNewer(local, remote)
                ? SidecarStore.merged(local: remote, remote: local)
                : SidecarStore.merged(local: local, remote: remote)
            return sameBody(chosen, remote) ? .pull(remote) : .push(chosen)
        }

        let localChanged = bodyDiffers(local, base)
        let remoteChanged = bodyDiffers(remote, base)
        if !localChanged && !remoteChanged { return .upToDate(base) }
        if localChanged && !remoteChanged { return .push(SidecarStore.merged(local: remote, remote: local)) }
        if !localChanged && remoteChanged { return .pull(remote) }

        // 两端都改：集合并集，标量再按「是否都改且不同」判冲突。
        let union = SidecarStore.merged(local: local, remote: remote)
        let localSide = withScalars(union, scalarFrom: local)
        let remoteSide = withScalars(union, scalarFrom: remote)
        let localScalarChanged = scalarDiffers(local, base)
        let remoteScalarChanged = scalarDiffers(remote, base)
        if localScalarChanged && remoteScalarChanged && scalarDiffers(local, remote) {
            return .conflict(local: localSide, remote: remoteSide)
        }
        if localScalarChanged { return .push(localSide) }
        if remoteScalarChanged { return .push(remoteSide) }
        return .push(isBodyNewer(local, remote) ? localSide : remoteSide)
    }

    /// 保留 `base` 的内容（含并集集合），但标量取 `scalars` 的。
    static func withScalars(_ base: BookRecord, scalarFrom scalars: BookRecord) -> BookRecord {
        var record = base
        record.progress = scalars.progress
        record.page = scalars.page
        record.locator = scalars.locator
        record.updatedAt = scalars.updatedAt
        if !scalars.deviceName.isEmpty { record.deviceName = scalars.deviceName }
        return record
    }

    static func scalarDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        abs(a.progress - b.progress) > 1e-9 ||
            a.page != b.page ||
            (a.locator ?? "") != (b.locator ?? "")
    }

    static func collectionsEqual(_ a: BookRecord, _ b: BookRecord) -> Bool {
        func sorted<T: Identifiable & Equatable>(_ items: [T]) -> [T] where T.ID == UUID {
            items.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        let deletionsA = a.allDeletions.map { "\($0.kind.rawValue)#\($0.id.uuidString)#\($0.deletedAt.timeIntervalSince1970)" }
            .sorted()
        let deletionsB = b.allDeletions.map { "\($0.kind.rawValue)#\($0.id.uuidString)#\($0.deletedAt.timeIntervalSince1970)" }
            .sorted()
        return sorted(a.bookmarks) == sorted(b.bookmarks)
            && sorted(a.notes) == sorted(b.notes)
            && sorted(a.highlights) == sorted(b.highlights)
            && deletionsA == deletionsB
    }

    static func bodyDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        scalarDiffers(a, b) || !collectionsEqual(a, b)
    }

    static func sameBody(_ a: BookRecord, _ b: BookRecord) -> Bool { !bodyDiffers(a, b) }

    static func isBodyNewer(_ candidate: BookRecord, _ reference: BookRecord) -> Bool {
        candidate.updatedAt > reference.updatedAt
    }
}

/// 可接线的同步执行器（与 Android `BookRecordSyncer` 同源）。
///
/// 接线示例：
/// ```swift
/// let syncer = BookRecordSyncer(
///     remote: SidecarStore(folderPath: settings.folderPath),
///     meta: FileSyncMetaStore.forLocalRecords()
/// )
/// let outcome = await syncer.sync(bookKey: key, local: record)
/// switch outcome {
/// case .conflict(let local, let remote): // 弹两份 progress 由用户选
/// case .pending(let record, let reason): // 弹失败提示（已暂存本机）
/// default: break
/// }
/// ```
actor BookRecordSyncer {
    private let remote: any SidecarRemote
    private let meta: any SyncMetaStore
    private let now: @Sendable () -> Date
    private let deviceName: @Sendable () -> String
    private let onState: (@Sendable (String, SyncState) -> Void)?

    private var states: [String: SyncState] = [:]
    private var conflicts: [String: SyncConflict] = [:]

    init(
        remote: any SidecarRemote,
        meta: any SyncMetaStore,
        now: @escaping @Sendable () -> Date = { Date() },
        deviceName: @escaping @Sendable () -> String = { SidecarStore.deviceName },
        onState: (@Sendable (String, SyncState) -> Void)? = nil
    ) {
        self.remote = remote
        self.meta = meta
        self.now = now
        self.deviceName = deviceName
        self.onState = onState
    }

    func status(_ bookKey: String) -> SyncState {
        states[bookKey] ?? (meta.readPending(bookKey) != nil ? .pending : .notSynced)
    }

    func conflict(_ bookKey: String) -> SyncConflict? { conflicts[bookKey] }

    /// 本机书 / 服务器未配置：明确「不同步」。
    func markNotSyncable(_ bookKey: String, reason: String) -> SyncOutcome {
        remember(bookKey, .notSyncable)
        return .notSyncable(reason: reason)
    }

    func sync(bookKey: String, local: BookRecord) async -> SyncOutcome {
        await runSync(bookKey, local, resolveChoice: nil)
    }

    func resolveConflict(bookKey: String, local: BookRecord, choice: ConflictChoice) async -> SyncOutcome {
        await runSync(bookKey, local, resolveChoice: choice)
    }

    func retryPending(bookKey: String) async -> SyncOutcome {
        guard let edit = meta.readPending(bookKey) else {
            return .failed(reason: "没有待重试的同步记录")
        }
        // 历史毒 pending：联网前伪造出的空记录（progress 0 / page nil / 无集合）
        // 重放会把服务器上真实的阅读进度清空。没有可信标量、也没有任何集合内容时
        // 直接丢弃，绝不再推回去。
        if Self.isScalarless(edit.record), Self.hasNoCollections(edit.record) {
            meta.clearPending(bookKey)
            remember(bookKey, .upToDate)
            return .synchronized(record: edit.record, wroteRemote: false)
        }
        return await runSync(bookKey, edit.record, resolveChoice: nil)
    }

    // ---------------------------------------------------------------

    private func runSync(_ bookKey: String, _ localInput: BookRecord, resolveChoice: ConflictChoice?) async -> SyncOutcome {
        remember(bookKey, .inProgress)
        let local = mergePendingIntoLocal(bookKey, localInput)

        let remoteNow: BookRecord?
        do {
            remoteNow = try await remote.loadRecord(bookKey: bookKey)
        } catch {
            return stagePending(bookKey, local, reason: error.localizedDescription)
        }

        let plan: SyncPlan
        if let choice = resolveChoice {
            if let remoteNow {
                let union = SidecarStore.merged(local: local, remote: remoteNow)
                let chosen = choice == .keepLocal
                    ? BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
                    : BookRecordSyncPlanner.withScalars(union, scalarFrom: remoteNow)
                plan = .push(chosen)
            } else if choice == .keepLocal {
                plan = .push(local)
            } else {
                return .notSyncable(reason: "服务器上没有可保留的版本")
            }
        } else {
            let base = meta.readBaseline(bookKey)
            // 本机记录没有任何可信的阅读位置（典型是离线时伪造的空记录）：
            // 集合改动照常保留，但标量必须取服务器 / 上次成功同步的基线，
            // 否则会把「读到 80%」推回成第 1 页。
            var localForPlan = local
            if Self.isScalarless(localForPlan), let anchor = remoteNow ?? base {
                localForPlan = BookRecordSyncPlanner.withScalars(
                    SidecarStore.merged(local: localForPlan, remote: anchor),
                    scalarFrom: anchor
                )
            }
            plan = BookRecordSyncPlanner.plan(local: localForPlan, remote: remoteNow, base: base)
        }

        return await execute(bookKey, plan, remoteNow)
    }

    private func execute(_ bookKey: String, _ plan: SyncPlan, _ remoteNow: BookRecord?) async -> SyncOutcome {
        switch plan {
        case .upToDate(let record), .pull(let record):
            return commitSynced(bookKey, record, wroteRemote: false)

        case .push(let record):
            var toWrite = Self.cleanedForWrite(record)
            toWrite.updatedAt = now()
            if toWrite.deviceName.isEmpty { toWrite.deviceName = deviceName() }
            switch await guardedSave(bookKey, toWrite, expected: remoteNow) {
            case .ok:
                return commitSynced(bookKey, toWrite, wroteRemote: true)
            case .stale(let current):
                remember(bookKey, .notSynced)
                return .stale(record: current)
            case .failure(let error):
                return stagePending(bookKey, toWrite, reason: error.localizedDescription)
            }

        case .conflict(let local, let remote):
            conflicts[bookKey] = SyncConflict(local: local, remote: remote)
            remember(bookKey, .conflict)
            return .conflict(local: local, remote: remote)
        }
    }

    private func commitSynced(_ bookKey: String, _ record: BookRecord, wroteRemote: Bool) -> SyncOutcome {
        meta.writeBaseline(bookKey, record)
        meta.clearPending(bookKey)
        conflicts[bookKey] = nil
        remember(bookKey, .upToDate)
        return .synchronized(record: record, wroteRemote: wroteRemote)
    }

    private func stagePending(_ bookKey: String, _ record: BookRecord, reason: String) -> SyncOutcome {
        // 保留内容自身的 updatedAt：pending 的语义是「用户最后一次读到这份内容的
        // 时间」。用 now() 会让「失败时刻」冒充内容时刻，联网重试时把旧进度判成较新、
        // 覆盖另一台设备更新的进度。
        var staged = Self.cleanedForWrite(record)
        if staged.deviceName.isEmpty { staged.deviceName = deviceName() }
        let saved = meta.writePending(
            bookKey, PendingEdit(record: staged, reason: reason, stagedAt: now())
        )
        guard saved else {
            // 本机都没落下，就不能再说「已暂存在本机，联网后可重试」：这次改动确实没保存。
            remember(bookKey, .failed)
            return .failed(reason: "本机暂存失败：这次改动没有保存（存储空间不足或目录不可写）。")
        }
        remember(bookKey, .pending)
        return .pending(record: staged, reason: reason)
    }

    /// 「结果已陈旧时不覆盖」：写前重读远端，与决策快照不一致（另一台设备刚写过，
    /// 含同秒写入）就放弃本次覆盖。SMB 无原子 CAS，这是尽力而为的 compare-before-write。
    private func guardedSave(_ bookKey: String, _ record: BookRecord, expected: BookRecord?) async -> SaveResult {
        let current: BookRecord?
        do {
            current = try await remote.loadRecord(bookKey: bookKey)
        } catch {
            return .failure(error)
        }
        if let expected {
            guard let current, current == expected else { return .stale(current) }
        } else if let current, !isEmptyBody(current) {
            return .stale(current)
        }
        do {
            try await remote.saveRecord(record)
            return .ok
        } catch {
            return .failure(error)
        }
    }

    private func mergePendingIntoLocal(_ bookKey: String, _ local: BookRecord) -> BookRecord {
        guard let pending = meta.readPending(bookKey) else { return local }
        return pending.record.updatedAt > local.updatedAt
            ? SidecarStore.merged(local: local, remote: pending.record)
            : SidecarStore.merged(local: pending.record, remote: local)
    }

    /// 没有任何可信的阅读位置（progress 0 / page nil / locator nil）。
    ///
    /// 用来挡住「离线时伪造的空记录」：它被 pending 重放时会把服务器上真实的
    /// 进度覆盖成第 1 页；空标量应回退到服务器 / 基线，而不是当作本机权威值。
    static func isScalarless(_ record: BookRecord) -> Bool {
        record.progress == 0 && record.page == nil && record.locator == nil
    }

    /// 完全没有集合内容（书签 / 笔记 / 标注 / 墓碑）。与 `isScalarless` 一起
    /// 判断「这条记录没有任何可保留的东西」。
    static func hasNoCollections(_ record: BookRecord) -> Bool {
        record.bookmarks.isEmpty && record.notes.isEmpty &&
            record.highlights.isEmpty && record.allDeletions.isEmpty
    }

    private func isEmptyBody(_ record: BookRecord) -> Bool {
        record.progress == 0 &&
            record.page == nil &&
            record.locator == nil &&
            record.bookmarks.isEmpty &&
            record.notes.isEmpty &&
            record.highlights.isEmpty &&
            record.allDeletions.isEmpty
    }

    private func remember(_ bookKey: String, _ state: SyncState) {
        states[bookKey] = state
        onState?(bookKey, state)
    }

    /// 与 SidecarStore 同源的输入清洗（NaN/越界进度、负页码）。
    static func cleanedForWrite(_ record: BookRecord) -> BookRecord {
        var record = record
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }
        return record
    }

    private enum SaveResult {
        case ok
        case stale(BookRecord?)
        case failure(Error)
    }
}

