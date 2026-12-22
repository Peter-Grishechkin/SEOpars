#!/usr/bin/env python3
"""Тестовый сайт для SEOpars: редиректы, 404/500, robots.txt, sitemap из двух файлов, кириллица,
windows-1251, utm, дубли по слэшу и регистру, сирота, глубокие страницы, петля, meta refresh,
большой sitemap (/sitemap-big.xml: 200 000 адресов в четырёх файлах, один из них .gz), ответы 429,
HTML с неверным Content-Type, ошибки разметки head и body, содержимое, которое рисует JavaScript,
ошибки исходящих ссылок и анкоров, адреса с ошибками, область контента, почти дубли текста, битые якоря, текст сразу после закрытого блока.
С главной не связаны, начинать обход с них: /rewrite/ – адреса с лишним параметром, /guard/ – доступ по заголовку или cookie,
/bots/ – 403 поисковым роботам, /filters/ – адрес, тяжёлый для регулярок, /members/ – открытая страница со ссылками на закрытый раздел,
/schema/ – микроразметка schema.org, /shop/ – товары с ценой и артикулом для своих полей, /locked/ – раздел за логином и паролем.
Запуск: python3 -I fixture_server.py [порт] [страниц в /gen/, по умолчанию 5000] [stand] [v2]
stand – закрытый стенд: весь сайт за логином и паролем, robots.txt – «Disallow: /», все ответы – с X-Robots-Tag: noindex.
v2 – тот же сайт «после релиза», для сравнения обходов: по странице на изменение, `VERSION_2`."""
import base64, gzip, random, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import parse_qs, quote, unquote, urlsplit

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18990
BASE = f"http://127.0.0.1:{PORT}"
STAND = "stand" in sys.argv[3:]
VERSION_2 = "v2" in sys.argv[3:]

# P-747-7: текст страницы – 120 слов, свой для каждого title. Общий текст сделал бы почти дублями почти все страницы фикстуры.
LOREM = "<p>" + " ".join(["слово"] * 120) + "</p>"
WORDS = ("чай лист вода гора туман утро чашка глина аромат сбор склон дерево весна осень сушка огонь пар настой цвет вкус мёд орех дым "
         "камень река дождь ветер сад рынок мастер посылка коробка полка заказ скидка доставка город улица магазин гость беседа вечер").split()

def lorem(title):
    r = random.Random(title)
    return "<p>" + " ".join(r.choice(WORDS) for _ in range(120)) + "</p>"

def page(title, h1, body, desc="Описание страницы тестового сайта SEOpars для проверки парсера, достаточно длинное.", extra_head="", h2=None, bare=False):
    # H2 в конце контента, свой у каждой страницы (№ 106): иначе «нет H2» и «дубль H2» были бы везде.
    # h2=False — страница без H2. bare=True — без шапки, меню и подвала, то есть без их ссылок (№ 102, тупик).
    body = body.replace(LOREM, lorem(title))
    h2_html = "" if h2 is False else f"<h2>{h2 if h2 is not None else 'Подробнее: ' + h1}</h2>"
    header = "" if bare else """<header><a href="/">Главная</a></header>
<nav><a href="/about/">О нас</a> <a href="/каталог/">Каталог</a></nav>"""
    footer = "" if bare else """<footer><a href="/about/">О компании</a> <a href="https://external.example.org/">Партнёр</a></footer>"""
    return f"""<!doctype html><html lang="ru"><head><meta charset="utf-8">
<title>{title}</title><meta name="description" content="{desc}">{extra_head}</head>
<body>{header}
<main><h1>{h1}</h1>{body}{h2_html}</main>
{footer}</body></html>"""

# P-17: адрес длиннее 115 символов вместе с http://127.0.0.1:<порт>.
LONG_PATH = "/" + "-".join(["very-long-address"] * 6)

