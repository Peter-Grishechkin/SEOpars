import AppKit
import SEOparsCore
import WebKit

/// Страница после JavaScript или причина, по которой её нет.
public enum RenderResult: Sendable, Equatable {
    /// `settled` = false – страница до самого предела менялась, загружалась или ждала ответа, это её вид на тот момент.
    /// `stoppedAt` – адрес, на который страница пыталась уйти сама: переход остановлен.
    case rendered(html: String, settled: Bool, stoppedAt: String?)
    case failed(String)
}

/// Отрисовка одной страницы в WKWebView для сравнения с ответом сервера (P-30).
///
/// Страница готова, когда загрузилась (событие load) и успокоилась: 1,5 с не менялись элементы и текст DOM,
/// нет незавершённых fetch и XMLHttpRequest, и после последнего из них прошло 0,5 с. Атрибуты не считаются: их всё
/// время меняют карусели и анимации. Через `limit` снимается то, что есть.
///
/// Не видит: содержимое iframe и shadow DOM, блоки, которые появляются только при прокрутке или щелчке.
/// Куки и кэш живут одну отрисовку, на диск ничего не пишется. Со своими заголовками обхода (P-23) уходит запрос самой
/// страницы: у картинок, скриптов и fetch их нет, WebKit не даёт добавить. Cookie обхода и вход по логину и паролю (P-1069) есть у всех
/// запросов страницы к сайту обхода.
@MainActor
public final class PageRenderer: NSObject {
    /// Сколько ждать страницу, прежде чем снять её как есть.
    public static let limit: Duration = .seconds(20)

    /// Отрисовка одна: новая отменяет прежнюю. Ссылка держит объект живым, у WKWebView делегаты слабые.
    private static var current: PageRenderer?

    private let web: WKWebView
    private let window: NSWindow
    private let fetcher: Fetcher?
    private var continuation: CheckedContinuation<RenderResult, Never>?
    private var tasks: [Task<Void, Never>] = []
    /// Адрес самой страницы, как его записал WebKit: по нему видно, что она пытается уйти на другой.
    private var page: URL?
    private var stoppedAt: URL?
    private var committed = false

    /// Загружает страницу с User-Agent обхода и отдаёт её HTML после JavaScript. Отмена задачи прерывает отрисовку.
    /// `fetcher` – загрузчик обхода: от него свои заголовки и cookie, без него запрос обычный.
    public static func render(_ address: String, userAgent: String, fetcher: Fetcher? = nil, limit: Duration = PageRenderer.limit) async -> RenderResult {
        guard let url = URL(string: address) else { return .failed("Некорректный URL") }
        let renderer = PageRenderer(userAgent: userAgent, fetcher: fetcher)
        var request = fetcher?.request(url, userAgent: userAgent) ?? Fetcher.request(url, userAgent: userAgent)
        // У отрисовки свои куки, как и раньше: настройка обхода действует только на запросы обходчика.
        request.httpShouldHandleCookies = true
        for cookie in fetcher?.cookies(for: url) ?? [] { await renderer.web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) }
        // Пока ставились cookie, эту отрисовку могли отменить: новую она прервать не должна. Дальше до `continuation` ждать нельзя.
        if Task.isCancelled { return .failed("Отменено") }
        current?.finish(.failed("Отменено"))
        current = renderer
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                renderer.continuation = c
                if Task.isCancelled { renderer.finish(.failed("Отменено")) } else { renderer.start(request, limit) }
            }
        } onCancel: {
            Task { @MainActor in renderer.finish(.failed("Отменено")) }
        }
    }

    private init(userAgent: String, fetcher: Fetcher?) {
        self.fetcher = fetcher
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.upgradeKnownHostsToHTTPS = false  // отрисовать надо тот же адрес, что обошёл обходчик
        config.mediaTypesRequiringUserActionForPlayback = .all  // без звука
        config.userContentController.addUserScript(WKUserScript(source: Self.watcher, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        web.customUserAgent = userAgent
        window = OffscreenWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.contentView = web
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
    }

    private func start(_ request: URLRequest, _ limit: Duration) {
        web.load(request)
        tasks.append(Task { [weak self] in
            guard (try? await Task.sleep(for: limit)) != nil, let self else { return }
            guard committed else { return finish(.failed("Страница не загрузилась за \(limit.components.seconds) с")) }
            capture(settled: false)
            // Скрипт в бесконечном цикле не даст ответить и на этот запрос.
            guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
            finish(.failed("Скрипты страницы зависли, её HTML получить не удалось"))
        })
    }

    /// После события load ждёт, пока страница успокоится. Ответа не ждёт в самой задаче: зависшая страница не ответит
    /// никогда, и объект вместе с её процессом остался бы в памяти.
    private func waitUntilQuiet() {
        tasks.append(Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(200))) != nil {
                self?.captureIfQuiet()
            }
        })
    }

    private func captureIfQuiet() {
        web.evaluateJavaScript(Self.isQuiet) { [weak self] quiet, _ in
            if quiet as? Bool == true { self?.capture(settled: true) }
        }
    }

    private func capture(settled: Bool) {
        web.evaluateJavaScript("(document.doctype ? '<!doctype html>' : '') + document.documentElement.outerHTML") { [weak self] html, _ in
            guard let self, let html = html as? String else { return }
            finish(.rendered(html: html, settled: settled, stoppedAt: stoppedAt?.absoluteString))
        }
    }

    /// Ответ отдаётся один раз: первый, кто его получил, закрывает отрисовку.
    private func finish(_ result: RenderResult) {
        guard let continuation else { return }
        self.continuation = nil
        tasks.forEach { $0.cancel() }
        web.navigationDelegate = nil
        web.uiDelegate = nil
        web.stopLoading()
        // Страница больше не нужна, а зависшую WebKit сам не завершает: она заняла бы ядро процессора до выхода
        // из приложения (проверено 2026-12-21, macOS 27). Публичного метода нет; исчезнет этот – останется как было.
        let kill = Selector(("_killWebContentProcessAndResetState"))
        if web.responds(to: kill) { web.perform(kill) }
        window.contentView = nil
        if Self.current === self { Self.current = nil }
        continuation.resume(returning: result)
    }

    /// Следит за DOM и сетевыми запросами скриптов; ставится до первого скрипта страницы.
    private static let watcher = """
    (() => {
      const s = { changed: performance.now(), finished: 0, pending: 0 };
      Object.defineProperty(window, '__seopars', { value: s });
      new MutationObserver(() => { s.changed = performance.now(); })
        .observe(document, { childList: true, characterData: true, subtree: true });
      const begin = () => {
        let open = true;
        s.pending++;
        return () => { if (open) { open = false; s.pending--; s.finished = performance.now(); } };
      };
      const fetch = window.fetch, send = XMLHttpRequest.prototype.send;
      window.fetch = function () {
        const end = begin(), response = fetch.apply(this, arguments);
        response.then(r => r.clone().arrayBuffer()).then(end, end);  // до конца тела, а не до заголовков
        return response;
      };
      XMLHttpRequest.prototype.send = function () {
        const end = begin();
        this.addEventListener('loadend', end, { once: true });
        try { return send.apply(this, arguments); } catch (e) { end(); throw e; }
      };
    })();
    """

    private static let isQuiet = """
    (() => {
      const s = window.__seopars, now = performance.now();
      return !s || (s.pending === 0 && now - s.changed >= 1500 && now - s.finished >= 500);
    })()
    """
}

