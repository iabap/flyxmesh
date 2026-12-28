import Foundation

/// Assign numbers in source order, before filtering, sorting by latency or pulling favorites to the top.
/// Routing still uses the original ID or the unmodified policy member name.
public struct NodeLabels: Sendable {
    private var numbers: [String: Int] = [:]

    public init(_ profiles: [ProxyProfile]) {
        var last: [String: String] = [:]
        for item in profiles {
            if let previous = last.updateValue(item.id, forKey: item.name), previous != item.id {
                let number = numbers[previous] ?? 1
                numbers[previous] = number
                numbers[item.id] = number + 1
            }
        }
    }

    public subscript(_ id: String) -> Int? { numbers[id] }
    public func title(_ name: String, for id: String) -> String {
        guard let number = numbers[id] else { return name }
        return "\(name) #\(number)"
    }
    public func title(_ profile: ProxyProfile) -> String { title(profile.name, for: profile.id) }
}
