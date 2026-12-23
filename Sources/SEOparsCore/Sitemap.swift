import Foundation
import zlib

/// Разбор sitemap.xml и индексных sitemap.
public enum SitemapParser {
    public struct Result: Sendable, Equatable {
        public var urls: [String] = []
        public var sitemaps: [String] = []
        /// Строка с ошибкой XML, дальше файл не прочитан (P-747-33). `nil` – разобран целиком.
        public var errorLine: Int?
        /// false – адресов нет, и корня sitemap тоже: страница сайта вместо файла или простой текст.
        public var isSitemap = true
    }

    public static func parse(_ data: Data) -> Result {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        // Без ошибки в делегате разбор не удаётся только у пустого файла.
        if !parser.parse(), delegate.result.errorLine == nil, !delegate.isComplete { delegate.result.errorLine = 1 }
        if delegate.result.urls.isEmpty, delegate.result.sitemaps.isEmpty {
            // По тексту, а не по корню: до него разбор с ошибкой в начале файла не доходит.
            delegate.result.isSitemap = ["urlset", "sitemapindex"].contains { data.range(of: Data($0.utf8)) != nil }
        }
        return delegate.result
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var result = Result()
        var stack: [String] = []
        var text = ""
        /// Корень закрыт: дальше адресов не бывает, и ошибка там чтению не мешает.
        var isComplete = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
            stack.append(elementName.lowercased())
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        // Строка берётся здесь: после `parse()` в `lineNumber` бывает уже конец файла.
        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            if result.errorLine == nil, !isComplete { result.errorLine = parser.lineNumber }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = elementName.lowercased()
            if name == "loc", stack.count >= 2 {
                let parent = stack[stack.count - 2]
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    if parent == "url" { result.urls.append(value) }
                    else if parent == "sitemap" { result.sitemaps.append(value) }
                }
            }
            _ = stack.popLast()
            isComplete = stack.isEmpty
            text = ""
        }
    }
}

/// Распаковка gzip: сжатые файлы sitemap `.gz` (P-427).
enum Gzip {
    static func isGzip(_ data: Data) -> Bool { data.starts(with: [0x1F, 0x8B]) }

    /// nil – данные повреждены, обрезаны или после распаковки больше `limit` байт: предел не даёт
    /// маленькому файлу развернуться в гигабайты.
    static func decompress(_ data: Data, limit: Int) -> Data? {
        var stream = z_stream()
        // 15 + 32: окно 32 КБ, заголовок gzip или zlib определяется сам.
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        return data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data? in
            stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(src.count)
            while true {
                let status = chunk.withUnsafeMutableBufferPointer { buf -> Int32 in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(buf.count)
                    let s = inflate(&stream, Z_NO_FLUSH)
                    out.append(buf.baseAddress!, count: buf.count - Int(stream.avail_out))
                    return s
                }
                if out.count > limit { return nil }
                if status == Z_STREAM_END {
                    // В одном файле бывает несколько gzip-потоков подряд.
                    if stream.avail_in > 0, inflateReset(&stream) == Z_OK { continue }
                    return out
                }
                // Обрезанный файл: вход кончился, а конца потока нет – inflate отвечает Z_BUF_ERROR.
                guard status == Z_OK else { return nil }
            }
        }
    }
}
