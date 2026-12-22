import Foundation
import Security
import Synchronization

// Доступ к сайту по белому списку владельца (P-23): свои HTTP-заголовки и cookie. Значения заголовков – возможно, секретные
// токены: они есть только в Связке ключей и в запросе. В настройках и файле обхода – одни имена.

/// Свой заголовок запроса. Значение отдаёт `HeaderVault`.
public struct CustomHeader: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var name: String

    public init(name: String) { self.name = name }

    /// Этими заголовками управляет сама сеть macOS или другая настройка: своё значение сломало бы запрос или разбор ответа.
    private static let reserved: Set<String> = ["host", "connection", "content-length", "transfer-encoding", "te", "trailer", "upgrade",
                                                "keep-alive", "expect", "range", "accept-encoding"]

    /// Почему такое имя нельзя. nil – можно.
    public static func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return "У заголовка нет имени" }
        guard name.utf8.allSatisfy({ c in UInt8(ascii: "0")...UInt8(ascii: "9") ~= c || UInt8(ascii: "a")...UInt8(ascii: "z") ~= c | 0x20 || "!#$%&'*+-.^_`|~".utf8.contains(c) }) else {
            return "В имени заголовка допустимы только латинские буквы, цифры и дефис"
        }
        let lower = name.lowercased()
        if lower == "user-agent" { return "User-Agent задаётся отдельной настройкой (в CLI – ключом --user-agent)" }
        if reserved.contains(lower) || lower.hasPrefix("proxy-") { return "Заголовок \(name) служебный, его задать нельзя" }
        return nil
    }

    /// Почему такое значение нельзя. Самого значения в тексте нет.
    public static func valueProblem(_ value: String, name: String) -> String? {
        if value.trimmingCharacters(in: .whitespaces).isEmpty { return "У заголовка \(name) нет значения" }
        // Перевод строки в значении дописал бы в запрос ещё один заголовок.
        if value.utf8.contains(where: { $0 < 0x20 && $0 != 0x09 || $0 >= 0x7F }) {
            return "В значении заголовка \(name) допустимы только латинские буквы, цифры и знаки, без переводов строки"
        }
        return nil
    }
}

