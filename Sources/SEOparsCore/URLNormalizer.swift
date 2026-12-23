import Foundation
import Synchronization

/// Правило Clean-param из robots.txt (директива Яндекса).
public struct CleanParamRule: Sendable, Equatable {
    public var params: [String]
    /// Префикс пути, может содержать `*`. Пусто — для всего сайта.
    public var pathPrefix: String

    public init(params: [String], pathPrefix: String) {
        self.params = params
        self.pathPrefix = pathPrefix
    }
}

/// Приводит URL к одному виду, чтобы одинаковые адреса не считались разными страницами.
///
/// Что делает:
/// - схема и хост в нижнем регистре, кириллический домен — в punycode, порт по умолчанию убирается;
/// - кириллица в пути и `%d0%ba`/`%D0%BA` сводятся к одному виду (верхний регистр hex);
/// - `.` и `..` в пути раскрываются, `#фрагмент` отбрасывается;
/// - параметры из списка «игнорировать» и Clean-param удаляются;
/// - последними – свои правила переписывания (P-6), если заданы: `URLRewriter`.
///
/// Чего не делает намеренно: не склеивает слэш на конце и регистр пути — это разные URL,
/// их дубли показываются как проблема.
public struct URLNormalizer: Sendable {
    public var ignoredParams: [String]
    public var cleanParams: [CleanParamRule]
    var rewriter: URLRewriter?

    public init(ignoredParams: [String] = [], cleanParams: [CleanParamRule] = []) {
        self.ignoredParams = ignoredParams.map { $0.lowercased() }
        self.cleanParams = cleanParams
    }

    /// Нормализация обхода: правила переписывания действуют только на адреса своего сайта, а он определяется
    /// по стартовым адресам до правил – увести обход на чужой хост правило не может.
    public init(_ config: CrawlConfig) {
        self.init(ignoredParams: config.ignoredParams)
        let start = Crawler.startAddresses(config).compactMap { resolve($0) }
        rewriter = URLRewriter(rules: config.rewriteRules, lowercase: config.lowercaseURLs, scope: CrawlScope(kind: config.scope, startURLs: start))
    }

    /// Нормализует ссылку и применяет правила переписывания. Возвращает nil для не-http ссылок.
    /// `page` – адрес страницы, на которой стоит ссылка: ссылка на саму себя не переписывается. Иначе страница, на которую
    /// привёл редирект (его цель правила не меняют), получила бы canonical «на другой адрес» вместо себя.
    public func normalize(_ raw: String, base: URL? = nil, page: String? = nil) -> String? {
        guard let url = resolve(raw, base: base) else { return nil }
        guard let rewriter, url != page else { return url }
        return rewriter.rewrite(url)
    }

    /// То же без правил переписывания: настоящий адрес, как его запросит браузер, – для цели редиректа.
    func resolve(_ raw: String, base: URL? = nil) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Браузеры вырезают переводы строк и табы внутри адреса.
        s.removeAll { $0 == "\n" || $0 == "\r" || $0 == "\t" }
        if s.isEmpty || s.hasPrefix("#") { return nil }
        let lower = s.lowercased()
        for scheme in ["mailto:", "tel:", "javascript:", "data:", "sms:", "skype:", "viber:", "whatsapp:", "callto:", "fax:", "ftp:", "file:", "blob:"] where lower.hasPrefix(scheme) {
            return nil
        }
        // Обратные слэши браузеры трактуют как прямые.
        if s.contains("\\") { s = s.replacingOccurrences(of: "\\", with: "/") }

        guard let resolved = URL(string: s, relativeTo: base)?.absoluteURL,
              let comps = URLComponents(url: resolved, resolvingAgainstBaseURL: true),
              let schemeRaw = comps.scheme?.lowercased(),
              schemeRaw == "http" || schemeRaw == "https"
        else { return nil }

        guard var host = comps.encodedHost?.lowercased(), !host.isEmpty else { return nil }
        if host.contains("%") {
            // На случай, если Foundation отдал хост percent-encoded: переводим в punycode.
            host = (host.removingPercentEncoding ?? host)
            host = Self.punycodeHost(host)
        }
        while host.hasSuffix(".") { host.removeLast() }
        if host.isEmpty { return nil }  // http://./

        var result = schemeRaw + "://" + host
        if let port = comps.port, !(schemeRaw == "http" && port == 80), !(schemeRaw == "https" && port == 443) {
            result += ":\(port)"
        }

