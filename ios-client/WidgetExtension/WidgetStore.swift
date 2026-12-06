import CoreFoundation
import CoreText
import Foundation

/// Lightweight App Group state access for widgets and their intents.
enum WidgetStore {
    static let configChangedNotification = "io.flyxmesh.ios.configChanged"
    static let defaultAppGroup = "group.io.flyxmesh.ios"

    struct Snapshot: Decodable {
        enum State: String, Decodable { case stopped, starting, running, stopping, failed }
        struct Sample: Decodable {
            let date: Date
            let uploadedBytes: Int64
            let downloadedBytes: Int64
        }

        struct Totals: Decodable {
            let uploadedBytes: Int64
            let downloadedBytes: Int64
        }

        let startedAt: Date?
        let updatedAt: Date?
        let totals: Totals?
        let state: State
        let engine: String
        let mode: String
        let activeNodeName: String?
        let activeFeedID: String?
        let samples: [Sample]

        /// Tunnel heartbeat updates `tunnel.json` every second while active.
        /// Treat an active state without a recent heartbeat as stopped so widgets never stick on "已连接".
        static let staleInterval: TimeInterval = 45

        func effectiveState(at now: Date = .now) -> State {
            switch state {
            case .running, .starting, .stopping:
                if let updatedAt, now.timeIntervalSince(updatedAt) > Self.staleInterval {
                    return .stopped
                }
                return state
            case .stopped, .failed:
                return state
            }
        }
    }

    struct Config: Decodable {
        struct Profile: Decodable {
            let id: String
            let name: String
            let feed: String
            let source: String?
            let protocolName: String?

            enum CodingKeys: String, CodingKey {
                case id, name, feed, source
                case protocolName = "protocol"
            }
        }

        struct Meta: Decodable {
            let uploadBytes: Int64?
            let downloadBytes: Int64?
            let totalBytes: Int64?

            enum CodingKeys: String, CodingKey {
                case uploadBytes = "upload_bytes"
                case downloadBytes = "download_bytes"
                case totalBytes = "total_bytes"
            }
        }

        struct Group: Decodable {
            let name: String
            let type: String
            let current: String?
            let members: [String]
        }

        struct Feed: Decodable {
            let id: String
            let name: String
            let kind: String
            let meta: Meta?
            let defaultTarget: String?
            let groups: [Group]?
            let clashGroups: [Group]?

            enum CodingKeys: String, CodingKey {
                case id, name, kind, groups
                case meta = "subscription"
                case clashGroups = "clash_groups"
                case defaultTarget = "default_target"
            }
        }

        var engine: String = "https"
        var mode: String = "rule"
        var active: String = ""
        var activeFeedID: String?
        var groupSelections: [String: String]?
        var profiles: [Profile] = []
        var feeds: [Feed] = []

        var activeProfile: Profile? {
            let candidates = profiles.filter { $0.feed == (activeFeedID ?? "") }
            return candidates.first { $0.id == active }
        }

        var activeFeed: Feed? { feeds.first { $0.id == activeFeedID } }

        var activeNodeName: String? {
            guard let feed = activeFeed, engine == "mihomo" || engine == "singbox" else { return activeProfile?.name }
            let groups: [Group]
            if engine == "mihomo" {
                groups = feed.clashGroups ?? (["clash", "singbox"].contains(feed.kind) ? feed.groups ?? [] : [])
            } else {
                let hasNativeNodes = profiles.contains { $0.feed == feed.id && $0.source == "singbox" }
                groups = feed.kind == "flyx" && !hasNativeNodes ? feed.clashGroups ?? feed.groups ?? [] : feed.groups ?? []
            }
            let selectors = groups.filter { $0.type == "selector" }
            let primary = ["代理", "节点选择", "PROXY", feed.defaultTarget].compactMap { $0 }
                .lazy.compactMap { name in selectors.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }.first
                ?? selectors.first ?? groups.first { $0.type != "direct" }
            var group = primary
            var visited = Set<String>()
            while let current = group, visited.insert(current.name).inserted {
                if current.type == "direct" { return "DIRECT" }
                let picked = groupSelections?[current.name].flatMap { current.members.contains($0) ? $0 : nil }
                guard let member = picked ?? current.current ?? (current.type == "selector" ? current.members.first : nil)
                else { return current.name }
                group = groups.first { $0.name == member }
                if group == nil { return member }
            }
            return primary?.name ?? activeProfile?.name
        }
    }

    static func load() -> (Snapshot?, Config) {
        guard let dir = sharedDirectory() else { return (nil, Config()) }
        let decoder = JSONDecoder()
        let snapshot = (try? Data(contentsOf: dir.appendingPathComponent("tunnel.json")))
            .flatMap { try? decoder.decode(Snapshot.self, from: $0) }
        let config = (try? Data(contentsOf: dir.appendingPathComponent("config.json")))
            .flatMap { try? decoder.decode(Config.self, from: $0) } ?? Config()
        return (snapshot, config)
    }

