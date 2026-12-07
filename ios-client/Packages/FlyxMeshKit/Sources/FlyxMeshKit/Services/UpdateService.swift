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

public struct UpdateService: Sendable {
    public static let defaultManifestURL = URL(string: "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/updates.json")!
    public static let defaultAltStoreSourceURL = URL(string: "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/altstore-source.json")!
    public static let defaultReleasesAPIURL = URL(string: "https://api.github.com/repos/iabap/flyxmesh/releases?per_page=30")!
    public static let defaultReleasesPageURL = URL(string: "https://github.com/iabap/flyxmesh/releases")!

    public init() {}

    /// Returns negative if `latest` is newer than `current`.
    public static func compareVersion(current: String, latest: String) -> Int {
        guard let left = parseSemVer(current), let right = parseSemVer(latest) else { return 0 }
        for (a, b) in zip(left.numbers, right.numbers) where a != b {
            return a < b ? -1 : 1
        }
        if left.prerelease == right.prerelease { return 0 }
        if left.prerelease.isEmpty { return 1 }
        if right.prerelease.isEmpty { return -1 }
        return left.prerelease < right.prerelease ? -1 : 1
    }

    public static func isNewer(currentVersion: String, currentBuild: Int, latestVersion: String, latestBuild: Int?) -> Bool {
        if let latestBuild, latestBuild > currentBuild { return true }
        return compareVersion(current: currentVersion, latest: latestVersion) < 0
    }

    public static func isTrustedURL(_ url: URL, manifestURL: URL = defaultManifestURL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.user == nil else { return false }
        if host == "github.com" || host == "githubusercontent.com" || host.hasSuffix(".githubusercontent.com") {
            return true
        }
        if let manifestHost = manifestURL.host?.lowercased(), host == manifestHost {
            return true
        }
        return false
    }

    public static func parseIOSManifest(_ data: Data, hasCore: Bool, manifestURL: URL = defaultManifestURL) -> AppUpdateInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ios = root["ios"] as? [String: Any],
              let version = ios["version"] as? String, parseSemVer(version) != nil else { return nil }
        let buildNumber = ios["build_number"] as? Int
        let releaseURL = (ios["release_url"] as? String).flatMap(URL.init(string:)) ?? defaultReleasesPageURL
        let altStoreURL = (ios["altstore_source_url"] as? String).flatMap(URL.init(string:)) ?? defaultAltStoreSourceURL
        let notes = (ios["notes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let assets = ios["assets"] as? [String: Any]
        let key = hasCore ? "full" : "https-only"
        let asset = (assets?[key] as? [String: Any]) ?? (hasCore ? nil : assets?["full"] as? [String: Any])
        let ipaURL = (asset?["url"] as? String).flatMap(URL.init(string:)).flatMap { isTrustedURL($0, manifestURL: manifestURL) ? $0 : nil }
        let size = (asset?["size"] as? NSNumber)?.int64Value ?? 0
        return AppUpdateInfo(version: version, buildNumber: buildNumber, releaseURL: releaseURL,
                             notes: notes, ipaURL: ipaURL, altStoreSourceURL: altStoreURL, size: size)
    }

    public static func parseGitHubIOSReleases(_ data: Data, hasCore: Bool) -> AppUpdateInfo? {
        guard let releases = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for rel in releases {
            if rel["draft"] as? Bool == true || rel["prerelease"] as? Bool == true { continue }
            guard let tag = rel["tag_name"] as? String, tag.hasPrefix("ios-v") else { continue }
            let version = String(tag.dropFirst("ios-".count))
            guard parseSemVer(version) != nil else { continue }
            let releaseURL = (rel["html_url"] as? String).flatMap(URL.init(string:)) ?? defaultReleasesPageURL
            let notes = (rel["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let assets = rel["assets"] as? [[String: Any]] ?? []
            let expectedName = hasCore ? "FlyxMesh-ios-\(version).ipa" : "FlyxMesh-ios-\(version)-https-only.ipa"
            let asset = assets.first { ($0["name"] as? String) == expectedName }
            let ipaURL = (asset?["browser_download_url"] as? String).flatMap(URL.init(string:))
                .flatMap { isTrustedURL($0) ? $0 : nil }
            let size = (asset?["size"] as? NSNumber)?.int64Value ?? 0
            return AppUpdateInfo(version: version, buildNumber: nil, releaseURL: releaseURL,
                                 notes: notes, ipaURL: ipaURL, altStoreSourceURL: defaultAltStoreSourceURL, size: size)
        }
        return nil
    }

    public func checkForUpdates(hasCore: Bool, manifestURL: URL = defaultManifestURL) async throws -> AppUpdateInfo? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        if let data = try? await fetch(session: session, url: manifestURL),
           let info = Self.parseIOSManifest(data, hasCore: hasCore, manifestURL: manifestURL) {
            return info
        }
        let releasesData = try await fetch(session: session, url: Self.defaultReleasesAPIURL)
        return Self.parseGitHubIOSReleases(releasesData, hasCore: hasCore)
    }

    private func fetch(session: URLSession, url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("FlyxMesh-iOS/1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json, application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw FlyxMeshError.unavailable("检查更新失败（HTTP \(code)）")
        }
        return data
    }

    private struct SemVer {
        let numbers: [Int]
        let prerelease: String
    }

    private static func parseSemVer(_ raw: String) -> SemVer? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let nums = parts[0].split(separator: ".").compactMap { Int($0) }
        guard nums.count == 3 else { return nil }
        return SemVer(numbers: nums, prerelease: parts.count > 1 ? String(parts[1]) : "")
    }
}
