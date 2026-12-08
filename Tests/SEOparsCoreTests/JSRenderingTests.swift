import Foundation
import Testing
@testable import SEOparsCore

/// Признаки отрисовки JavaScript по HTML ответа сервера (2026-12-02, DEBUG-2026-12-02-H1-H2-orphans.md).
@Suite struct JSRenderingTests {
    /// Меню и ссылки лежат данными в скрипте, ссылкой `<a>` стоит только одна.
    static let html = """
    <!doctype html><html><head><title>T</title>
    <script type="application/ld+json">{"url":"https://e.com/ld-only/"}</script>
    <script src="/app.js"></script>
    <script>window.menu = {"list":[{"link":"\\/cat\\/a\\/"},{"link":"\\u002Fcat\\u002Fb\\u002F"},
    {"img":"\\/img\\/x.png"},{"js":"/static/app.min.js"},{"page":"/page.html"},{"cdn":"//cdn.e.com/x/"},
    {"b64":"/9j/\(String(repeating: "A", count: 90))"},{"abs":"https://e.com/abs/"},{"www":"https://www.e.com/www/"},
    {"ext":"https://other.ru/x/"},{"re":"/a b/"}]};</script>
    <script type="text/x-template"><a href="/tpl/">x</a></script>
    </head><body><a href="/cat/a/">A</a></body></html>
    """

    @Test func scriptCandidatesSkipFilesDataAndJunk() {
        let r = HTMLAnalyzer.parse(Self.html)
        // JSON-LD пропущен; картинка, .js, //cdn, base64 и строка с пробелом – не адреса страниц.
        #expect(r.scriptURLs == ["/cat/a/", "/cat/b/", "/page.html", "https://e.com/abs/", "https://www.e.com/www/",
                                 "https://other.ru/x/", "/tpl/"])
        // Исполняемые: с src и встроенный; JSON-LD и шаблон – нет.
        #expect(r.info.scriptCount == 2)
    }

    @Test func recordCountsScriptOnlyLinksAgainstAnchors() {
        let rec = SFChecksTests.record("text/html; charset=utf-8", Self.html)
        let h = rec.html
        // /cat/a/ есть ссылкой, other.ru – чужой сайт; www.e.com – тот же сайт.
        #expect(h?.anchorTargets == 1)
        #expect(h?.scriptOnlyLinks == 5)
        #expect(h?.scriptOnlyLinkSamples.first == "https://e.com/cat/b/")
        #expect(h?.scriptOnlyLinkSamples.count == 5)
    }

    @Test func checkFiresOnlyOnStrongSignals() {
        let normal = SFChecksTests.page(0, "https://e.com/") { $0.scriptCount = 3; $0.scriptOnlyLinks = 2; $0.anchorTargets = 40 }
        let menuInScripts = SFChecksTests.page(1, "https://e.com/a") { $0.scriptCount = 50; $0.scriptOnlyLinks = 435; $0.anchorTargets = 20 }
        let manyAnchors = SFChecksTests.page(2, "https://e.com/b") { $0.scriptCount = 3; $0.scriptOnlyLinks = 32; $0.anchorTargets = 61 }
        let fewInScripts = SFChecksTests.page(3, "https://e.com/c") { $0.scriptCount = 3; $0.scriptOnlyLinks = 19; $0.anchorTargets = 0 }
        let emptyShell = SFChecksTests.page(4, "https://e.com/d") { $0.scriptCount = 2; $0.scriptOnlyLinks = 0; $0.anchorTargets = 0; $0.wordCount = 3 }
        let emptyNoScripts = SFChecksTests.page(5, "https://e.com/e") { $0.scriptCount = 0; $0.scriptOnlyLinks = 0; $0.anchorTargets = 0; $0.wordCount = 3 }
        // Обход до 2026-12-02: признаков нет, проверка молчит даже на пустой странице.
        let old = SFChecksTests.page(6, "https://e.com/f") { $0.wordCount = 0 }
        let a = CrawlAnalyzer.analyze(SFChecksTests.crawl([normal, menuInScripts, manyAnchors, fewInScripts, emptyShell, emptyNoScripts, old]))
        #expect(SFChecksTests.ids(a, .jsRenderedContent) == [1, 4])
        #expect(IssueID.jsRenderedContent.severity == .warning && IssueID.jsRenderedContent.group == .content)
        #expect(menuInScripts.html?.jsRenderingSummary == "адресов только в скриптах: 435, ссылок <a>: 20; слов в HTML: 300, скриптов: 50")
        #expect(old.html?.jsRenderingSummary == nil)
    }

    @Test func oldRecordsDecodeWithoutNewFields() throws {
        let json = #"{"titles":["T"],"wordCount":5}"#
        let info = try JSONDecoder().decode(HTMLInfo.self, from: Data(json.utf8))
        #expect(info.scriptCount == nil && info.scriptOnlyLinks == nil && info.anchorTargets == nil && info.scriptOnlyLinkSamples.isEmpty)
    }
}