        var path = comps.percentEncodedPath
        if path.isEmpty { path = "/" }
        path = Self.removeDotSegments(path)
        path = Self.normalizePercentEncoding(path)
        result += path

        if let query = comps.percentEncodedQuery, !query.isEmpty {
            let kept = query.split(separator: "&", omittingEmptySubsequences: true).filter { item in
                let name = String(item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                let decoded = (name.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? name).lowercased()
                return !shouldDrop(param: decoded, path: path)
            }
            if !kept.isEmpty {
                result += "?" + Self.normalizePercentEncoding(kept.joined(separator: "&"))
            }
        }
        return result
    }

    private func shouldDrop(param: String, path: String) -> Bool {
        for pattern in ignoredParams {
            if pattern.hasSuffix("*") {
                if param.hasPrefix(pattern.dropLast()) { return true }
            } else if param == pattern {
                return true
            }
        }
        for rule in cleanParams where rule.params.contains(where: { $0.lowercased() == param }) {
            if rule.pathPrefix.isEmpty || RobotsPattern.matches(pattern: rule.pathPrefix, path: path) {
                return true
            }
        }
        return false
    }

    // MARK: - Вспомогательное

    /// RFC 3986, 5.2.4.
    static func removeDotSegments(_ path: String) -> String {
        guard path.contains(".") else { return path }
        var input = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // Первый элемент пустой (путь начинается со «/»).
        if input.first == "" { input.removeFirst() }
        var output: [String] = []
        for (i, seg) in input.enumerated() {
            let isLast = i == input.count - 1
            if seg == "." {
                if isLast { output.append("") }
            } else if seg == ".." {
                if !output.isEmpty { output.removeLast() }
                if isLast { output.append("") }
            } else {
                output.append(seg)
            }
        }
        return "/" + output.joined(separator: "/")
    }

    /// Раскрывает %XX для незарезервированных символов и переводит остальные в верхний регистр.
    static func normalizePercentEncoding(_ s: String) -> String {
        guard s.contains("%") else { return s }
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == UInt8(ascii: "%"), i + 2 < bytes.count, let h = hexValue(bytes[i + 1]), let l = hexValue(bytes[i + 2]) {
                let v = h << 4 | l
                if isUnreserved(v) {
                    out.append(v)
                } else {
                    out.append(UInt8(ascii: "%"))
                    out.append(hexDigit(v >> 4))
                    out.append(hexDigit(v & 0xF))
                }
                i += 3
            } else if b == UInt8(ascii: "%") {
                // Одинокий «%» кодируем, чтобы адрес оставался валидным.
                out.append(contentsOf: Array("%25".utf8))
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    fileprivate static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    fileprivate static func hexDigit(_ v: UInt8) -> UInt8 {
        v < 10 ? UInt8(ascii: "0") + v : UInt8(ascii: "A") + v - 10
    }

    private static func isUnreserved(_ c: UInt8) -> Bool {
        switch c {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        case UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            true
        default:
            false
        }
    }

    static func punycodeHost(_ host: String) -> String {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        return c.encodedHost ?? host
    }

    // MARK: - Отображение

    /// Читаемый вид: кириллица в домене и пути вместо punycode и %XX.
    public static func display(_ url: String) -> String {
        guard let range = url.range(of: "://") else { return url }
        let scheme = url[..<range.lowerBound]
        let rest = url[range.upperBound...]
        let hostEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == ":" }) ?? rest.endIndex
        let host = String(rest[..<hostEnd])
        let tail = String(rest[hostEnd...])
        let shownHost = host.contains("xn--") ? Punycode.decodeHost(host) : host
        let shownTail = decodeForDisplay(tail)
        return "\(scheme)://\(shownHost)\(shownTail)"
    }

    /// Адрес для ячейки таблицы (P-31): у своего сайта – только путь с параметрами, чужой адрес – целиком.
    /// `shown` и `origin` – в читаемом виде (`display`), `origin` – схема, хост и порт стартового адреса без слэша.
    /// Свой сайт – точное совпадение схемы, хоста и порта: http и https, www и без www – разные адреса,
    /// и в таблице это должно быть видно.
    public static func pathDisplay(_ shown: String, origin: String) -> String {
        guard !origin.isEmpty, shown.hasPrefix(origin) else { return shown }
        let rest = shown.dropFirst(origin.count)
        switch rest.first {
        case nil: return "/"
        case "/": return String(rest)
        case "?": return "/" + rest
        default: return shown
        }
    }