ROUTES = {
    "/": (200, page("Главная тестового сайта SEOpars — проверка парсера", "Главная",
        LOREM + """
        <a href="/catalog/phones?utm_source=test&utm_medium=cpc">Телефоны</a>
        <a href="/old-page">Старая страница</a>
        <a href="/missing">Битая ссылка</a>
        <a href="/error">Ошибка сервера</a>
        <a href="/win1251">Страница в 1251</a>
        <a href="/about">О нас без слэша</a>
        <a href="/blocked/secret">Закрытая</a>
        <a href="/noindex-page">Noindex</a>
        <a href="/canonical-other">Canonical</a>
        <a href="/loop-a">Петля</a>
        <a href="/file.pdf">Прайс PDF</a>
        <a href="/photo.jpg"><img src="/photo.jpg"></a>
        <a href="/deep1" rel="nofollow">Глубже</a>
        <a href="mailto:test@example.org">Почта</a>
        <a href="/headings">Заголовки</a>
        <a href="/duplicate-a">Дубль А</a> <a href="/duplicate-b">Дубль Б</a>
        <a href="/images">Картинки</a>
        <a href="/h1-long">Длинный H1</a> <a href="/no-h2">Без H2</a> <a href="/h2-long">Длинный H2</a>
        <a href="/h2-dup-a">H2 А</a> <a href="/h2-dup-b">H2 Б</a>
        <a href="/canonical-none">Без canonical</a> <a href="/canonical-two-same">Два одинаковых canonical</a>
        <a href="/canonical-two-diff">Два разных canonical</a> <a href="/canonical-relative">Относительный canonical</a>
        <a href="/hreflang/ru/">Hreflang ru</a> <a href="/hreflang/no-return">Hreflang без обратной</a>
        <a href="/hreflang/no-self-ru">Hreflang без себя</a> <a href="/hreflang/no-xdefault">Hreflang без x-default</a>
        <a href="/hreflang/broken">Hreflang на 404</a> <a href="/hreflang/bad-code">Hreflang с неверным кодом</a>
        <a href="/nofollow-only" rel="nofollow">Только nofollow</a> <a href="/dead-end">Тупик</a>
        <a href="/meta-refresh">Meta refresh</a> <a href="/plain-html">HTML как text/plain</a> <a href="/no-content-type">Без Content-Type</a>
        <a href="/head-img">Картинка в head</a> <a href="/head-noscript">Счётчик в head</a>
        <a href="/two-bodies">Два body</a> <a href="/no-head-body">Без head и body</a>
        <a href="/js-catalog">Каталог на JavaScript</a> <a href="/js-shell">Приложение на JavaScript</a>
        <a href="/rate-limited">Всегда 429</a> <a href="/rate-limited-once">429 только в первый раз</a>
        <a href="/links-clean">Ссылки без ошибок</a> <a href="/links-internal">Много внутренних</a> <a href="/links-external">Много внешних</a>
        <a href="/links-localhost">Ссылка на localhost</a> <a href="/links-no-protocol">Без протокола</a>
        <a href="/links-blank">Без noopener</a> <a href="/anchors">Плохие анкоры</a>
        <a href="/under_score">Подчёркивание</a> <a href="/double//slash">Двойной слэш</a> <a href="/with space">Пробел</a>
        <a href="/repeat/repeat/">Повтор</a> <a href="{LONG_PATH}">Длинный адрес</a> <a href="/filter?color=red">Параметр</a>
        <a href="/search">Поиск по сайту</a>
        <a href="/menu-a">Одно меню</a> <a href="/menu-b">Другое меню</a> <a href="/h2-footer-a">Подвал А</a> <a href="/h2-footer-b">Подвал Б</a>
        <a href="/all-in-header">Всё в header</a> <a href="/header-in-main">Шапка статьи</a>
        <a href="/near-a">Почти дубль А</a> <a href="/near-b">Почти дубль Б</a> <a href="/near-clean">Свой текст</a>
        <a href="/anchors-broken">Битые якоря</a> <a href="/anchors-clean">Якоря без ошибок</a>
        <a href="/moved-to-canonical">Редирект на страницу с canonical</a> <a href="/glued">Текст после блока</a>
        """.replace("{LONG_PATH}", LONG_PATH)), "text/html; charset=utf-8"),
    # P-747-9: якорь #est – цель ссылок со страниц /anchors-…
    "/about/": (200, page("О компании — тестовый сайт SEOpars для парсера", "О компании", '<span id="est"></span>' + LOREM), "text/html; charset=utf-8"),
    "/about": (200, page("О компании — тестовый сайт SEOpars для парсера", "О компании", LOREM), "text/html; charset=utf-8"),
    "/каталог/": (200, page("Каталог товаров тестового сайта SEOpars парсер", "Каталог", LOREM + '<a href="/%d0%ba%d0%b0%d1%82%d0%b0%d0%bb%d0%be%d0%b3/">Каталог в нижнем регистре hex</a>'), "text/html; charset=utf-8"),
    "/catalog/phones": (200, page("Телефоны — каталог тестового сайта SEOpars", "Телефоны", LOREM), "text/html; charset=utf-8"),
    "/old-page": (301, "/redirect-step", None),
    "/redirect-step": (302, "/about/", None),
    "/moved-to-canonical": (301, "/canonical-other", None),  # P-747-8: редирект, затем canonical на /about/
    "/error": (500, "<h1>500</h1>", "text/html"),
    "/blocked/secret": (200, page("Секрет", "Секрет", ""), "text/html; charset=utf-8"),
    "/noindex-page": (200, page("Страница с noindex на тестовом сайте SEOpars", "Noindex", LOREM + '<a href="/from-noindex">Ссылка только отсюда</a>',
        extra_head='<meta name="robots" content="noindex, follow">'), "text/html; charset=utf-8"),
    "/canonical-other": (200, page("Страница с canonical на другой адрес SEOpars", "Canonical", LOREM, extra_head=f'<link rel="canonical" href="{BASE}/about/">'), "text/html; charset=utf-8"),
    "/loop-a": (301, "/loop-b", None),
    "/loop-b": (301, "/loop-a", None),
    "/deep1": (200, page("Глубина 1 тестового сайта SEOpars для проверки", "Глубина 1", LOREM + '<a href="/deep2">дальше</a>'), "text/html; charset=utf-8"),
    "/deep2": (200, page("Глубина 2 тестового сайта SEOpars для проверки", "Глубина 2", LOREM + '<a href="/deep3">дальше</a>'), "text/html; charset=utf-8"),
    "/deep3": (200, page("Глубина 3 тестового сайта SEOpars для проверки", "Глубина 3", LOREM + '<a href="/deep4">дальше</a>'), "text/html; charset=utf-8"),
    "/deep4": (200, page("Глубина 4 тестового сайта SEOpars для проверки", "Глубина 4", LOREM + '<a href="/deep5">дальше</a>'), "text/html; charset=utf-8"),
    "/deep5": (200, page("Глубина 5 тестового сайта SEOpars для проверки", "Глубина 5", LOREM), "text/html; charset=utf-8"),
    "/orphan": (200, page("Сирота: только в sitemap тестового сайта SEOpars", "Сирота", LOREM), "text/html; charset=utf-8"),
    "/headings": (200, page("", "", "<h3>Сразу H3</h3><h2></h2>" + LOREM, desc=""), "text/html; charset=utf-8"),
    "/duplicate-a": (200, page("Дубль", "Дубль", "<p>Один и тот же текст</p>"), "text/html; charset=utf-8"),
    "/duplicate-b": (200, page("Дубль", "Дубль", "<p>Один и тот же текст</p>"), "text/html; charset=utf-8"),
    "/file.pdf": (200, b"%PDF-1.4 test", "application/pdf"),
    # № 113: без атрибута alt, пустой alt, alt длиннее 100 символов и нормальный alt.
    "/images": (200, page("Картинки с разными alt на тестовом сайте SEOpars", "Картинки", LOREM
        + '<img src="/no-alt.png"> <img src="/decor.png" alt=""> <img src="/long.png" alt="' + "длинный " * 15
        + '"> <img src="/ok.png" alt="Нормальная подпись">'), "text/html; charset=utf-8"),
    # № 106: H1 и H2 длиннее 70 символов, страница без H2, одинаковый первый H2 на двух страницах.
    "/h1-long": (200, page("Длинный H1 на тестовом сайте SEOpars для парсера",
        "Очень длинный заголовок первого уровня, который не помещается в семьдесят символов", LOREM,
        h2="Раздел страницы с длинным H1"), "text/html; charset=utf-8"),
    "/no-h2": (200, page("Страница без H2 на тестовом сайте SEOpars парсер", "Без H2", LOREM, h2=False), "text/html; charset=utf-8"),
    "/h2-long": (200, page("Длинный H2 на тестовом сайте SEOpars для парсера", "Длинный H2", LOREM,
        h2="Очень длинный заголовок второго уровня, который не помещается в семьдесят символов"), "text/html; charset=utf-8"),
    "/h2-dup-a": (200, page("Первая страница с общим H2 на сайте SEOpars", "Общий H2, страница А", LOREM, h2="Похожие товары"), "text/html; charset=utf-8"),
    "/h2-dup-b": (200, page("Вторая страница с общим H2 на сайте SEOpars", "Общий H2, страница Б", LOREM, h2="Похожие товары"), "text/html; charset=utf-8"),
    # № 100: без canonical, два одинаковых, два разных, относительный адрес.
    "/canonical-none": (200, page("Страница без canonical на тестовом сайте SEOpars", "Без canonical", LOREM), "text/html; charset=utf-8"),
    "/canonical-two-same": (200, page("Два одинаковых canonical на сайте SEOpars", "Два одинаковых canonical", LOREM,
        extra_head=f'<link rel="canonical" href="{BASE}/canonical-two-same"><link rel="canonical" href="{BASE}/canonical-two-same">'), "text/html; charset=utf-8"),
    "/canonical-two-diff": (200, page("Два разных canonical на тестовом сайте SEOpars", "Два разных canonical", LOREM,
        extra_head=f'<link rel="canonical" href="{BASE}/canonical-two-diff"><link rel="canonical" href="{BASE}/about/">'), "text/html; charset=utf-8"),
    "/canonical-relative": (200, page("Относительный canonical на сайте SEOpars парсер", "Относительный canonical", LOREM,
        extra_head='<link rel="canonical" href="/canonical-relative">'), "text/html; charset=utf-8"),
    # № 102: на страницу ведёт только nofollow (с главной); ссылка только с noindex-страницы; тупик.
    # Уже существующие /deep1 (только nofollow с главной) и /win1251 (ссылок нет) тоже попадают в эти проверки.
    "/nofollow-only": (200, page("Страница только с nofollow-ссылками на сайте SEOpars", "Только nofollow", LOREM), "text/html; charset=utf-8"),
    "/from-noindex": (200, page("Страница со ссылкой только с noindex на сайте SEOpars", "Ссылка только с noindex", LOREM), "text/html; charset=utf-8"),
    "/dead-end": (200, page("Тупик без внутренних ссылок на тестовом сайте SEOpars", "Тупик", LOREM
        + '<a href="/dead-end">Эта же страница</a> <a href="https://external.example.org/">Внешняя</a>', bare=True), "text/html; charset=utf-8"),
    # № 103: переход по meta refresh; HTML с Content-Type text/plain; HTML без заголовка Content-Type.
    "/meta-refresh": (200, page("Переход по meta refresh на тестовом сайте SEOpars", "Meta refresh", LOREM,
        extra_head='<meta http-equiv="refresh" content="0; url=/about/">'), "text/html; charset=utf-8"),
    "/plain-html": (200, page("HTML с Content-Type text/plain на сайте SEOpars", "HTML как текст", LOREM), "text/plain; charset=utf-8"),
    "/no-content-type": (200, page("HTML без заголовка Content-Type на сайте SEOpars", "Без Content-Type", LOREM), None),
    # № 112: <img> в <head> перед canonical; счётчик в <noscript> в <head> — не ошибка; два <body>.
    "/head-img": (200, page("Картинка в head перед canonical на сайте SEOpars", "Картинка в head", LOREM,
        extra_head=f'<img src="/pixel.gif" alt="Пиксель счётчика"><link rel="canonical" href="{BASE}/head-img">'), "text/html; charset=utf-8"),
    "/head-noscript": (200, page("Счётчик в noscript в head на сайте SEOpars", "Счётчик в head", LOREM,
        extra_head='<script>(function(){ var counter = "<body>"; })();</script><noscript><div><img src="https://mc.example.org/watch/1" style="position:absolute; left:-9999px;" alt="" /></div></noscript>'),
        "text/html; charset=utf-8"),
    "/two-bodies": (200, page("Два тега body на тестовом сайте SEOpars парсер", "Два body", '<body class="widget">' + LOREM), "text/html; charset=utf-8"),
}