    @discardableResult
    static func updateMode(_ mode: String) -> String? {
        guard ["rule", "global", "direct"].contains(mode) else { return nil }
        return changeMode { _ in mode }
    }

    @discardableResult
    static func cycleMode() -> String? {
        changeMode { current in
            switch current {
            case "rule": "global"
            case "global": "direct"
            default: "rule"
            }
        }
    }

    private static func changeMode(_ select: (String) -> String) -> String? {
        guard let directory = sharedDirectory() else { return nil }
        let configURL = directory.appendingPathComponent("config.json")
        let snapshotURL = directory.appendingPathComponent("tunnel.json")
        let mode = try? SharedStateLock.withLock(in: directory) {
            var config = try readObject(configURL)
            let mode = select(config["mode"] as? String ?? "rule")
            config["mode"] = mode
            try writeObject(config, to: configURL)
            if var snapshot = try? readObject(snapshotURL) {
                snapshot["mode"] = mode
                try? writeObject(snapshot, to: snapshotURL)
            }
            return mode
        }
        if mode != nil {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(configChangedNotification as CFString), nil, nil, true)
        }
        return mode
    }

    static func markStopped() {
        guard let directory = sharedDirectory() else { return }
        let snapshotURL = directory.appendingPathComponent("tunnel.json")
        _ = try? SharedStateLock.withLock(in: directory) {
            guard var snapshot = try? readObject(snapshotURL) else { return }
            let state = snapshot["state"] as? String
            guard state != "stopped", state != "failed" else { return }
            snapshot["state"] = "stopped"
            snapshot.removeValue(forKey: "startedAt")
            snapshot.removeValue(forKey: "localProxyPort")
            snapshot["samples"] = []
            snapshot["updatedAt"] = Date().timeIntervalSinceReferenceDate
            try? writeObject(snapshot, to: snapshotURL)
        }
    }

    private static func readObject(_ url: URL) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    private static func writeObject(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func flaggedNodeName(_ name: String) -> String {
        let label = name.filter { !isFlag($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
        let flag = safeFlag(nodeFlag(name))
        return label.isEmpty ? flag : "\(flag) \(label)"
    }

    private static let supportsTaiwanFlag: Bool = {
        if Locale.current.region?.identifier.uppercased() == "CN" { return false }
        func glyph(_ emoji: String) -> CGGlyph? {
            let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
            let attr = NSAttributedString(string: emoji, attributes: [.font: font])
            let line = CTLineCreateWithAttributedString(attr)
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count == 1,
                  let run = runs.first, CTRunGetGlyphCount(run) == 1 else { return nil }
            var glyph: CGGlyph = 0
            CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
            return glyph
        }
        guard let tw = glyph("🇹🇼"), tw != 0 else { return false }
        return tw != glyph("🇽🇽")
    }()

    private static func safeFlag(_ flag: String) -> String {
        (flag == "🇹🇼" && !supportsTaiwanFlag) ? "🌐" : flag
    }

    static func nodeFlag(_ name: String) -> String {
        if let existing = name.first(where: isFlag) { return String(existing) }
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "DIRECT", "直连": return "🎯"
        case "REJECT", "REJECT-DROP", "拒绝": return "🚫"
        default: return regionFlag(name)
        }
    }

    private static func isFlag(_ character: Character) -> Bool {
        character.unicodeScalars.count == 2 &&
            character.unicodeScalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
    }

    private static func regionFlag(_ name: String) -> String {
        let text = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        let words = text.utf8.split { !(97...122).contains($0) }.map { String(decoding: $0, as: UTF8.self) }
        let phrase = " " + words.joined(separator: " ") + " "
        let namedRegion = regions.first { region in
            region.chinese.split(separator: "|").contains { text.contains($0) }
                || region.english.split(separator: "|").contains { phrase.contains(" \($0) ") }
        }?.code
        let token = words.lazy.map { regionAliases[$0] ?? $0.uppercased() }.first(where: regionCodes.contains)
        if let code = namedRegion ?? token {
            return String(String.UnicodeScalarView(code.utf8.compactMap { Unicode.Scalar(0x1F1E6 + Int($0) - 65) }))
        }
        if name.range(of: #"(?<![\p{L}])港(?=原生|家宽|中转|专线|节点|[^\p{L}]|$)"#, options: .regularExpression) != nil {
            return "🇭🇰"
        }
        return "🌐"
    }

    // The widget is a separate lightweight target and reads node names directly from App Group state.
    private static let regions: [(code: String, chinese: String, english: String)] = [
        ("HK", "香港", "hong kong|hongkong"),
        ("SG", "新加坡|狮城|獅城", "singapore"),
        ("US", "美国|美國|美西|美东|美東|洛杉矶|圣何塞|硅谷|西雅图|纽约|达拉斯|芝加哥|凤凰城|旧金山",
         "united states|america|los angeles|san jose|silicon valley|seattle|new york|dallas|chicago|phoenix|san francisco"),
        ("JP", "日本|东京|東京|大阪", "japan|tokyo|osaka"),
        ("TW", "台湾|台灣|臺灣|台北|臺北|高雄|新北", "taiwan|taipei|kaohsiung"),
        ("KR", "韩国|韓國|首尔", "korea|seoul"),
        ("GB", "英国|英國|伦敦", "united kingdom|britain|london"),
        ("DE", "德国|德國|法兰克福", "germany|frankfurt"),
        ("FR", "法国|法國|巴黎", "france|paris"),
        ("NL", "荷兰|荷蘭|阿姆斯特丹", "netherlands|amsterdam"),
        ("CA", "加拿大|多伦多|温哥华", "canada|toronto|vancouver"),
        ("AU", "澳大利亚|澳洲|悉尼", "australia|sydney"),
        ("ID", "印度尼西亚|印尼|雅加达", "indonesia|jakarta"),
        ("IN", "印度|孟买", "india|mumbai"),
        ("RU", "俄罗斯|莫斯科", "russia|moscow"),
        ("TR", "土耳其|伊斯坦布尔", "turkey|istanbul"),
        ("AR", "阿根廷", "argentina"),
        ("BR", "巴西|圣保罗", "brazil|sao paulo"),
        ("MY", "马来西亚|吉隆坡", "malaysia|kuala lumpur"),
        ("TH", "泰国|曼谷", "thailand|bangkok"),
        ("VN", "越南", "vietnam"),
        ("PH", "菲律宾", "philippines"),
        ("CH", "瑞士|苏黎世", "switzerland|zurich"),
        ("SE", "瑞典|斯德哥尔摩", "sweden|stockholm"),
        ("FI", "芬兰|赫尔辛基", "finland|helsinki"),
        ("PL", "波兰", "poland|warsaw"),
        ("IT", "意大利|米兰", "italy|milan"),
        ("ES", "西班牙", "spain|madrid"),
        ("IE", "爱尔兰", "ireland|dublin"),
        ("AE", "阿联酋|迪拜", "united arab emirates|dubai"),
        ("IL", "以色列", "israel"),
        ("ZA", "南非", "south africa"),
        ("MO", "澳门|澳門", "macau|macao"),
        ("CN", "中国|中國|大陆|北京|上海|广州|深圳", "china|beijing|shanghai|guangzhou|shenzhen")
    ]

    private static let regionCodes = Set(regions.map { $0.code })
    private static let regionAliases = ["uk": "GB", "usa": "US", "uae": "AE"]

    static func engineShortTitle(_ raw: String) -> String {
        switch raw {
        case "https": return "HTTPS"
        case "mihomo": return "Mihomo"
        case "singbox": return "sing-box"
        case "xray": return "Xray"
        default: return raw
        }
    }

    static func modeTitle(_ raw: String) -> String {
        switch raw {
        case "global": return "全局"
        case "direct": return "直连"
        default: return "规则"
        }
    }

    private static func sharedDirectory() -> URL? {
        let files = FileManager.default
        for group in candidateAppGroups() {
            if let container = files.containerURL(forSecurityApplicationGroupIdentifier: group) {
                return container.appendingPathComponent("FlyxMesh", isDirectory: true)
            }
        }
        return try? files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("FlyxMesh", isDirectory: true)
    }

    private static func candidateAppGroups(bundle: Bundle = .main) -> [String] {
        let bundleURL = bundle.bundleURL
        let isExtension = bundleURL.pathExtension == "appex"
        let hostURL = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let host = isExtension && hostURL.pathExtension == "app" ? Bundle(url: hostURL) : nil

        var candidates = ([bundle] + [host].compactMap { $0 }).flatMap { source -> [String] in
            guard let url = source.url(forResource: "embedded", withExtension: "mobileprovision"),
                  let data = try? Data(contentsOf: url) else { return [] }
            return parseProvisioningAppGroups(from: data)
        }
        if let identifier = host?.bundleIdentifier ?? bundle.bundleIdentifier {
            let base = isExtension && host == nil && identifier.hasSuffix(".widget")
                ? String(identifier.dropLast(".widget".count)) : identifier
            candidates.append("group.\(base)")
        }
        candidates.append(defaultAppGroup)
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private static func parseProvisioningAppGroups(from data: Data) -> [String] {
        guard let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.upperBound..<data.endIndex),
              let profile = (try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound), options: [], format: nil
              )) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }
}