    private static func decodeForDisplay(_ s: String) -> String {
        guard s.contains("%") else { return s }
        // Раскрываем только то, что даёт валидный UTF-8, служебные символы оставляем закодированными.
        var result = ""
        var bytes: [UInt8] = []
        func flush() {
            if bytes.isEmpty { return }
            if let str = String(bytes: bytes, encoding: .utf8), !str.contains(where: { "/?#&=%+ ".contains($0) }) {
                result += str
            } else {
                result += bytes.map { String(format: "%%%02X", $0) }.joined()
            }
            bytes.removeAll()
        }
        let chars = Array(s.utf8)
        var i = 0
        while i < chars.count {
            if chars[i] == UInt8(ascii: "%"), i + 2 < chars.count, let h = hexValue(chars[i + 1]), let l = hexValue(chars[i + 2]) {
                bytes.append(h << 4 | l)
                i += 3
            } else {
                flush()
                result += String(decoding: [chars[i]], as: UTF8.self)
                i += 1
            }
        }
        flush()
        return result
    }
}

// MARK: - Регулярки пользователя

/// Регулярка из настроек с пределом перебора – общая для переписывания (P-6), «Исключить» и «Обходить только» (P-747-22).
/// `(a+)+$` на длинном адресе не закончил бы работу никогда, а вместе с ним встал бы обход: «Пауза» и «Стоп» его ждут.
///
/// ICU сообщает о ходе поиска на каждой новой позиции строки и каждые 10 000 шагов перебора; предел – 200 таких сообщений
/// сверх двух длин адреса (для `(a+)+$` и 75 символов – 0,05 с), а не время, чтобы на любом Mac выражение вело себя одинаково.
struct BoundedRegex: Sendable {
    struct TooSlow: Error { let pattern: String }

    let pattern: String
    private let regex: NSRegularExpression

    /// nil – строка пустая или выражение с ошибкой.
    init?(_ pattern: String) {
        guard !pattern.isEmpty, let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        self.pattern = pattern
        self.regex = regex
    }

    /// Выражение с ошибкой. Пустая строка – не ошибка: она ничего не делает.
    static func isInvalid(_ pattern: String) -> Bool { !pattern.isEmpty && BoundedRegex(pattern) == nil }

    func matches(_ s: String) throws(TooSlow) -> Bool { try !find(in: s, onlyFirst: true).isEmpty }

    /// Все совпадения с заменой.
    func replace(in s: String, with template: String) throws(TooSlow) -> String {
        let matches = try find(in: s, onlyFirst: false)
        if matches.isEmpty { return s }
        let ns = s as NSString
        var out = "", from = 0
        for m in matches {
            out += ns.substring(with: NSRange(location: from, length: m.range.location - from))
            out += regex.replacementString(for: m, in: s, offset: 0, template: template)
            from = m.range.upperBound
        }
        return out + ns.substring(from: from)
    }

    /// Первое совпадение на странице – первая группа, а без групп целиком – и сколько их всего (P-1066). Предел здесь – время, а не число сообщений:
    /// страница в тысячу раз длиннее адреса, и предел по её длине отпустил бы перебору минуты.
    func first(in page: NSString, limit: Duration = .seconds(1)) throws(TooSlow) -> (text: String?, count: Int) {
        var text: String?, count = 0, calls = 0, failed = false
        // Сон Mac посреди страницы – не перебор.
        let clock = SuspendingClock(), end = clock.now + limit
        regex.enumerateMatches(in: page as String, options: .reportProgress, range: NSRange(location: 0, length: page.length)) { match, flags, stop in
            if let match {
                count += 1
                if count == 1 {
                    let groups = (1..<match.numberOfRanges).map(match.range(at:)).filter { $0.location != NSNotFound }
                    text = page.substring(with: groups.first ?? match.range)
                }
            }
            calls += 1
            // Сообщения идут на каждой позиции страницы, а внутри перебора – раз в 10 000 шагов (0,1 мс): часы – на каждом 64-м.
            failed = failed || flags.contains(.internalError) || (calls % 64 == 0 && clock.now > end)
            if failed { stop.pointee = true }
        }
        if failed { throw TooSlow(pattern: pattern) }
        return (text, count)
    }

    private func find(in s: String, onlyFirst: Bool) throws(TooSlow) -> [NSTextCheckingResult] {
        let length = (s as NSString).length
        var matches: [NSTextCheckingResult] = []
        var steps = 0, failed = false
        regex.enumerateMatches(in: s, options: .reportProgress, range: NSRange(location: 0, length: length)) { match, flags, stop in
            if let match { matches.append(match) } else { steps += 1 }
            failed = failed || flags.contains(.internalError) || steps > 2 * length + 200
            if failed || (onlyFirst && match != nil) { stop.pointee = true }
        }
        if failed { throw TooSlow(pattern: pattern) }
        return matches
    }
}