# P-12 и P-747-11: по странице на проверку исходящих ссылок и анкоров. /links-clean не попадает ни в одну: внешняя ссылка
# с noopener, внешняя с noreferrer, своя страница в новой вкладке, картинка с alt, иконка с aria-label, ссылка на саму себя
# без текста. Картинка по http:// на http-странице – не смешанный контент: он бывает только на https, а фикстура по http.
EXT = "https://external.example.org"
for path, title, body in [
    ("/links-clean", "Ссылки без ошибок", f'<a href="{EXT}/a" target="_blank" rel="noopener">Партнёр А</a> '
        f'<a href="{EXT}/b" target="_blank" rel="nofollow noreferrer">Партнёр Б</a> <a href="/about/" target="_blank">О компании в новой вкладке</a> '
        '<a href="/catalog/phones"><img src="/phone.png" alt="Телефоны"></a> <a href="/about/" aria-label="О нас"><svg></svg></a> '
        '<a href="/links-clean"></a> <img src="http://external.example.org/a.png" alt="Картинка по http">'),
    ("/links-internal", "Больше 1000 внутренних ссылок", " ".join(f'<a href="/about/">Пункт меню {i}</a>' for i in range(1, 1002))),
    ("/links-external", "Больше 10 внешних ссылок", " ".join(f'<a href="{EXT}/{i}">Партнёр {i}</a>' for i in range(1, 11))),
    ("/links-localhost", "Ссылка на localhost", '<a href="http://localhost:3000/dev/">Тестовая копия</a>'),
    ("/links-no-protocol", "Ссылка без протокола", '<a href="//external.example.org/page">Партнёр</a>'),
    ("/links-blank", "Новая вкладка без noopener", f'<a href="{EXT}/new" target="_blank" rel="nofollow">Партнёр</a>'),
    ("/anchors", "Пустые и неинформативные анкоры", '<a href="/catalog/phones"></a> <a href="/about/"><img src="/i.png"></a> '
        '<a href="/deep5">Подробнее →</a> <a href="/headings">здесь</a> <a href="/images">Read more</a>'),
    # P-17: по странице на проверку адреса; чистые – /каталог/ и /catalog/phones.
    ("/under_score", "Подчёркивание в адресе", ""), ("/double//slash", "Двойной слэш в адресе", ""), ("/with space", "Пробел в адресе", ""),
    ("/repeat/repeat/", "Повтор сегмента в адресе", ""), (LONG_PATH, "Адрес длиннее 115 символов", ""),
    ("/filter", "Параметр в адресе", ""), ("/search", "Внутренний поиск", ""),
]:
    # canonical на себя добавляет with_canonical, но без параметров, а /filter открывается с ?color=red.
    head = f'<link rel="canonical" href="{BASE}/filter?color=red">' if path == "/filter" else ""
    ROUTES[path] = (200, page(f"{title} – тестовый сайт SEOpars", title, LOREM + body, extra_head=head), "text/html; charset=utf-8")

