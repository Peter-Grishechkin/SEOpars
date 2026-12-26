import CryptoKit
import Foundation
import SwiftSoup

/// Разбор HTML: мета-теги, заголовки, ссылки, текст.
public enum HTMLAnalyzer {
    public struct Result: Sendable {
        public var info: HTMLInfo
        public var links: [RawLink]
        /// `<base href>`, если есть.
        public var baseHref: String?
        /// Похожие на адреса страниц строки из встроенных скриптов, как в коде (2026-12-02). Обходчик сравнит их со ссылками.
        public var scriptURLs: [String] = []
        /// Ресурсы страницы, которые грузятся по `http://`, как в коде, без повторов (P-747-12).
        public var insecureResources: [String] = []
    }

    /// Сколько строк-адресов из скриптов брать с одной страницы.
    static let maxScriptURLs = 2000

    /// `exclusion` – что не считать текстом страницы (P-5). `nil` – весь видимый текст, как в обходах старше 2026-12-21.
    public static func parse(_ html: String, zoneRules: [ZoneRule] = [], exclusion: ContentExclusion? = nil) -> Result {
        parse(html, zoneRules: zoneRules, exclusion: exclusion, fields: nil)
    }

    /// `fields` – свои поля обхода (P-1066).
    static func parse(_ html: String, zoneRules: [ZoneRule] = [], exclusion: ContentExclusion? = nil, fields: FieldExtractor?) -> Result {
        var info = HTMLInfo()
        var links: [RawLink] = []
        var baseHref: String?

        // До SwiftSoup: он сам исправляет разметку и прячет ошибки <head> (№ 112).
        let head = scanHead(html)
        info.headCount = head.headCount
        info.bodyCount = head.bodyCount
        info.headBreaker = head.breaker
        info.headHiddenTags = head.hidden

        guard let doc = try? SwiftSoup.parse(html) else {
            return Result(info: info, links: [], baseHref: nil)
        }

        if let base = try? doc.select("base[href]").first()?.attr("href"), !base.isEmpty {
            baseHref = base
        }

        // Якоря страницы (P-747-9) и блоки вне области контента (P-5) – одним проходом.
        var anchorNames: Set<UInt16> = []
        let isExcluded = exclusion.map(exclusionTest)
        var excludedBlocks: [Element] = []
        var excludedIds: Set<ObjectIdentifier> = []
        var itemScopes: [Element] = []
        for el in (try? doc.getAllElements())?.array() ?? [] {
            let id = el.id()
            if !id.isEmpty { anchorNames.insert(PageAnchors.hash(id)) }
            if el.tagName() == "a", let name = try? el.attr("name"), !name.isEmpty { anchorNames.insert(PageAnchors.hash(name)) }
            if el.hasAttr("itemscope") { itemScopes.append(el) }
            if let isExcluded, isExcluded(el, id), hasAncestor(el, named: ["body"]), !isInside(el, excludedIds) {
                excludedBlocks.append(el)
                excludedIds.insert(ObjectIdentifier(el))
            }
        }
        info.anchorIds = PageAnchors.pack(anchorNames)

        // Смешанный контент (P-747-12): адрес с http:// или без схемы при `<base href="http://…">`. На https-странице без такого
        // base адреса `/a.png` и `//cdn/a.png` грузятся по https. Содержимое noscript и template браузер не загружает.
        let insecureBase = hasScheme(baseHref ?? "", "http:")
        var insecureResources: [String] = []
        var seenInsecure: Set<String> = []
        func resource(_ el: Element, _ address: String) {
            let u = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard hasScheme(u, "http:") || (insecureBase && !u.isEmpty && !u.prefix(while: { !"/?#".contains($0) }).contains(":")),
                  !seenInsecure.contains(u), !hasAncestor(el, named: ["noscript", "template"]) else { return }
            seenInsecure.insert(u)
            insecureResources.append(u)
        }
        func srcset(_ el: Element) {
            for address in srcsetURLs((try? el.attr("srcset")) ?? "") { resource(el, address) }
        }

        // title: только вне svg.
        if let titles = try? doc.select("title") {
            for t in titles where !hasAncestor(t, named: ["svg"]) {
                info.titles.append(clean((try? t.text()) ?? ""))
            }
        }

        if let metas = try? doc.select("meta") {
            for m in metas {
                let name = ((try? m.attr("name")) ?? "").lowercased()
                let property = ((try? m.attr("property")) ?? "").lowercased()
                let httpEquiv = ((try? m.attr("http-equiv")) ?? "").lowercased()
                let content = clean((try? m.attr("content")) ?? "")
                switch name {
                case "description": info.descriptions.append(content)
                case "keywords": info.keywords = content
                case "robots": info.metaRobots.append(content)
                case "googlebot": info.metaGooglebot.append(content)
                case "yandex": info.metaYandex.append(content)
                case "viewport": info.viewport = content
                case "twitter:card": info.twitterCard = content
                default: break
                }
                switch property {
                case "og:title": info.ogTitle = content
                case "og:description": info.ogDescription = content
                case "og:image": info.ogImage = content
                default: break
                }
                if httpEquiv == "refresh" { info.metaRefresh = content }
            }
        }

        if let linkTags = try? doc.select("link[rel]") {
            for l in linkTags {
                let rel = ((try? l.attr("rel")) ?? "").lowercased().split(separator: " ")
                let href = ((try? l.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if rel.contains("canonical") { info.canonicals.append(href) }
                if rel.contains("stylesheet") { resource(l, href) }
                if rel.contains("alternate"), let lang = try? l.attr("hreflang"), !lang.isEmpty {
                    info.hreflang.append(Hreflang(lang: lang, href: href))
                }
            }
        }

        if let lang = try? doc.select("html").first()?.attr("lang"), !lang.isEmpty { info.lang = lang }

        // Без области контента (обход начат до 2026-12-21) текст читается по-старому, склеенные слова тоже (P-747-20, P-747-21):
        // иначе у страниц одного обхода разошлись бы хеши одинакового текста и дубли H1.
        func text(of el: Element, skipping: Set<ObjectIdentifier> = []) -> String {
            exclusion == nil ? (try? el.text()) ?? "" : Self.text(el, skipping: skipping)
        }

        if let hs = try? doc.select("h1, h2, h3, h4, h5, h6") {
            for h in hs {
                let level = Int(h.tagName().dropFirst()) ?? 0
                info.headings.append(Heading(level: level, text: clean(text(of: h)), excluded: isInside(h, excludedIds) ? true : nil))
            }
        }

        if let imgs = try? doc.select("img") {
            info.imagesCount = imgs.size()
            var withAlt: [ImageAltSample] = []
            for img in imgs {
                let rawSrc = (try? img.attr("src")) ?? ""
                let src = rawSrc.isEmpty ? ((try? img.attr("data-src")) ?? "") : rawSrc
                resource(img, src)
                srcset(img)
                guard img.hasAttr("alt") else {
                    info.imagesWithoutAlt += 1
                    if info.imagesWithoutAltSamples.count < 20 { info.imagesWithoutAltSamples.append(src) }
                    continue
                }
                let alt = clean((try? img.attr("alt")) ?? "")
                if alt.isEmpty {
                    info.imagesEmptyAlt += 1
                    if info.imagesEmptyAltSamples.count < 20 { info.imagesEmptyAltSamples.append(src) }
                } else {
                    info.altLengths.append(alt.count)
                    withAlt.append(ImageAltSample(src: src, length: alt.count))
                }
            }
            info.longestAlts = Array(withAlt.sorted { $0.length > $1.length }.prefix(5))
        }
        if let media = try? doc.select("iframe, source, video, audio") {
            for m in media {
                resource(m, (try? m.attr("src")) ?? "")
                resource(m, (try? m.attr("poster")) ?? "")
                srcset(m)
            }
        }

        // Свои правила зон: элементы, подходящие под селектор. Ошибочный селектор пропускается.
        let ruleMatches: [(LinkZone, Set<ObjectIdentifier>)] = zoneRules.compactMap { rule in
            let selector = rule.selector.trimmingCharacters(in: .whitespaces)
            guard !selector.isEmpty, let found = try? doc.select(selector) else { return nil }
            return (rule.zone, Set(found.array().map(ObjectIdentifier.init)))
        }

        if let anchors = try? doc.select("a[href], area[href]") {
            for a in anchors {
                let href = (try? a.attr("href")) ?? ""
                var anchor = clean(text(of: a))
                var kind = LinkKind.anchor
                if anchor.isEmpty {
                    if let imgs = try? a.select("img"), !imgs.isEmpty() {
                        kind = .image
                        anchor = imgs.array().lazy.map { clean((try? $0.attr("alt")) ?? "") }.first { !$0.isEmpty } ?? ""
                    }
                    // Свой alt бывает у <area>.
                    for name in ["alt", "aria-label", "title"] where anchor.isEmpty { anchor = clean((try? a.attr(name)) ?? "") }
                }
                links.append(RawLink(
                    href: href,
                    anchor: anchor,
                    rel: RelFlags(relAttribute: (try? a.attr("rel")) ?? "", target: (try? a.attr("target")) ?? "", href: href),
                    kind: kind,
                    zone: zone(of: a, rules: ruleMatches)
                ))
            }
        }

        // Признаки отрисовки JavaScript (2026-12-02): число исполняемых скриптов и адреса страниц во встроенных.
        // Читать до удаления скриптов ниже. JSON-LD – данные для поисковиков, а не отрисовка: пропускаем.
        var scriptURLs: [String] = []
        var jsonLD: [String] = []
        if let scripts = try? doc.select("script") {
            var executable = 0
            var seen: Set<String> = []
            for s in scripts {
                resource(s, (try? s.attr("src")) ?? "")
                let type = ((try? s.attr("type")) ?? "").lowercased().trimmingCharacters(in: .whitespaces)
                if type.contains("ld+json") {
                    jsonLD.append(s.data())
                    continue
                }
                if type.isEmpty || type.contains("javascript") || type.contains("ecmascript") || type == "module" { executable += 1 }
                if s.hasAttr("src") || seen.count >= maxScriptURLs { continue }
                for u in scriptURLCandidates(s.data()) where seen.count < maxScriptURLs && seen.insert(u).inserted {
                    scriptURLs.append(u)
                }
            }
            info.scriptCount = executable
        }
        StructuredData.read(blocks: jsonLD, scopes: itemScopes, in: doc, html: html, into: &info)
        info.customFields = fields?.values(in: doc, html: html)

        // Видимый текст: убираем то, что не показывается.
        _ = try? doc.select("script, style, noscript, template, svg, iframe").remove()
        func words(_ el: Element?) -> [Substring] {
            guard let el else { return [] }
            return text(of: el, skipping: excludedIds)
                .split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
        }
        let excludedWords = excludedBlocks.flatMap { words($0) }
        var words = words(doc.body())
        var hasContentText = exclusion != nil
        if exclusion != nil {
            info.totalWords = words.count + excludedWords.count
            // Весь текст – в исключённых блоках: «0 слов» было бы неправдой, слова и хеш – по всей странице, как до P-5.
            if words.isEmpty, !excludedWords.isEmpty {
                words = excludedWords
                info.contentAreaIsEmpty = true
                // H1 там же – значит, в <header> завёрнута сама страница, и H2 с подписью тоже по ней. Без H1 это меню и подвал
                // страницы, которую рисует JavaScript: H2 из подвала и сходство меню о её тексте ничего не говорят.
                if info.headings.contains(where: { $0.level == 1 && $0.excluded == true }) {
                    for i in info.headings.indices { info.headings[i].excluded = nil }
                } else {
                    hasContentText = false
                }
            }
        }
        info.wordCount = words.count
        let normalized = words.joined(separator: " ").lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        info.contentHash = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        // По тексту с меню подпись не считается: меню на всех страницах одно, и похожи были бы почти все.
        if hasContentText { info.textSketch = TextSketch.make(normalized) }

        return Result(info: info, links: links, baseHref: baseHref, scriptURLs: scriptURLs, insecureResources: insecureResources)
    }

    /// Текст элемента, где слова не склеиваются ни перед блоком, ни после него (P-747-20): `text()` в SwiftSoup ставит пробел
    /// только перед открытием блока, и `</p>Текст` читался одним словом. Блоки из `skipping` внутри элемента пропускаются.
    static func text(_ root: Element, skipping: Set<ObjectIdentifier> = []) -> String {
        let space = UInt8(ascii: " ")
        var out: [UInt8] = []
        var stack: [Node?] = [root]  // nil – конец блока
        while let next = stack.popLast() {
            guard let node = next else {
                out.append(space)
                continue
            }
            if let text = node as? TextNode {
                out += text.getWholeTextUTF8()
                continue
            }
            if let el = node as? Element {
                let isBlock = el.isBlock(), isSkipped = el !== root && skipping.contains(ObjectIdentifier(el))
                if isBlock || isSkipped || el.tagNameNormal() == "br" { out.append(space) }
                if isSkipped { continue }
                // Эти три SwiftSoup считает блоками, а в браузере они строчные: `<del>1</del>00` – одно слово.
                if isBlock, !["s", "ins", "del"].contains(el.tagNameNormal()) { stack.append(nil) }
            }
            stack += node.getChildNodes().reversed()
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `scheme` – с двоеточием, в нижнем регистре.
    private static func hasScheme(_ address: String, _ scheme: String) -> Bool { address.prefix(scheme.count).lowercased() == scheme }

    /// Адреса из `srcset` («a.jpg 1x, b.jpg 2x»). Запятая внутри адреса его не делит, как и в браузере.
    static func srcsetURLs(_ srcset: String) -> [String] {
        var urls: [String] = []
        var rest = srcset[...]
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            let token = rest.prefix { !$0.isWhitespace }
            if token.isEmpty { return urls }
            rest = rest[token.endIndex...]
            urls.append(token.trimmingCharacters(in: ["," as Unicode.Scalar]))
            if token.last != "," { rest = rest.drop { $0 != "," } }
        }
    }

    // MARK: - Адреса в скриптах (2026-12-02)

    /// Похожие на адреса страниц строки в кавычках из кода скрипта или JSON: путь от корня (`/a/b/`, не `//host`)
    /// или полный адрес http(s). `\/` и `\u002F` раскодируются. Символы – только допустимые в адресе, путь и запрос
    /// не длиннее 200: так не попадают регулярки, шаблоны и base64 картинок. Грамматика как у регулярки
    /// `["'](/(?!/)P{0,200}(\?Q{0,200})?|https?://H+(:\d+)?(/P{0,200})?(\?Q{0,200})?)["']`, но разбор по байтам:
    /// на странице бывает по 400 КБ встроенных скриптов, а регулярка с заменами строк утраивала время разбора.
    static func scriptURLCandidates(_ code: String) -> [String] {
        let raw = Array(code.utf8)
        guard raw.contains(slash) else { return [] }
        let b = unescapeSlashes(raw)
        var out: [String] = []
        var i = 0
        while i < b.count {
            guard b[i] == dquote || b[i] == squote, let end = matchURL(b, from: i + 1) else { i += 1; continue }
            let v = String(decoding: b[(i + 1)..<end], as: UTF8.self)
            if looksLikePageURL(v) { out.append(v) }
            i = end + 1
        }
        return out
    }

    private static let slash = UInt8(ascii: "/"), backslash = UInt8(ascii: "\\")
    private static let dquote = UInt8(ascii: "\""), squote = UInt8(ascii: "'")

    private static func isAlnum(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
    }
    private static func isPathByte(_ c: UInt8) -> Bool { isAlnum(c) || c == 0x2D || c == 0x2E || c == 0x5F || c == 0x7E || c == 0x25 || c == 0x2F }
    private static func isQueryByte(_ c: UInt8) -> Bool { isAlnum(c) || c == 0x2D || c == 0x2E || c == 0x5F || c == 0x7E || c == 0x25 || c == 0x3D || c == 0x26 }
    private static func isHostByte(_ c: UInt8) -> Bool { isAlnum(c) || c == 0x2D || c == 0x2E }

    /// `\/` → `/`, `\u002F` и `\u002f` → `/`.
    static func unescapeSlashes(_ b: [UInt8]) -> [UInt8] {
        guard b.contains(backslash) else { return b }
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            if b[i] == backslash, i + 1 < b.count {
                if b[i + 1] == slash { out.append(slash); i += 2; continue }
                if i + 5 < b.count, b[i + 1] == UInt8(ascii: "u"), b[i + 2] == 0x30, b[i + 3] == 0x30, b[i + 4] == 0x32,
                   b[i + 5] == UInt8(ascii: "F") || b[i + 5] == UInt8(ascii: "f") {
                    out.append(slash); i += 6; continue
                }
            }
            out.append(b[i]); i += 1
        }
        return out
    }

    /// Адрес от позиции `start` (сразу после открывающей кавычки): индекс закрывающей кавычки или `nil`.
    static func matchURL(_ b: [UInt8], from start: Int) -> Int? {
        let n = b.count
        var j = start
        /// Жадно берёт подходящие байты; `false`, если их больше `max`.
        func take(_ ok: (UInt8) -> Bool, max: Int) -> Bool {
            var k = 0
            while j < n, ok(b[j]) {
                j += 1; k += 1
                if k > max { return false }
            }
            return true
        }
        func at(_ s: String) -> Bool {
            let p = Array(s.utf8)
            return j + p.count <= n && b[j..<(j + p.count)].elementsEqual(p)
        }
        guard j < n else { return nil }
        if b[j] == slash {
            j += 1
            if j < n, b[j] == slash { return nil }
            guard take(isPathByte, max: 200) else { return nil }
        } else if at("http://") || at("https://") {
            j += at("https://") ? 8 : 7
            let hostStart = j
            while j < n, isHostByte(b[j]) { j += 1 }
            guard j > hostStart else { return nil }
            if j < n, b[j] == UInt8(ascii: ":") {
                var k = j + 1
                while k < n, b[k] >= 0x30, b[k] <= 0x39 { k += 1 }
                if k > j + 1 { j = k }
            }
            if j < n, b[j] == slash {
                j += 1
                guard take(isPathByte, max: 200) else { return nil }
            }
        } else {
            return nil
        }
        if j < n, b[j] == UInt8(ascii: "?") {
            j += 1
            guard take(isQueryByte, max: 200) else { return nil }
        }
        guard j < n, b[j] == dquote || b[j] == squote else { return nil }
        return j
    }

    /// Адрес страницы, а не файла: без расширения или `.html`/`.htm`, без сегментов длиннее 80 символов.
    static func looksLikePageURL(_ v: String) -> Bool {
        var path = Substring(v)
        if let r = path.range(of: "://") {
            let rest = path[r.upperBound...]
            path = rest.firstIndex(of: "/").map { rest[$0...] } ?? "/"
        }
        if let q = path.firstIndex(of: "?") { path = path[..<q] }
        let segments = path.split(separator: "/")
        if segments.contains(where: { $0.count > 80 }) { return false }
        if path.hasSuffix("/") { return true }
        guard let last = segments.last, let dot = last.lastIndex(of: ".") else { return true }
        let ext = last[last.index(after: dot)...].lowercased()
        return ext == "html" || ext == "htm"
    }

    static func clean(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: - Meta refresh (№ 103)

    /// Разбор `content` у meta refresh по шагам HTML Living Standard («shared declarative refresh steps»), упрощённо:
    /// `0; url=/x`, `0;URL='/x'`, `0, /x`, `5` (перезагрузка той же страницы). `nil` — значение браузер не примет.
    public static func parseMetaRefresh(_ content: String) -> (delay: Double, url: String?)? {
        var s = Substring(content).drop(while: \.isWhitespace)
        // Время — целые секунды; дробная часть по стандарту отбрасывается. «.5» — тоже 0.
        let digits = s.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty || s.first == "." else { return nil }
        // Цифр бывает сколько угодно, а дальше число станет `Int` (P-747-31).
        let delay = min(Double(digits) ?? 0, Double(Int32.max))
        s = s.drop(while: { ($0.isASCII && $0.isNumber) || $0 == "." })
        if s.isEmpty { return (delay, nil) }
        guard let sep = s.first, sep.isWhitespace || sep == ";" || sep == "," else { return nil }
        s = s.drop(while: \.isWhitespace)
        if s.first == ";" || s.first == "," { s = s.dropFirst() }
        s = s.drop(while: \.isWhitespace)
        if s.lowercased().hasPrefix("url") {
            let rest = s.dropFirst(3).drop(while: \.isWhitespace)
            if rest.first == "=" { s = rest.dropFirst().drop(while: \.isWhitespace) }
        }
        if let q = s.first, q == "'" || q == "\"" {
            s = s.dropFirst()
            if let end = s.firstIndex(of: q) { s = s[..<end] }
        }
        let url = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (delay, url.isEmpty ? nil : url)
    }

    // MARK: - Разметка <head> по исходным тегам (№ 112)

    public struct HeadScan: Sendable, Equatable {
        public var headCount = 0
        public var bodyCount = 0
        /// Первый недопустимый элемент в области `<head>`, если после него стоят canonical или meta robots.
        public var breaker: String?
        public var hidden: [String] = []
    }

    /// Элементы, которые парсер HTML оставляет в `<head>` (HTML Living Standard, режим «in head»).
    /// Google Search Central «Use valid HTML elements in the head» (проверено 2026-11-12) называет допустимыми
    /// title, meta, link, script, style, base, noscript, template: на первом недопустимом элементе Google считает
    /// `<head>` законченным и следующие за ним элементы не читает.
    static let headElements: Set<String> = ["base", "basefont", "bgsound", "link", "meta", "title", "noscript", "noframes", "style", "script", "template"]
    /// Содержимое этих элементов — текст, а не разметка: теги внутри не считаются. `noscript` тоже: при включённом
    /// JavaScript браузер и Google (рендер с JS) читают его как текст, а в `<head>` он допустим. Иначе стандартный код
    /// Яндекс Метрики (`<noscript><div><img …></div></noscript>` в `<head>`) давал бы ошибку почти на каждом сайте.
    /// Предположение: что Google делает с noscript до рендера, в документации не сказано.
    static let rawTextElements: Set<String> = ["script", "style", "noscript", "template", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "plaintext"]

    /// Считает `<head>` и `<body>` и ищет элемент, который закрывает `<head>` раньше canonical или meta robots.
    /// Область `<head>` — то, что автор считал головой страницы: от начала до `</head>` или `<body>`.
    public static func scanHead(_ html: String) -> HeadScan {
        var r = HeadScan()
        let b = Array(html.utf8)
        let n = b.count
        let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), slash = UInt8(ascii: "/"), bang = UInt8(ascii: "!"), question = UInt8(ascii: "?")
        func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 12 || c == 13 }
        func isLetter(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
        func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
        /// Поиск без учёта регистра букв; `needle` — в нижнем регистре.
        func find(_ needle: [UInt8], from: Int) -> Int? {
            guard !needle.isEmpty, from <= n - needle.count else { return nil }
            var j = from
            while j <= n - needle.count {
                if lower(b[j]) == needle[0] {
                    var k = 1
                    while k < needle.count, lower(b[j + k]) == needle[k] { k += 1 }
                    if k == needle.count { return j }
                }
                j += 1
            }
            return nil
        }
        /// Конец тега: `>` вне значения атрибута в кавычках.
        func tagEnd(from: Int) -> Int {
            var j = from
            while j < n {
                let c = b[j]
                if c == gt { return j }
                if c == UInt8(ascii: "=") {
                    j += 1
                    while j < n, isSpace(b[j]) { j += 1 }
                    if j < n, b[j] == UInt8(ascii: "\"") || b[j] == UInt8(ascii: "'") {
                        let q = b[j]
                        j += 1
                        while j < n, b[j] != q { j += 1 }
                    }
                }
                j += 1
            }
            return n
        }

        var headOpen = true
        var breaker: String?
        var hidden: [String] = []
        var i = 0
        if n >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { i = 3 }
        while i < n {
            let c = b[i]
            if c != lt || i + 1 >= n {
                if headOpen, breaker == nil, !isSpace(c) {
                    var end = i
                    while end < n, b[end] != lt { end += 1 }
                    let text = clean(String(decoding: b[i..<min(end, i + 120)], as: UTF8.self))
                    breaker = "текст «\(text.count > 30 ? String(text.prefix(30)) + "…" : text)»"
                }
                i += 1
                continue
            }
            let next = b[i + 1]
            if next == bang, i + 3 < n, b[i + 2] == UInt8(ascii: "-"), b[i + 3] == UInt8(ascii: "-") {
                i = (find(Array("-->".utf8), from: i + 4) ?? n) + 3
                continue
            }
            if next == bang || next == question {
                i = tagEnd(from: i + 2) + 1
                continue
            }
            let isEnd = next == slash
            let nameStart = i + (isEnd ? 2 : 1)
            guard nameStart < n, isLetter(b[nameStart]) else {
                if isEnd { i = tagEnd(from: nameStart) + 1; continue }
                // «<» не перед буквой — это текст.
                if headOpen, breaker == nil { breaker = "текст «<»" }
                i += 1
                continue
            }
            var nameEnd = nameStart
            while nameEnd < n, !isSpace(b[nameEnd]), b[nameEnd] != slash, b[nameEnd] != gt { nameEnd += 1 }
            let name = String(decoding: b[nameStart..<nameEnd], as: UTF8.self).lowercased()
            let end = tagEnd(from: nameEnd)
            i = end + 1
            if isEnd {
                if name == "head" { headOpen = false }
                continue
            }
            switch name {
            case "head": r.headCount += 1
            case "body":
                r.bodyCount += 1
                headOpen = false
            case "html": break
            default:
                if headOpen {
                    if !headElements.contains(name) {
                        if breaker == nil { breaker = "<\(name)>" }
                    } else if breaker != nil, let tag = seoTag(name, attributes(b[nameEnd..<min(end, n)])) {
                        if !hidden.contains(tag) { hidden.append(tag) }
                    }
                }
            }
            if rawTextElements.contains(name) {
                i = name == "plaintext" ? n : ((find(Array("</\(name)".utf8), from: i)).map { tagEnd(from: $0 + 2) + 1 } ?? n)
            }
        }
        if let breaker, !hidden.isEmpty {
            r.breaker = breaker
            r.hidden = hidden
        }
        return r
    }

    /// canonical и meta robots, ради которых важен порядок в `<head>`.
    static func seoTag(_ name: String, _ attrs: [String: String]) -> String? {
        switch name {
        case "link":
            let rel = (attrs["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
            return rel.contains("canonical") ? "canonical" : nil
        case "meta":
            let n = (attrs["name"] ?? "").lowercased().trimmingCharacters(in: .whitespaces)
            return ["robots", "googlebot", "yandex"].contains(n) ? "meta \(n)" : nil
        default:
            return nil
        }
    }

    /// Атрибуты тега из исходного текста: имя в нижнем регистре, первое вхождение.
    static func attributes(_ s: ArraySlice<UInt8>) -> [String: String] {
        var r: [String: String] = [:]
        let b = Array(s)
        var i = 0
        func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 12 || c == 13 }
        while i < b.count {
            while i < b.count, isSpace(b[i]) || b[i] == UInt8(ascii: "/") { i += 1 }
            let ns = i
            while i < b.count, !isSpace(b[i]), b[i] != UInt8(ascii: "="), b[i] != UInt8(ascii: "/") { i += 1 }
            guard i > ns else { i += 1; continue }
            let name = String(decoding: b[ns..<i], as: UTF8.self).lowercased()
            while i < b.count, isSpace(b[i]) { i += 1 }
            var value = ""
            if i < b.count, b[i] == UInt8(ascii: "=") {
                i += 1
                while i < b.count, isSpace(b[i]) { i += 1 }
                if i < b.count, b[i] == UInt8(ascii: "\"") || b[i] == UInt8(ascii: "'") {
                    let q = b[i]
                    i += 1
                    let vs = i
                    while i < b.count, b[i] != q { i += 1 }
                    value = String(decoding: b[vs..<min(i, b.count)], as: UTF8.self)
                    i += 1
                } else {
                    let vs = i
                    while i < b.count, !isSpace(b[i]) { i += 1 }
                    value = String(decoding: b[vs..<i], as: UTF8.self)
                }
            }
            if r[name] == nil { r[name] = value }
        }
        return r
    }

    /// Подходит ли элемент под список исключений (P-5). `<header>` и `<footer>` внутри `<main>` и `<article>` – часть текста.
    private static func exclusionTest(_ e: ContentExclusion) -> (Element, String) -> Bool {
        let tags = Set(e.tags.map { $0.lowercased() })
        let classes = Set(e.classes.map { ContentExclusion.bare($0, ".") }), ids = Set(e.ids.map { ContentExclusion.bare($0, "#") })
        return { el, id in
            let tag = el.tagName()
            if tags.contains(tag), !["header", "footer"].contains(tag) || !hasAncestor(el, named: ["main", "article"]) { return true }
            if ids.contains(id) { return true }
            return !classes.isEmpty && ((try? el.attr("class")) ?? "").split(whereSeparator: \.isWhitespace).contains { classes.contains(String($0)) }
        }
    }

    /// Сам элемент или его предок – из набора.
    private static func isInside(_ el: Element, _ set: Set<ObjectIdentifier>) -> Bool {
        guard !set.isEmpty else { return false }
        var p: Element? = el
        while let cur = p {
            if set.contains(ObjectIdentifier(cur)) { return true }
            p = cur.parent()
        }
        return false
    }

    private static func hasAncestor(_ el: Element, named names: Set<String>) -> Bool {
        var p = el.parent()
        while let cur = p {
            if names.contains(cur.tagName().lowercased()) { return true }
            p = cur.parent()
        }
        return false
    }

    /// Есть ли в селекторе регулярка. Её выполняет сам SwiftSoup, без предела на перебор: `:matches((a+)+$)` повесил бы обход. Для него регулярка –
    /// и значение в [атрибут~=…]: слово можно, выражение нет.
    static func hasRegex(_ selector: String) -> Bool {
        selector.lowercased().contains(":matches") || selector.range(of: #"~=\s*["']?[^\]"']*[^\]"'\p{L}\p{N}_\s-]"#, options: .regularExpression) != nil
    }

    /// Ошибка в CSS-селекторе правила зоны или своего поля; `nil` – селектор разбирается, и регулярки в нём нет.
    public static func selectorError(_ selector: String) -> String? {
        let s = selector.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return "Пустой селектор" }
        if hasRegex(s) { return "В селекторе нельзя регулярку (:matches, [атрибут~=…])" }
        do {
            _ = try SwiftSoup.parse("<p></p>").select(s)
            return nil
        } catch {
            return "Ошибка в селекторе: \(s)"
        }
    }

    /// Зона ссылки: сначала свои правила (ближайший подходящий предок, при равенстве — правило выше в списке),
    /// затем эвристика.
    static func zone(of el: Element, rules: [(LinkZone, Set<ObjectIdentifier>)] = []) -> LinkZone {
        if !rules.isEmpty {
            var p = el.parent()
            while let cur = p {
                let id = ObjectIdentifier(cur)
                if let hit = rules.first(where: { $0.1.contains(id) }) { return hit.0 }
                p = cur.parent()
            }
        }
        return heuristicZone(of: el)
    }

    /// Эвристика зоны: ближайший семантический предок, затем подсказки в class/id.
    static func heuristicZone(of el: Element) -> LinkZone {
        var p = el.parent()
        var hinted: LinkZone?
        while let cur = p {
            let tag = cur.tagName().lowercased()
            if tag == "body" || tag == "html" { break }
            let role = ((try? cur.attr("role")) ?? "").lowercased()
            switch (tag, role) {
            case ("nav", _), (_, "navigation"): return .nav
            case ("header", _), (_, "banner"): return .header
            case ("footer", _), (_, "contentinfo"): return .footer
            case ("aside", _), (_, "complementary"): return .aside
            case ("main", _), ("article", _), (_, "main"): return .content
            default: break
            }
            if hinted == nil {
                let cls = (((try? cur.attr("class")) ?? "") + " " + cur.id()).lowercased()
                if cls.contains("footer") { hinted = .footer }
                else if cls.contains("header") && !cls.contains("entry-header") && !cls.contains("page-header") { hinted = .header }
                else if cls.contains("nav") || cls.contains("menu") { hinted = .nav }
                else if cls.contains("sidebar") { hinted = .aside }
            }
            p = cur.parent()
        }
        return hinted ?? .other
    }
}
