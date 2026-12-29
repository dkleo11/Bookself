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
    /// PDF 阅读器的划线标注（文本层高亮 / 扫描件手划）。坐标归一化到页面 0…1，
    /// `page` 是 0-based 页索引；元素 schema 与 Android `PDFMark` 一致。
    ///
    /// Optional 是硬要求：旧侧车 JSON 没有这个键，合成 Decodable 对非 Optional
    /// 缺键会直接失败；旧客户端遇到新键则按未知字段忽略。新客户端写出的 `[]`
    /// 表示「这本书的标注已被清空」，与 `nil`（从未有过 PDF 标注）区别只在编码。
    var pdfMarks: [PDFMark]? = nil
    /// PDF 划线的删除墓碑（小写 UUID 字符串）。旧客户端不认识这个键会忽略；
    /// 新客户端合并时取并集并在渲染前过滤，避免「一端删掉的划线被另一端的旧副本
    /// 并集复活」。与 `pdfMarks` 一样是 Optional：旧侧车 JSON 缺键也能解码。
    var pdfMarkDeletions: [String]? = nil
    var updatedAt: Date = Date()
    var deviceName: String = ""
    /// 「已读完状态」最后一次变化（完成 / 取消）的**事件**时间。
    ///
    /// `updatedAt` 是队列写入 / 推送时刻（`performReaderSave` staging 与 syncer 写远端都会
    /// 把它改成 now），不能代表用户真正到达末页、或按下取消的时刻：离线读完延迟上传的
    /// 1.0 记录会拿到一个晚于另一台设备取消的 `updatedAt`，从而把取消反杀（复审 P1-2）。
    /// 本字段只记事件本身，合并时随标量一起挑；旧客户端不认识这个键会忽略，旧侧车没有
    /// 这个键 → nil，比较时退回 `updatedAt`（向后兼容）。
    ///
    /// 取消已读完时这里就是**取消时刻**（与 `cancelled` 标记配套）。
    var finishedChangedAt: Date? = nil

    /// 「取消已读完」的持久事实标记（与 `finishedChangedAt` 的取消时刻配套）。
    ///
    /// 真实书库 186 本取消后进度就是 0，但 `progress/page/locator` 的空记录判定
    /// （`BookRecordSyncer.isScalarless`）会把这条取消当成「没有任何阅读位置」的
    /// 毒记录清掉——取消就只留在 `library.json` / home.json，没有成为阅读记录的
    /// 持久事实（复审 P0-2/阻断 A）。本字段独立于进度标量存在：true 表示这条记录
    /// 代表一次取消事件，即使 progress 为 0 也不能按空记录丢弃。
    ///
    /// Optional 保持向后兼容：旧侧车没有该键 → nil（未知字段在旧客户端被忽略）。
    var cancelled: Bool? = nil

    /// 这条记录是否代表一次「取消已读完」事件（不依赖 progress 标量）。
    var isCancelFact: Bool { cancelled == true }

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
    var allPDFMarkDeletions: [String] { pdfMarkDeletions ?? [] }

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
        let positionProgress = entry.progress.isFinite ? min(max(entry.progress, 0), 1) : 0
        let stateProgress = state.progress.isFinite ? min(max(state.progress, 0), 1) : 0
        // P1-01：位置块可能来自一条陈旧完成条目（`isFinished = true, progress = 1.0`），
        // 状态块却是另一条「取消已读完」（`isFinished = false`）。两者的完成态或完成时间
        // 不一致时，位置块的 100% 不能拼进合并结果 —— 否则界面/另一端按「progress >= 1.0
        // 即已读完」重新归一会把取消操作弹回已读完，而且新设备没有本机状态时间时尤其明显。
        // 与 Android `SidecarStore.combine` 完全同口径：取状态胜者的 <1 进度，没有合法值兜底 0。
        let stateDiffers = position.isFinished != entry.isFinished
            || date(position.updatedAt) != date(entry.updatedAt)
        if !entry.isFinished, positionProgress >= 1.0, stateDiffers {
            entry.progress = stateProgress < 1.0 ? stateProgress : 0
        } else {
            entry.progress = positionProgress
        }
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
struct ReadingPlanRecord: Codable, Equatable, Sendable {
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

/// 服务器记录文件的指纹：目录枚举时看到的 mtime + 字节数。
///
/// 记录增量拉取的基线必须是**同一台服务器、同一份目录枚举**里的这个值：
/// 记录内部的 `BookRecord.updatedAt` 是写入设备的本地时钟，和 NAS 文件系统时间
/// 不同源，拿它做比较会把「另一台设备刚写、但时钟略慢」的记录永久判成旧值。
struct RemoteFileStamp: Codable, Equatable, Sendable {
    /// 服务器文件 mtime（距 1970 的秒数，保留小数秒；不用 `Date` 编码，避免
    /// `FileSyncMetaStore` 的 `.iso8601` 策略把小数秒截掉）。
    var modifiedAt: TimeInterval
    var byteCount: Int64

    init(modifiedAt: Date, byteCount: Int64) {
        self.modifiedAt = modifiedAt.timeIntervalSince1970
        self.byteCount = byteCount
    }

    init(modifiedAt: TimeInterval, byteCount: Int64) {
        self.modifiedAt = modifiedAt
        self.byteCount = byteCount
    }

    /// 与基线相比是否有变化。时间差超过 0.5ms 就算变了（服务器时钟回拨/恢复旧文件
    /// 也宁可多拉一次，不能永久漏更新）；同一时刻再靠字节数区分「同一秒内两次写」。
    func differs(from baseline: RemoteFileStamp) -> Bool {
        if abs(modifiedAt - baseline.modifiedAt) > 0.0005 { return true }
        return byteCount != baseline.byteCount
    }
}

/// 记录增量拉取的纯决策层（不碰 SMB，可直接单测）。
///
/// 旧实现拿「服务器 mtime」和「记录内部 `updatedAt` + 2 秒容差」比较：跨时钟、
/// 且一旦判旧就每轮都判旧，那本书的进度永久停在旧值。现在只比同一来源的
/// 服务器文件指纹；没有指纹时保守拉取（多读一次也绝不永久漏书）。
enum RecordPullGate {
    static func needsPull(server: RemoteFileStamp?, baseline: RemoteFileStamp?) -> Bool {
        guard let server else { return true }
        guard let baseline else { return true }
        return server.differs(from: baseline)
    }

    /// 服务器上的记录文件是否是删除墓碑（零字节）。
    ///
    /// 拉取时 `loadRecord` 把「文件缺失」和「空文件墓碑」都折成 nil；两者的本机处置
    /// 不同：墓碑代表别的设备**明确删除**了这条记录，本机 baseline 已经没有意义
    /// （留着会在下一次同步里被当成旧改动底稿）；文件缺失只说明服务器上没有这份
    /// 记录，baseline 是否保留由调用方决定。指纹拿不到（目录列表失败）按「不是
    /// 墓碑」处理，保守保留本机副本。
    static func isTombstone(_ server: RemoteFileStamp?) -> Bool {
        guard let server else { return false }
        return server.byteCount == 0
    }

    /// 文件指纹没变时，baseline（上次接受的服务器记录）仍是权威；但本机
    /// `library.json` 的 `book.progress` 可能因为旧版本「打开书没回写服务器进度」
    /// 而残留（实测服务器 66%、本机 2%）。返回要让书库采用的进度（与记录一致），
    /// 一致或记录没有可信进度时返回 nil。
    ///
    /// 只在本机**明显落后**时纠正：
    /// - `local >= server` 一律 nil。服务器书在阅读中只写 library、不落 pending，
    ///   本机领先 baseline 是常态；无条件纠正等于把卡片改回上次同步点（并随
    ///   home.json 写回服务器，另一台设备的「继续阅读」也跟着回退）。
    /// - 差值不到 `pageCount` 一页（缺页数时按 0.1%）也不纠正：1 页取整差是
    ///   `adoptRestoredPage` 写页派值的正常结果，每轮「纠正」只会让卡片 ±1 页抖动。
    /// progress <= 0 的空记录不是权威：不能把本机有效进度抹成 0。
    static func driftedProgress(
        baseline: BookRecord?,
        local: Double,
        pageCount: Int = 0
    ) -> Double? {
        guard let baseline, baseline.progress.isFinite else { return nil }
        let server = min(max(baseline.progress, 0), 1)
        guard server > 0 else { return nil }
        let localProgress = local.isFinite ? min(max(local, 0), 1) : 0
        guard server > localProgress else { return nil }
        let tolerance = pageCount > 0
            ? max(1.0 / Double(pageCount), 0.001)
            : 0.001
        guard server - localProgress > tolerance else { return nil }
        return server
    }

    /// 拉取到的服务器记录是否仍应保留本机领先的未读完进度（P1-2）。
    ///
    /// 服务器书在阅读中只写 `library.progress`、不落 pending，本机领先 baseline 是常态。
    /// 旧实现只在「有 baseline 且远端标量逐字段等于 baseline」时才保护，导致三类回退：
    /// 1. 升级后首次全量拉取 baseline 为空；
    /// 2. 另一台设备只翻页 / 迁移 locator（progress 没动但 page/locator 变了）；
    /// 3. 远端进度小幅前进但仍低于本机（baseline 66% → remote 70%，本机 71.49%）。
    ///
    /// 口径：
    /// - 本机未读完且 `0 < local < 1`、远端不是取消事实也不是 100% 完成、远端有限进度
    ///   仍低于本机时，默认保留本机领先的未同步进度（集合仍随 baseline 推进）。
    /// - **但若远端相对 `baseline` 明确回退（`remote.progress < baseline.progress`）**：
    ///   说明另一台设备主动从高进度跳回/重读到低进度（例如 99% → 13%），绝不能被领先
    ///   保护挡掉，否则拉取会静默保留旧 99% 并把 baseline / 指纹推进到 13%。
    /// - **无 `baseline` 且调用方提供了本机 `lastOpened`**：若远端 `updatedAt` 严格晚于
    ///   本机 `lastOpened`（整秒），说明本机进度更陈旧，应采纳远端进度。
    static func preservesLeadingLocalProgress(
        remote: BookRecord,
        baseline: BookRecord?,
        localProgress: Double,
        isFinished: Bool = false,
        localLastOpened: Date? = nil
    ) -> Bool {
        guard !isFinished, localProgress.isFinite else { return false }
        let local = min(max(localProgress, 0), 1)
        guard local > 0, local < 1 else { return false }
        guard remote.progress.isFinite else { return false }
        // 跨设备取消 / 读完是完成状态事件，必须照常应用。
        guard remote.cancelled != true, remote.progress < 1 else { return false }
        let remoteProgress = min(max(remote.progress, 0), 1)
        guard local > remoteProgress + 1e-9 else { return false }
        if let baseline {
            let baseProgress = baseline.progress.isFinite ? min(max(baseline.progress, 0), 1) : 0
            if remoteProgress < baseProgress - 1e-9 {
                return false
            }
        } else if let localLastOpened,
                  SidecarStore.stateEventOrder(remote.updatedAt, versus: localLastOpened) == .later {
            return false
        }
        return true
    }
}

/// 阅读计划写入的纯决策层：SMB 不可单测，把「写前合并 / 回读确认」抽出来锁定。
///
/// 不变量：
///  - 目标按 `goalUpdatedAt` LWW，每天每设备取 max（重试/并发写入不翻倍、不回退）；
///  - 回读内容必须仍包含本次要写的全部设备秒数与目标，否则说明另一台设备在
///    「读 → 写 → 回读」之间插了一笔，必须重读重合并，不能宣称成功。
enum ReadingPlanWrite {
    /// 本次尝试真正要落盘的内容：本机这份 + 服务器最新一份合并，再盖本次写入时间。
    static func merged(
        intended: ReadingPlanRecord,
        server: ReadingPlanRecord?,
        now: Date,
        deviceName: String
    ) -> ReadingPlanRecord {
        var output = server.map { ReadingPlanRecord.merged(local: intended, remote: $0) } ?? intended
        output.version = max(1, max(intended.version, server?.version ?? 0))
        output.dailyGoalMinutes = ReadingPlanRecord.normalizedGoal(output.dailyGoalMinutes)
        output.days = ReadingPlanRecord.sanitizedDays(output.days)
        output.updatedAt = ReadingPlanStamp.format(now)
        if output.deviceName.isEmpty { output.deviceName = deviceName }
        return output
    }

    /// 回读确认：服务器上的内容仍包含本次写入的全部设备秒数。
    /// 目标被另一台设备用更晚的 `goalUpdatedAt` 改掉 → 接受（LWW 本来就收敛到它）；
    /// 目标被更旧的版本覆盖 → 不确认，重写。
    static func confirmed(_ intended: ReadingPlanRecord, readBack: ReadingPlanRecord) -> Bool {
        guard readBack.version >= intended.version else { return false }
        for (day, devices) in intended.days {
            guard let readBackDevices = readBack.days[day] else { return false }
            for (device, seconds) in devices {
                guard let value = readBackDevices[device], value + 0.5 >= seconds else { return false }
            }
        }
        let intendedGoal = ReadingPlanStamp.date(intended.goalUpdatedAt)
        let readBackGoal = ReadingPlanStamp.date(readBack.goalUpdatedAt)
        if intendedGoal >= readBackGoal, readBack.dailyGoalMinutes != intended.dailyGoalMinutes {
            return false
        }
        return true
    }