# P-5: у /menu-a и /menu-b один текст и разные меню – полный дубль. У /h2-footer-a и /h2-footer-b H2 только в подвале,
# один и тот же: это «Нет H2», а не «Первый H2 повторяется». В /all-in-header весь текст в <header>: посчитан целиком, а не «0 слов».
# В /header-in-main H1 и вступление в <header> внутри <main> – это текст.
def custom(title, body):
    return (200, f'''<!doctype html><html lang="ru"><head><meta charset="utf-8"><title>{title} – тестовый сайт SEOpars</title>
<meta name="description" content="Описание страницы тестового сайта SEOpars для проверки парсера, достаточно длинное."></head>
<body>{body}</body></html>''', "text/html; charset=utf-8")

FOOTER_H2 = '<footer><h2>Подпишитесь на рассылку</h2><p>Письма раз в неделю</p><a href="/about/">О компании</a></footer>'
SAME_TEXT = f"<main><h1>Один текст</h1>{lorem('Один текст')}<h2>Условия</h2></main>"
ROUTES["/menu-a"] = custom("Первая страница с одним текстом", f'<nav><a href="/">Главная</a> <a href="/about/">О компании</a></nav>{SAME_TEXT}')
ROUTES["/menu-b"] = custom("Вторая страница с одним текстом",
    '<nav><a href="/">Главная</a> <a href="/catalog/phones">Телефоны</a> <a href="/каталог/">Весь каталог товаров</a></nav>' + SAME_TEXT + FOOTER_H2)
for x in "ab":
    ROUTES[f"/h2-footer-{x}"] = custom(f"H2 только в подвале, страница {x}",
        f'<nav><a href="/">Главная</a></nav><main><h1>H2 только в подвале, страница {x}</h1>{lorem(x)}</main>{FOOTER_H2}')
ROUTES["/all-in-header"] = custom("Вся страница в header",
    f'<header><a href="/">Главная</a><h1>Вся страница в header</h1>{lorem("всё в шапке")}<h2>Раздел внутри header</h2></header>')
ROUTES["/header-in-main"] = custom("Шапка статьи внутри main",
    f'<nav><a href="/">Главная</a></nav><main><header><h1>Шапка статьи</h1><p>Вступление из пяти слов здесь</p></header>{lorem("статья")}<h2>Раздел статьи</h2></main>')

# P-747-7: 30 предложений по 10 слов, у /near-b другое одно – семнадцатое. У /near-clean текст той же длины, но свой.
def sentences(seed):
    r = random.Random(seed)
    return [(" ".join(r.choice(WORDS) for _ in range(10))).capitalize() + "." for _ in range(30)]

NEAR_A = sentences("почти дубль")
NEAR_B = NEAR_A[:16] + ["Этого предложения на соседней странице нет, остальные двадцать девять одинаковые."] + NEAR_A[17:]
for path, title, text in [("/near-a", "Почти дубль: первая страница", NEAR_A), ("/near-b", "Почти дубль: вторая страница", NEAR_B),
                          ("/near-clean", "Свой текст из тридцати предложений", sentences("свой текст"))]:
    ROUTES[path] = (200, page(f"{title} – тестовый сайт SEOpars", "Условия доставки" if path != "/near-clean" else title,
        "<p>" + " ".join(text) + "</p>", h2="Сроки" if path != "/near-clean" else "Раздел со своим текстом"), "text/html; charset=utf-8")

# P-747-9: якорь есть на /about/, на своей странице – id, <a name> и id кириллицей; не якоря – #, #top, #:~:text= и команды скриптам.
ANCHORS_OK = '''<h2 id="razdel">Раздел</h2><a name="old-style"></a><p id="доставка">Доставка</p>
<a href="/about/#est">Якорь есть</a> <a href="#razdel">Раздел</a> <a href="#old-style">Старый якорь</a> <a href="#%D0%B4%D0%BE%D1%81%D1%82%D0%B0%D0%B2%D0%BA%D0%B0">Доставка</a>
<a href="#">Наверх</a> <a href="#top">Наверх</a> <a href="#!/tab">Вкладка</a> <a href="#popup:form">Заявка</a> <a href="/about/#:~:text=слово">Цитата</a>'''
ROUTES["/anchors-clean"] = (200, page("Якоря без ошибок – тестовый сайт SEOpars", "Якоря без ошибок", LOREM + ANCHORS_OK, h2=False), "text/html; charset=utf-8")
ROUTES["/anchors-broken"] = (200, page("Битые якоря – тестовый сайт SEOpars", "Битые якоря", LOREM + ANCHORS_OK.replace(">Раздел</h2>", ">Раздел с битым оглавлением</h2>")
    + '<a href="/about/#net-takogo">Якоря нет</a> <a href="#staryj-razdel">Пункт оглавления</a>', h2=False), "text/html; charset=utf-8")

# P-747-20: текст сразу после закрытого блока. Слов в области контента – 18: H1 – 3, «один … восемь» – 8,
# «100900» – 1 (зачёркнутое в браузере строчное, пробела после него нет), ссылки – 5, H2 – 1. Раньше «дватри», «пятьшесть» и «семьвосемь»
# были одним словом. P-747-21: H1 – «Текст после блока», а не «Текстпосле блока», анкоры – «Чай 300 ₽» и «Глубина пять»: <b> слово не рвёт.
ROUTES["/glued"] = custom("Текст после закрытого блока", "<main><h1><div>Текст</div>после блока</h1><p>один два</p>три четыре<ul><li>пять</li></ul>шесть "
    '<div>семь</div><span>восемь</span> <s>100</s>900 <a href="/about/"><div>Чай</div>300 ₽</a> <a href="/deep5">Глу<b>бина</b><br>пять</a> '
    '<a href="/">Главная</a> <h2>Раздел</h2></main>')

# № 112: без <head> и <body> — HTML это разрешает, проверка отмечает.
ROUTES["/no-head-body"] = (200, f"""<!doctype html><html lang="ru"><meta charset="utf-8">
<title>Страница без head и body на тестовом сайте SEOpars</title>
<meta name="description" content="Описание страницы тестового сайта SEOpars для проверки парсера, достаточно длинное.">
<link rel="canonical" href="{BASE}/no-head-body">
<header><a href="/">Главная</a></header>
<main><h1>Без head и body</h1>{LOREM}<h2>Подробнее: без head и body</h2></main></html>""", "text/html; charset=utf-8")

