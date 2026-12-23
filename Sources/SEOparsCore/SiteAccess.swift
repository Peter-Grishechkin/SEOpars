import Foundation
import Security
import Synchronization

// Доступ к сайту по белому списку владельца (P-23): свои HTTP-заголовки и cookie. Значения заголовков – возможно, секретные
// токены: они есть только в Связке ключей и в запросе. В настройках и файле обхода – одни имена. Логин и пароль закрытого стенда
// (P-1069) – тот же механизм: из них собирается заголовок Authorization.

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
/// а токен одного сайта не должен уйти на другой. `name` – имя заголовка или `CrawlConfig.passwordName`.
public protocol HeaderVault: Sendable {
    func value(site: String, name: String) throws -> String?
    func save(_ value: String, site: String, name: String) throws
}

/// Регистр в имени заголовка не важен, а в логине важен: записи с паролем отличаются пробелом в имени.
private func vaultKey(_ name: String) -> String { name.contains(" ") ? name : name.lowercased() }

/// Связка ключей. Подпись приложения ad-hoc: после обновления и при чтении записи другой программой (CLI) macOS может спросить разрешение.
public struct KeychainVault: HeaderVault {
    public init() {}

    private func item(_ site: String, _ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "SEOpars: заголовки обхода", kSecAttrAccount: "\(site) \(vaultKey(name))"]
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status != errSecSuccess else { return }
        throw StoreError(description: "Связка ключей: не удалось \(action) – \(SecCopyErrorMessageString(status, nil) as String? ?? "код \(status)")")
    }

    public func value(site: String, name: String) throws -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item(site, name).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status, "прочитать «\(name)» для \(site)")
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    public func save(_ value: String, site: String, name: String) throws {
        let data = [kSecValueData: Data(value.utf8)] as [CFString: Any]
        var status = SecItemUpdate(item(site, name) as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            let new = item(site, name).merging(data) { $1 }.merging([kSecAttrLabel: "SEOpars: \(name) для \(site)"]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        try check(status, "сохранить «\(name)» для \(site)")
    }
}

/// Значения в памяти: из ключей CLI, с Связкой на случай, если значения там нет, и в тестах.
public final class MemoryVault: HeaderVault {
    private let values: Mutex<[String: String]>
    private let fallback: (any HeaderVault)?

    /// `values`: имя заголовка → значение для любого сайта.
    public init(_ values: [String: String] = [:], fallback: (any HeaderVault)? = nil) {
        self.values = Mutex(Dictionary(values.map { (vaultKey($0), $1) }) { $1 })
        self.fallback = fallback
    }

    public func value(site: String, name: String) throws -> String? {
        if let own = values.withLock({ $0["\(site) \(vaultKey(name))"] ?? $0[vaultKey(name)] }) { return own }
        // Прочитанное запоминается: второй раз Связка разрешения не спросит.
        guard let value = try fallback?.value(site: site, name: name) else { return nil }
        try save(value, site: site, name: name)
        return value
    }

    public func save(_ value: String, site: String, name: String) throws {
        values.withLock { $0["\(site) \(vaultKey(name))"] = value }
    }
}

extension CrawlConfig {
    /// Первый верный стартовый адрес. Список дальше него не читается: окно спрашивает на каждую букву, а адресов бывает 50 000 (P-747-47).
    private var firstAddress: String? {
        for address in mode == .list ? listURLs : [startURL] {
            if let url = URLNormalizer().resolve(Crawler.withScheme(address)) { return url }
        }
        return nil
    }

    /// Сайт, к которому относятся значения заголовков: хост первого стартового адреса без `www.`.
    public var headerSite: String? { firstAddress.flatMap(CrawlScope.host).map(CrawlScope.baseHost) }

    /// Сохраняет введённые в окне значения: id заголовка → значение, `passwordField` → пароль. Пустое не трогает сохранённое раньше.
    public func saveHeaderValues(_ values: [UUID: String], to vault: any HeaderVault) throws {
        guard let site = headerSite else { return }
        for h in customHeaders {
            guard let value = values[h.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            if let problem = CustomHeader.nameProblem(h.name) ?? CustomHeader.valueProblem(value, name: h.name) { throw StoreError(description: problem) }
            try vault.save(value, site: site, name: h.name)
        }
        // Пробелы по краям – часть пароля, а перевод строки попадает только при вставке.
        if !login.isEmpty, let password = values[Self.passwordField]?.trimmingCharacters(in: .newlines), !password.isEmpty {
            if let problem = loginProblem ?? Self.passwordProblem(password) { throw StoreError(description: problem) }
            try vault.save(password, site: site, name: Self.passwordName(login))
        }
    }

    func headerValues(from vault: any HeaderVault) throws -> [String: HeaderValue] {
        guard !customHeaders.isEmpty || !login.isEmpty, let site = headerSite else { return [:] }
        if let loginProblem { throw StoreError(description: loginProblem) }
        var values: [String: HeaderValue] = [:]
        for h in customHeaders {
            guard let value = try vault.value(site: site, name: h.name) else {
                throw StoreError(description: "Для заголовка \(h.name) нет значения в Связке ключей (сайт \(Punycode.decodeHost(site))). Без него сайт ответит как обычному роботу. "
                    + "Введите его в настройках обхода, в CLI – ключом --header \"\(h.name): значение\"")
            }
            if let problem = CustomHeader.valueProblem(value, name: h.name) { throw StoreError(description: problem) }
            values[h.name] = HeaderValue(secret: value)
        }
        guard !login.isEmpty else { return values }
        guard let password = try vault.value(site: site, name: Self.passwordName(login)) else {
            throw StoreError(description: "Для логина \(login) нет пароля в Связке ключей (сайт \(Punycode.decodeHost(site))). Введите его в настройках обхода, "
                + "в CLI – ключ --user \(login). Если сайт открыт без пароля, начните новый обход без логина.")
        }
        if let problem = Self.passwordProblem(password) { throw StoreError(description: problem) }
        // «й» и «é» бывают одним символом и двумя: сервер сверяет байты, а RFC 7617 с UTF-8 требует слитный вид, NFC.
        let pair = "\(login):\(password)".precomposedStringWithCanonicalMapping
        values["Authorization"] = HeaderValue(secret: "Basic " + Data(pair.utf8).base64EncodedString())
        return values
    }
}

// MARK: - Логин и пароль (P-1069)

extension CrawlConfig {
    /// Под этим id пароль лежит среди введённых в окне значений заголовков.
    public static let passwordField = UUID()

    /// Имя записи с паролем. Пробела в имени заголовка не бывает, а логин внутри не даёт взять пароль от прежнего логина.
    public static func passwordName(_ login: String) -> String { "пароль \(login.precomposedStringWithCanonicalMapping)" }

    private static func hasControlCharacters(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.generalCategory == .control } }

    /// Почему с таким логином войти нельзя. nil – можно или вход не нужен.
    public var loginProblem: String? {
        if login.isEmpty { return nil }
        if login.contains(":") { return "В логине не может быть двоеточия: сервер отделяет им логин от пароля. Пароль вводится отдельно" }
        if Self.hasControlCharacters(login) { return "В логине не может быть переводов строки и других управляющих символов" }
        if customHeaders.contains(where: { $0.name.lowercased() == "authorization" }) {
            return "Заданы и логин с паролем, и свой заголовок Authorization: сайт получит только один. Уберите что-то из них"
        }
        return nil
    }

    /// Почему такой пароль нельзя. Самого пароля в тексте нет.
    public static func passwordProblem(_ password: String) -> String? {
        if password.isEmpty { return "Пароль пуст" }
        return hasControlCharacters(password) ? "В пароле не может быть переводов строки и других управляющих символов" : nil
    }

    /// Стенды часто открыты только по http, поэтому обход не запрещается. nil – предупреждать не о чем.
    public var passwordWarning: String? {
        guard !login.isEmpty, firstAddress?.hasPrefix("http://") == true else { return nil }
        return "Адрес начинается с http://, поэтому пароль уйдёт открытым текстом: его увидит любой, кто перехватит трафик. Если стенд открывается по https, начните с https://"
    }

    /// Есть ли в адресе логин и пароль: `https://логин:пароль@сайт.ру`. Смотрит на текст: с «/» или «#» в пароле адрес разобрался бы неверно.
    public static func hasCredentials(_ address: String) -> Bool {
        Crawler.withScheme(address).range(of: "^https?://([a-z]+://)?([^/?#]+@|[^/?#:@]+:[0-9]*[^/?#@0-9][^/?#@]*[/?#].*@)",
                                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Адреса с паролем внутри не принимаются: они целиком лежат в файле обхода, в журнале и в списке обходов.
    var addressProblem: String? {
        let place: String
        if mode == .spider, Self.hasCredentials(startURL) {
            place = "адреса сайта"
        } else if mode == .list, let i = listURLs.firstIndex(where: Self.hasCredentials) {
            place = "адреса № \(i + 1) в списке"
        } else if Self.hasCredentials(sitemapURL) {
            place = "адреса sitemap"
        } else {
            return nil
        }
        return "Уберите логин и пароль из \(place): адрес записывается в файл обхода. Укажите их в настройках обхода, раздел «Вход по логину и паролю», в CLI – ключом --user"
    }

    /// Для настроек приложения: черновик пишется на диск при каждом изменении, адрес или логин с паролем внутри туда не попадает.
    public var withoutCredentials: CrawlConfig {
        var c = self
        if Self.hasCredentials(startURL) { c.startURL = "" }
        if login.contains(":") { c.login = "" }
        c.listURLs.removeAll(where: Self.hasCredentials)
        if Self.hasCredentials(sitemapURL) { c.sitemapURL = "" }
        return c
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
