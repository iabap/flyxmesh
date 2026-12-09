import Foundation

/// One ephemeral request, with an explicit redirect policy and a bounded response body.
final class StreamingHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Limit {
        case headers
        case reject(Int)
        case prefix(Int)
        case measure(Int)
    }

    struct Response {
        let response: HTTPURLResponse
        let body: Data
        let bytes: Int
    }

    typealias RedirectPolicy = @Sendable (URL, URL, Int) -> Bool
    private let lock = NSLock()
    private let limit: Limit
    private let redirectPolicy: RedirectPolicy
    private let progress: (@Sendable (Int) -> Void)?
    private var session: URLSession?
    private var continuation: CheckedContinuation<Response, Error>?
    private var terminal = false
    // URLSession delivers delegate callbacks serially.
    private var body = Data()
    private var bytes = 0
    private var response: HTTPURLResponse?
    private var redirects = 0

    init(limit: Limit, redirectPolicy: @escaping RedirectPolicy = { _, _, _ in false },
         progress: (@Sendable (Int) -> Void)? = nil) {
        self.limit = limit
        self.redirectPolicy = redirectPolicy
        self.progress = progress
    }

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> Response {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let started = lock.withLock {
                    guard !terminal else { return false }
                    self.continuation = continuation
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    session.dataTask(with: request).resume()
                    return true
                }
                if !started { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        redirects += 1
        guard let start = response.url, let end = request.url, redirectPolicy(start, end, redirects) else {
            completionHandler(nil)
            return
        }
        var next = request
        next.setValue(nil, forHTTPHeaderField: "Referer")
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(FlyxMeshError.invalid("Expected an HTTP response")))
            return
        }
        self.response = response
        if case .headers = limit {
            completionHandler(.cancel)
            finishResponse()
        } else if case .measure = limit, !(200..<300).contains(response.statusCode) {
            completionHandler(.cancel)
            finish(.failure(FlyxMeshError.httpStatus(response.statusCode)))
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !lock.withLock({ terminal }) else { return }
        switch limit {
        case .headers: return
        case let .reject(maximum):
            guard data.count <= maximum - bytes else {
                finish(.failure(FlyxMeshError.invalid("HTTP response exceeds the size limit")))
                return
            }
            body.append(data)
            bytes += data.count
        case let .prefix(maximum):
            body.append(data.prefix(max(0, maximum - bytes)))
            bytes = body.count
            if bytes >= maximum { finishResponse() }
        case let .measure(maximum):
            bytes += min(data.count, max(0, maximum - bytes))
            progress?(bytes)
            if bytes >= maximum { finishResponse() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if case .measure = limit, bytes > 0, (error as? URLError)?.code == .timedOut {
            finishResponse()
        } else if let error {
            finish(.failure(error))
        } else {
            finishResponse()
        }
    }

    private func finishResponse() {
        guard let response else {
            finish(.failure(FlyxMeshError.invalid("Missing HTTP response")))
            return
        }
        finish(.success(Response(response: response, body: body, bytes: bytes)))
    }

    private func finish(_ result: Result<Response, Error>) {
        let resources: (URLSession?, CheckedContinuation<Response, Error>?) = lock.withLock {
            guard !terminal else { return (nil, nil) }
            terminal = true
            let resources = (session, continuation)
            session = nil
            continuation = nil
            return resources
        }
        resources.0?.invalidateAndCancel()
        resources.1?.resume(with: result)
    }
}
