import Foundation

public struct AppUpdateInfo: Equatable, Sendable {
    public var version: String
    public var buildNumber: Int?
    public var releaseURL: URL
    public var notes: String
    public var ipaURL: URL?
    public var altStoreSourceURL: URL
    public var size: Int64

    public init(version: String, buildNumber: Int? = nil, releaseURL: URL, notes: String = "",
                ipaURL: URL? = nil, altStoreSourceURL: URL = UpdateService.defaultAltStoreSourceURL, size: Int64 = 0) {
        self.version = version
        self.buildNumber = buildNumber
        self.releaseURL = releaseURL
        self.notes = notes
        self.ipaURL = ipaURL
        self.altStoreSourceURL = altStoreSourceURL
        self.size = size
    }

    public var trollStoreInstallURL: URL? {
        guard let ipaURL else { return nil }
        var components = URLComponents()
        components.scheme = "apple-magnifier"
        components.host = "install"
        components.queryItems = [URLQueryItem(name: "url", value: ipaURL.absoluteString)]
        return components.url
    }

    public var altStoreAddSourceURL: URL? {
        var components = URLComponents()
        components.scheme = "altstore"
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: altStoreSourceURL.absoluteString)]
        return components.url
    }

    public var sideStoreAddSourceURL: URL? {
        var components = URLComponents()
        components.scheme = "sidestore"
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: altStoreSourceURL.absoluteString)]
        return components.url
    }
}

public struct AppUpdateLookup: Sendable {
    public let info: AppUpdateInfo?
    public let olderManifest: Bool
}

public struct UpdateService: Sendable {
    public static let defaultManifestURL = URL(string: "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/updates.json")!
    public static let defaultAltStoreSourceURL = URL(string: "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/altstore-source.json")!
    public static let defaultReleasesAPIURL = URL(string: "https://api.github.com/repos/iabap/flyxmesh/releases?per_page=100")!
    public static let defaultReleasesPageURL = URL(string: "https://github.com/iabap/flyxmesh/releases")!

    public init() {}

    public static func isValidVersion(_ version: String) -> Bool { parseSemVer(version) != nil }

    /// Returns negative if `latest` is newer than `current`.
    public static func compareVersion(current: String, latest: String) -> Int {
        guard let left = parseSemVer(current), let right = parseSemVer(latest) else { return 0 }
        return compare(left, right)
    }

    private static func compare(_ left: SemVer, _ right: SemVer) -> Int {
        func number(_ a: String, _ b: String) -> Int {
            let x = a.drop { $0 == "0" }
            let y = b.drop { $0 == "0" }
            if x.count != y.count { return x.count < y.count ? -1 : 1 }
            return x == y ? 0 : (x < y ? -1 : 1)
        }

        for (a, b) in zip(left.numbers, right.numbers) {
            let order = number(a, b)
            if order != 0 { return order }
        }
        let l = left.prerelease
        let r = right.prerelease
        if l == r { return 0 }
        if l.isEmpty { return 1 }
        if r.isEmpty { return -1 }
        for (a, b) in zip(l, r) where a != b {
            let x = a.allSatisfy(\.isNumber)
            let y = b.allSatisfy(\.isNumber)
            if x != y { return x ? -1 : 1 }
            if !x { return a < b ? -1 : 1 }
            let order = number(a, b)
            if order != 0 { return order }
        }
        return l.count == r.count ? 0 : (l.count < r.count ? -1 : 1)
    }

    public static func isNewer(currentVersion: String, currentBuild: Int, latestVersion: String, latestBuild: Int?) -> Bool {
        guard let current = parseSemVer(currentVersion), let latest = parseSemVer(latestVersion) else { return false }
        let order = compare(current, latest)
        return order < 0 || (order == 0 && (latestBuild ?? 0) > currentBuild)
    }

    public static func isTrustedURL(_ url: URL, manifestURL: URL = defaultManifestURL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil, (1...65535).contains(url.port ?? 443)
        else { return false }
        if (url.port ?? 443) == 443,
           host == "github.com" || host == "githubusercontent.com" || host.hasSuffix(".githubusercontent.com") {
            return true
        }
        return manifestURL.scheme?.lowercased() == "https" && manifestURL.user == nil && manifestURL.password == nil
            && host == manifestURL.host?.lowercased() && (url.port ?? 443) == (manifestURL.port ?? 443)
    }

    private static func trustedLink(_ value: Any?, manifestURL: URL = defaultManifestURL) -> URL? {
        guard let string = value as? String, let url = URL(string: string),
              isTrustedURL(url, manifestURL: manifestURL) else { return nil }
        return url
    }