# 2026-12-02: содержимое рисует JavaScript. В /js-catalog H1 и 25 ссылок каталога лежат данными в скрипте
# (адреса с экранированным слэшем, как в JSON), ссылок <a> – только шапка и подвал. /js-shell – пустая оболочка приложения.
JS_ITEMS = ",".join('{"title":"Товар %d","link":"\\/js-catalog\\/item-%d\\/"}' % (i, i) for i in range(1, 26))
ROUTES["/js-catalog"] = (200, f"""<!doctype html><html lang="ru"><head><meta charset="utf-8">
<title>Каталог, который рисует JavaScript, на тестовом сайте SEOpars</title>
<meta name="description" content="Описание страницы тестового сайта SEOpars для проверки парсера, достаточно длинное.">
<script>window.vueCatalog = {{"h1":"Каталог на JavaScript","products":[{JS_ITEMS}]}};</script></head>
<body><header><a href="/">Главная</a></header><div id="catalog"></div>
<script>document.getElementById("catalog").innerHTML = "<h1>" + window.vueCatalog.h1 + "</h1>";</script>
<footer><a href="/about/">О компании</a></footer></body></html>""", "text/html; charset=utf-8")
ROUTES["/js-shell"] = (200, """<!doctype html><html lang="ru"><head><meta charset="utf-8">
<title>Приложение на JavaScript на тестовом сайте SEOpars</title>
<meta name="description" content="Описание страницы тестового сайта SEOpars для проверки парсера, достаточно длинное.">
</head><body><noscript>Включите JavaScript</noscript><div id="root"></div><script src="/app.js"></script></body></html>""",
    "text/html; charset=utf-8")

# № 101: правильная пара ru/ ↔ en/ и по странице на каждую ошибку. en/, no-self-en и missing-en (404)
# находятся только через hreflang — так проверяется, что обходчик ставит цели hreflang в очередь.
HREFLANG = {
    "ru/": [("ru", "ru/"), ("en", "en/"), ("x-default", "ru/")],
    "en/": [("ru", "ru/"), ("en", "en/"), ("x-default", "ru/")],
    "no-return": [("ru", "no-return"), ("en", "en/"), ("x-default", "no-return")],
    "no-self-ru": [("en", "no-self-en"), ("x-default", "no-self-en")],
    "no-self-en": [("ru", "no-self-ru"), ("en", "no-self-en"), ("x-default", "no-self-en")],
    "no-xdefault": [("ru", "no-xdefault")],
    "broken": [("ru", "broken"), ("en", "missing-en"), ("x-default", "broken")],
    "bad-code": [("ru-RUS", "bad-code"), ("x-default", "bad-code")],
}
for name, pairs in HREFLANG.items():
    head = "".join(f'<link rel="alternate" hreflang="{lang}" href="{BASE}/hreflang/{target}">' for lang, target in pairs)
    ROUTES["/hreflang/" + name] = (200, page(f"Hreflang {name} — тестовый сайт SEOpars", f"Hreflang {name}", LOREM, extra_head=head),
                                   "text/html; charset=utf-8")

# Остальные HTML-страницы получают canonical на себя полным адресом: иначе «нет canonical» было бы везде.
NO_SELF_CANONICAL = {"/canonical-none"}

def with_canonical(path, html):
    if path in NO_SELF_CANONICAL or 'rel="canonical"' in html: return html
    return html.replace("</head>", f'<link rel="canonical" href="{BASE}{quote(path)}"></head>', 1)

ROBOTS = f"""User-agent: *
Disallow: /blocked/
Sitemap: {BASE}/sitemap.xml
"""
SITEMAP_INDEX = f"""<?xml version="1.0" encoding="UTF-8"?>
<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
<sitemap><loc>{BASE}/sitemap-pages.xml</loc></sitemap><sitemap><loc>{BASE}/sitemap-extra.xml</loc></sitemap></sitemapindex>"""
# № 104: /about/ записан и здесь, и в sitemap-pages.xml.
SITEMAP_EXTRA = f"""<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
<url><loc>{BASE}/about/</loc></url></urlset>"""
SITEMAP_PAGES = f"""<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
<url><loc>{BASE}/</loc></url><url><loc>{BASE}/about/</loc></url>
<url><loc>{BASE}/orphan</loc></url><url><loc>{BASE}/noindex-page</loc></url>
<url><loc>{BASE}/%D0%BA%D0%B0%D1%82%D0%B0%D0%BB%D0%BE%D0%B3/</loc></url></urlset>"""

# P-427: большой sitemap – 200 000 адресов /gen/N в четырёх файлах по 50 000, четвёртый сжат gzip.
# В robots.txt его нет, чтобы обычный обход фикстуры не менялся: адрес /sitemap-big.xml задаётся
# в настройках обхода или ключом seopars-cli --sitemap.
BIG_FILES, BIG_PER_FILE = 4, 50000
BIG_INDEX = '<?xml version="1.0" encoding="UTF-8"?>\n<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">' + "".join(
    f"<sitemap><loc>{BASE}/sitemap-big-{i}.xml{'.gz' if i == BIG_FILES else ''}</loc></sitemap>" for i in range(1, BIG_FILES + 1)) + "</sitemapindex>"

def big_sitemap(path):
    """Файл большого sitemap по адресу /sitemap-big-<номер>.xml[.gz] или None."""
    name = path[len("/sitemap-big-"):]
    gz = name.endswith(".xml.gz")
    num = name[:-len(".xml.gz" if gz else ".xml")]
    if not num.isdigit() or not 1 <= int(num) <= BIG_FILES or gz != (int(num) == BIG_FILES): return None
    first = (int(num) - 1) * BIG_PER_FILE
    xml = ('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'
           + "".join(f"<url><loc>{BASE}/gen/{n}</loc></url>" for n in range(first, first + BIG_PER_FILE)) + "</urlset>").encode("utf-8")
    return (gzip.compress(xml), "application/gzip") if gz else (xml, "application/xml")

WIN1251 = """<html><head><meta http-equiv="Content-Type" content="text/html; charset=windows-1251">
<title>Страница в кодировке windows-1251 тестового сайта</title>
<meta name="description" content="Проверка: кириллица в windows-1251 должна читаться без кракозябр в парсере SEOpars.">
</head><body><h1>Кириллица в 1251</h1><p>Съешь же ещё этих мягких французских булок, да выпей чаю.</p><h2>Раздел в 1251</h2></body></html>"""

# Число страниц нагрузочного сайта – второй аргумент: fixture_server.py 18990 50000 (P-1). По умолчанию 5000.
GEN_TOTAL = int(sys.argv[2]) if len(sys.argv) > 2 else 5000

