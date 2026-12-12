import Foundation

public enum SubscriptionFormat: String, Codable, CaseIterable, Sendable {
    case pxlocal, singbox, clash, base64

    var userAgent: String {
        switch self {
        case .pxlocal: return "PxLocal/1"
        case .singbox: return "FlyxMesh/1 sing-box/1.14.7"
        case .clash, .base64: return "FlyxMesh/1 Mihomo"
        }
    }

    var limit: Int { self == .pxlocal ? 2 << 20 : 8 << 20 }
}

public struct SubscriptionImport: Equatable, Sendable {
    public var feed: SubscriptionFeed
    public var profiles: [ProxyProfile]
    public var bodies: [SubscriptionFormat: Data]
    public var formatErrors: [SubscriptionFormat: String]

    public func saveBodies(to store: SharedStore) throws {
        for (format, body) in bodies {
            try store.saveFeedBody(body, feedID: feed.id, format: format)
        }
    }

    private var warning: String? {
        guard !formatErrors.isEmpty else { return nil }
        return SubscriptionFormat.allCases.compactMap { formatErrors[$0] }.joined(separator: "；")
    }

    private func lostVariant(_ existing: SubscriptionFeed, previous: [ProxyProfile], store: SharedStore?) -> Bool {
        guard !formatErrors.isEmpty else { return false }
        if profiles.isEmpty && !previous.isEmpty { return true }
        let sources = Set(previous.map(\.source))
        return formatErrors.keys.contains { format in
            if store?.hasFeedBody(feedID: existing.id, format: format) == true { return true }
            switch format {
            case .pxlocal: return true
            case .base64: return sources.contains("xray") || sources.contains("share")
            case .clash: return sources.contains("clash") || existing.clashGroups != nil
            case .singbox: return sources.contains("singbox") || !existing.groups.isEmpty
            }
        }
    }

    /// Applies a successful sync while retaining the feed's ID, custom rules, and user-set IP pins.
    /// A false result updates only the failure state. Keep the previous bodies and running session.
    @discardableResult
    public func apply(to config: inout AppConfig, now: Date = Date(), activateIfNeeded: Bool = true,
                      store: SharedStore? = nil) -> Bool {
        let index = config.feeds.firstIndex { $0.id == feed.id }
        let previous = config.profiles.filter { $0.feed == feed.id }
        if let index, let warning, lostVariant(config.feeds[index], previous: previous, store: store) {
            config.feeds[index].attemptedAt = now
            config.feeds[index].syncError = warning + "，已保留上次成功的订阅"
            return false
        }
        let before = config.activeFeedID == feed.id ? config.displayedNodeName : nil
        var updated = feed
        if let index {
            updated.autoSync = config.feeds[index].autoSync
            updated.excludeKeywords = config.feeds[index].excludeKeywords
            updated.disabledFeedRules = config.feeds[index].disabledFeedRules
        }
        updated.syncedAt = now
        updated.attemptedAt = now
        updated.syncError = warning

        let previousActive = previous.first { $0.id == config.active }
        let nodes = profiles.map { input in
            var profile = input
            let matches = previous.filter { $0.name == input.name && $0.host == input.host &&
                $0.port == input.port && $0.sni == input.sni && $0.protocolName == input.protocolName }
            let sameSource = matches.filter { $0.source == input.source }
            let match = previous.first { $0.id == input.id } ?? (sameSource.count == 1 ? sameSource.first : nil)
                ?? (matches.count == 1 && matches.first?.source == "share" ? matches.first : nil)
            if let match {
                if !match.upstreamIP.isEmpty { profile.upstreamIP = match.upstreamIP }
                if match.id == previousActive?.id, profile.isCompatible(with: config.engine) { config.active = profile.id }
            }
            return profile
        }
        config.profiles.removeAll { $0.feed == feed.id }
        config.profiles.append(contentsOf: nodes)
        if let index { config.feeds[index] = updated }
        else { config.feeds.append(updated) }
        if config.activeFeedID == nil, index == nil, activateIfNeeded {
            config.activateFeed(feed.id)
        } else if config.activeFeedID == feed.id {
            config.activateFeed(feed.id)
        }
        if let index, feed.url != nil {
            let oldNames = Set(previous.map(\.name))
            let newNames = Set(nodes.map(\.name))
            let added = newNames.subtracting(oldNames).sorted()
            let removed = oldNames.subtracting(newNames).sorted()
            let changed = !added.isEmpty || !removed.isEmpty
            var summary = changed ? "新增 \(added.count) · 移除 \(removed.count)" : "节点名单无变化"
            if config.activeFeedID == feed.id, config.displayedNodeName != before, config.mode != .direct {
                summary += " · 保存的节点选择：\(before ?? "未选定") → \(config.displayedNodeName ?? "未选定")"
            }
            config.feeds[index].syncSummary = summary
            config.feeds[index].syncNodeChanges = changed ? SubscriptionNodeChanges(added: added, removed: removed) : nil
        }
        return true
    }