    private static func releaseNotes(_ value: Any?) -> String {
        String((value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
    }

    public static func parseIOSManifest(_ data: Data, hasCore: Bool, manifestURL: URL = defaultManifestURL) -> AppUpdateInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseIOSManifest(root, hasCore: hasCore, manifestURL: manifestURL)
    }

    private static func parseIOSManifest(_ root: [String: Any], hasCore: Bool, manifestURL: URL) -> AppUpdateInfo? {
        guard let ios = root["ios"] as? [String: Any],
              let version = (ios["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              isValidVersion(version) else { return nil }
        let buildNumber = (ios["build_number"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        let releaseURL = trustedLink(ios["release_url"], manifestURL: manifestURL) ?? defaultReleasesPageURL
        let altStoreURL = trustedLink(ios["altstore_source_url"], manifestURL: manifestURL) ?? defaultAltStoreSourceURL
        let notes = releaseNotes(ios["notes"])
        let assets = ios["assets"] as? [String: Any]
        let key = hasCore ? "full" : "https-only"
        let asset = assets?[key] as? [String: Any]
        let ipaURL = trustedLink(asset?["url"], manifestURL: manifestURL)
        let size = (asset?["size"] as? NSNumber)?.int64Value ?? 0
        return AppUpdateInfo(version: version, buildNumber: buildNumber, releaseURL: releaseURL,
                             notes: notes, ipaURL: ipaURL, altStoreSourceURL: altStoreURL, size: size)
    }

    public static func parseGitHubIOSReleases(_ data: Data, hasCore: Bool) -> AppUpdateInfo? {
        guard let releases = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        var best: AppUpdateInfo?
        for case let rel as [String: Any] in releases {
            if rel["draft"] as? Bool == true || rel["prerelease"] as? Bool == true { continue }
            guard let tag = rel["tag_name"] as? String, tag.hasPrefix("ios-v") else { continue }
            let version = String(tag.dropFirst("ios-".count))
            guard parseSemVer(version)?.prerelease.isEmpty == true else { continue }
            if let best, compareVersion(current: best.version, latest: version) >= 0 { continue }
            let releaseURL = trustedLink(rel["html_url"]) ?? defaultReleasesPageURL
            let notes = releaseNotes(rel["body"])
            let assets = (rel["assets"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            let expectedName = hasCore ? "FlyxMesh-ios-\(version).ipa" : "FlyxMesh-ios-\(version)-https-only.ipa"
            let asset = assets.first { ($0["name"] as? String) == expectedName }
            let ipaURL = trustedLink(asset?["browser_download_url"])
            let size = (asset?["size"] as? NSNumber)?.int64Value ?? 0
            best = AppUpdateInfo(version: version, buildNumber: nil, releaseURL: releaseURL,
                                 notes: notes, ipaURL: ipaURL, altStoreSourceURL: defaultAltStoreSourceURL, size: size)
        }
        return best
    }

    public func checkForUpdates(hasCore: Bool, manifestURL: URL = defaultManifestURL) async throws -> AppUpdateInfo? {
        try await lookup(hasCore: hasCore, manifestURL: manifestURL).info
    }

    public func lookup(hasCore: Bool, manifestURL: URL = defaultManifestURL) async throws -> AppUpdateLookup {
        let data = try? await fetch(url: manifestURL, manifestURL: manifestURL)
        try Task.checkCancellation()
        var older = false
        let info = try await Self.resolveUpdate(data, hasCore: hasCore, manifestURL: manifestURL, onStale: { older = true }) {
            try Task.checkCancellation()
            return try await fetch(url: Self.defaultReleasesAPIURL, manifestURL: Self.defaultReleasesAPIURL)
        }
        return AppUpdateLookup(info: info, olderManifest: older)
    }

    static func resolveUpdate(_ data: Data?, hasCore: Bool, manifestURL: URL = defaultManifestURL,
                              now: Date = Date(), onStale: () -> Void = {},
                              fetchReleases: () async throws -> Data) async throws -> AppUpdateInfo? {
        try Task.checkCancellation()
        let root = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let manifest = root.flatMap { parseIOSManifest($0, hasCore: hasCore, manifestURL: manifestURL) }
        if let manifest, let timestamp = root?["generated_at"] as? String,
           let generated = ISO8601DateFormatter().date(from: timestamp),
           (0 ..< 86400).contains(now.timeIntervalSince(generated)) {
            return manifest
        }
        do {
            let releases = try await fetchReleases()
            try Task.checkCancellation()
            guard let latest = parseGitHubIOSReleases(releases, hasCore: hasCore) else {
                if manifest != nil { onStale() }
                return manifest
            }
            if let manifest, compareVersion(current: manifest.version, latest: latest.version) >= 0 {
                return manifest
            }
            return latest
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let manifest {
                onStale()
                return manifest
            }
            throw error
        }
    }

    private func fetch(url: URL, manifestURL: URL) async throws -> Data {
        guard Self.isTrustedURL(url, manifestURL: manifestURL) else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        var request = URLRequest(url: url)
        request.setValue("FlyxMesh-iOS/1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json, application/json", forHTTPHeaderField: "Accept")
        let result = try await StreamingHTTP(limit: .reject(4 * 1024 * 1024), redirectPolicy: { _, next, count in
            count <= 5 && Self.isTrustedURL(next, manifestURL: manifestURL)
        }).run(request, configuration: config)
        let code = result.response.statusCode
        guard (200..<300).contains(code) else { throw FlyxMeshError.httpStatus(code) }
        return result.body
    }

    private struct SemVer {
        let numbers: [String]
        let prerelease: [String]
    }

    private static func parseSemVer(_ raw: String) -> SemVer? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^[vV]?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"#
        guard (5...128).contains(text.utf8.count),
              text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        let parts = text.split(separator: "-", maxSplits: 1)
        let numbers = parts[0].split(separator: ".").map(String.init)
        let label = parts.count > 1 ? String(parts[1]) : ""
        let pre = label.replacingOccurrences(of: #"^(alpha|beta|rc)([0-9]+)(\.|$)"#, with: "$1.$2$3", options: .regularExpression)
        return SemVer(numbers: numbers, prerelease: pre.split(separator: ".").map(String.init))
    }
}
