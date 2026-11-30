import Foundation

public protocol ProfileDownloader: Sendable {
    func download(from url: URL, maximumBytes: Int) async throws -> Data
    func download(request: URLRequest, maximumBytes: Int) async throws -> Data
    func downloadSubscription(from url: URL, maximumBytes: Int) async throws -> SubscriptionDownload
}

public extension ProfileDownloader {
    func downloadSubscription(from url: URL, maximumBytes: Int) async throws -> SubscriptionDownload {
        SubscriptionDownload(data: try await download(from: url, maximumBytes: maximumBytes))
    }

    func download(request: URLRequest, maximumBytes: Int) async throws -> Data {
        guard request.allHTTPHeaderFields?.isEmpty != false else { throw ProfileDownloadError.headersUnsupported }
        guard let url = request.url else { throw ProfileStoreError.invalidSourceURL }
        return try await download(from: url, maximumBytes: maximumBytes)
    }
}

public enum ProfileDownloadError: Error, Equatable, LocalizedError {
    case headersUnsupported
    case transport(URLError.Code)

    public var errorDescription: String? {
        switch self {
        case .headersUnsupported:
            return "This downloader cannot apply the provider's HTTP headers."
        case .transport(let code):
            let category: String
            switch code {
            case .timedOut: category = "网络请求超时"
            case .cannotFindHost, .dnsLookupFailed: category = "DNS 解析失败"
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired:
                category = "TLS 连接或证书验证失败"
            case .notConnectedToInternet: category = "当前没有网络连接"
            case .cannotConnectToHost: category = "无法连接服务器"
            case .networkConnectionLost: category = "网络连接已中断"
            default: category = "网络请求失败"
            }
            return "\(category)（URL 错误 \(code.rawValue)）。"
        }
    }
}

public struct URLSessionProfileDownloader: ProfileDownloader {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
    }

    public func download(from url: URL, maximumBytes: Int) async throws -> Data {
        try await download(request: URLRequest(url: url), maximumBytes: maximumBytes)
    }

    public func download(request original: URLRequest, maximumBytes: Int) async throws -> Data {
        try await fetch(request: original, maximumBytes: maximumBytes).data
    }

    public func downloadSubscription(from url: URL, maximumBytes: Int) async throws -> SubscriptionDownload {
        try await fetch(request: URLRequest(url: url), maximumBytes: maximumBytes)
    }

    private func fetch(request original: URLRequest, maximumBytes: Int) async throws -> SubscriptionDownload {
        guard let url = original.url, maximumBytes > 0 else { throw ProfileStoreError.invalidSourceURL }
        try validateSubscriptionURL(url)
        do {
            var request = original
            request.timeoutInterval = 30
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue("Clash/FlClash-iOS", forHTTPHeaderField: "User-Agent")
            }
            let task = session.dataTask(with: request)
            let results = AsyncThrowingStream<SubscriptionDownload, Error> { result in
                task.delegate = ProfileDownloadDelegate(url: url, maximumBytes: maximumBytes, result: result)
                result.onTermination = { @Sendable reason in
                    if case .cancelled = reason { task.cancel() }
                }
                task.resume()
            }
            var iterator = results.makeAsyncIterator()
            let download = try await iterator.next()
            try Task.checkCancellation()
            guard let download else { throw ProfileStoreError.downloadFailed }
            return download
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw ProfileDownloadError.transport(error.code)
        } catch let error as ProfileStoreError {
            throw error
        } catch {
            throw ProfileStoreError.downloadFailed
        }
    }
}

// URLSession delivers a single task's delegate callbacks on its serial delegate queue.
private final class ProfileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maximumBytes: Int
    private let result: AsyncThrowingStream<SubscriptionDownload, Error>.Continuation
    private var data = Data()
    private var usage: SubscriptionUsage?
    private var requiresHTTPS: Bool
    private var redirects = 0

    init(url: URL, maximumBytes: Int, result: AsyncThrowingStream<SubscriptionDownload, Error>.Continuation) {
        requiresHTTPS = url.scheme?.lowercased() == "https"
        self.maximumBytes = maximumBytes
        self.result = result
    }

    private func validateDestination(_ url: URL?) throws {
        guard let url else { throw ProfileStoreError.invalidSourceURL }
        try validateSubscriptionURL(url)
        let secure = url.scheme?.lowercased() == "https"
        guard !requiresHTTPS || secure else { throw ProfileStoreError.invalidSourceURL }
        requiresHTTPS = secure
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        do {
            try validateDestination(request.url)
            guard redirects < 10 else { throw URLError(.httpTooManyRedirects) }
            redirects += 1
            completionHandler(request)
        } catch {
            result.finish(throwing: error)
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw ProfileStoreError.downloadFailed }
            try validateDestination(http.url)
            guard (200..<300).contains(http.statusCode) else { throw ProfileStoreError.httpStatus(http.statusCode) }
            guard http.expectedContentLength <= maximumBytes else { throw ProfileStoreError.tooLarge }
            usage = SubscriptionUsage(header: http.value(forHTTPHeaderField: "Subscription-Userinfo"))
            completionHandler(.allow)
        } catch {
            result.finish(throwing: error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= maximumBytes - data.count else {
            result.finish(throwing: ProfileStoreError.tooLarge)
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { result.finish(throwing: error) }
        else {
            result.yield(SubscriptionDownload(data: data, usage: usage))
            result.finish()
        }
    }
}

func validateSubscriptionURL(_ url: URL) throws {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host, !host.isEmpty else { throw ProfileStoreError.invalidSourceURL }
}
