import Foundation

public struct PolicyGroup: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case selector, urltest, fallback, direct
    }

    public var id: String { name }
    public var name: String
    public var type: Kind
    public var current: String?
    public var members: [String]
    public var testURL: String?
    public var interval: Int?
    public var tolerance: Int?

    public init(name: String, type: Kind, current: String? = nil, members: [String] = [],
                testURL: String? = nil, interval: Int? = nil, tolerance: Int? = nil) {
        self.name = name
        self.type = type
        self.current = current
        self.members = members
        self.testURL = testURL
        self.interval = interval
        self.tolerance = tolerance
    }
}