/// Значение заголовка: не печатается ни в тексте, ни в отладочном выводе.
struct HeaderValue: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let secret: String
    var description: String { "•••" }
    var debugDescription: String { "•••" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// Хранилище значений. Запись привязана к сайту: имена заголовков переходят в новый обход вместе с настройками,
/// а токен одного сайта не должен уйти на другой.
public protocol HeaderVault: Sendable {
    func value(site: String, name: String) throws -> String?
    func save(_ value: String, site: String, name: String) throws
}

/// Связка ключей. Подпись приложения ad-hoc: после обновления и при чтении записи другой программой (CLI) macOS может спросить разрешение.
public struct KeychainVault: HeaderVault {
    public init() {}

    private func item(_ site: String, _ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "SEOpars: заголовки обхода", kSecAttrAccount: "\(site) \(name.lowercased())"]
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status != errSecSuccess else { return }
        throw StoreError(description: "Связка ключей: не удалось \(action) – \(SecCopyErrorMessageString(status, nil) as String? ?? "код \(status)")")
    }

    public func value(site: String, name: String) throws -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item(site, name).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status, "прочитать значение заголовка \(name)")
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    public func save(_ value: String, site: String, name: String) throws {
        let data = [kSecValueData: Data(value.utf8)] as [CFString: Any]
        var status = SecItemUpdate(item(site, name) as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            let new = item(site, name).merging(data) { $1 }.merging([kSecAttrLabel: "SEOpars: \(name) для \(site)"]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        try check(status, "сохранить значение заголовка \(name)")
    }
}

/// Значения в памяти: из ключей CLI, с Связкой на случай, если значения там нет, и в тестах.
public final class MemoryVault: HeaderVault {
    private let values: Mutex<[String: String]>
    private let fallback: (any HeaderVault)?

    /// `values`: имя заголовка → значение для любого сайта.
    public init(_ values: [String: String] = [:], fallback: (any HeaderVault)? = nil) {
        self.values = Mutex(Dictionary(values.map { ($0.lowercased(), $1) }) { $1 })
        self.fallback = fallback
    }

    public func value(site: String, name: String) throws -> String? {
        if let own = values.withLock({ $0["\(site) \(name.lowercased())"] ?? $0[name.lowercased()] }) { return own }
        // Прочитанное запоминается: второй раз Связка разрешения не спросит.
        guard let value = try fallback?.value(site: site, name: name) else { return nil }
        try save(value, site: site, name: name)
        return value
    }

    public func save(_ value: String, site: String, name: String) throws {
        values.withLock { $0["\(site) \(name.lowercased())"] = value }
    }
}

extension CrawlConfig {
    /// Сайт, к которому относятся значения заголовков: хост первого стартового адреса без `www.`.
    public var headerSite: String? {
        Crawler.startAddresses(self).lazy.compactMap { URLNormalizer().resolve($0) }.first
            .flatMap(CrawlScope.host).map(CrawlScope.baseHost)
    }

    /// Сохраняет введённые в окне значения: id заголовка → значение. Пустое не трогает сохранённое раньше.
    public func saveHeaderValues(_ values: [UUID: String], to vault: any HeaderVault) throws {
        guard let site = headerSite else { return }
        for h in customHeaders {
            guard let value = values[h.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            if let problem = CustomHeader.nameProblem(h.name) ?? CustomHeader.valueProblem(value, name: h.name) { throw StoreError(description: problem) }
            try vault.save(value, site: site, name: h.name)
        }
    }

    func headerValues(from vault: any HeaderVault) throws -> [String: HeaderValue] {
        guard !customHeaders.isEmpty, let site = headerSite else { return [:] }
        var values: [String: HeaderValue] = [:]
        for h in customHeaders {
            guard let value = try vault.value(site: site, name: h.name) else {
                throw StoreError(description: "Для заголовка \(h.name) нет значения в Связке ключей (сайт \(Punycode.decodeHost(site))). Без него сайт ответит как обычному роботу. "
                    + "Введите его в настройках обхода, в CLI – ключом --header \"\(h.name): значение\"")
            }
            if let problem = CustomHeader.valueProblem(value, name: h.name) { throw StoreError(description: problem) }
            values[h.name] = HeaderValue(secret: value)
        }
        return values
    }
}

/// Что и на какие адреса отправляет обходчик. Каждый запрос проверяется отдельно, редиректы сам загрузчик не проходит,
/// поэтому заголовок не уйдёт вслед за переходом на чужой хост.
struct SiteAccess: Sendable, Equatable {
    var headers: [String: HeaderValue] = [:]
    let cookies: Bool
    /// Заголовки – только сайту первого стартового адреса: в списке URL бывают разные сайты, а токен выдал один.
    private let headerScope: CrawlScope
    private let cookieScope: CrawlScope
    private let secureOnly: Bool

    init(_ config: CrawlConfig) {
        cookies = config.acceptCookies
        let start = Crawler.startAddresses(config).compactMap { URLNormalizer().resolve($0) }
        headerScope = CrawlScope(kind: config.scope, startURLs: Array(start.prefix(1)))
        cookieScope = CrawlScope(kind: config.scope, startURLs: start)
        secureOnly = start.first?.hasPrefix("https://") == true
    }

    /// Через нормализацию, а не разбором строки: в `https://site.ru:x@чужой/` запрос уйдёт на чужой хост.
    private func isInside(_ scope: CrawlScope, _ url: URL) -> Bool {
        URLNormalizer().resolve(url.absoluteString).map(scope.isInternal) ?? false
    }

    /// Обход начат по https – по http значение не отправляется: оно ушло бы открытым текстом.
    func headers(for url: URL) -> [String: HeaderValue] {
        isInside(headerScope, url) && (!secureOnly || url.scheme?.lowercased() == "https") ? headers : [:]
    }

    func acceptsCookies(from url: URL) -> Bool { cookies && isInside(cookieScope, url) }
}
