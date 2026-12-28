import Foundation

struct RingBuffer<Element> {
    private var storage: [Element?]
    private var next = 0
    private(set) var count = 0

    init(capacity: Int) { storage = Array(repeating: nil, count: capacity) }

    mutating func append(_ value: Element) {
        storage[next] = value
        next = (next + 1) % storage.count
        count = min(count + 1, storage.count)
    }

    var elements: [Element] {
        let start = (next - count + storage.count) % storage.count
        return (0..<count).compactMap { storage[(start + $0) % storage.count] }
    }
}

public final class TrafficMeter: @unchecked Sendable {
    public struct Totals: Codable, Equatable, Sendable {
        public let uploadedBytes: Int64
        public let downloadedBytes: Int64

        public init(uploadedBytes: Int64 = 0, downloadedBytes: Int64 = 0) {
            self.uploadedBytes = uploadedBytes
            self.downloadedBytes = downloadedBytes
        }
    }

    private let lock = NSLock()
    private let start = ContinuousClock.now
    private let startDate = Date()
    private var currentSecond: Int64 = 0
    private var uploaded: Int64 = 0
    private var downloaded: Int64 = 0
    private var bucketUp: Int64 = 0
    private var bucketDown: Int64 = 0
    private var history = RingBuffer<TrafficSample>(capacity: 60)
    private var connections = RingBuffer<ConnectionRecord>(capacity: 200)

    public init() {}

    public func recordBytes(uploaded: Int = 0, downloaded: Int = 0) {
        lock.withLock {
            advance()
            let up = Int64(max(0, uploaded)), down = Int64(max(0, downloaded))
            self.uploaded += min(.max - self.uploaded, up)
            self.downloaded += min(.max - self.downloaded, down)
            bucketUp += min(.max - bucketUp, up)
            bucketDown += min(.max - bucketDown, down)
        }
    }

    public var totals: Totals {
        lock.withLock { Totals(uploadedBytes: uploaded, downloadedBytes: downloaded) }
    }

    public var samples: [TrafficSample] {
        lock.withLock {
            advance()
            return Array(history.elements.suffix(59)) + [
                TrafficSample(date: startDate.addingTimeInterval(Double(currentSecond)),
                              uploadedBytes: bucketUp, downloadedBytes: bucketDown)
            ]
        }
    }

    /// A partially filled bucket is useful for accounting, but understates bytes per second.
    public var completedSamples: [TrafficSample] {
        lock.withLock {
            advance()
            return history.elements
        }
    }

    public func recordConnection(_ connection: ConnectionRecord) {
        lock.withLock { connections.append(connection) }
    }

    public var recentConnections: [ConnectionRecord] {
        lock.withLock { connections.elements.reversed() }
    }

    private func advance() {
        let second = start.duration(to: .now).components.seconds
        guard second > currentSecond else { return }
        for index in max(currentSecond, second - 59)..<second {
            history.append(TrafficSample(date: startDate.addingTimeInterval(Double(index)),
                                         uploadedBytes: index == currentSecond ? bucketUp : 0,
                                         downloadedBytes: index == currentSecond ? bucketDown : 0))
        }
        currentSecond = second
        bucketUp = 0
        bucketDown = 0
    }
}