    /// 强回读确认：把「回读内容」再与本写入合并一次，只有再合并**不会多出任何内容**
    /// 才算写成功。
    ///
    /// 为什么不能只检查本写入方的内容：A 写完后 B 在锁外用自己的旧快照覆盖，
    /// B 的内容里没有 A 的秒数/目标，但 `confirmed` 只看 A 自己那份 → A 也会确认
    /// 成功，这一轮两端都不报冲突。重算 merge 后，expected 会包含 A∪B；若服务器
    /// 上只有 B，`sameContent(expected, readBack)` 为假，A 必须重读重合并，
    /// 把双方增量重新写回去。B 若已经合并过 A，expected == readBack，才确认成功。
    static func converged(
        _ intended: ReadingPlanRecord,
        readBack: ReadingPlanRecord,
        now: Date,
        deviceName: String
    ) -> Bool {
        guard readBack.version >= intended.version else { return false }
        let expected = merged(intended: intended, server: readBack, now: now, deviceName: deviceName)
        return ReadingPlanRecord.sameContent(expected, readBack)
    }
}

/// 读到的是主文件还是 `.bak`：回读确认只接受 `.main`，避免把「主文件仍是半截、
/// 恰好被 `.bak` 救回来」误当成写成功（Android / 旧客户端没有 `.bak` 兜底）。
enum ReadingPlanReadSource: Equatable {
    case main
    case backup
    case missing
}

/// 一次阅读计划读取的完整结果（内容 + 来源 + 主文件是否损坏）。
struct ReadingPlanSnapshot: Equatable {
    let record: ReadingPlanRecord?
    let source: ReadingPlanReadSource
    let mainCorrupt: Bool
}

/// `.bak` 写入决策（纯逻辑，可单测）。
///
/// 不变量：碰主文件之前，服务器上必须存在一份**可解码**的 `.bak`。
///  - 主文件有效 / 缺失 / 损坏且没有有效备份：写 `latest ?? output`；
///  - 已经读到有效 `.bak`（主文件待重建）：保留这份唯一可恢复副本，不再覆盖。
enum ReadingPlanBackupPolicy {
    struct Decision: Equatable {
        let write: Bool
        let record: ReadingPlanRecord?
    }

    static func decide(
        source: ReadingPlanReadSource,
        latest: ReadingPlanRecord?,
        output: ReadingPlanRecord
    ) -> Decision {
        if source == .backup {
            return Decision(write: false, record: nil)
        }
        return Decision(write: true, record: latest ?? output)
    }
}

/// 阅读计划锁的持有者元数据：设备 ID + 进程 ID + 阶段心跳。
///
/// 陈旧判定**不再**把本机 `Date()` 与 NAS 目录 mtime 相减：设备时钟比 NAS 快
/// 30 秒以上时，另一台设备刚创建的活锁会被误删，互斥直接失效。这里记录 PID +
/// 心跳，配合本进程活跃 token 集合和单调时钟观察时长，既不会误删活锁，也能在
/// 持有者崩溃后回收（见 `ReadingPlanLockPolicy`）。
struct ReadingPlanLockOwner: Codable, Equatable, Sendable {
    var token: String
    var deviceID: String
    var processID: Int32
    var heartbeat: Int
    var phase: String
    /// 仅用于诊断（日志 / 人工排查），不参与陈旧判定。
    var startedAt: String

    var fingerprint: String {
        "\(token)|\(processID)|\(heartbeat)|\(phase)"
    }
}

/// 一次成功获取的锁租约（token 同时登记进进程内活跃集合）。
struct ReadingPlanLockLease: Sendable {
    let token: String
    let deviceID: String
    let processID: Int32
}

/// 进程内活跃锁 token 集合：`SidecarStore` 是 actor 但会在 await 处重入，
/// 同一进程的两个 `saveReadingPlan` 可能交错。第二个调用看到「本进程 PID、
/// token 仍活跃」时必须继续等待，不能把第一个调用正在持有的锁当成陈旧锁删掉。
enum ReadingPlanLockRegistry {
    private static let lock = NSLock()
    private static var activeTokens: Set<String> = []

    static func activate(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        activeTokens.insert(token)
    }

    static func deactivate(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        activeTokens.remove(token)
    }

    static func snapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return activeTokens
    }
}

/// 同一 `reading-plan.json` 的本进程写入闸门：同一文件同一时刻只允许一条
/// load→merge→write→readback。
///
/// SMB 锁是跨设备的；这里再串一次本进程（`SidecarStore` actor 会在 await 处重入），
/// 避免两个 `saveReadingPlan` 交错到「一个刚删锁、另一个刚建锁」的窗口。
actor ReadingPlanWriteGate {
    static let shared = ReadingPlanWriteGate()
    private var tails: [String: Task<Void, Never>] = [:]

    func run(
        key: String,
        _ work: @escaping @Sendable () async throws -> ReadingPlanRecord
    ) async throws -> ReadingPlanRecord {
        let previous = tails[key]
        let task = Task { () -> Result<ReadingPlanRecord, Error> in
            _ = await previous?.value
            do { return .success(try await work()) } catch { return .failure(error) }
        }
        tails[key] = Task { _ = await task.value }
        let result = await task.value
        return try result.get()
    }
}

/// 阅读计划锁策略（纯函数，可直接单测）。
///
/// 不变量：
///  - 锁拿不到时**绝不无锁写**：等待超时就抛错，本机 pending 保留到下次重试；
///  - 本进程正在持有的 token → 永不判陈旧；
///  - 本进程已放弃 / 崩溃留下的 token → 立即（同 PID）或短暂观察后回收；
///  - 其他设备的锁只按**单调时钟持续观察同一心跳指纹**超过阈值才回收，
///    不用墙上时钟与服务器 mtime 比较，时钟偏差不会误删活锁。
enum ReadingPlanLockPolicy {
    /// 单次写入最多等一次完整写周期（读 + `.bak` + 主文件 + 回读 + 重试）。
    static let waitSeconds: TimeInterval = 15
    static let initialBackoffSeconds: TimeInterval = 0.25
    static let maxBackoffSeconds: TimeInterval = 3
    /// 同设备（上次 App 进程崩溃）的锁：观察到同一心跳 120 秒没变化才回收。
    /// 必须大于单次 SMB 传输超时（60s），否则持有者只是卡在一次慢写里就会被误删。
    static let sameDeviceObservationSeconds: TimeInterval = 120
    /// 其他设备 / 没有元数据的锁：宽容阈值 300 秒，远大于一次写周期 + 60s 传输超时。
    static let foreignObservationSeconds: TimeInterval = 300

    static func backoff(after delay: TimeInterval) -> TimeInterval {
        min(max(delay * 2, initialBackoffSeconds), maxBackoffSeconds)
    }

    static func isStale(
        owner: ReadingPlanLockOwner?,
        localDeviceID: String,
        localProcessID: Int32,
        activeTokens: Set<String>,
        observedSeconds: TimeInterval
    ) -> Bool {
        guard let owner else {
            // 没有 owner.json：可能是「建目录后瞬间崩溃」或旧版本。只有在持续
            // 观察到锁内容不变超过宽容阈值后才回收，不凭 mtime 猜。
            return observedSeconds >= foreignObservationSeconds
        }
        if owner.deviceID == localDeviceID, owner.processID == localProcessID {
            return !activeTokens.contains(owner.token)
        }
        if owner.deviceID == localDeviceID {
            return observedSeconds >= sameDeviceObservationSeconds
        }
        return observedSeconds >= foreignObservationSeconds
    }
}

/// 阅读计划锁的「持续观察」记录（IOS-P0-03）。
///
/// 陈旧锁回收依赖「持续观察到同一指纹超过 120 / 300 秒」，而单次拿锁最多只等
/// `waitSeconds`（15 秒）。旧实现把计时放在 `SidecarStore` 的实例字段里：
///  - 自动同步与手动「立即同步」各是一个 `SidecarStore` 实例 → 各自从 0 开始计时；
///  - App 重启直接清零（进程崩溃留下的锁本来正要靠这个时长回收）。
/// 于是同一把陈旧锁永远攒不到阈值：每次都在 15 秒超时后失败，用户只能去 NAS 上手动删目录。
///
/// 现在按 `(serverIdentity, readingPlanLockPath)` + 指纹持久化**累计**观察时长：
/// 再点一次同步、杀进程重开都接着算。只有 `removeReadingPlanLockArtifacts()`
/// **确认目录已不存在**时才清空 —— 删锁失败就清空的话，刚攒到的时长又归零，
/// 会回到「永远攒不够」的老毛病。
enum ReadingPlanLockObservationStore {
    /// 单个指纹的观察状态。
    struct Record: Codable, Equatable, Sendable {
        var observedSeconds: TimeInterval
        var lastSeenUptime: TimeInterval
        var lastSeenWallClock: TimeInterval
        /// 上次采样时的开机时刻（`wall - uptime`），用来判断是否同一次开机。
        var bootWallClock: TimeInterval
    }

    static let storagePrefix = "bookself.readingPlanLockObservation.v1."
    /// 每个锁最多保留几条指纹（主文件反复改写会不断产生新指纹）。
    static let maxRecordsPerLock = 4
    /// 累计时长上限，避免坏时钟把数字堆到荒谬值。
    static let maxObservedSeconds: TimeInterval = 7 * 24 * 3600

    static func storageKey(identity: String, lockPath: String) -> String {
        identity.isEmpty ? storagePrefix + lockPath : storagePrefix + identity + "|" + lockPath
    }

    static func load(
        identity: String,
        lockPath: String,
        defaults: UserDefaults = .standard
    ) -> [String: Record] {
        guard let data = defaults.data(forKey: storageKey(identity: identity, lockPath: lockPath)),
              let records = try? JSONDecoder().decode([String: Record].self, from: data)
        else { return [:] }
        return records
    }

    static func save(
        _ records: [String: Record],
        identity: String,
        lockPath: String,
        defaults: UserDefaults = .standard
    ) {
        let key = storageKey(identity: identity, lockPath: lockPath)
        guard !records.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: key)
    }

    /// 采样一次并返回**累计**观察时长（秒）。
    ///
    /// `now` / `uptime` 可注入：单测里模拟「跨重启」「时钟回拨」不用真的等。
    static func observe(
        identity: String,
        lockPath: String,
        fingerprint: String,
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        defaults: UserDefaults = .standard
    ) -> TimeInterval {
        var records = load(identity: identity, lockPath: lockPath, defaults: defaults)
        let bootWallClock = now.timeIntervalSince1970 - uptime
        var observed: TimeInterval = 0
        if let previous = records[fingerprint] {
            // 同一次开机用单调时钟（用户改时钟也不受影响）；跨重启只能退化成墙上时钟差。
            let sameBoot = abs(previous.bootWallClock - bootWallClock) <= 2
            let delta = sameBoot
                ? uptime - previous.lastSeenUptime
                : now.timeIntervalSince1970 - previous.lastSeenWallClock
            // 时钟回拨 / 跨重启时间倒退：不累加。宁可晚一点回收，也不误删活锁。
            observed = previous.observedSeconds + max(0, delta)
        }
        records[fingerprint] = Record(
            observedSeconds: min(observed, maxObservedSeconds),
            lastSeenUptime: uptime,
            lastSeenWallClock: now.timeIntervalSince1970,
            bootWallClock: bootWallClock
        )
        if records.count > maxRecordsPerLock {
            let kept = records
                .sorted { $0.value.lastSeenWallClock > $1.value.lastSeenWallClock }
                .prefix(maxRecordsPerLock)
            records = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        save(records, identity: identity, lockPath: lockPath, defaults: defaults)
        return observed
    }

    /// 只在该锁目录**确认已不存在**之后调用。
    static func clear(identity: String, lockPath: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey(identity: identity, lockPath: lockPath))
    }
}

/// 拿锁等待循环的外部依赖：生产实现走 SMB，单测注入假实现
/// （要能在不接 NAS 的前提下断言「删锁失败不许紧循环」）。
protocol ReadingPlanLockEnvironment: Sendable {
    func now() -> TimeInterval
    /// true = 本次调用创建了锁目录（拿到了锁）。
    func createDirectory() async throws -> Bool
    func isStale() async -> Bool
    /// 返回 true **只在确认锁目录已不存在**时。
    func removeArtifacts() async -> Bool
    /// 只允许在 `removeArtifacts()` 返回 true 之后调用。
    func clearObservation() async
    func sleep(_ seconds: TimeInterval) async
}