def gen_page(path):
    """Нагрузочный сайт: /gen/0 … /gen/<GEN_TOTAL-1>. Общее меню на 80 ссылок, подвал, по 10 ссылок в контенте."""
    try: n = int(path.split("/")[2])
    except ValueError: n = 0
    nav = " ".join(f'<a href="/gen/{i}">Раздел {i}</a>' for i in range(80))
    kids = " ".join(f'<a href="/gen/{c}">Товар {c}</a>' for c in range(10 * n + 1, min(10 * n + 11, GEN_TOTAL)))
    return f"""<!doctype html><html lang="ru"><head><meta charset="utf-8"><title>Страница {n} нагрузочного теста SEOpars</title>
<meta name="description" content="Описание страницы {n} для нагрузочного теста парсера SEOpars на пять тысяч страниц."></head>
<body><header><a href="/gen/0">Главная</a></header><nav>{nav}</nav><main><h1>Страница {n}</h1><h2>Подраздел</h2>
<p>{" ".join(["текст"] * 150)} {n}</p>{kids}</main>
<footer><a href="/gen/1">Доставка</a> <a href="/gen/2">Контакты</a> <a href="https://external.example.org/">Партнёр</a></footer></body></html>"""

# Разделы ниже – отдельные маленькие сайты без общего меню: с них нет ссылок на остальную фикстуру.
# P-6: /rewrite/ – список, где первая страница открывается и с лишним ?PAGEN_1=1, раздел в разном регистре и редирект на адрес
# с большой буквы. Без правил страниц 7, с «[?&]PAGEN_1=1$=>» и нижним
# регистром – 6: лишнего параметра нет, а /rewrite/Sale/ остаётся рядом с /rewrite/sale/, потому что цель редиректа не переписывается.
REWRITE = {
    "/rewrite/": '<a href="/rewrite/list">Список</a> <a href="/rewrite/list?PAGEN_1=1">Первая страница</a> <a href="/rewrite/list?PAGEN_1=2">Вторая страница</a> '
        '<a href="/rewrite/Sale/">Скидки</a> <a href="/rewrite/sale/">Скидки</a> <a href="/rewrite/old">Старый адрес</a>',
    "/rewrite/list": '<a href="/rewrite/">Назад</a> <a href="?PAGEN_1=1">1</a> <a href="?PAGEN_1=2">2</a>',
    "/rewrite/sale/": '<a href="/rewrite/list?PAGEN_1=1">Список</a>',
}

# P-747-22: /filters/ ссылается на адрес, на котором выражение (a+)+$ перебирало бы варианты без конца, и на два обычных.
SLOW = "/filters/" + "a" * 60 + "-1"

# P-23 и P-765: доступ по белому списку. Каждый адрес /guard/… без заголовка X-Seopars-Access: fixture-token и без cookie rr=ok
# отвечает 307 на себя же с ?__rr=N и ставит cookie – так ведёт себя защита от роботов на реальном сайте. /guard/leak уводит
# на другой хост (localhost). /bots/… отвечает 403 на User-Agent поискового робота и подписывается заголовком Cloudflare.
ACCESS_TOKEN = "fixture-token"
GUARD_SITEMAP = f"""<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><url><loc>{BASE}/guard/orphan</loc></url></urlset>"""

# P-1069: HTTP Basic. Логин с кириллицей в пароле: заголовок собирается в UTF-8. /locked/leak уводит на другой хост, /locked/js рисует H1
# ответом на fetch, а картинка, скрипт и сам fetch – за тем же паролем.
LOGIN, PASSWORD = "demo", "пароль-фикстуры"
AUTHORIZATION = "Basic " + base64.b64encode(f"{LOGIN}:{PASSWORD}".encode("utf-8")).decode("ascii")
LOCKED_JS = page("Страница на JavaScript за паролем – тестовый сайт SEOpars", "", LOREM + '<a href="/locked/">Назад</a><img src="/locked/pixel.gif" alt="Пиксель">'
    '<script src="/locked/app.js"></script>', bare=True)
LOCKED_APP = "fetch('/locked/api').then(r => r.text()).then(t => { document.querySelector('h1').textContent = t; });"

def small_site(root, path, names):
    """Маленький сайт под своим префиксом: главная ссылается на страницы, страницы – на главную."""
    name = path[len(root):]
    if name and name not in names: return None
    links = "".join(f'<a href="{root}{n}">Страница {n}</a> ' for n in names if n != "orphan") if not name else f'<a href="{root}">Назад</a>'
    return page(f"Страница {name or 'главная'} раздела {root} – тестовый сайт SEOpars", f"Страница {name or 'главная'}", LOREM + links, bare=True)

# P-1065: микроразметка. На каждую ошибку – по странице, *-clean и no-required – без ошибок, на /schema/ разметки нет.
def ld(code): return f'<script type="application/ld+json">{code}</script>'

CRUMBS = """{"@context": "https://schema.org", "@type": "BreadcrumbList", "itemListElement": [
  {"@type": "ListItem", "position": 1, "name": "Главная", "item": "/schema/"},
  {"@type": "ListItem", "position": 2, "item": {"@id": "/schema/tea", "name": "Чай"}},
  {"@type": "ListItem", "position": 3, "name": "Пуэр"}]}"""
PRODUCT = """{"@type": "Product", "@id": "#tea", "name": "Пуэр", "image": ["/tea.jpg"], "brand": {"@type": "Brand", "name": "SEOpars"},
  "offers": {"@type": "Offer", "price": 0, "priceCurrency": "RUB", "availability": "https://schema.org/InStock"}}"""
