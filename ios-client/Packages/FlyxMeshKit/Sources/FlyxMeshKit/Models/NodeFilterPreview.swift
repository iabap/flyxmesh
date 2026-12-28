import Foundation

/// A read-only preview against all locally saved formats for one subscription.
public struct NodeFilterPreview: Sendable {
    public let keywords: [String]
    public let total: Int
    public let hidden: Int
    public let restored: Int
    public let hiddenExamples: [String]
    public let restoredExamples: [String]
    public let selected: String?
    public let blocked: String?

    public init(config: AppConfig, feedID: String, input: [String]) throws {
        guard var feed = config.feeds.first(where: { $0.id == feedID }) else {
            throw FlyxMeshError.invalid("订阅已移除，请重新选择。")
        }
        keywords = try NodeExclusionMatcher.validate(input)
        let original = config.excludedNodeNames(in: feed)
        feed.excludeKeywords = keywords
        let excluded = config.excludedNodeNames(in: feed)
        let returning = original.subtracting(excluded)
        let groups = feed.groupNames
        total = Set(config.profiles.lazy.filter {
            $0.feed == feedID && !groups.contains($0.name) && !NodeExclusionMatcher.builtins.contains($0.name.uppercased())
        }.map(\.name)).count
        hidden = excluded.count
        restored = returning.count
        hiddenExamples = Array(excluded.sorted().prefix(5))
        restoredExamples = Array(returning.sorted().prefix(5))
        if feedID == config.activeFeedID, let name = config.displayedNodeName, excluded.contains(name) {
            selected = name
        } else {
            selected = nil
        }
        do {
            try config.validateRelayFilters(in: feed, excluded: excluded)
            blocked = nil
        } catch {
            blocked = error.localizedDescription
        }
    }
}