    public func validateCandidate(_ config: AppConfig) throws {
        guard let target = config.feeds.first(where: { $0.id == feed.id }) else { return }
        try config.validateRelayFilters(in: target)
        let active = config.activeFeedID == target.id && !config.activeProfiles.isEmpty
        let filtered = !target.excludeKeywords.isEmpty
        if active && config.engine == .mihomo || filtered && bodies[.clash] != nil {
            _ = try MihomoConfigCompiler.compile(config: config, clashYAML: bodies[.clash], feed: target,
                                                 controllerPort: config.settings.httpPort == 9090 ? 9091 : 9090)
        }
        if active && config.engine == .singbox || filtered && bodies[.singbox] != nil {
            _ = try SingboxConfigCompiler.compile(config: config, singboxJSON: bodies[.singbox], feed: target)
        }
        if active && config.engine == .xray {
            _ = try XrayConfigCompiler.compile(config: config, feed: target, base64: bodies[.base64])
        }
    }
}

public struct SubscriptionService: Sendable {
    public init() {}

    public func pull(_ link: String, format: SubscriptionFormat? = nil, existingFeed: SubscriptionFeed? = nil) async throws -> SubscriptionImport {
        let source = try subscriptionURL(link)
        guard let url = source.url else { throw FlyxMeshError.invalid("Invalid subscription URL") }
        if format == .pxlocal || existingFeed?.kind == "flyx" || isFLYXURL(source) {
            let canonical = flyxURL(source, format: "pxlocal")
            let formats = SubscriptionFormat.allCases
            let variants = try await withThrowingTaskGroup(of: Variant.self, returning: [Variant].self) { group in
                for format in formats {
                    group.addTask {
                        do {
                            guard let endpoint = flyxURL(source, format: format.rawValue).url else {
                                throw FlyxMeshError.invalid("Invalid FLYX subscription URL")
                            }
                            let (body, headers) = try await download(endpoint, format: format, flyx: true)
                            let parsed = try parse(body, format: format, headers: headers, flyx: true)
                            return Variant(format: format, body: body, parsed: parsed, error: nil)
                        } catch {
                            try Task.checkCancellation()
                            if format == .pxlocal { throw error }
                            if case FlyxMeshError.httpStatus(let code) = error, code == 401 || code == 403 { throw error }
                            return Variant(format: format, body: nil, parsed: nil,
                                           error: "无法加载 \(format.rawValue) 格式")
                        }
                    }
                }
                var result: [Variant] = []
                for try await variant in group { result.append(variant) }
                return result
            }
            guard let primary = variants.first(where: { $0.format == .pxlocal })?.parsed else {
                throw FlyxMeshError.invalid("Missing FLYX pxlocal response")
            }
            let singbox = variants.first(where: { $0.format == .singbox })?.parsed
            let share = variants.first(where: { $0.format == .base64 })?.parsed
            var parsed = primary
            // Keep each core's node identity, even when two formats describe the same upstream.
            let clash = variants.first(where: { $0.format == .clash })?.parsed
            parsed.profiles += (clash?.profiles ?? []) + (singbox?.profiles ?? []) + (share?.profiles ?? [])
            parsed.groups = singbox?.groups ?? []
            if parsed.rules.isEmpty {
                parsed.rules = [singbox?.rules, clash?.rules].compactMap { $0 }.first { !$0.isEmpty } ?? []
            }
            if parsed.defaultAction == nil, let routing = [singbox, clash].compactMap({ $0 }).first(where: { $0.defaultAction != nil }) {
                parsed.defaultAction = routing.defaultAction
                parsed.defaultTarget = routing.defaultTarget
            }
            if parsed.meta == nil { parsed.meta = singbox?.meta ?? clash?.meta ?? share?.meta }
            let bodies = Dictionary(uniqueKeysWithValues: variants.compactMap { item in item.body.map { (item.format, $0) } })
            let errors = Dictionary(uniqueKeysWithValues: variants.compactMap { item in item.error.map { (item.format, $0) } })
            return assemble(parsed, bodies: bodies, kind: "flyx", url: canonical.string, name: canonical.host ?? "",
                            id: existingFeed?.id, autoSync: existingFeed?.autoSync ?? true,
                            excludeKeywords: existingFeed?.excludeKeywords ?? [], errors: errors, clashGroups: clash?.groups)
        }

        let (body, headers) = try await download(url, format: format ?? .clash, flyx: false)
        let detected = try format ?? detect(body)
        let parsed = try parse(body, format: detected, headers: headers)
        return assemble(parsed, bodies: [detected: body], kind: detected.rawValue, url: source.string,
                        name: source.host ?? "", id: existingFeed?.id, autoSync: existingFeed?.autoSync ?? true,
                        excludeKeywords: existingFeed?.excludeKeywords ?? [])
    }