// MARK: - Переписывание (P-6)

/// Правило «регулярка → замена». В замене `$1` – группа из регулярки, пустая замена удаляет найденное.
public struct URLRewriteRule: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var pattern: String
    public var replacement: String

    public init(pattern: String, replacement: String) {
        self.pattern = pattern
        self.replacement = replacement
    }

    public var isInvalid: Bool { BoundedRegex.isInvalid(pattern) }
    public var summary: String { "\(pattern) → \(replacement.isEmpty ? "(пусто)" : replacement)" }
}

/// Переписывает нормализованный адрес: правила по порядку, каждое – все совпадения, затем, если включено, нижний регистр.
/// Регулярка видит адрес таким, каким он лежит в файле обхода: кириллица – в виде `%D0%…`, домен .рф – в punycode.
///
/// `scope` – граница обхода: чужие адреса не меняются, а адрес, который правило увело на чужой хост, превратило в не-адрес
/// или меняет ещё раз при повторном применении (относительные ссылки росли бы без конца), остаётся прежним. О каждом
/// таком случае – одна запись, `takeProblems`. Без `scope` правило может сменить и домен: так адреса «до» сопоставляются
/// с адресами «после» при сравнении обходов (SPEC, «Сравнение двух обходов»).
///
/// Класс, а не структура: копии `URLNormalizer` в потоках обходчика делят список отключённых правил.
public final class URLRewriter: Sendable {
    private enum Problem: Error { case tooSlow(Int), notAddress(String), foreignHost(String), unstable(String) }
    private struct State { var disabled: Set<Int> = [], seen: Set<String> = [], new: [String] = [] }

    private let rules: [(regex: BoundedRegex, replacement: String)]
    private let lowercase: Bool
    private let scope: CrawlScope?
    private let state = Mutex(State())

    /// nil – переписывать нечего: правил нет и регистр не меняется.
    public init?(rules: [URLRewriteRule], lowercase: Bool, scope: CrawlScope?) {
        self.rules = rules.compactMap { rule in BoundedRegex(rule.pattern).map { ($0, rule.replacement) } }
        self.lowercase = lowercase
        self.scope = scope
        if self.rules.isEmpty, !lowercase { return nil }
    }

    /// Адрес после правил или тот же, если его не удалось переписать.
    public func rewrite(_ url: String) -> String {
        if let scope, !scope.isInternal(url) { return url }
        do {
            let new = try apply(url)
            if new != url, scope != nil, try apply(new) != new { throw Problem.unstable(new) }
            return new
        } catch {
            if let problem = error as? Problem { report(problem, url) }
            return url
        }
    }

    /// Новые записи о правилах, которые не сработали: по одной на правило и на вид причины.
    func takeProblems() -> [String] {
        state.withLock { s in
            defer { s.new = [] }
            return s.new
        }
    }

    private func apply(_ url: String) throws -> String {
        let disabled = state.withLock { $0.disabled }
        var s = url
        for (i, r) in rules.enumerated() where !disabled.contains(i) {
            do { s = try r.regex.replace(in: s, with: r.replacement) } catch { throw Problem.tooSlow(i) }
        }
        var new = url
        if s != url {
            guard let clean = URLNormalizer().resolve(s) else { throw Problem.notAddress(s) }
            new = clean
        }
        if lowercase { new = Self.lowercased(new) }
        if new == url { return url }
        if let scope, !scope.isInternal(new) { throw Problem.foreignHost(new) }
        return new
    }

