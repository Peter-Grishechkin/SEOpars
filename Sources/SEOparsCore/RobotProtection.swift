import Foundation

// Похоже ли, что сайт не пускает робота (P-23-4, P-765). Один счётчик, два текста: сайт защищён от роботов вообще или
// CDN проверяет поискового робота по IP. User-Agent SEOpars сам не меняет: отчёт врал бы о том, чем обходили.
// Там же – закрытый стенд (P-1069): вход по паролю и robots.txt, который запрещает весь сайт.

/// Редирект на тот же адрес с проверкой cookie: «307 на себя же с `?__rr=1`» и Set-Cookie в ответе.
enum CookieCheck: Sendable {
    /// У адреса появился новый параметр. Бывает и на открытых сайтах: `/x` → `/x?city=…` с кодом 200.
    case first
    /// Адрес тот же или у параметра новое значение (`__rr=1` → `__rr=2`): проверка идёт по кругу, cookie сайт не получил.
    case repeated

    /// Адреса нормализованные. nil – обычный редирект.
    static func of(from: String, to: String) -> CookieCheck? {
        if from == to { return .repeated }
        func split(_ url: String) -> (page: Substring, query: [Substring]) {
            let parts = url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            return (parts[0], parts.count > 1 ? parts[1].split(separator: "&") : [])
        }
        func name(_ item: Substring) -> Substring { item.prefix { $0 != "=" } }
        let a = split(from), b = split(to)
        let new = b.query.filter { !a.query.contains($0) }
        guard a.page == b.page, !new.isEmpty else { return nil }
        let known = Set(a.query.map(name))
        return new.contains { known.contains(name($0)) } ? .repeated : .first
    }
}

extension FetchResult {
    func isCookieCheck(_ url: URL) -> Bool {
        guard (300..<400).contains(statusCode), headers["set-cookie"] != nil, let location,
              let from = URLNormalizer().resolve(url.absoluteString), let to = URLNormalizer().resolve(location, base: url) else { return false }
        return CookieCheck.of(from: from, to: to) != nil
    }
}

/// Отказы роботу среди ответов обхода. Только суммы: при открытии файла страницы идут в другом порядке, чем загружались,
/// а вывод должен получиться тот же.
struct RefusalTally: Sendable, Equatable {
    /// 403, 429 (после всех повторов), 503, коды от 600 и повторная проверка cookie.
    var total = 0
    var forbidden = 0, rateLimited = 0, unavailable = 0, nonstandard = 0, cookieChecks = 0
    /// Первая проверка cookie у адреса: считается, только если сайт не отдал ни одной страницы.
    var firstChecks = 0
    /// Разделы первого уровня с отказами, до трёх: дальше число не важно.
    var sections: Set<Substring> = []
    var cdn: String?
    /// 401: сайт спрашивает логин и пароль. Отдельно от отказов роботу – текст другой.
    var unauthorized = 0
    /// Из них на адресах http:// и без предложения войти по Basic.
    var unauthorizedPlain = 0, unauthorizedOther = 0

    /// Меньше отказов – ещё не «массово»: пока открыта хоть одна страница, это закрытые страницы, а не закрытый сайт.
    static let minimum = 20
    /// Столько отказов без единой страницы – ответ ясен, не дожидаясь конца обхода.
    static let earlyMinimum = 10