    public func importOffline(_ data: Data, format: SubscriptionFormat? = nil, name: String = "Imported subscription",
                              existingFeed: SubscriptionFeed? = nil) throws -> SubscriptionImport {
        let detected = try format ?? detect(data)
        let parsed = try parse(data, format: detected, headers: [:])
        return assemble(parsed, bodies: [detected: data], kind: detected == .pxlocal ? "flyx" : detected.rawValue,
                        url: nil, name: name, id: existingFeed?.id, autoSync: false,
                        excludeKeywords: existingFeed?.excludeKeywords ?? [])
    }

    private struct Variant: Sendable {
        let format: SubscriptionFormat
        let body: Data?
        let parsed: ParsedSubscription?
        let error: String?
    }

    private func detect(_ data: Data) throws -> SubscriptionFormat {
        guard data.count <= 8 << 20, let text = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Unsupported subscription format or size")
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).hasPrefix("{") {
            let object = try jsonObject(data)
            if object["outbounds"] != nil { return .singbox }
            if object["nodes"] != nil || object["profiles"] != nil { return .pxlocal }
            throw FlyxMeshError.invalid("Unrecognized JSON subscription")
        }
        if text.range(of: #"(?m)^\s*(?:proxies|proxy-groups|proxy-providers|rule-providers|rules)\s*:"#, options: .regularExpression) != nil { return .clash }
        return .base64
    }

    private func parse(_ data: Data, format: SubscriptionFormat, headers: [String: String],
                       flyx: Bool = false) throws -> ParsedSubscription {
        var parsed: ParsedSubscription
        switch format {
        case .pxlocal: return try FLYXSubscriptionParser.parse(data, headers: headers)
        case .singbox: parsed = try SingboxParser.parse(data)
        case .clash: parsed = try ClashYAMLParser.parse(data)
        case .base64:
            parsed = try XrayConfigCompiler.parseSubscription(data, flyx: flyx)
        }
        parsed.meta = FLYXSubscriptionParser.withHeaders(parsed.meta, headers: headers)
        return parsed
    }

    private func assemble(_ parsed: ParsedSubscription, bodies: [SubscriptionFormat: Data], kind: String,
                          url: String?, name: String, id: String?, autoSync: Bool, excludeKeywords: [String],
                          errors: [SubscriptionFormat: String] = [:], clashGroups: [PolicyGroup]? = nil) -> SubscriptionImport {
        let id = id ?? url.map { stableID("subscription\0" + $0) } ?? UUID().uuidString
        let feed = SubscriptionFeed(id: id, name: parsed.name.trimmed.isEmpty ? name : parsed.name, url: url, kind: kind,
                                    meta: parsed.meta, autoSync: autoSync, groups: parsed.groups, rules: parsed.rules,
                                    defaultAction: parsed.defaultAction, defaultTarget: parsed.defaultTarget,
                                    clashGroups: clashGroups ?? (kind == "clash" ? parsed.groups : nil),
                                    excludeKeywords: excludeKeywords)
        var seen = Set<String>()
        let profiles: [ProxyProfile] = parsed.profiles.compactMap { node in
            var node = node
            node.feed = id
            node.id = stableID([id, node.source, node.id].joined(separator: "\0"))
            return seen.insert(node.id).inserted ? node : nil
        }
        return SubscriptionImport(feed: feed, profiles: profiles, bodies: bodies, formatErrors: errors)
    }

    private func download(_ url: URL, format: SubscriptionFormat, flyx: Bool) async throws -> (Data, [String: String]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(format.userAgent, forHTTPHeaderField: "User-Agent")
        if flyx { request.setValue("1", forHTTPHeaderField: "X-Flyxmesh-Subscription") }
        let result = try await StreamingHTTP(limit: .reject(format.limit), redirectPolicy: { previous, next, count in
            guard count < 5, let target = try? subscriptionURL(next.absoluteString),
                  target.scheme == previous.scheme || target.scheme == "https" else { return false }
            let sameAuthority = target.host?.lowercased() == previous.host?.lowercased() && target.port == previous.port
            return sameAuthority || !flyx && target.scheme == "https"
        }).run(request, configuration: configuration)
        guard result.response.statusCode == 200 else {
            throw FlyxMeshError.httpStatus(result.response.statusCode)
        }
        let headers = result.response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let key = entry.key as? String { result[key] = String(describing: entry.value) }
        }
        return (result.body, headers)
    }
}