enum ReadingPlanLockAcquireOutcome: Equatable {
    case acquired
    case timedOut
}

/// 拿锁的等待 / 回收循环（IOS-P0-03）。
///
/// 关键不变量：**删锁失败也必须走 deadline 检查与退避 sleep**。旧实现在
/// 「判定陈旧 → 删锁 → `continue`」里无条件重来：删锁失败（Samba 拒绝删目录、
/// 目录里残留 `.DS_Store`）时就成了零延时紧循环，一路把 SMB 连接刷到退避 / 断连，
/// 本该 15 秒结束的等待变成几十秒的 CPU 空转 + 连接风暴。
enum ReadingPlanLockAcquireLoop {
    static func run(
        _ environment: any ReadingPlanLockEnvironment,
        waitSeconds: TimeInterval = ReadingPlanLockPolicy.waitSeconds
    ) async throws -> ReadingPlanLockAcquireOutcome {
        let deadline = environment.now() + waitSeconds
        var backoff = ReadingPlanLockPolicy.initialBackoffSeconds

        while true {
            if try await environment.createDirectory() {
                return .acquired
            }
            if await environment.isStale(), await environment.removeArtifacts() {
                // 目录确认已删除：观察记录作废（不清的话下次换锁指纹还带着旧账），
                // 然后立刻重建（正常路径要快，不 sleep）。
                await environment.clearObservation()
                continue
            }
            // 走到这里是「锁还活着」或「脏锁删不掉」：两种都必须退避，绝不 continue。
            let remaining = deadline - environment.now()
            if remaining <= 0 { return .timedOut }
            await environment.sleep(min(backoff, remaining))
            backoff = ReadingPlanLockPolicy.backoff(after: backoff)
        }
    }
}

/// `SidecarStore` 的锁环境实现：把 SMB 调用与持久化观察记录接起来。
final class SMBReadingPlanLockEnvironment: ReadingPlanLockEnvironment, @unchecked Sendable {
    private let store: SidecarStore

    init(store: SidecarStore) {
        self.store = store
    }

    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func createDirectory() async throws -> Bool {
        try await store.client.createDirectoryIfAbsent(store.readingPlanLockPath)
    }

    func isStale() async -> Bool {
        await store.isReadingPlanLockStale()
    }

    func removeArtifacts() async -> Bool {
        await store.removeReadingPlanLockArtifacts()
    }

    func clearObservation() async {
        await store.clearLockObservation()
    }

    func sleep(_ seconds: TimeInterval) async {
        let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }
}


/// 锁等待超时：不是「无锁继续」的信号，调用方必须保留本机 pending 并稍后重试。
struct ReadingPlanLockTimeoutError: LocalizedError, Equatable {
    let waitedSeconds: TimeInterval

    var errorDescription: String? {
        "阅读计划写锁等待超时（\(Int(waitedSeconds)) 秒）：另一台设备正在同步，本机改动已保留，稍后会自动重试。"
    }
}