SCHEMA = {
    # Рейтинг товара – отдельным блоком с тем же @id, издатель без адреса и телефона – ссылкой.
    "jsonld-clean": ld(CRUMBS) + ld("""{"@context": "https://schema.org", "@graph": [""" + PRODUCT + """,
  {"@type": "WebSite", "name": "SEOpars", "publisher": {"@id": "#org"}}, {"@type": "Organization", "@id": "#org", "name": "SEOpars", "url": "/", "logo": "/logo.png"}]}""")
        + ld("""{"@context": "http://schema.org/", "@id": "#tea", "aggregateRating": {"@type": "AggregateRating", "ratingValue": "4.9", "reviewCount": 7}}"""),
    "jsonld-wrapped-clean": ld("""
<!-- Разметка магазина -->
//<![CDATA[
[{"@context": "http:\\/\\/schema.org", "@type": ["Store", "Organization"], "name": "Чайная", "url": "/", "address": "Москва", "telephone": "+7 495 000-00-00"}]
//]]>
"""),
    "microdata-clean": """<div itemscope itemtype="https://schema.org/Product" itemref="tea-brand"><h2 itemprop="name">Улун</h2><img itemprop="image" src="/oolong.jpg" alt="Улун">
<div itemprop="offers" itemscope itemtype="https://schema.org/Offer"><span itemprop="price" content="900">900 ₽</span><meta itemprop="priceCurrency" content="RUB">
<link itemprop="availability" href="https://schema.org/InStock"></div></div><p id="tea-brand">Марка: <b itemprop="brand">SEOpars</b></p>
<ol itemscope itemtype="https://schema.org/BreadcrumbList"><li itemprop="itemListElement" itemscope itemtype="https://schema.org/ListItem">
<a itemprop="item" href="/schema/"><span itemprop="name">Главная</span></a><meta itemprop="position" content="1"></li>
<li itemprop="itemListElement" itemscope itemtype="https://schema.org/ListItem"><span itemprop="name">Улун</span><meta itemprop="position" content="2"></li></ol>""",
    # У Article и FAQPage обязательных полей нет: расширенный результат FAQ Google убрал в мае 2026.
    "no-required-clean": ld('{"@context": "https://schema.org", "@type": "Article"}') + ld('{"@context": "https://schema.org", "@type": "FAQPage"}'),
    "jsonld-comma": ld(CRUMBS.replace('"Пуэр"}]', '"Пуэр"},]')),
    "jsonld-quote": ld(CRUMBS) + ld('{"@context": "https://schema.org", "@type": "Product",\n "name": "Чай "Пуэр""}'),
    "product-no-price": ld(PRODUCT.replace('"@type": "Product"', '"@context": "https://schema.org", "@type": "Product"').replace('"price": 0, "priceCurrency": "RUB", ', '"price": "", ')),
    "product-microdata": """<div itemscope itemtype="http://schema.org/Product"><h2 itemprop="name">Габа</h2><img itemprop="image" src="/gaba.jpg" alt="Габа">
<div itemprop="offers" itemscope itemtype="http://schema.org/Offer"><b itemprop="price">700</b><meta itemprop="priceCurrency" content="RUB"></div></div>""",
    "breadcrumbs": ld(CRUMBS.replace(', "item": {"@id": "/schema/tea", "name": "Чай"}', ', "name": "Чай"')),
    "local-business": ld('{"@context": "https://schema.org", "@type": "Dentist", "name": "Клиника", "url": "/", "telephone": "+7 495 000-00-00"}'),
}

# P-1066: свои поля. Наличие – в <header>, вне области контента; цена – текстом с неразрывными пробелами и в JSON-LD, артикул – в атрибуте. У /shop/oolong две цены
# и три отзыва, у /shop/gaba цена «от» и с копейками, у /shop/request – словами, у /shop/no-price цены и артикула нет, а блок наличия пуст.
def product(name, price, sku, stock="В наличии", ld_price=None, reviews=0):
    data = ld('{"@context": "https://schema.org", "@type": "Product", "name": "%s", "sku": "%s", "offers": {"@type": "Offer", "price": "%s", "priceCurrency": "RUB"}}' % (name, sku, ld_price)) if ld_price else ""
    return f'''<header><span class="stock">{stock}</span></header><div class="product"{f' data-sku="{sku}"' if sku else ""}>{price}</div>''' + '<p class="review">Отзыв</p>' * reviews + data

SHOP = {
    "puer": product("Пуэр", '<span class="price">1&nbsp;290&nbsp;₽</span>', "PU-0012", ld_price="1290.00"),
    "oolong": product("Улун", '<s class="price">1&nbsp;100&nbsp;₽</s> <span class="price">900&nbsp;₽</span>', "OO-0002", ld_price="900.00", reviews=3),
    "gaba": product("Габа", '<span class="price">от 2&nbsp;450,50 ₽</span>', "GA-0103", stock="Под заказ", ld_price="2450.50", reviews=1),
    "request": product("Набор", '<span class="price">По запросу</span>', "NA-0001", stock="Под заказ"),
    "no-price": product("Пиала", "", "", stock=""),
}

# P-1064: вторая версия сайта. /catalog/phones – другой title, /h1-long – короткий H1 вместо длинного, /near-clean – редирект, /h2-long удалена,
# а на её месте в ссылках главной – новая /fresh. У /shop/puer другая цена. Обычный обход (без v2) от этого не меняется.
if VERSION_2:
    SHOP["puer"] = SHOP["puer"].replace("1&nbsp;290", "1&nbsp;190").replace("1290.00", "1190.00")
    def edit(path, old, new):
        code, html, ctype = ROUTES[path]
        assert old in html, path
        ROUTES[path] = (code, html.replace(old, new), ctype)
    edit("/catalog/phones", "<title>Телефоны — каталог тестового сайта SEOpars</title>", "<title>Телефоны и планшеты – каталог тестового сайта SEOpars</title>")
    edit("/h1-long", "<h1>Очень длинный заголовок первого уровня, который не помещается в семьдесят символов</h1>", "<h1>Короткий H1</h1>")
    edit("/", 'href="/h2-long"', 'href="/fresh"')
    del ROUTES["/h2-long"]
    ROUTES["/fresh"] = (200, page("Новая страница второй версии сайта SEOpars", "Новая страница", LOREM), "text/html; charset=utf-8")
    ROUTES["/near-clean"] = (301, "/about/", None)

# P-1068: настоящие даты правки у трёх страниц, у /headings – текущее время, как у страницы, которую сервер собирает на лету.
LAST_MODIFIED = {"/about/": "Mon, 02 Mar 2026 05:06:07 GMT", "/catalog/phones": "Tue, 10 Nov 2026 12:30:00 GMT", "/orphan": "Fri, 20 Feb 2026 08:00:00 GMT", "/headings": None}

RATE_LOCK, RATE_SEEN = threading.Lock(), set()