    mutating func add(_ p: PageRecord) {
        switch p.statusCode {
        case 401:
            unauthorized += 1
            if p.url.hasPrefix("http://") { unauthorizedPlain += 1 }
            // Несколько способов входа URLSession склеивает через запятую.
            let schemes = (p.headers["www-authenticate"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if !schemes.contains(where: { $0.hasPrefix("basic") }) { unauthorizedOther += 1 }
            return
        case 403: forbidden += 1
        case 429: rateLimited += 1
        case 503: unavailable += 1
        case 600...: nonstandard += 1  // в HTTP таких нет, их отдаёт защита (P-747-58)
        case 300..<400 where p.headers["set-cookie"] != nil:
            switch p.redirectURL.flatMap({ CookieCheck.of(from: p.url, to: $0) }) {
            case .repeated: cookieChecks += 1
            case .first:
                firstChecks += 1
                return
            case nil: return
            }
        default: return
        }
        total += 1
        sections.insert(CrawlScope.path(of: p.url).split(separator: "/").first ?? "")
        // Остаются первые по алфавиту, а не первые встреченные: в файле страницы идут в другом порядке, чем загружались.
        if sections.count > 3, let last = sections.max() { sections.remove(last) }
        if cdn == nil { cdn = Self.cdn(p.headers) }
    }

    /// Только заголовки, которые CDN сам описывает: `cf-ray` – Cloudflare, «Cloudflare HTTP headers»; `x-hcdn-request-id` – Hostinger,
    /// «Hostinger CDN: Search engine crawlers and SEO»; `x-amz-cf-id` – AWS, «Troubleshooting» у CloudFront (проверено 2026-12-21).
    static func cdn(_ headers: [String: String]) -> String? {
        if headers["cf-ray"] != nil { return "Cloudflare" }
        if headers["x-hcdn-request-id"] != nil { return "Hostinger" }
        if headers["x-amz-cf-id"] != nil { return "Amazon CloudFront" }
        return nil
    }

    /// Роботы, которых сайты и CDN сверяют с опубликованными списками IP или обратным DNS.
    static func searchBot(_ userAgent: String) -> String? {
        let ua = userAgent.lowercased()
        return ["Googlebot", "GoogleOther", "Google-InspectionTool", "AdsBot-Google", "YandexBot", "YandexMobileBot", "YandexRenderResourcesBot",
                "bingbot", "Applebot", "DuckDuckBot", "Baiduspider", "Mail.RU_Bot"].first { ua.contains($0.lowercased()) }
    }
}

extension CrawlStats {
    /// Почему в обходе нет страниц: сайт закрыт паролем, запрещён в robots.txt или не пускает робота. nil – не похоже.
    /// `robotsText` – robots.txt стартового сайта.
    public func accessNotice(_ config: CrawlConfig, robotsText: String?, final: Bool) -> String? {
        // Отказы – раньше robots.txt: сайту, который не пускает робота, «Игнорировать» не поможет.
        passwordNotice(config, final: final) ?? accessNotice(userAgent: config.userAgent, final: final) ?? (final ? robotsNotice(config, robotsText) : nil)
    }

    /// Открытая страница есть – закрыт раздел, а не сайт: подсказки нет.
    private func passwordNotice(_ config: CrawlConfig, final: Bool) -> String? {
        let n = refusals.unauthorized
        guard status2xx == 0, n >= (final ? 1 : RefusalTally.earlyMinimum), n * 2 >= status4xx + status5xx + rateLimited else { return nil }
        let codes = "код 401 – \(n)"
        if refusals.unauthorizedOther * 2 > n {
            return "Сайт требует вход (\(codes)), но не по логину и паролю HTTP Basic: другие способы SEOpars не умеет. Попросите разработчиков включить Basic, "
                + "открыть стенд для вашего IP или выдать заголовок доступа."
        }
        if config.customHeaders.contains(where: { $0.name.lowercased() == "authorization" }) {
            return "Сайт не принял ваш заголовок Authorization (\(codes)). Проверьте его значение или замените заголовок логином и паролем в настройках нового обхода, "
                + "в CLI – ключом --user."
        }
        if config.login.isEmpty {
            return "Сайт закрыт паролем (\(codes)). Укажите логин и пароль в настройках нового обхода, раздел «Вход по логину и паролю», в CLI – ключом --user."
        }
        // Предупреждения нет – обход начат по https.
        if config.passwordWarning == nil, refusals.unauthorizedPlain * 2 > n {
            return "Обход начат по https, а сайт ведёт на http (\(codes)): туда логин и пароль не отправляются, они ушли бы открытым текстом. "
                + "Если стенд работает только по http, начните новый обход с адреса http://."
        }
        return "Сайт не принял логин и пароль (\(codes)). Проверьте логин \(config.login) и введите пароль заново в настройках нового обхода, в CLI – ключ --user."
    }

    /// Обход остановился на первой же странице или пометил закрытой каждую, потому что robots.txt закрыт целиком, – так закрывают стенды. Запрет
    /// одного раздела не считается. Загружалось всё, но ни одной страницы сайт не отдал – дело не в robots.txt.
    private func robotsNotice(_ config: CrawlConfig, _ robotsText: String?) -> String? {
        guard config.robotsMode == .respect || config.robotsMode == .warn && status2xx > 0, crawled > 0, blocked == crawled, let robotsText,
              let (rule, agent) = RobotsTxt(text: robotsText).decisiveRule("/", token: config.userAgentPreset.robotsToken),
              !rule.allow, ["/", "/*", "*"].contains(rule.pattern) else { return nil }
        return "robots.txt запрещает весь сайт (User-agent: \(agent), \(rule.line))"
            + (config.robotsMode == .respect ? ", поэтому страницы не загружались."
                : ": все страницы считаются закрытыми, и проверки дублей, входящих ссылок и отсутствия в sitemap по ним не считаются.")
            + " Для стенда выберите «Игнорировать» у robots.txt в настройках нового обхода, в CLI – ключ --no-robots."
    }

    /// Подсказка, что сайт не пускает робота, или nil. `final` – обход стоит: новых ответов пока не будет.
    ///
    /// Два случая. Сайт не отдал ни одной страницы, а отказов не меньше остальных ошибок: так выглядит полностью закрытый сайт,
    /// и ответ там может быть единственным – стартовый адрес. Или страницы есть, но отказов не меньше 20, это не меньше половины
    /// ответов без обычных редиректов, и они в трёх разделах или больше: один закрытый раздел подсказку не даёт, сколько бы
    /// в нём ни было страниц. Пороги – рабочие ориентиры.
    func accessNotice(userAgent: String, final: Bool) -> String? {
        let r = refusals
        let answers = status2xx + status4xx + status5xx + rateLimited + r.cookieChecks
        if status2xx == 0 {
            let all = r.total + r.firstChecks
            guard all >= (final ? 1 : RefusalTally.earlyMinimum), all >= answers - r.total else { return nil }
        } else {
            guard r.total >= RefusalTally.minimum, r.total * 2 >= answers, r.sections.count >= 3 else { return nil }
        }

        let codes = [("403", r.forbidden), ("429", r.rateLimited), ("503", r.unavailable), ("600 и выше", r.nonstandard), ("редирект на тот же адрес с cookie", r.cookieChecks + r.firstChecks)]
            .filter { $0.1 > 0 }.map { "\($0.0) – \($0.1)" }.joined(separator: ", ")
        if let bot = RefusalTally.searchBot(userAgent), r.forbidden * 2 >= r.total + r.firstChecks {
            return "Похоже, CDN\(r.cdn.map { " \($0)" } ?? " или защита сайта") проверяет робота по IP: User-Agent – \(bot), а адрес не его, и вместо страниц приходит отказ (\(codes)). "
                + "О настоящем роботе это ничего не говорит. Выберите другой User-Agent или попросите владельца добавить вас в белый список."
        }
        return "Сайт, похоже, защищён от роботов: попросите владельца добавить вас в белый список (IP, User-Agent, заголовок). Отказы\(r.cdn.map { " (CDN \($0))" } ?? ""): \(codes). "
            + (r.unavailable * 2 >= r.total && r.unavailable > 0 ? "Код 503 бывает и у сайта, который перегружен или закрыт на обслуживание. " : "")
            + "Выданный доступ укажите в настройках нового обхода: свой User-Agent, HTTP-заголовки, «Принимать cookie»."
    }
}