/// 计划写入了但回读对不上（另一台设备正在同时改，或主文件被写成半截）。
/// 抛出去让上层保留本机 pending 并重试，不能悄悄当成功。
struct ReadingPlanWriteConflictError: LocalizedError, Equatable {
    let attempts: Int
    var errorDescription: String? {
        "阅读计划写入未被服务器确认（重试 \(attempts) 次）：另一台设备正在同时修改，稍后会自动重试。"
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

// MARK: - 锁目录清理（IOS-P0-03）

/// 锁目录清理需要的文件操作：生产走 SMB，单测注入内存假文件系统。
///
/// 存在的理由：`removeDirectory` 是非递归的，锁目录里只要还剩一个子项就删不掉；
/// 而 SMB 列举会过滤 `.DS_Store` 这类 dot 文件，光靠列举永远看不见挡路的那个子项。
protocol ReadingPlanLockFileSweeper: Sendable {
    /// 目录内**可见**子项（隐藏的由 `ReadingPlanLockCleanup.knownHiddenLeftoverNames` 兜底）。
    func visibleChildren(of path: String) async -> [(name: String, isDirectory: Bool)]
    func removeFile(_ path: String) async
    func removeDirectory(_ path: String) async
    func exists(_ path: String) async -> Bool
}

/// 删锁目录：先清空目录内全部子项，再删目录；返回 true **只在确认目录已不存在**时。
///
/// 旧实现只删 `owner.json` 就 `removeDirectory`：NAS 上只要有 `.DS_Store` /
/// `._owner.json` / Samba 残留，删目录就永远失败，而 `exists` 也不复核，于是
/// 「判定陈旧 → 删不掉 → 无条件 continue」变成零延时紧循环，同时观察时长被清零，
/// 下次启动又从 0 开始 —— 用户表现为「同步永远卡在等待锁」。
enum ReadingPlanLockCleanup {
    /// 已知会被 SMB 列举过滤、又确实会挡住删目录的 dot 残留。
    static let knownHiddenLeftoverNames = [
        ".DS_Store", "._.DS_Store", "._owner.json",
        ".AppleDouble", ".TemporaryItems", ".apdisk",
    ]
    static let maxAttempts = 3
    static let retryDelaySeconds: TimeInterval = 0.15

    static func removeAll(
        lockPath: String,
        ownerPath: String,
        using sweeper: any ReadingPlanLockFileSweeper,
        attempts: Int = maxAttempts,
        retryDelaySeconds: TimeInterval = retryDelaySeconds
    ) async -> Bool {
        for attempt in 0..<attempts {
            await sweeper.removeFile(ownerPath)
            for child in await sweeper.visibleChildren(of: lockPath) {
                let childPath = join(lockPath, child.name)
                if child.isDirectory {
                    await sweeper.removeDirectory(childPath)
                } else {
                    await sweeper.removeFile(childPath)
                }
            }
            for name in knownHiddenLeftoverNames {
                await sweeper.removeFile(join(lockPath, name))
            }
            await sweeper.removeDirectory(lockPath)
            // Samba 可能「报错但已删掉」：一律以 exists 复核为准。
            if await sweeper.exists(lockPath) == false { return true }
            if attempt < attempts - 1, retryDelaySeconds > 0 {
                let nanoseconds = UInt64(retryDelaySeconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        }
        NSLog("Bookself: 阅读计划锁目录删除失败：\(lockPath) 仍存在")
        return await sweeper.exists(lockPath) == false
    }

    static func join(_ base: String, _ name: String) -> String {
        base.hasSuffix("/") ? base + name : base + "/" + name
    }
}

/// `SidecarStore` 上的锁目录清理实现。
final class SMBReadingPlanLockSweeper: ReadingPlanLockFileSweeper, @unchecked Sendable {
    private let store: SidecarStore

    init(store: SidecarStore) {
        self.store = store
    }

    func visibleChildren(of path: String) async -> [(name: String, isDirectory: Bool)] {
        let entries = (try? await store.client.list(path)) ?? []
        return entries.map { (name: $0.name, isDirectory: $0.isDirectory) }
    }

    func removeFile(_ path: String) async {
        try? await store.client.removeFile(path)
    }

    func removeDirectory(_ path: String) async {
        try? await store.client.removeDirectory(path)
    }

    func exists(_ path: String) async -> Bool {
        ((try? await store.client.exists(path)) ?? false)
    }
}

/// 远端整记录文件的三态探测结果。
///
/// `SidecarStore.loadRecord` 对「文件不存在」与「空文件墓碑」都返回 nil，两者语义却完全
/// 相反：缺失可以首推本机记录，墓碑代表**别的设备删除了这条记录**，推上去就等于复活。
/// 墓碑还需要 mtime 判断「本机进度是不是删除后重新读出来的新内容」（一次性压制）。
enum RecordTombstoneProbe: Equatable {
    /// 文件不存在：不是墓碑（新书 / 从未同步过）。
    case absent
    /// 完整记录。
    case alive
    /// 空文件墓碑；`modifiedAt` 是服务器给的删除写入时间（拿不到时为 nil，保守压制）。
    case tombstone(modifiedAt: Date?)
}

/// 墓碑「一次性压制」的重建容忍窗口（秒），与 Android
/// `TOMBSTONE_REBUILD_TOLERANCE_MS = 2_000L` 同值。
///
/// 本机 pending 的 `updatedAt` 与服务器文件的 mtime 来自两个时钟，2 秒只吸收正常 NTP
/// 抖动：本机进度晚于 `mtime + 2s` 才认为用户是删除之后重新阅读，允许覆盖重建；
/// 否则继续压制（删除即删除，旧副本不得复活）。
let tombstoneRebuildTolerance: TimeInterval = 2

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
    /// 服务器身份（host/port/share/folder 归一化后的字符串）。阅读计划锁的
    /// 「持续观察时长」按它在本地存储分区累计（IOS-P0-03）；旧版本没区分服务器，
    /// 换服务器/换目录后缓存的热度会串到另一把锁上。为空时退回锁路径当键。
    let serverIdentity: String

    init(client: SMBClient = .shared, folderPath: String, serverIdentity: String = "") {
        self.client = client
        self.folderPath = folderPath
        self.serverIdentity = serverIdentity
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

    /// 一次列目录拿到 `records/*.json` 的服务器文件指纹（mtime + 字节数，文件名去
    /// `.json` = bookKey）。全量同步用它跳过「服务器文件与上次成功拉取的指纹一致」
    /// 的书，避免每次「立即同步」都逐本读 270+ 份未变化的记录（实测要 2–3 分钟）。
    ///
    /// 指纹必须来自这一次枚举：拉取成功后写回基线的是**同一个** `modifiedAt`，
    /// 这样「枚举 → 判定 → 读取 → 记基线」不会因为中途又发生写入而漂移。
    func recordStamps() async throws -> [String: RemoteFileStamp] {
        let entries = try await client.list(recordsPath)
        var result: [String: RemoteFileStamp] = [:]
        for entry in entries where !entry.isDirectory && entry.name.hasSuffix(".json") {
            guard let modified = entry.modified else { continue }
            let key = String(entry.name.dropLast(5))
            if !key.isEmpty {
                result[key] = RemoteFileStamp(modifiedAt: modified, byteCount: entry.size)
            }
        }
        return result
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

    // MARK: - 「已读完状态」事件时间比较（P2-A）

    /// 侧车记录与 home.json 的时间戳都是 ISO8601 **整秒**（无小数秒），而本机的
    /// `finishedStateDate` 是带亚秒的 `Date()`（取消 / 完成时就地取 `Date()`）。
    /// 跨设备比较必须先压到同一精度，否则「同一秒内先到达 100%、随后取消」会拿
    /// 服务器 `.000` 去比本机 `.750`，取消被判成「不更新」而静默输掉（P2-A）。
    enum StateEventOrder: Equatable {
        case earlier
        case sameSecond
        case later
    }

    static func stateEventOrder(_ incoming: Date, versus known: Date) -> StateEventOrder {
        let a = incoming.timeIntervalSince1970.rounded(.down)
        let b = known.timeIntervalSince1970.rounded(.down)
        if a < b { return .earlier }
        if a > b { return .later }
        return .sameSecond
    }

    /// 取消事件是否**不早于**已知的完成状态时间（同一秒并列算取消赢）。
    ///
    /// 「取消同秒必赢」（P2-A）只在这一侧放宽：取消结果是幂等的，重复到达再写一次
    /// 也是同一个事实，不会来回翻。
    static func cancelNotStale(_ cancelAt: Date, knownStateAt: Date) -> Bool {
        stateEventOrder(cancelAt, versus: knownStateAt) != .earlier
    }

    /// 服务器的完成事件是否**严格更晚**（整秒）于本机取消时刻。
    ///
    /// 完成侧必须严格更晚才能赢过取消事实：若把同秒也算「更新」，同一份 1.0 记录
    /// 每轮拉取都会重新反杀取消（同一事件重复到达永不尽头），这是「不能简单把
    /// `>` 改成 `>=`」的另一半。
    static func finishBeatsCancel(_ finish: Date, cancelAt: Date) -> Bool {
        stateEventOrder(finish, versus: cancelAt) == .later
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

    /// 显式推送：标量保留调用方已经裁决的值，服务器只做集合并集（含删除墓碑）。
    ///
    /// 与 `saveRecord` 的区别只有一处：**不再用 `updatedAt` 决定标量由谁获胜**。
    /// `saveRecord` 的 LWW 是为「不知道谁更新」的直写路径兜底的；手动同步 / 自动重试
    /// 的标量已经由 planner 裁决，若服务器上那份的 `updatedAt` 更晚（另一台设备时钟领先），
    /// LWW 会把它换回去：调用方看到 `wroteRemote = true`、baseline 推进到新进度，
    /// 服务器却仍停在旧页（「报成功、进度没变」）。Android `SidecarStore.saveRecordPreferScalars`
    /// 与此同构。
    ///
    /// 读远端失败**不能**当成「远端没有记录」继续写：那会把另一台设备刚加的集合整条覆盖。
    /// 抛出去交给 `BookRecordSyncer` 暂存 pending 重试。
    func saveRecordPreferScalars(_ record: BookRecord) async throws {
        var record = record
        if record.bookKey.isEmpty {
            record.bookKey = Self.bookKey(forRelativePath: record.relativePath)
        }
        if record.deviceName.isEmpty {
            record.deviceName = Self.deviceName
        }
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }

        try await ensureContainer()

        let remote: BookRecord?
        do {
            remote = try await loadRecord(bookKey: record.bookKey)
        } catch {
            NSLog("Bookself: 读远端记录失败，本次不写：\(error.localizedDescription)")
            throw error
        }
        // 只并集合：标量是 planner 已经裁决过的结果，服务端不得再按时间戳改。
        record = Self.recordPreferringScalars(local: record, remote: remote)

        record.updatedAt = Date()
        record.deviceName = Self.deviceName
        let data = Self.encodeRecord(record)
        try await client.writeAtomically(data, to: recordPath(for: record.bookKey))
    }

    /// 写前合并（`saveRecord` 用）：远端没有记录就原样写本地；有记录就至少把两端的
    /// 集合 / 墓碑并起来，标量按 `updatedAt` 决胜——远端不更新时保留本地标量
    /// （本次写入方），但绝不丢远端集合。
    static func recordForSave(local: BookRecord, remote: BookRecord) -> BookRecord {
        guard remote != local else { return local }
        let union = merged(local: local, remote: remote)
        // 「取消已读完」事实不能按写入时间被旧 100% 换回：真实 186 本取消后 progress=0，
        // 直写路径的 LWW 在另一台设备时钟领先时会把服务器旧 1.0 换回来，取消静默丢失
        // （复审阻断 A 的直写版本）。只有服务器记录带**更晚**的完成事件时间
        // （取消后又确实读完了）才走正常 LWW 裁决。
        if local.isCancelFact, let localCancelAt = local.finishedChangedAt,
           !remote.isCancelFact,
           remote.finishedChangedAt.map({ !Self.finishBeatsCancel($0, cancelAt: localCancelAt) }) ?? true {
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
        }
        if local.updatedAt >= remote.updatedAt {
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
        }
        return union
    }

    /// 显式推送的写前合并（`saveRecordPreferScalars` 用）：标量**始终**取 `local`
    /// （调用方已经裁决），远端只贡献集合 / 墓碑。
    ///
    /// 与 `recordForSave` 的唯一区别是不看 `updatedAt`：另一台设备时钟领先时，
    /// 服务器旧标量不能把本次推送换回去（Android `mergeRecords(remote, input)`
    /// 以 input 为底，语义相同）。
    static func recordPreferringScalars(local: BookRecord, remote: BookRecord?) -> BookRecord {
        guard let remote, remote != local else { return local }
        // `merged` 以第二个参数为底：把 local 当 remote 传，标量 / 时间戳都来自 local；
        // 第一个参数 remote 只贡献书签 / 笔记 / 标注 / 墓碑的并集。
        return merged(local: remote, remote: local)
    }

    /// 打开书时用哪份标量（page / progress / locator / updatedAt）：本机副本与服务器
    /// 谁的**内容时间**更新就用谁的，集合（书签 / 笔记 / 标注 / 墓碑）一律并集。
    ///
    /// **旧规则「服务器无条件优先，本机 pending 只并集合」已废弃（P0-3）**。它假设
    /// 本机 pending 一定是上次没同步出去的旧位置，于是把服务器标量写回 pending，
    /// 甚至当本机 pending 的 `updatedAt` 更晚时也照写。真实现场：断网读到 80% →
    /// 回网后 30s 被动推送之前点开这本书 → 打开即以服务器 20% 覆盖本机这一页，退出
    /// 时 `performReaderSave` 又拿 pending 当底稿把 20% 推回服务器，80% 没有任何副本。
    /// 旧语义还被 `RecordSyncCoreTests.testOpeningRecordPrefersServerProgressEvenWhenPendingIsNewer`
    /// 固化成「正确行为」，那条测试已按新语义改写。
    ///
    /// 裁决口径与 `recordForSave` 的 LWW 一致：`local.updatedAt >= remote.updatedAt`
    /// （服务器不比本机新）时保留本机标量；服务器更新才采纳服务器。取消事实（P0-2）
    /// 在 `openingRecordForPending` 里由 `preferCanceledPending` 先行裁决，这里只对它
    /// 保留一条闸：服务器带着**更晚的真实完成事件**时服务器赢（见 `prefersLocalScalars`）。
    static func openingRecord(local: BookRecord?, remote: BookRecord) -> BookRecord {
        guard let local else { return remote }
        let union = merged(local: local, remote: remote)
        // P1-2：服务器记录可能是一个「空 / 毒记录」（progress 0 / page nil / locator nil）——
        // 历史版本在服务器无记录且本机无快照时 push 过这种空记录。它没有任何可信的
        // 阅读位置，不能当权威把本机 pending 的有效 page / progress 清掉；集合仍按并集。
        if BookRecordSyncer.isScalarless(remote), !BookRecordSyncer.isScalarless(local) {
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
        }
        if prefersLocalScalars(local: local, remote: remote, localCancelledAt: nil) {
            // `withScalars` 同时把 updatedAt / deviceName 钉回本机：打开书不改内容时间，
            // 之后退出保存 / 推送仍按本机这份「更新更晚」的标量走。
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
        }
        // 服务器更新：`withScalars` 把 updatedAt / deviceName 钉回服务器，本机 pending 的
        // 旧内容时间不能成为打开后的记录时间（否则下一次 LWW 又会判它更新）。
        return BookRecordSyncPlanner.withScalars(union, scalarFrom: remote)
    }

    /// 打开书时本机副本的标量是否应该压过服务器（P0-2 / P0-3 共用裁决）。
    ///
    /// - 取消事实：服务器带着比本机取消**更晚**的真实完成事件时间时让服务器赢
    ///   （另一台设备取消后确实又读完了），与 `preferCanceledPending` 同口径；
    ///   事件缺失（旧客户端写出的记录）不能用写入时刻推翻本机取消。
    /// - 其余（普通 pending / baseline）：本机内容时间不早于服务器才保留本机，
    ///   服务器更新就采纳服务器——**不得**用服务器旧记录覆盖更新更晚的本机 pending。
    /// - 例外：本机这一份没有任何可信阅读位置（`isScalarless`：只有书签 / 笔记 / 墓碑，
    ///   或删除后重建的空副本）时，即使 `updatedAt` 更晚也不能赢——否则服务器的有效
    ///   页号 / 进度会被一份「只有集合」的记录清掉（P0-3 不得扩大成新的丢进度通路）。
    static func prefersLocalScalars(
        local: BookRecord,
        remote: BookRecord,
        localCancelledAt: Date?
    ) -> Bool {
        if local.isCancelFact,
           let remoteFinish = remote.finishedChangedAt,
           let cancelAt = local.finishedChangedAt ?? localCancelledAt,
           Self.finishBeatsCancel(remoteFinish, cancelAt: cancelAt) {
            return false
        }
        if BookRecordSyncer.isScalarless(local), !BookRecordSyncer.isScalarless(remote) {
            return false
        }
        return local.updatedAt >= remote.updatedAt
    }

    /// 打开书时本机 pending 与服务器记录的裁决结果（`openingRecordForPending` 的决策层，
    /// 调用方据它决定 pending 的 reason 与是否改写）。
    enum OpeningPendingVerdict: Equatable {
        /// 取消事实优先（P0-2）：服务器旧 1.0 / 旧 <1 记录都不能覆盖本机取消。
        case keepCanceledPending
        /// 普通 pending 的内容时间不早于服务器：保留本机待同步进度（P0-3）。
        case keepLocalPending
        /// 服务器更新：采纳服务器标量，pending 只并集合。
        case serverWins
    }

    static func openingPendingVerdict(
        _ pending: PendingEdit?,
        remote: BookRecord,
        localCancelledAt: Date?
    ) -> OpeningPendingVerdict {
        guard let pending else { return .serverWins }
        // 取消事实先裁决：服务器的旧 1.0（真实 186 本取消后 progress=0 也覆盖）必须先被
        // `preferCanceledPending` 拦下；它的门槛只对「服务器还停在已完成」成立。
        if preferCanceledPending(pending, remote: remote, localCancelledAt: localCancelledAt) {
            return .keepCanceledPending
        }
        // 服务器记录没有可信阅读位置（空 / 毒记录）：本机 pending 是唯一有内容的副本。
        if BookRecordSyncer.isScalarless(remote), !BookRecordSyncer.isScalarless(pending.record) {
            return .keepLocalPending
        }
        if prefersLocalScalars(local: pending.record, remote: remote, localCancelledAt: localCancelledAt) {
            // 取消 pending 与更新的服务器记录同秒/更早时也走取消口径，reason 保持取消。
            return pending.record.isCancelFact ? .keepCanceledPending : .keepLocalPending
        }
        return .serverWins
    }

    /// 打开书时这条本机 pending 是否应该压过服务器的旧 100% 标量（P0-2）。
    ///
    /// 只覆盖一种真实冲突：本机 pending 是一次「取消已读完」（带 `cancelled`
    /// 取消事实，或本机明确记录过取消状态且进度是 0<progress<1），服务器还停在
    /// 旧的 progress=1.0 —— 此时取消是更新的事实，pending 的标量优先。
    /// 该门槛（服务器 `progress >= 1`）只约束**取消**这条特殊通道：普通翻页 pending
    /// 的覆盖问题由 `openingPendingVerdict` 按内容时间裁决（P0-3），不再走这里。
    /// 服务器记录若带着比本机取消**更晚**的真实完成事件时间（另一台设备取消后
    /// 又确实读完了），也让服务器赢。
    /// 旧客户端写出的记录没有事件时间：不能用写入时刻 `updatedAt` 推翻本机取消（P1-2）。
    ///
    /// 真实 186 本取消后 pending 的 progress 就是 0：不能再用 `progress > 0` 当
    /// 门槛（复审阻断 A），`cancelled` 标记本身就是取消事实。
    ///
    /// 门槛口径与 `openingPendingVerdict` 对齐（新-N1）：`remote.progress >= 1`
    /// 只对「普通 pending + 本机记录过取消状态」这条宽松范围成立。带 `cancelled`
    /// 标记的 pending 是**显式取消事实**，服务器上一条 <1 的普通记录（另一台设备
    /// 还没拉到取消时写下的旧阅读位置）不许把它抹掉——否则打开一次书就把取消事实
    /// 从 pending 里改写没了，之后重试 / 推送出去的是非取消记录，记录层取消闭环断掉。
    static func preferCanceledPending(
        _ pending: PendingEdit?,
        remote: BookRecord,
        localCancelledAt: Date?
    ) -> Bool {
        guard let pending else { return false }
        let local = pending.record
        guard local.progress.isFinite, remote.progress.isFinite else { return false }
        // 取消事实优先；普通 pending 仍要求本机明确记录过取消状态（P0-2 的原来范围），
        // 那条旧范围继续沿用「服务器还停在已完成」的门槛。
        if !local.isCancelFact {
            guard remote.progress >= 1,
                  localCancelledAt != nil, local.progress > 0, local.progress < 1 else {
                return false
            }
        }
        // 取消事件时间：pending 自己带的取消时刻优先（跨启动不依赖 UserDefaults），
        // 其次才是本机已读完状态时间。服务器更晚的真实完成事件才让它赢。
        let cancelAt = local.finishedChangedAt ?? localCancelledAt
        if let remoteFinish = remote.finishedChangedAt, let cancelAt,
           Self.finishBeatsCancel(remoteFinish, cancelAt: cancelAt) {
            return false
        }
        return true
    }

    /// 打开书时用哪份标量：取消事实优先于服务器旧 1.0（P0-2）；普通 pending 的内容
    /// 时间不早于服务器时保留本机（P0-3）；其余情况采纳服务器标量、pending 只并集合。
    static func openingRecordForPending(
        _ pending: PendingEdit?,
        remote: BookRecord,
        localCancelledAt: Date?
    ) -> BookRecord {
        guard let pending else { return remote }
        if openingPendingVerdict(pending, remote: remote, localCancelledAt: localCancelledAt) != .serverWins {
            let union = merged(local: pending.record, remote: remote)
            return BookRecordSyncPlanner.withScalars(union, scalarFrom: pending.record)
        }
        return openingRecord(local: pending.record, remote: remote)
    }

    /// 打开书时服务器记录存在但 `isScalarless`（没有可信阅读位置）、本机又没有 pending：
    /// 决定返回给界面的记录。返回 `nil` 表示两端都没有任何可显示内容。
    ///
    /// 关键：服务器记录里的书签 / 笔记 / 标注必须返回。旧实现在
    /// 「progress 0 / page nil / locator nil」时不看集合直接返回 nil，重开书时书签列表为空、
    /// 标注不恢复，直到下一次写页号才重新出现（P2-新）。
    /// 只有「无标量且无集合」的记录才真正没有内容，才能按「服务器没有记录」处理。
    static func openingRecordForScalarlessServer(
        _ remote: BookRecord,
        baseline: BookRecord?
    ) -> BookRecord? {
        if let baseline,
           !BookRecordSyncer.isScalarless(baseline) || !BookRecordSyncer.hasNoCollections(baseline) {
            // 本机 baseline 还有内容（标量或集合）：服务器没有可信位置，标量取 baseline，
            // 集合仍与服务器并集。
            return openingRecord(local: baseline, remote: remote)
        }
        guard !BookRecordSyncer.hasNoCollections(remote) else { return nil }
        return openingRecord(local: nil, remote: remote)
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
        // PDF 划线：按 id 并集（同一 id 取 createdAt 较新的一份），与 Android
        // `mergeRecords` 的 `mergeByID(pdfMarks)` 同语义——只并集才能保证「A 端新画
        // 的线不会被 B 端的旧记录整组覆盖」。删除用独立的 `pdfMarkDeletions` 墓碑
        // 传递（旧的整组 LWW 会把两端的删除/新增互相吞掉）。
        let markDeletions = mergedPDFMarkDeletions(
            local: local.pdfMarkDeletions,
            remote: remote.pdfMarkDeletions
        )
        merged.pdfMarkDeletions = markDeletions.isEmpty ? nil : markDeletions
        let deletedMarkIDs = Set(markDeletions.map { $0.lowercased() })
        merged.pdfMarks = mergedPDFMarks(local: local.pdfMarks, remote: remote.pdfMarks)?
            .filter { !deletedMarkIDs.contains($0.id.uuidString.lowercased()) }
        return merged
    }

    /// PDF 划线的删除墓碑并集（小写 UUID，排序保证序列化稳定）。
    static func mergedPDFMarkDeletions(local: [String]?, remote: [String]?) -> [String] {
        var seen = Set<String>()
        for raw in (local ?? []) + (remote ?? []) {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty { seen.insert(normalized) }
        }
        return seen.sorted()
    }

    /// PDF 划线的合并：按 id 并集；同 id 两端都有时取 `createdAt` 较新的一份，
    /// 同秒用内容签名做与参数顺序无关的确定性裁决（与 Android `markStableKey` 同构）。
    /// 两端都没有 `pdfMarks` 时保持 nil（不往旧侧车塞空数组）；只要有一端显式写过，
    /// 返回数组（可为空，表示「这本书没有划了」）。
    static func mergedPDFMarks(local: [PDFMark]?, remote: [PDFMark]?) -> [PDFMark]? {
        guard local != nil || remote != nil else { return nil }
        var byID: [UUID: PDFMark] = [:]
        for mark in (remote ?? []) + (local ?? []) {
            if let existing = byID[mark.id] {
                byID[mark.id] = preferred(
                    mark, existing,
                    newer: { $0.createdAt > $1.createdAt },
                    tieBreak: { pdfMarkSignature($0) }
                )
            } else {
                byID[mark.id] = mark
            }
        }
        return byID.values.sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }
    }

    private static func pdfMarkSignature(_ mark: PDFMark) -> String {
        let rects = mark.rects.map { "\($0.x),\($0.y),\($0.w),\($0.h)" }.joined(separator: "/")
        let points = mark.points.map { "\($0.x),\($0.y)" }.joined(separator: "/")
        return [
            mark.id.uuidString, String(mark.page), mark.type.rawValue, mark.color,
            String(mark.lineWidth), rects, points,
            String(mark.createdAt.timeIntervalSince1970)
        ].joined(separator: "|")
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

    /// 探测 records/<bookKey>.json 的三态。一次 `attributesOfItem` 同时拿到字节数与
    /// mtime：`loadRecord` 已经读过内容，但「空文件」到底是删除墓碑还是从未有过记录，
    /// 必须靠「文件是否存在」区分。
    ///
    /// IO 失败（连不上 / 权限）原样抛出，让调用方按「拿不到证据」保守压制；只有
    /// 文件不存在才返回 `.absent`。
    func recordTombstone(bookKey: String) async throws -> RecordTombstoneProbe {
        do {
            let attributes = try await client.fileAttributes(recordPath(for: bookKey))
            return attributes.byteCount == 0
                ? .tombstone(modifiedAt: attributes.modifiedAt)
                : .alive
        } catch let error as SMBClientError {
            if case .notFound = error { return .absent }
            throw error
        }
    }

    /// SMBClient 没有删除 API，所以这里写一个空文件当墓碑：`loadRecord` 见到空数据
    /// 就返回 nil，等价于“没有记录”。
    ///
    /// @return true 仅当远端确认写入。调用方（`RecordDeletionCore` / 协调器）**只能**
    /// 在 true 时清本机镜像 / pending / baseline：墓碑没写上还清本机副本，等于既没有
    /// 删除标记、也丢了唯一一份进度。
    @discardableResult
    func deleteRecord(bookKey: String) async -> Bool {
        do {
            // 空文件也走原子写：半份墓碑会让别的设备读到损坏内容而不是「已删除」。
            try await client.writeAtomically(Data(), to: recordPath(for: bookKey))
            return true
        } catch {
            // 异常不抛给 UI：删除失败时本机副本原样保留，下次可以重试；只留日志。
            NSLog("Bookself: 记录墓碑写入失败：\(error.localizedDescription)")
            return false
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

    /// 读阅读计划，返回内容 + 来源 + 主文件健康状态。
    ///
    /// 不存在 → 试 `.bak`（主文件可能刚在「删旧再改名 / 临时文件改名」窗口里被删掉）；
    /// 坏 JSON 先重读一次主文件（覆盖写不是原子的，另一台设备正在写的半截 JSON
    /// 通常几十毫秒后就是完整的），仍坏才回退 `.bak`。
    ///
    /// **主文件坏且没有可用 `.bak` 时不再抛 `CorruptSidecarError`**：把坏字节归档到
    /// 本机后返回 `.missing`，让写路径用本机 pending 重建一份有效文件。否则一次
    /// 后台中断就会让之后每一次计划同步都卡在同一处，只能手动删服务器坏文件才能恢复。
    func loadReadingPlan() async throws -> ReadingPlanRecord? {
        try await loadReadingPlanSnapshot().record
    }

    func loadReadingPlanSnapshot() async throws -> ReadingPlanSnapshot {
        var corruptData: Data?
        var lastDecodeError: Error?
        for attempt in 0..<2 {
            let data: Data
            do {
                data = try await client.data(at: readingPlanPath)
            } catch let error as SMBClientError {
                if case .notFound = error {
                    // 主文件不存在不等于「服务器没有计划」：原子写的删除窗口、另一台
                    // 设备正在改名都会短暂表现为 notFound，而 `.bak` 是完整的上一份。
                    if let recovered = try await loadReadingPlanBackup() {
                        NSLog("Bookself: 阅读计划主文件缺失，已从 .bak 读取：\(readingPlanPath)")
                        return ReadingPlanSnapshot(record: recovered, source: .backup, mainCorrupt: false)
                    }
                    return ReadingPlanSnapshot(record: nil, source: .missing, mainCorrupt: false)
                }
                throw error
            }
            if !data.isEmpty {
                do {
                    let record = try JSONDecoder().decode(ReadingPlanRecord.self, from: data)
                    return ReadingPlanSnapshot(record: record, source: .main, mainCorrupt: false)
                } catch {
                    corruptData = data
                    lastDecodeError = error
                }
            }
            // 半文件窗口：截断 / 写了一半的 JSON 先等一小段再读主文件。
            if attempt == 0 { try? await Task.sleep(nanoseconds: 150_000_000) }
        }
        if let recovered = try await loadReadingPlanBackup() {
            NSLog("Bookself: 阅读计划损坏，已从 .bak 读取：\(readingPlanPath)")
            return ReadingPlanSnapshot(record: recovered, source: .backup, mainCorrupt: true)
        }
        if let corruptData {
            Self.archiveCorruptReadingPlan(corruptData)
            NSLog(
                "Bookself: 阅读计划主文件损坏且没有可用备份，已归档坏文件，下次写入将重建：\(lastDecodeError?.localizedDescription ?? "无法解析")"
            )
            return ReadingPlanSnapshot(record: nil, source: .missing, mainCorrupt: true)
        }
        return ReadingPlanSnapshot(record: nil, source: .missing, mainCorrupt: false)
    }

    /// 读 `.bak`。只有「明确不存在」才返回 nil；网络 / IO 错误必须抛出，避免
    /// 把「读不到备份」误当成「没有备份」然后覆盖掉唯一可恢复的那份。
    private func loadReadingPlanBackup() async throws -> ReadingPlanRecord? {
        let data: Data
        do {
            data = try await client.data(at: readingPlanPath + Self.backupSuffix)
        } catch let error as SMBClientError {
            if case .notFound = error { return nil }
            throw error
        }
        guard !data.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(ReadingPlanRecord.self, from: data)
        } catch {
            NSLog("Bookself: 阅读计划 .bak 损坏：\(error.localizedDescription)")
            return nil
        }
    }

    /// 把无法解析的主文件留一份本机副本（Documents/CorruptSidecars），供人工找回；
    /// 文件名用内容 SHA256 前 8 字节，避免每次同步都堆一份同样的坏文件。
    /// 随后写路径会用 pending 重建服务器主文件，不再永久抛错。
    private static func archiveCorruptReadingPlan(_ data: Data) {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CorruptSidecars", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: data).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("reading-plan-\(digest).json")
        try? data.write(to: url)
        NSLog("Bookself: 阅读计划损坏文件已归档到 \(url.path)")
    }

    /// 计划写锁：SMB 没有 CAS，用「独占创建目录」作为跨设备互斥原语。
    /// 放 `.bookself/` 下，Android / 旧客户端只认 `reading-plan.json`，不会读它。
    var readingPlanLockPath: String {
        Self.join(containerPath, "reading-plan.lock")
    }

    /// 锁目录里的持有者元数据：设备 ID + 进程 ID + 阶段心跳。
    var readingPlanLockOwnerPath: String {
        Self.join(readingPlanLockPath, "owner.json")
    }

    /// 一次写入要走的次数上限：第一次失败通常只是「另一台设备刚插了一笔」，
    /// 重读重合并后第二次就能确认；留第三次覆盖极端交错。
    static let readingPlanWriteAttempts = 3

    /// 本机单调时钟的锁指纹观察已迁到 `ReadingPlanLockObservationStore`（IOS-P0-03）：
    /// 按 `(serverIdentity, readingPlanLockPath)` 落盘累计，跨实例 / 跨重启连续。
    /// 持有锁期间写 owner.json 的心跳序号（每次阶段切换 +1）。
    private var lockHeartbeat = 0

    /// 写阅读计划：拿跨设备写锁 → 重读服务器最新副本并合并（目标 LWW + 每天每设备 max）
    /// → 写一份**可解码**的 `.bak` → temp+rename 主文件（rename 被拒才直接覆盖写）
    /// → **回读主文件并重算 merge 确认**；确认失败就重读重合并，最多 3 次。
    ///
    /// 锁拿不到时**绝不无锁写**：等待超过 `ReadingPlanLockPolicy.waitSeconds` 就抛
    /// `ReadingPlanLockTimeoutError`，调用方保留本机 pending，下一次同步再试。
    ///
    /// 返回服务器上确认过的最终内容：调用方必须用它写本机基线。否则「本机合并的那份」
    /// 可能已落后于服务器（另一台设备刚写进来），下次同步又会把服务器当成无变化。
    @discardableResult
    func saveReadingPlan(_ plan: ReadingPlanRecord) async throws -> ReadingPlanRecord {
        try await ReadingPlanWriteGate.shared.run(key: readingPlanPath) {
            try await self.saveReadingPlanSerialized(plan)
        }
    }

    /// 本进程闸门内的实际写流程：跨设备锁 → 合并 → `.bak` → 主文件 → 回读。
    private func saveReadingPlanSerialized(
        _ plan: ReadingPlanRecord
    ) async throws -> ReadingPlanRecord {
        try await ensureContainer()
        let lease = try await acquireReadingPlanLock()
        do {
            let result = try await performReadingPlanWrite(plan, lease: lease)
            await releaseReadingPlanLock(lease)
            return result
        } catch {
            await releaseReadingPlanLock(lease)
            throw error
        }
    }

    private func performReadingPlanWrite(
        _ plan: ReadingPlanRecord,
        lease: ReadingPlanLockLease
    ) async throws -> ReadingPlanRecord {
        var intended = plan
        for attempt in 0..<Self.readingPlanWriteAttempts {
            // 写前重读服务器最新副本。两次同步之间另一台设备写入的秒数 / 目标修改
            // 必须先并进来，否则这次覆盖会把对方那份直接抹掉（lost update）。
            let snapshot = try await loadReadingPlanSnapshot()
            let latest = snapshot.record
            if snapshot.mainCorrupt {
                NSLog(
                    "Bookself: 阅读计划主文件损坏（第 %d/%d 次），用有效备份/本机内容重建",
                    attempt + 1, Self.readingPlanWriteAttempts
                )
            }
            let output = ReadingPlanWrite.merged(
                intended: intended,
                server: latest,
                now: Date(),
                deviceName: Self.deviceName
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(output)

            // 关键顺序：先保证 `.bak` 是一份**能解码**的完整计划，再碰主文件。
            // 首写 / 主文件坏且没有备份时 `.bak` = 本次要写的内容；这样任何时刻
            // 服务器上都有一份可恢复的计划，不会出现「坏主文件 + 无备份 → 永久抛错」。
            // 读自有效 `.bak`（主文件正在损坏/缺失）时**不覆盖这份唯一可恢复的副本**，
            // 直接修主文件；等主文件恢复后再在后续轮次更新 `.bak`。
            // 写 `.bak` 失败则整次写入失败（主文件原样保留，pending 留在本机）。
            let backupDecision = ReadingPlanBackupPolicy.decide(
                source: snapshot.source, latest: latest, output: output
            )
            if backupDecision.write, let backupRecord = backupDecision.record {
                let backupData = try encoder.encode(backupRecord)
                await heartbeatReadingPlanLock(lease, phase: "backup", attempt: attempt)
                try await writeReadingPlanBackup(backupData)
            } else {
                NSLog("Bookself: 保留现有有效 .bak（主文件待重建），本次不回写备份")
            }

            await heartbeatReadingPlanLock(lease, phase: "main", attempt: attempt)
            try await writeReadingPlanAtomically(data)

            // 等服务器把临时文件 / 删除句柄释放完再回读；Samba 上立刻读偶尔会
            // 读到写前内容，造成一次无谓重试。
            try? await Task.sleep(nanoseconds: 120_000_000)
            await heartbeatReadingPlanLock(lease, phase: "readback", attempt: attempt)
            let readBackSnapshot = try await loadReadingPlanSnapshot()

            // 只接受主文件。读到 `.bak` 说明主文件仍是坏的 / 缺失的：哪怕 `.bak`
            // 恰好等于本次内容也不能算写成功，否则 Android / 旧客户端会一直读到坏主文件。
            if readBackSnapshot.source == .main,
               let readBack = readBackSnapshot.record,
               ReadingPlanWrite.converged(
                   output, readBack: readBack, now: Date(), deviceName: Self.deviceName
               ) {
                // 锁内再做一次短延迟回读：缩小「本机回读之后、释放锁之前」被
                // Android / 旧客户端锁外覆盖的窗口；两次都确认才返回。
                try? await Task.sleep(nanoseconds: 150_000_000)
                await heartbeatReadingPlanLock(lease, phase: "recheck", attempt: attempt)
                let recheckSnapshot = try await loadReadingPlanSnapshot()
                if recheckSnapshot.source == .main,
                   let confirmed = recheckSnapshot.record,
                   ReadingPlanWrite.converged(
                       output, readBack: confirmed, now: Date(), deviceName: Self.deviceName
                   ) {
                    return confirmed
                }
            }
            NSLog(
                "Bookself: 阅读计划回读未确认（第 %d/%d 次，source=%@）：另一台设备同时在改或主文件未落盘",
                attempt + 1, Self.readingPlanWriteAttempts,
                String(describing: readBackSnapshot.source)
            )
            // 保留本次合并结果（含对方刚写进来的秒数）再重试，不能退回原始的 plan。
            intended = output
            if attempt + 1 < Self.readingPlanWriteAttempts {
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
        throw ReadingPlanWriteConflictError(attempts: Self.readingPlanWriteAttempts)
    }

    /// `.bak` 必须是完整可解码的一份：优先 temp+rename，rename 被拒才直接覆盖。
    /// 写失败就重连再试；仍失败则让本次写入失败，主文件保持原样（不能出现
    /// 「主文件已覆盖、备份却是半截」的顺序）。
    private func writeReadingPlanBackup(_ data: Data) async throws {
        let path = readingPlanPath + Self.backupSuffix
        do {
            try await client.writeReplacing(data, to: path)
        } catch {
            NSLog("Bookself: 阅读计划 .bak 写失败，重连后重试：\(error.localizedDescription)")
            // 三态断开（第三轮 P1-N2）：只有 `.clean`（确实干净断开了一条连接）
            // 才允许立即重连；`.none`（传输失败时 manager 已退役为 nil）与
            // `.retiredNow`（断开也失败、连接已退役保活）都保留退避，立即重试
            // 只会被退避挡住。这里直接抛出原错误，绝不为重试绕过退避。
            let drop = await client.disconnect()
            guard drop == .clean else { throw error }
            try await client.writeReplacing(data, to: path)
        }
    }

    /// 主文件写入：优先 temp+rename；Samba 拒绝 rename 覆盖时才直接覆盖写目标
    /// （`writeReplacing` 不会先删目标，避免主文件消失窗口）。调用方已经写好 `.bak`。
    private func writeReadingPlanAtomically(_ data: Data) async throws {
        do {
            try await client.writeReplacing(data, to: readingPlanPath)
        } catch {
            NSLog("Bookself: 阅读计划原子写失败，重连后重试：\(error.localizedDescription)")
            // 三态断开（第三轮 P1-N2）：语义同 `.bak` 写入 —— 只有 `.clean`
            // 才允许立即重连；`.none` / `.retiredNow` 保留退避并直接失败。
            let drop = await client.disconnect()
            guard drop == .clean else { throw error }
            try await client.writeReplacing(data, to: readingPlanPath)
        }
    }

    /// 拿写锁：独占创建目录 + 写 owner.json（PID + 心跳）。最多等 15 秒，指数退避。
    /// 拿不到就抛错，**绝不在无锁状态写服务器**。
    ///
    /// 等待 / 陈旧锁回收的循环在 `ReadingPlanLockAcquireLoop`（IOS-P0-03）里，
    /// 这里只负责「拿到锁之后」的 owner.json 与进程内活跃登记。
    private func acquireReadingPlanLock() async throws -> ReadingPlanLockLease {
        let token = UUID().uuidString
        let deviceID = ReadingPlanLocal.deviceID()
        let processID = ProcessInfo.processInfo.processIdentifier

        let outcome: ReadingPlanLockAcquireOutcome
        do {
            outcome = try await ReadingPlanLockAcquireLoop.run(SMBReadingPlanLockEnvironment(store: self))
        } catch {
            NSLog("Bookself: 阅读计划锁目录创建失败，放弃本次写入：\(error.localizedDescription)")
            throw error
        }
        guard outcome == .acquired else {
            throw ReadingPlanLockTimeoutError(waitedSeconds: ReadingPlanLockPolicy.waitSeconds)
        }

        let lease = ReadingPlanLockLease(token: token, deviceID: deviceID, processID: processID)
        do {
            lockHeartbeat = 0
            try await writeReadingPlanLockOwner(lease, phase: "acquired")
            ReadingPlanLockRegistry.activate(token)
            // 锁已归本进程：观察记录作废（否则下一次拿锁会继承陈旧时长）。
            clearLockObservation()
            return lease
        } catch {
            NSLog("Bookself: 阅读计划锁元数据写入失败，释放本次锁：\(error.localizedDescription)")
            _ = await removeReadingPlanLockArtifacts()
            throw error
        }
    }

    private enum ReadingPlanLockOwnerRead {
        case owner(ReadingPlanLockOwner)
        case absent
        case unreadable(fingerprint: String)
        case failed
    }

    /// 读 owner.json 判断锁是否陈旧。整个判定不引用服务器 mtime：
    ///  - 本进程活跃 token → 不陈旧；
    ///  - 同设备同 PID 但 token 已放弃 → 陈旧（立即回收）；
    ///  - 同设备其他 PID / 其他设备 / 无元数据 → 只有单调时钟持续观察同一指纹
    ///    超过 120 / 300 秒才回收，设备时钟偏差不会误删活锁。
    private func readingPlanLockIsStale(localDeviceID: String, localProcessID: Int32) async -> Bool {
        let read: ReadingPlanLockOwnerRead
        do {
            let data = try await client.data(at: readingPlanLockOwnerPath)
            if data.isEmpty {
                read = .unreadable(fingerprint: "empty")
            } else if let owner = try? JSONDecoder().decode(ReadingPlanLockOwner.self, from: data) {
                read = .owner(owner)
            } else {
                read = .unreadable(fingerprint: "corrupt|\(data.count)")
            }
        } catch let error as SMBClientError {
            if case .notFound = error {
                read = .absent
            } else {
                // 读不到不等于锁已死：网络 / 权限抖动时绝不删别人的锁。
                NSLog("Bookself: 读阅读计划锁元数据失败，按持有中处理：\(error.localizedDescription)")
                read = .failed
            }
        } catch {
            read = .failed
        }

        let owner: ReadingPlanLockOwner?
        let fingerprint: String
        switch read {
        case .owner(let value):
            owner = value
            fingerprint = value.fingerprint
        case .absent:
            owner = nil
            fingerprint = "absent"
        case .unreadable(let value):
            owner = nil
            fingerprint = value
        case .failed:
            return false
        }
        let observed = observedLockSeconds(fingerprint: fingerprint)
        return ReadingPlanLockPolicy.isStale(
            owner: owner,
            localDeviceID: localDeviceID,
            localProcessID: localProcessID,
            activeTokens: ReadingPlanLockRegistry.snapshot(),
            observedSeconds: observed
        )
    }

    /// 供 `SMBReadingPlanLockEnvironment` 调用（同一环境内设备 / PID 固定）。
    fileprivate func isReadingPlanLockStale() async -> Bool {
        await readingPlanLockIsStale(
            localDeviceID: ReadingPlanLocal.deviceID(),
            localProcessID: ProcessInfo.processInfo.processIdentifier
        )
    }

    /// 单调时钟（`systemUptime`）观察时长：同一指纹持续不变多久。
    /// 用系统运行时间而不是 `Date()`，用户改时钟 / 设备与 NAS 有时钟偏差都不影响。
    ///
    /// 记录按 `(serverIdentity, readingPlanLockPath)` 落盘（IOS-P0-03）：自动同步、
    /// 手动「立即同步」（各自一个 `SidecarStore` 实例）和 App 重启之后的观察时长
    /// **连续累计**。旧实现放在实例字段里，重启就归零，陈旧锁永远攒不到回收阈值。
    fileprivate func observedLockSeconds(fingerprint: String) -> TimeInterval {
        ReadingPlanLockObservationStore.observe(
            identity: serverIdentity,
            lockPath: readingPlanLockPath,
            fingerprint: fingerprint
        )
    }

    /// 只在锁目录**确认已不存在**后清空观察记录（IOS-P0-03）。
    fileprivate func clearLockObservation() {
        ReadingPlanLockObservationStore.clear(
            identity: serverIdentity,
            lockPath: readingPlanLockPath
        )
    }

    /// 写持有者元数据：token + 设备 ID + PID + 递增心跳 + 当前阶段。
    private func writeReadingPlanLockOwner(
        _ lease: ReadingPlanLockLease,
        phase: String
    ) async throws {
        lockHeartbeat += 1
        let owner = ReadingPlanLockOwner(
            token: lease.token,
            deviceID: lease.deviceID,
            processID: lease.processID,
            heartbeat: lockHeartbeat,
            phase: phase,
            startedAt: ReadingPlanStamp.format(Date())
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try await client.write(encoder.encode(owner), to: readingPlanLockOwnerPath)
    }

    /// 阶段心跳：失败只记日志，不阻断本次写入。锁目录仍持有；其他设备要连续
    /// 观察同一指纹 300 秒才会回收，远大于写周期 + 60s SMB 传输超时。
    private func heartbeatReadingPlanLock(
        _ lease: ReadingPlanLockLease,
        phase: String,
        attempt: Int
    ) async {
        do {
            try await writeReadingPlanLockOwner(lease, phase: "\(phase)#\(attempt + 1)")
        } catch {
            NSLog("Bookself: 阅读计划锁心跳写入失败（%@）：\(error.localizedDescription)", phase)
        }
    }

    /// 删除锁目录及目录内**全部**子项；返回 true **只在确认目录已不存在**时。
    ///
    /// 具体清理顺序在 `ReadingPlanLockCleanup.removeAll`（可注入假文件系统单测）：
    /// `removeDirectory` 是非递归的，只删 `owner.json` 时 NAS 上的 `.DS_Store` /
    /// `._owner.json` / Samba 残留会让删目录永远失败，而这些 dot 文件又被
    /// `client.list` 过滤掉、列举根本看不到。返回 false 时调用方必须保留观察记录
    /// 并退避重试，不能当「已释放」继续（IOS-P0-03）。
    @discardableResult
    fileprivate func removeReadingPlanLockArtifacts() async -> Bool {
        await ReadingPlanLockCleanup.removeAll(
            lockPath: readingPlanLockPath,
            ownerPath: readingPlanLockOwnerPath,
            using: SMBReadingPlanLockSweeper(store: self)
        )
    }

    private func releaseReadingPlanLock(_ lease: ReadingPlanLockLease) async {
        // 先删锁、最后才撤销活跃标记。反过来的话，另一个并发调用会在删除的
        // await 窗口里看到 token 已不活跃，把锁判成陈旧、删掉并重建，随后本调用
        // 又把新持有者的锁目录删掉 —— 对方就会在没有锁的情况下写计划。
        defer { ReadingPlanLockRegistry.deactivate(lease.token) }
        // 只有确认锁里仍是本次 token 才删，避免误删刚被另一台设备接手的锁。
        if let data = try? await client.data(at: readingPlanLockOwnerPath),
           let owner = try? JSONDecoder().decode(ReadingPlanLockOwner.self, from: data),
           owner.token != lease.token {
            NSLog("Bookself: 阅读计划锁 token 已变化，放弃释放（持有者已接手）")
            return
        }
        await removeReadingPlanLockArtifacts()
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
    ///
    /// `goalOverride`：同步窗口里用户改过目标时传入用户当前值——合并结果的目标作废，
    /// 绝不把用户刚设的目标回退成同步前读到的旧值。
    @MainActor
    static func apply(
        _ plan: ReadingPlanRecord,
        settings: ServerSettings,
        defaults: UserDefaults = .standard,
        goalOverride: Int? = nil
    ) {
        let goal = goalOverride.map(ReadingPlanRecord.normalizedGoal)
            ?? ReadingPlanRecord.normalizedGoal(plan.dailyGoalMinutes)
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
///
/// `String` raw value 只为把状态持久化到本机（`SyncStateLedger`）：枚举语义与
/// 既有 case 完全不变，老代码里的 `.notSynced` / `.upToDate` 比较不受影响。
enum SyncState: String, Equatable, Codable {
    case notSyncable // 不同步：本机书或服务器未配置
    case notSynced   // 尚未同步 / 需要重试（含陈旧放弃）
    case inProgress  // 进行中
    case upToDate    // 已同步
    case pending     // 失败已暂存本机，待重试
    case conflict    // 两端都改，等待用户选择
    case failed      // 硬失败

    /// 书库卡片是否要在进度旁显示同步小图标。
    ///
    /// 「已同步」与「不同步」都算无需提示，成功即隐藏；没有记录的书在拉取后
    /// 被判定为「已对齐」（`.upToDate`），同样不会留下一个假的「未同步」图标。
    var showsRecordSyncIcon: Bool {
        switch self {
        case .upToDate, .notSyncable: return false
        case .notSynced, .inProgress, .pending, .conflict, .failed: return true
        }
    }
}

/// 拉取结束后「本机记录 vs 服务器记录」的一致性判定（纯逻辑，可直接单测）。
///
/// 修的是「全量同步完成，图标还是未同步」：旧实现只对**真正读到并应用**的书
/// 写 `.upToDate`；指纹未变被增量跳过、服务器没有记录的书都保留默认
/// `.notSynced`。现在每本被扫描的书都按实际内容判定：
///
/// - `local == nil, remote == nil`：两边都没有记录，无事可同步 → `.upToDate`
///   （隐藏图标，不留「未同步」噪音）；
/// - `local == nil, remote != nil`：本机没记录、服务器有 → `.upToDate`；
/// - `local != nil, remote == nil`：本机有记录但服务器没有 → `.pending`
///   （这份记录还没推上去）；
/// - 两边都有且 progress / page / updatedAt 一致 → `.upToDate`；
/// - 两边都有但本机 `updatedAt` 更新 → `.pending`（本机有未推送的改动）；
/// - 其余（服务器更新）→ `.upToDate`：服务器优先语义不变，本次拉取已对齐。
/// - 读取失败 → `.failed`（UI 的「同步失败」图标，不是默认未同步）。
enum RecordSyncStateResolver {
    static func state(local: BookRecord?, remote: BookRecord?, readFailed: Bool = false) -> SyncState {
        if readFailed { return .failed }
        guard let remote else {
            return local == nil ? .upToDate : .pending
        }
        guard let local else { return .upToDate }
        if samePosition(local, remote) { return .upToDate }
        return local.updatedAt > remote.updatedAt ? .pending : .upToDate
    }

    /// progress / page / updatedAt 三项都一致才算「同一份阅读位置」。
    /// 进度用与拉取判定一致的 0.0005 容差，时间容差 1ms（编码往返不会丢精度，
    /// 容差只为吸收浮点表示差异）。
    static func samePosition(_ a: BookRecord, _ b: BookRecord) -> Bool {
        abs(a.progress - b.progress) <= 0.0005
            && a.page == b.page
            && abs(a.updatedAt.timeIntervalSince(b.updatedAt)) <= 0.001
    }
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
    /// 显式推送：标量保留调用方（sync planner）已经裁决的值，服务器只做集合并集
    /// （含删除墓碑），**不再用 `updatedAt` 把标量换回服务器旧值**。
    ///
    /// 必须与 `saveRecord` 分开：`saveRecord` 写前会重读远端并按 LWW 选标量，
    /// 另一台设备时钟领先（`remote.updatedAt > 本次 now()`）时会把刚决定的进度
    /// 静默换回旧值——调用方拿到「成功」、基线也推进到新进度，服务器却仍是旧页。
    ///
    /// 默认实现回落到 `saveRecord`，内存 fake 无需重写（与 Android `SidecarRemote` 同构）。
    func saveRecordPreferScalars(_ record: BookRecord) async throws

    /// 探测整记录文件：缺失 / 完整记录 / 空文件墓碑（附 mtime）。
    ///
    /// 默认 `.absent`：内存 fake 没有文件系统，旧行为「缺失可首推」保持不变。
    /// 真实实现必须区分三态——把墓碑当缺失会让已删除的记录被本机旧副本推回去复活。
    func recordTombstone(bookKey: String) async throws -> RecordTombstoneProbe

    /// 写整记录删除墓碑（空文件）。@return true 仅当远端确认写入。
    ///
    /// 默认 false：fake / 只读远端不删。调用方**只能在 true 时**清本机副本，
    /// 否则既没有墓碑、也没有本机唯一一份进度。
    func deleteRecord(bookKey: String) async -> Bool
}

extension SidecarRemote {
    func saveRecordPreferScalars(_ record: BookRecord) async throws {
        try await saveRecord(record)
    }

    func recordTombstone(bookKey: String) async throws -> RecordTombstoneProbe { .absent }

    func deleteRecord(bookKey: String) async -> Bool { false }
}

/// 删除整条阅读记录的纯逻辑（可单测）：先写远端墓碑，**确认成功后才清本机副本**。
///
/// 为什么必须清本机镜像 / pending / baseline：只写墓碑的话，删除前最后一页还留在
/// baseline / pending 里，下一轮同步看到 `remote == nil` 会把它当成「删除后重新读出的
/// 新进度」，在墓碑 mtime 之后覆盖重建——删除等于没删（Android `deleteRecord` 同源）。
///
/// 墓碑写失败时本机副本必须原样保留：否则既没有删除标记，也丢了唯一一份进度。
enum RecordDeletionCore {
    @discardableResult
    static func delete(
        bookKey: String,
        remote: any SidecarRemote,
        meta: any SyncMetaStore
    ) async -> Bool {
        guard await remote.deleteRecord(bookKey: bookKey) else {
            NSLog("Bookself: 删除阅读记录：远端墓碑写入失败，本机副本保留：\(bookKey)")
            return false
        }
        meta.clearPending(bookKey)
        meta.clearBaseline(bookKey)
        return true
    }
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
    /// 本机这条记录没有任何可保留的内容（无标量、无集合），服务器也没有记录：
    /// 不推送空记录，直接判「不可同步」（P2-1'）。
    case notSyncable(reason: String)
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

    /// 手动「同步阅读记录」的底稿优先级：本机待重试 → 上次成功同步的基线。
    ///
    /// 关键：**不能先读服务器**。旧实现用服务器记录当 local，planner 看到
    /// `local == remote` 就会判「本机没改过」→ `upToDate`，随后 `commitSynced`
    /// 把 pending（刚读到第五章的那份）清掉：服务器仍是旧进度，重开书自然回到旧页。
    /// 先取 pending / baseline 才能让三方合并区分「本机改了」与「服务器改了」。
    ///
    /// 两者都没有时返回 nil，由 `syncNow` 读服务器（先读会让上面的误判重新出现）。
    /// 早先这里还有一个永远传 nil 的 `remote` 参数，第三分支不可达、测试也无法区分，
    /// 已删除（P2-3）。
    static func manualSyncLocal(
        pending: BookRecord?,
        baseline: BookRecord?
    ) -> BookRecord? {
        pending ?? baseline
    }

    /// 手动「同步阅读记录」的底稿：在 pending → baseline 快照之上并入**本机书库里
    /// 已经领先的未读完进度**（P0-1）。
    ///
    /// 服务器书在阅读中只写 `library.progress`、通常没有 pending；若直接拿旧 baseline
    /// 当底稿，planner 看到 `local == remote == base` 会返回 `.upToDate(base)`，随后
    /// `RecordSyncUI.applySynced` 把书库进度改回旧 baseline（真实 71%→66%）。这里把
    /// 领先的书库标量当作本机改动：planner 判 `localChanged` 并 push 上去，既不回退
    /// 卡片，也让用户真正读到进度同步到服务器。
    ///
    /// 只抬未读完且未取消的记录；已读完（1.0）由完成状态通道处理，取消 pending 的
    /// 0 进度不能被旧书库值覆盖。
    static func manualSyncLocal(
        pending: BookRecord?,
        baseline: BookRecord?,
        libraryProgress: Double,
        libraryIsFinished: Bool,
        libraryPage: Int? = nil,
        libraryLocator: String? = nil,
        libraryLastOpened: Date? = nil,
        now: Date = Date()
    ) -> BookRecord? {
        guard let snapshot = manualSyncLocal(pending: pending, baseline: baseline) else {
            return nil
        }
        return adoptingLeadingLibraryProgress(
            snapshot,
            libraryProgress: libraryProgress,
            libraryIsFinished: libraryIsFinished,
            libraryPage: libraryPage,
            libraryLocator: libraryLocator,
            libraryLastOpened: libraryLastOpened,
            now: now
        )
    }

    /// 把本机书库领先的未读完成进度并进记录底稿（P0-1 / P1-3 共用的方向保护）。
    /// 取消事实（`cancelled`）与已读完状态绝不被旧书库进度覆盖。
    ///
    /// P1-1：抬 `progress` 时必须同步抬 `updatedAt`。无 pending / 无 baseline 的 seed
    /// 分支走 `plan(local:remote:base:nil)`，该分支只按 `isBodyNewer`（仅比
    /// `updatedAt`）选标量；时间相同会选中 remote → `.pull(remote)` → 领先进度回退。
    ///
    /// P1-2（口径）：进度抬到书库当前位置时，旧 `page` / `locator` 指向的是被抬升前
    /// 的旧位置，不能一起留在记录里。调用方提供 `libraryPage` / `libraryLocator` 就
    /// 晋升；提供不了就清空（`locator = nil`、`page = nil`），让其它设备按进度兜底
    /// 恢复，而不是按旧锚点落回旧页。
    ///
    /// 若调用方提供了本机 `libraryLastOpened`，且记录本身的 `updatedAt` 严格晚于
    /// `libraryLastOpened`（整秒），说明记录来自更晚的阅读事件（例如另一台设备从 99%
    /// 回退/重读到 13%），绝不能把陈旧的本机 99% 当成“领先改动”写回服务器。
    static func adoptingLeadingLibraryProgress(
        _ record: BookRecord,
        libraryProgress: Double,
        libraryIsFinished: Bool,
        libraryPage: Int? = nil,
        libraryLocator: String? = nil,
        libraryLastOpened: Date? = nil,
        now: Date = Date()
    ) -> BookRecord {
        guard !libraryIsFinished, record.cancelled != true, libraryProgress.isFinite else { return record }
        let clamped = min(max(libraryProgress, 0), 1)
        guard clamped > 0, clamped < 1 else { return record }
        let current = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        guard clamped > current + 1e-9 else { return record }
        if let libraryLastOpened,
           SidecarStore.stateEventOrder(record.updatedAt, versus: libraryLastOpened) == .later {
            return record
        }
        var updated = record
        updated.progress = clamped
        // 必须严格晚于记录原时间，保证 base == nil 时 isBodyNewer 选本机标量。
        updated.updatedAt = max(now, record.updatedAt.addingTimeInterval(0.001))
        if let libraryPage, libraryPage > 0 {
            updated.page = libraryPage
        } else {
            updated.page = nil
        }
        if let libraryLocator, !libraryLocator.isEmpty {
            updated.locator = libraryLocator
        } else {
            updated.locator = nil
        }
        return updated
    }

    /// 本机完全没有快照时读到的服务器记录，能不能当底稿？
    ///
    /// 没有记录（nil）或「无标量且无集合」的空记录才返回 nil：`syncNow` 据此提示
    /// 「没有可同步的阅读记录」，而不是凭空构造一条空记录 push 到服务器（P2-6）。
    /// 无标量但有书签 / 笔记 / 标注的记录是**有效**记录：它现在已经能显示在打开的书里
    /// （P2-新），手动同步必须能把它记成 baseline，否则弹错误提示（P2-2'）。
    static func manualSyncRemoteSeed(_ remote: BookRecord?) -> BookRecord? {
        guard let remote else { return nil }
        if BookRecordSyncer.isScalarless(remote), BookRecordSyncer.hasNoCollections(remote) {
            return nil
        }
        return remote
    }

    static func plan(local: BookRecord, remote: BookRecord?, base: BookRecord?) -> SyncPlan {
        guard let remote else {
            // 本机这条记录本身是空毒记录（老版本遗留的空 baseline / 空 pending）：推上去
            // 只会污染服务器，让其它设备打开这本书时把空标量当权威、清掉有效进度
            //（P1-2 的源头）。没有内容可保留就不推（P2-1'）。
            if BookRecordSyncer.isScalarless(local), BookRecordSyncer.hasNoCollections(local) {
                return .notSyncable(reason: "本机这条阅读记录没有进度，也没有书签 / 标注，不需要同步。")
            }
            return .push(local)
        }

        // ── 取消事实不可被 `.pull` 覆盖（复审 4 P1-1）────────────────────────
        // `recordForSave` 的取消短路只保护直写；阅读记录的主保存路径走
        // `plan → saveRecordPreferScalars`，这里没有裁决。服务器上一条更早写出、
        // 但所在设备时钟更快（或延迟推送）的旧 1.0 会让 `isBodyNewer` 判远端新 →
        // `.pull(remote)` → `commitSynced` 清掉取消 pending，取消事实从记录层消失。
        // 与 `recordForSave` 同构：本机是取消事实、服务器不是，且服务器没有更晚的
        // 完成事件（取消后真的重新读完）时，标量取本机，集合仍按并集。
        if local.isCancelFact, let localCancelAt = local.finishedChangedAt,
           !remote.isCancelFact,
           remote.finishedChangedAt.map({ !SidecarStore.finishBeatsCancel($0, cancelAt: localCancelAt) }) ?? true {
            return .push(SidecarStore.merged(local: remote, remote: local))
        }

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
        // 完成状态事件时间属于标量：标量取谁，它就跟谁走；否则一次合并会把
        // 「用户真正读完 / 取消的时刻」换成另一端的写入时刻（P1-2）。
        record.finishedChangedAt = scalars.finishedChangedAt
        // 「取消已读完」事实同样属于标量：合并 / 打开书重写 pending 时不能丢，
        // 否则 0 进度的取消记录又会退化成空记录（复审阻断 A）。
        record.cancelled = scalars.cancelled
        if !scalars.deviceName.isEmpty { record.deviceName = scalars.deviceName }
        return record
    }

    static func scalarDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        abs(a.progress - b.progress) > 1e-9 ||
            a.page != b.page ||
            (a.locator ?? "") != (b.locator ?? "") ||
            a.finishedChangedAt != b.finishedChangedAt ||
            a.cancelled != b.cancelled
    }

    static func collectionsEqual(_ a: BookRecord, _ b: BookRecord) -> Bool {
        func sorted<T: Identifiable & Equatable>(_ items: [T]) -> [T] where T.ID == UUID {
            items.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        let deletionsA = a.allDeletions.map { "\($0.kind.rawValue)#\($0.id.uuidString)#\($0.deletedAt.timeIntervalSince1970)" }
            .sorted()
        let deletionsB = b.allDeletions.map { "\($0.kind.rawValue)#\($0.id.uuidString)#\($0.deletedAt.timeIntervalSince1970)" }
            .sorted()
        let pdfDeletionsA = a.allPDFMarkDeletions.map { $0.lowercased() }.sorted()
        let pdfDeletionsB = b.allPDFMarkDeletions.map { $0.lowercased() }.sorted()
        return sorted(a.bookmarks) == sorted(b.bookmarks)
            && sorted(a.notes) == sorted(b.notes)
            && sorted(a.highlights) == sorted(b.highlights)
            && sorted(a.pdfMarks ?? []) == sorted(b.pdfMarks ?? [])
            && deletionsA == deletionsB
            && pdfDeletionsA == pdfDeletionsB
    }

    static func bodyDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        scalarDiffers(a, b) || !collectionsEqual(a, b)
    }

    static func sameBody(_ a: BookRecord, _ b: BookRecord) -> Bool { !bodyDiffers(a, b) }

    static func isBodyNewer(_ candidate: BookRecord, _ reference: BookRecord) -> Bool {
        candidate.updatedAt > reference.updatedAt
    }
}

/// 按 key 串行执行异步任务的链。协调器用它把「阅读器保存 / 手动同步 / 重试 /
/// 打开书读记录」排到同一本书的同一条队列上（与 Android `RecordSyncCoordinator`
/// 的 per-key 串行链同构）。
///
/// 关键契约：`enqueue` 在**返回前**同步登记新的链尾，调用方不需要等任务开跑，
/// 下一个任务就一定排在它后面。旧实现把登记放在外层 `Task` 里，退出保存尚未登记时
/// 手动同步可能先跑，拿旧服务器记录报「已同步」——竞态就是这样回来的。
@MainActor
final class SerialTaskChain {
    private var tails: [String: Task<Void, Never>] = [:]

    @discardableResult
    func enqueue<T>(key: String, work: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = tails[key]
        let task = Task { @MainActor () -> T in
            _ = await previous?.value
            return await work()
        }
        // 链尾只记录「上一个任务什么时候彻底结束」，下一个调用 await 它即可。
        tails[key] = Task { @MainActor in _ = await task.value }
        return task
    }

    /// 抛错版本：错误原样带回调用方（打开书读记录要区分「离线」与「服务器没有记录」）。
    @discardableResult
    func enqueueThrowing<T>(
        key: String,
        work: @escaping @MainActor () async throws -> T
    ) -> Task<T, Error> {
        let previous = tails[key]
        let task = Task { @MainActor () throws -> T in
            _ = await previous?.value
            return try await work()
        }
        tails[key] = Task { @MainActor in _ = try? await task.value }
        return task
    }

    /// 只在服务器身份变化时调用；同一身份下清链会让新旧任务并行做 load→save。
    func reset() { tails = [:] }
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

    /// 墓碑压制时返回的固定原因（任务契约要求 `.notSyncable("记录已删除")`）。
    static let tombstoneSuppressedReason = "记录已删除"

    /// 墓碑「一次性压制」判据：本机**内容时间**是否晚于墓碑 mtime + 容忍窗口。
    ///
    /// 必须在 `execute` 把 `updatedAt` 改成「写入时刻（now）」之前判断：pending 的
    /// `updatedAt` 是用户最后一次读这份内容的时间，也是区分「删除前旧副本」与
    /// 「删除后重新阅读」的唯一证据；用 now() 比会把所有旧副本都判成新内容。
    /// mtime 不可用 → false（保守压制：没有证据就不复活删除）。
    static func allowsTombstoneRebuild(_ record: BookRecord, tombstoneAt: Date?) -> Bool {
        guard let tombstoneAt else { return false }
        return record.updatedAt > tombstoneAt.addingTimeInterval(tombstoneRebuildTolerance)
    }

    /// 远端墓碑探测（只在 `remoteNow == nil` 的 push 决策点调用）。
    ///
    /// 探测报错 → 保守压制：读不到墓碑状态时继续写远端，可能把另一台设备刚删除的
    /// 记录用本机旧副本复活。返回 nil 表示压制。
    private func tombstoneProbe(_ bookKey: String) async -> RecordTombstoneProbe? {
        do {
            return try await remote.recordTombstone(bookKey: bookKey)
        } catch {
            NSLog("Bookself: 墓碑探测失败，保守压制本次推送（不复活删除）：\(bookKey) \(error.localizedDescription)")
            return nil
        }
    }

    private func execute(_ bookKey: String, _ plan: SyncPlan, _ remoteNow: BookRecord?) async -> SyncOutcome {
        switch plan {
        case .upToDate(let record), .pull(let record):
            return commitSynced(bookKey, record, wroteRemote: false)

        case .push(let record):
            var toWrite = Self.cleanedForWrite(record)
            // 墓碑闸门：`loadRecord` 对「文件缺失」与「空文件墓碑」都返回 nil，planner
            // 对 remote == nil 一律 Push，guardedSave 也因读不到记录而放行——所有推送
            // 路径（阅读器保存 / 手动同步 / pending 重放）都会把已删除的记录推回去复活。
            // 只认墓碑空文件：缺失文件 `.absent` 仍按首推（新书不能一律当墓碑）。
            if remoteNow == nil {
                guard let probe = await tombstoneProbe(bookKey) else {
                    remember(bookKey, .notSyncable)
                    return .notSyncable(reason: Self.tombstoneSuppressedReason)
                }
                if case .tombstone(let modifiedAt) = probe {
                    guard Self.allowsTombstoneRebuild(toWrite, tombstoneAt: modifiedAt) else {
                        NSLog("Bookself: 服务器上这本书的记录已删除（墓碑），本机副本不晚于墓碑 mtime，本次不推送：\(bookKey)")
                        // 不写远端、不 commitSynced、不推进 baseline；pending 原样保留，
                        // 下次用户真的读到更晚的进度时再按 mtime 放行重建。
                        remember(bookKey, .notSyncable)
                        return .notSyncable(reason: Self.tombstoneSuppressedReason)
                    }
                    NSLog("Bookself: 本机进度晚于墓碑 mtime（删除后重新阅读），允许覆盖重建：\(bookKey)")
                }
            }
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

        case .notSyncable(let reason):
            remember(bookKey, .notSyncable)
            return .notSyncable(reason: reason)
        }
    }

    private func commitSynced(_ bookKey: String, _ record: BookRecord, wroteRemote: Bool) -> SyncOutcome {
        if !meta.writeBaseline(bookKey, record) {
            // 基线没落盘不影响本次返回（内存里的同步结果仍然有效），但下一次同步会
            // 以旧基线做三方判断；磁盘满 / 目录不可写时至少要在日志里留下痕迹（P2-5）。
            NSLog("Bookself: 同步基线写入失败（磁盘不可写？）：\(bookKey)")
        }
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
            // 显式推送：标量已由 planner 裁决，只让服务端并集合（P2-2）。否则跨设备
            // 时钟偏差会让服务端按 updatedAt 把这份刚决定的进度换回旧值
            //（「保存成功」但服务器进度没变）。
            try await remote.saveRecordPreferScalars(record)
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
    ///
    /// **例外：取消已读完事实**。真实 186 本取消后进度就是 0、page/locator 都是 nil，
    /// 但它带着 `cancelled` 标记与取消事件时间，是一条有语义的持久记录：把它判成
    /// 空记录会被 syncer / retry 直接清掉，取消就丢了（复审阻断 A）。
    static func isScalarless(_ record: BookRecord) -> Bool {
        guard !record.isCancelFact else { return false }
        return record.progress == 0 && record.page == nil && record.locator == nil
    }

    /// 完全没有集合内容（书签 / 笔记 / 标注 / PDF 划线 / 墓碑）。与 `isScalarless`
    /// 一起判断「这条记录没有任何可保留的东西」。
    static func hasNoCollections(_ record: BookRecord) -> Bool {
        record.bookmarks.isEmpty && record.notes.isEmpty &&
            record.highlights.isEmpty && record.allDeletions.isEmpty &&
            (record.pdfMarks ?? []).isEmpty && (record.pdfMarkDeletions ?? []).isEmpty
    }

    private func isEmptyBody(_ record: BookRecord) -> Bool {
        record.progress == 0 &&
            record.page == nil &&
            record.locator == nil &&
            record.bookmarks.isEmpty &&
            record.notes.isEmpty &&
            record.highlights.isEmpty &&
            record.allDeletions.isEmpty &&
            (record.pdfMarks ?? []).isEmpty &&
            (record.pdfMarkDeletions ?? []).isEmpty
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
        if let raw = record.pdfMarkDeletions {
            let normalized = Array(Set(raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty })).sorted()
            record.pdfMarkDeletions = normalized.isEmpty ? nil : normalized
            if let marks = record.pdfMarks {
                let deleted = Set(normalized)
                record.pdfMarks = marks.filter { !deleted.contains($0.id.uuidString.lowercased()) }
            }
        }
        return record
    }

    private enum SaveResult {
        case ok
        case stale(BookRecord?)
        case failure(Error)
    }
}