/// Окно, которого нет на экране: его никогда не показывают. WebKit считает страницу видимой по этим двум свойствам,
/// а в невидимой останавливает requestAnimationFrame и притормаживает таймеры – содержимое не дорисовалось бы
/// (замер 2026-12-21, macOS 27: за 2 с 1 кадр и 7–8 срабатываний таймера на 50 мс против 127 и 40).
/// Панель, а не обычное окно: из-за окна, которое называет себя видимым, приложение не завершилось бы при закрытии
/// последнего настоящего (проверено там же: с NSWindow AppKit не спрашивает о выходе, с NSPanel спрашивает).
private final class OffscreenWindow: NSPanel {
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

extension PageRenderer: WKNavigationDelegate, WKUIDelegate {
    // Окна alert, confirm и prompt, window.open и выбор файла: без своих методов в WKUIDelegate WebKit ничего
    // не показывает и сразу отвечает странице отказом. Спрашивать он стал бы только про камеру и микрофон.
    public func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                        type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    /// Пускает только саму страницу, её перезагрузку и её iframe. Новые окна, загрузки файлов и уход на другой адрес – нет.
    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let frame = action.targetFrame, !action.shouldPerformDownload else { return decisionHandler(.cancel) }
        guard frame.isMainFrame else { return decisionHandler(.allow) }
        func withoutFragment(_ url: URL?) -> Substring? { url?.absoluteString.prefix { $0 != "#" } }
        let target = action.request.url
        if page == nil { page = target }  // первый переход – сама страница, редирект сервера придёт вторым
        if withoutFragment(target) == withoutFragment(page) { return decisionHandler(.allow) }
        stoppedAt = target
        decisionHandler(.cancel)
        if !committed { finish(.failed("При отрисовке страница перенаправила на \(URLNormalizer.display(target?.absoluteString ?? ""))")) }
    }

    /// Логин и пароль – только сайту обхода и один раз: неверный пароль сервер отверг бы и во второй. Остальным, кто спросил вход, отказ, и страница
    /// получает ответ 401. Сертификаты и прокси – как без этого метода.
    public func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let login = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate]
        guard login.contains(space.authenticationMethod), !space.isProxy() else { return completionHandler(.performDefaultHandling, nil) }
        guard challenge.previousFailureCount == 0, let credential = fetcher?.credential(for: space) else { return completionHandler(.rejectProtectionSpace, nil) }
        completionHandler(.useCredential, credential)
    }

    /// Второй запрос сервер мог принять иначе, чем первый: заглушка с кодом 403 – не «содержимое после JavaScript».
    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame else { return decisionHandler(response.canShowMIMEType ? .allow : .cancel) }
        let status = (response.response as? HTTPURLResponse)?.statusCode ?? 200
        let type = response.response.mimeType ?? ""
        if !(200..<300).contains(status) {
            decisionHandler(.cancel)
            finish(.failed("При отрисовке страница ответила кодом \(status)"))
        } else if !type.contains("html") {
            decisionHandler(.cancel)
            finish(.failed("При отрисовке пришла не HTML-страница: \(type)"))
        } else {
            decisionHandler(.allow)
        }
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { committed = true }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { waitUntilQuiet() }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failed("Отрисовка прервалась: процесс страницы завершился")) }

    /// Отмену даёт перезагрузка страницей самой себя, 102 – остановленный выше переход: отрисовка при этом продолжается.
    private func failed(_ error: Error) {
        let e = error as NSError
        if (error as? URLError)?.code == .cancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        finish(.failed(Fetcher.describe(error)))
    }
}