    /// Нижний регистр и для кириллицы: `%D0%9A` («К») → `%D0%BA` («к»). Закодированные `%2F` и подобные остаются закодированными.
    static func lowercased(_ url: String) -> String {
        let b = Array(url.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            var encoded: [UInt8] = []
            while i + 2 < b.count, b[i] == UInt8(ascii: "%"), let h = URLNormalizer.hexValue(b[i + 1]), let l = URLNormalizer.hexValue(b[i + 2]) {
                encoded.append(h << 4 | l)
                i += 3
            }
            if !encoded.isEmpty {
                for c in String(bytes: encoded, encoding: .utf8).map({ Array($0.lowercased().utf8) }) ?? encoded {
                    out += [UInt8(ascii: "%"), URLNormalizer.hexDigit(c >> 4), URLNormalizer.hexDigit(c & 0xF)]
                }
                continue
            }
            out.append((UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(b[i]) ? b[i] + 32 : b[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func report(_ problem: Problem, _ url: String) {
        let from = "адрес \(URLNormalizer.display(url))", work = scope == nil ? "сопоставляются" : "обходятся"
        let (key, text) = switch problem {
        case .tooSlow(let i):
            ("slow \(i)", "Правило переписывания «\(rules[i].regex.pattern)» перебирает слишком много вариантов и \(scope == nil ? "отключено, часть адресов сопоставлена без него: упростите регулярку и сравните заново" : "отключено, адреса после него могут повторяться: упростите регулярку и начните обход заново")")
        case .notAddress(let new):
            ("address", "Правила переписывания превратили \(from) в «\(new)», это не адрес страницы. Такие адреса \(work) без правил")
        case .foreignHost(let new):
            ("host", "Правила переписывания уводят \(from) на чужой хост: \(URLNormalizer.display(new)). Такие адреса обходятся без правил")
        case .unstable(let new):
            ("unstable", "Правила переписывания меняют свой же результат: \(from) → \(URLNormalizer.display(new)) и при повторе снова другой. Такие адреса обходятся без правил")
        }
        state.withLock { s in
            if case .tooSlow(let i) = problem { s.disabled.insert(i) }
            if s.seen.insert(key).inserted { s.new.append(text) }
        }
    }

    /// Поле проверки «адрес до / после»: той же функцией, что в обходе. nil – введён не адрес.
    public static func preview(_ address: String, config: CrawlConfig) -> (before: String, after: String, problem: String?)? {
        guard let before = URLNormalizer(ignoredParams: config.ignoredParams).resolve(Crawler.withScheme(address)) else { return nil }
        let scope = CrawlScope(kind: config.scope, startURLs: [before])
        guard let rewriter = URLRewriter(rules: config.rewriteRules, lowercase: config.lowercaseURLs, scope: scope) else { return (before, before, nil) }
        let after = rewriter.rewrite(before)
        return (before, after, rewriter.takeProblems().first)
    }
}

/// Декодер punycode (RFC 3492) для показа доменов .рф.
public enum Punycode {
    public static func decodeHost(_ host: String) -> String {
        host.split(separator: ".", omittingEmptySubsequences: false).map { label -> String in
            let l = String(label)
            if l.lowercased().hasPrefix("xn--"), let decoded = decode(String(l.dropFirst(4))) {
                return decoded
            }
            return l
        }.joined(separator: ".")
    }

    /// nil – не punycode или числа в нём переполняются (RFC 3492, 6.4): домен из чужой ссылки бывает любым (P-747-31).
    public static func decode(_ input: String) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        var n = 128, i = 0, bias = 72
        var output: [Unicode.Scalar] = []
        var chars = Array(input.unicodeScalars)
        if let delim = chars.lastIndex(of: "-") {
            output = Array(chars[..<delim])
            chars = Array(chars[(delim + 1)...])
        }
        var pos = 0
        func adapt(_ delta: Int, _ numPoints: Int, _ first: Bool) -> Int {
            var d = first ? delta / damp : delta / 2
            d += d / numPoints
            var k = 0
            while d > ((base - tMin) * tMax) / 2 {
                d /= base - tMin
                k += base
            }
            return k + (base - tMin + 1) * d / (d + skew)
        }
        while pos < chars.count {
            let oldI = i
            var w = 1
            var k = base
            while true {
                guard pos < chars.count else { return nil }
                let c = chars[pos].value
                pos += 1
                let digit: Int
                switch c {
                case 0x30...0x39: digit = Int(c) - 22
                case 0x41...0x5A: digit = Int(c) - 0x41
                case 0x61...0x7A: digit = Int(c) - 0x61
                default: return nil
                }
                i += digit * w
                guard i <= Int(Int32.max) else { return nil }
                let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if digit < t { break }
                w *= base - t
                guard w <= Int(Int32.max) else { return nil }
                k += base
            }
            bias = adapt(i - oldI, output.count + 1, oldI == 0)
            n += i / (output.count + 1)
            i %= output.count + 1
            guard let scalar = Unicode.Scalar(n) else { return nil }
            output.insert(scalar, at: i)
            i += 1
        }
        var s = ""
        s.unicodeScalars.append(contentsOf: output)
        return s
    }
}
