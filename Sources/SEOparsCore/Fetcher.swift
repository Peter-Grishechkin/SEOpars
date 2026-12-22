import Foundation

public struct FetchResult: Sendable {
    public var statusCode: Int = 0
    public var headers: [String: String] = [:]
    public var body = Data()
    public var responseTimeMs = 0
    public var error: String?
    public var truncated = false

    public var contentType: String { headers["content-type"] ?? "" }
    public var location: String? { headers["location"] }
}

/// Не даёт URLSession молча идти по редиректам: каждый 3xx записывается отдельной строкой.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

public final class Fetcher: Sendable {
    let session: URLSession
    /// Свои заголовки и cookie (P-23). Проверяются на каждом запросе: чужому хосту не достаётся ни то, ни другое.
    let access: SiteAccess

    init(timeout: TimeInterval, maxConnections: Int, access: SiteAccess, protocolClasses: [AnyClass]? = nil) {
        self.access = access
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 3
        cfg.httpMaximumConnectionsPerHost = max(1, maxConnections)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        // Хранилище у ephemeral своё, в памяти: cookie не доходят ни до другого обхода, ни до диска.
        cfg.httpShouldSetCookies = access.cookies
        cfg.httpCookieAcceptPolicy = access.cookies ? .always : .never
        if let protocolClasses { cfg.protocolClasses = protocolClasses + (cfg.protocolClasses ?? []) }
        session = URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    /// Те же настройки и те же cookie, другой предел соединений (у готовой URLSession его не сменить, P-661) или другие заголовки.
    init(_ other: Fetcher, maxConnections: Int, access: SiteAccess) {
        self.access = access
        let cfg = other.session.configuration
        cfg.httpMaximumConnectionsPerHost = max(1, maxConnections)
        session = URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Запрос страницы: с теми же заголовками её просит и отрисовка (P-30), чтобы сервер отдал то же самое.
    public static func request(_ url: URL, userAgent: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("ru-RU,ru;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        return req
    }

    /// То же со своими заголовками и cookie обхода, если адрес в его границах.
    public func request(_ url: URL, userAgent: String) -> URLRequest {
        var req = Self.request(url, userAgent: userAgent)
        req.httpShouldHandleCookies = access.acceptsCookies(from: url)
        for (name, value) in access.headers(for: url) { req.setValue(value.secret, forHTTPHeaderField: name) }
        // Со своим заголовком Cookie URLSession принятые cookie не добавляет.
        if let own = req.value(forHTTPHeaderField: "Cookie") {
            req.setValue(([own] + accepted(for: url).map { "\($0.name)=\($0.value)" }).joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        return req
    }

    private func accepted(for url: URL) -> [HTTPCookie] {
        access.acceptsCookies(from: url) ? session.configuration.httpCookieStorage?.cookies(for: url) ?? [] : []
    }

    /// Cookie для отрисовки (P-30): принятые обходом и из своего заголовка Cookie – его WebKit из запроса не берёт.
    public func cookies(for url: URL) -> [HTTPCookie] {
        let own = access.headers(for: url).first { $0.key.lowercased() == "cookie" }?.value.secret ?? ""
        return accepted(for: url) + own.split(separator: ";").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let host = url.host() else { return nil }
            // На https-странице – Secure: по http такая cookie не уйдёт, как и остальные заголовки (`SiteAccess`).
            let secure: [HTTPCookiePropertyKey: Any] = url.scheme?.lowercased() == "https" ? [.secure: "TRUE"] : [:]
            return HTTPCookie(properties: secure.merging([.name: parts[0], .value: parts[1], .domain: host, .path: "/"]) { $1 })
        }
    }

    /// Загружает адрес. Тело читается только если `wantBody` вернул true для Content-Type.
    public func fetch(_ url: URL, userAgent: String, maxBytes: Int, wantBody: @Sendable (String) -> Bool) async -> FetchResult {
        let req = request(url, userAgent: userAgent)
        var result = FetchResult()
        let start = ContinuousClock.now
        do {
            let (bytes, response) = try await session.bytes(for: req)
            result.responseTimeMs = Self.ms(since: start)
            guard let http = response as? HTTPURLResponse else {
                bytes.task.cancel()
                result.error = "Не HTTP-ответ"
                return result
            }
            result.statusCode = http.statusCode
            for (k, v) in http.allHeaderFields {
                if let k = k as? String { result.headers[k.lowercased()] = "\(v)" }
            }
            if wantBody(result.contentType) {
                var data = Data()
                if http.expectedContentLength > 0 { data.reserveCapacity(Int(min(http.expectedContentLength, Int64(maxBytes)))) }
                for try await byte in bytes {
                    data.append(byte)
                    if data.count >= maxBytes {
                        result.truncated = true
                        break
                    }
                }
                if result.truncated { bytes.task.cancel() }
                result.body = data
            } else {
                bytes.task.cancel()
            }
        } catch {
            if result.statusCode == 0 {
                result.responseTimeMs = Self.ms(since: start)
                result.error = Self.describe(error)
            } else if (200..<300).contains(result.statusCode) {
                // Соединение оборвалось посреди тела (P-747-3): содержимого нет, и страница – «Нет ответа», а не 200
                // без проблем. Остальным кодам тело не нужно: 404, 429 и редирект остаются собой.
                result.statusCode = 0
                result.error = Self.describe(error)
            }
        }
        return result
    }

    static func ms(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    public static func describe(_ error: Error) -> String {
        guard let e = error as? URLError else { return error.localizedDescription }
        switch e.code {
        case .timedOut: return "Тайм-аут"
        case .cannotFindHost, .dnsLookupFailed: return "Домен не найден"
        case .cannotConnectToHost: return "Нет соединения с сервером"
        case .networkConnectionLost: return "Соединение прервано"
        case .notConnectedToInternet: return "Нет интернета"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            return "Ошибка SSL: \(e.localizedDescription)"
        case .httpTooManyRedirects: return "Слишком много редиректов"
        case .badServerResponse: return "Некорректный ответ сервера"
        case .cancelled: return "Отменено"
        default: return e.localizedDescription
        }
    }
}
