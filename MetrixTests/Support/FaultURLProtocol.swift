import Foundation

/// Each test uses a unique host; rules and occurrence counters never cross tests.
nonisolated final class FaultURLProtocol: URLProtocol, @unchecked Sendable {
    struct Rule: Sendable {
        var method = "GET"
        var path = "/_matrix/client/v3/fault"
        var occurrence = 1
        var delay: TimeInterval = 0
        var status = 200
        var headers: [String: String] = [:]
        var body = Data("{}".utf8)
        var error: URLError.Code?
        var hang = false
    }
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var rules: [String: [Rule]] = [:]
        var counts: [String: Int] = [:]
    }
    private static let registry = Registry()
    private let lock = NSRecursiveLock()
    private var stopped = false
    private var work: DispatchWorkItem?

    static func install(_ rules: [Rule], host: String) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.rules[host] = rules
    }
    static func remove(host: String) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.rules.removeValue(forKey: host)
        registry.counts = registry.counts.filter { !$0.key.hasPrefix(host + "|") }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url!.host!
        let method = request.httpMethod ?? "GET"
        let path = request.url!.path
        let key = "\(host)|\(method)|\(path)"
        Self.registry.lock.lock()
        let count = (Self.registry.counts[key] ?? 0) + 1
        Self.registry.counts[key] = count
        let rule = Self.registry.rules[host]?.first { $0.method == method && $0.path == path && $0.occurrence == count }
        Self.registry.lock.unlock()
        guard let rule else { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return }
        if rule.hang { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.stopped else { return }
            if let error = rule.error {
                self.client?.urlProtocol(self, didFailWithError: URLError(error))
                return
            }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: rule.status, httpVersion: "HTTP/1.1", headerFields: rule.headers)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: rule.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        lock.lock()
        work = item
        if !stopped { DispatchQueue.global().asyncAfter(deadline: .now() + rule.delay, execute: item) }
        lock.unlock()
    }
    override func stopLoading() {
        lock.lock()
        stopped = true
        work?.cancel()
        work = nil
        lock.unlock()
    }
}
