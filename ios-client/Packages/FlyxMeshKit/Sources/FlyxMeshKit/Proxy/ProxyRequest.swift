import Foundation

struct ProxyRequest {
    let host: String
    let port: UInt16
    let isConnect: Bool
    let authority: String
    let body: ProxyRequestBody
    private let headers: [(String, String)]
    private let method: String
    private let target: String
    private let path: String

    init(_ data: Data) throws {
        let invalid = FlyxMeshError.invalid("Invalid HTTP proxy request")
        guard let text = String(data: data, encoding: .isoLatin1) else { throw invalid }
        let lines = text.components(separatedBy: "\r\n")
        guard let line = lines.first else { throw invalid }
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, isHTTPToken(String(parts[0])), ["HTTP/1.0", "HTTP/1.1"].contains(parts[2]),
              !parts[1].isEmpty, parts[1].utf8.allSatisfy({ (33...126).contains($0) }) else { throw invalid }
        method = String(parts[0])
        target = String(parts[1])
        isConnect = method == "CONNECT"
        if isConnect {
            guard !target.contains(where: { "/?#@\\".contains($0) }),
                  let address = URLComponents(string: "http://" + target), let hostname = address.host,
                  let port = address.port, validPort(port) else { throw invalid }
            host = canonicalHost(hostname)
            self.port = UInt16(port)
            authority = authorityString(host: host, port: self.port)
            path = ""
        } else {
            guard !target.contains("\\"), let url = URLComponents(string: target),
                  url.scheme?.lowercased() == "http", let hostname = url.host, url.user == nil, url.password == nil,
                  url.fragment == nil, validPort(url.port ?? 80) else { throw invalid }
            host = canonicalHost(hostname)
            port = UInt16(url.port ?? 80)
            authority = url.port == nil ? hostForAuthority(host) : authorityString(host: host, port: port)
            let requestPath = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
            path = requestPath + (url.percentEncodedQuery.map { "?" + $0 } ?? "")
        }
        guard validHost(host) else { throw invalid }
        var fields: [(String, String)] = []
        var lengths: [Int64] = []
        var encoding: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw invalid }
            let key = String(line[..<colon])
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard isHTTPToken(key), !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 || $0.value == 127 }) else {
                throw invalid
            }
            switch key.lowercased() {
            case "content-length":
                guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let length = Int64(value) else { throw invalid }
                lengths.append(length)
            case "transfer-encoding": encoding.append(value.lowercased())
            default: fields.append((key, value))
            }
        }
        guard lengths.count <= 1, encoding.isEmpty || encoding == ["chunked"] && lengths.isEmpty,
              !isConnect || encoding.isEmpty && (lengths.first ?? 0) == 0 else { throw invalid }
        headers = fields
        body = encoding.isEmpty ? .fixed(lengths.first ?? 0) : .chunked(.size)
    }

    func forwardedHeader(absolute: Bool, authorization: String?) -> Data {
        let destination = absolute ? target : path
        let nominated = headers.filter { ["connection", "proxy-connection"].contains($0.0.lowercased()) }
            .flatMap { $0.1.split(separator: ",").map { String($0).trimmed.lowercased() } }
        var blocked = Set(nominated)
        blocked.formUnion(["host", "proxy-authorization", "proxy-connection", "connection", "keep-alive",
                           "upgrade", "te", "trailer", "proxy-authenticate"])
        var result = "\(method) \(destination) HTTP/1.1\r\nHost: \(authority)\r\nConnection: close\r\n"
        for (key, value) in headers where !blocked.contains(key.lowercased()) {
            result += "\(key): \(value)\r\n"
        }
        switch body {
        case .chunked: result += "Transfer-Encoding: chunked\r\n"
        case let .fixed(bytes) where bytes > 0: result += "Content-Length: \(bytes)\r\n"
        default: break
        }
        if let authorization { result += "Proxy-Authorization: \(authorization)\r\n" }
        result += "\r\n"
        return result.data(using: .isoLatin1) ?? Data(result.utf8)
    }
}

private let tokenPunctuation = Set("!#$%&'*+-.^`_|~".utf8)

func isHTTPToken(_ input: String) -> Bool {
    !input.isEmpty && input.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
            tokenPunctuation.contains($0)
    }
}

func hostForAuthority(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }
func authorityString(host: String, port: UInt16) -> String { "\(hostForAuthority(host)):\(port)" }

enum ProxyRequestBody {
    enum Chunk {
        case size, bytes(Int), endOfChunk, trailers, finished
    }

    case fixed(Int64)
    case chunked(Chunk, pending: Data = Data())

    var isFinished: Bool {
        switch self {
        case .fixed(0), .chunked(.finished, _): return true
        default: return false
        }
    }

    mutating func consume(_ data: Data) throws -> Data {
        switch self {
        case let .fixed(remaining):
            let count = Int(min(remaining, Int64(data.count)))
            self = .fixed(remaining - Int64(count))
            return Data(data.prefix(count))
        case let .chunked(stage, pending):
            return try consumeChunks(data, stage: stage, pending: pending)
        }
    }

    private mutating func consumeChunks(_ bytes: Data, stage: Chunk, pending: Data) throws -> Data {
        let invalid = FlyxMeshError.invalid("Invalid chunked request body")
        let delimiter = Data([13, 10])
        var data = pending
        data.append(bytes)
        var index = data.startIndex
        var stage = stage
        var output = Data()
        while index < data.endIndex {
            switch stage {
            case .finished:
                self = .chunked(.finished)
                return output
            case let .bytes(left):
                let count = min(left, data.endIndex - index)
                output.append(data[index..<(index + count)])
                index += count
                stage = count == left ? .endOfChunk : .bytes(left - count)
            case .endOfChunk:
                if data.endIndex - index < 2 {
                    self = .chunked(stage, pending: Data(data[index...]))
                    return output
                }
                guard data[index] == 13, data[index + 1] == 10 else { throw invalid }
                output.append(delimiter)
                index += 2
                stage = .size
            case .size, .trailers:
                guard let end = data[index...].range(of: delimiter) else {
                    guard data.endIndex - index <= 8192 else { throw invalid }
                    self = .chunked(stage, pending: Data(data[index...]))
                    return output
                }
                let line = data[index..<end.lowerBound]
                guard line.count <= 8192 else { throw invalid }
                switch stage {
                case .size:
                    let size = line.prefix { $0 != 59 }
                    guard !size.isEmpty, size.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                          let count = Int(String(decoding: size, as: UTF8.self), radix: 16), count >= 0 else { throw invalid }
                    output.append(Data(String(count, radix: 16).utf8))
                    output.append(delimiter)
                    stage = count == 0 ? .trailers : .bytes(count)
                default:
                    // Strip trailer fields and retain the empty line that terminates the body.
                    if line.isEmpty {
                        output.append(delimiter)
                        stage = .finished
                    }
                }
                index = end.upperBound
            }
        }
        self = .chunked(stage)
        return output
    }
}