class H(BaseHTTPRequestHandler):
    # № 11: по HTTP/1.0 каждый ответ закрывал соединение, и на /gen/ за 30 с (TIME_WAIT в macOS)
    # копилось около 5 000 сокетов: новые подключения висели 7,8 с и падали с «Тайм-аутом».
    # С HTTP/1.1 обходчик держит по соединению на поток. send() всегда ставит Content-Length.
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, code, body, ctype, headers=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        if STAND: self.send_header("X-Robots-Tag", "noindex")
        if ctype: self.send_header("Content-Type", ctype)
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        path = unquote(urlsplit(self.path).path)
        if (STAND or path.startswith("/locked/")) and self.headers.get("Authorization") != AUTHORIZATION:
            return self.send(401, "<h1>401</h1>", "text/html", {"WWW-Authenticate": 'Basic realm="SEOpars fixture", charset="UTF-8"'})
        if STAND and path == "/robots.txt": return self.send(200, "User-agent: *\nDisallow: /\n", "text/plain; charset=utf-8")
        if path == "/robots.txt": return self.send(200, ROBOTS, "text/plain; charset=utf-8")
        if path == "/sitemap.xml": return self.send(200, SITEMAP_INDEX, "application/xml")
        if path == "/sitemap-pages.xml": return self.send(200, SITEMAP_PAGES, "application/xml")
        if path == "/sitemap-extra.xml": return self.send(200, SITEMAP_EXTRA, "application/xml")
        if path == "/sitemap-big.xml": return self.send(200, BIG_INDEX, "application/xml")
        if path.startswith("/sitemap-big-"):
            big = big_sitemap(path)
            if big: return self.send(200, big[0], big[1])
        # P-4: /rate-limited всегда отвечает 429 (Retry-After: 1 – три повтора добавляют к обходу 3 с),
        # /rate-limited-once – 429 на первый запрос, дальше 200: адрес должен обойтись со второй попытки.
        if path == "/rate-limited": return self.send(429, "<h1>429</h1>", "text/html", {"Retry-After": "1"})
        if path == "/rate-limited-once":
            with RATE_LOCK:
                first = path not in RATE_SEEN
                RATE_SEEN.add(path)
            if first: return self.send(429, "<h1>429</h1>", "text/html", {"Retry-After": "0"})
            return self.send(200, with_canonical(path, page("Страница после ответа 429 на тестовом сайте SEOpars", "После 429", LOREM)), "text/html; charset=utf-8")
        if path in REWRITE or path.lower() == "/rewrite/sale/":
            body = page(f"Раздел {path} – тестовый сайт SEOpars", f"Раздел {path.lower()}", LOREM + REWRITE[path.lower()], bare=True)
            return self.send(200, body, "text/html; charset=utf-8")
        if path == "/rewrite/old": return self.send(301, "", "text/html", {"Location": "/rewrite/Sale/"})
        if path.startswith("/filters/"):
            links = f'<a href="/filters/b">Б</a> <a href="{SLOW}">Много букв</a> <a href="/filters/c">В</a>' if path == "/filters/" else ""
            return self.send(200, page(f"Раздел {path[:20]} – тестовый сайт SEOpars", path[:20], LOREM + links, bare=True), "text/html; charset=utf-8")
        if path.startswith("/guard/"):
            if self.headers.get("X-Seopars-Access") != ACCESS_TOKEN and "rr=ok" not in (self.headers.get("Cookie") or ""):
                n = parse_qs(urlsplit(self.path).query).get("__rr", ["0"])[0]
                return self.send(307, "", "text/html", {"Location": f"{path}?__rr={int(n) % 9 + 1 if n.isdigit() else 1}", "Set-Cookie": "rr=ok; Path=/guard/"})
            if path == "/guard/sitemap.xml": return self.send(200, GUARD_SITEMAP, "application/xml")
            if path == "/guard/leak": return self.send(302, "", "text/html", {"Location": f"http://localhost:{PORT}/guard/leak"})
            body = small_site("/guard/", path, ["a", "b", "leak", "orphan"])
            if body: return self.send(200, body, "text/html; charset=utf-8")
        if path == "/locked/js": return self.send(200, LOCKED_JS, "text/html; charset=utf-8")
        if path == "/locked/app.js": return self.send(200, LOCKED_APP, "text/javascript")
        if path == "/locked/api": return self.send(200, "Заголовок из закрытого API", "text/plain; charset=utf-8")
        if path == "/locked/leak": return self.send(302, "", "text/html", {"Location": f"http://localhost:{PORT}/locked/leak"})
        if path.startswith("/locked/"):
            body = small_site("/locked/", path, ["a", "b", "leak", "js"])
            if body: return self.send(200, body, "text/html; charset=utf-8")
        if path.startswith("/bots/"):
            if any(bot in (self.headers.get("User-Agent") or "").lower() for bot in ("googlebot", "yandexbot", "bingbot")):
                return self.send(403, "<h1>403</h1>", "text/html", {"CF-RAY": "0000000000000000-DME"})
            body = small_site("/bots/", path, ["a", "b"])
            if body: return self.send(200, body, "text/html; charset=utf-8")
        if path == "/schema/" or path[len("/schema/"):] in SCHEMA and path.startswith("/schema/"):
            name = path[len("/schema/"):]
            links = '<a href="/schema/">Назад</a>' if name else "".join(f'<a href="/schema/{n}">Разметка {n}</a> ' for n in SCHEMA)
            body = page(f"Микроразметка {name or 'главная'} – тестовый сайт SEOpars", f"Микроразметка {name or 'главная'}", LOREM + links + SCHEMA.get(name, ""), bare=True)
            return self.send(200, with_canonical(path, body), "text/html; charset=utf-8")
        if path == "/shop/" or path.startswith("/shop/") and path[len("/shop/"):] in SHOP:
            name = path[len("/shop/"):]
            links = '<a href="/shop/">Назад</a>' if name else "".join(f'<a href="/shop/{n}">Товар {n}</a> ' for n in SHOP)
            body = page(f"Товар {name or 'главная'} – тестовый сайт SEOpars", f"Товар {name or 'главная'}", LOREM + links + SHOP.get(name, ""), bare=True)
            return self.send(200, with_canonical(path, body), "text/html; charset=utf-8")
        if path.startswith("/members/"):
            if path != "/members/": return self.send(403, "<h1>403</h1>", "text/html")
            return self.send(200, page("Открытая страница с закрытым разделом – тестовый сайт SEOpars", "Закрытый раздел",
                                       LOREM + "".join(f'<a href="/members/{i}">Документ {i}</a> ' for i in range(1, 101)), bare=True), "text/html; charset=utf-8")
        if path.startswith("/gen/"):
            return self.send(200, gen_page(path), "text/html; charset=utf-8")
        if path == "/win1251": return self.send(200, with_canonical(path, WIN1251).encode("cp1251"), "text/html")
        if path in ROUTES:
            code, body, ctype = ROUTES[path]
            if 300 <= code < 400: return self.send(code, "", "text/html", {"Location": body})
            if path.startswith("/deep"): time.sleep(0.05)
            if code == 200 and isinstance(body, str): body = with_canonical(path, body)
            return self.send(code, body, ctype, {"Last-Modified": LAST_MODIFIED[path] or self.date_time_string()} if path in LAST_MODIFIED else None)
        return self.send(404, page("404", "Не найдено", ""), "text/html; charset=utf-8")

ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
