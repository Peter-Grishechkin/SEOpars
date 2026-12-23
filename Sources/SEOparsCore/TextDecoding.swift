import Foundation

/// Декодирует HTML из байтов. Порядок – как в браузерах (WHATWG Encoding): BOM → charset из заголовка → `<meta charset>`,
/// без них – UTF-8 или windows-1251 по содержимому. Битые байты в UTF-8 заменяются на U+FFFD и кодировку не меняют (P-747-18).
/// Отличие от браузеров: если объявлена UTF-8, а текст в windows-1251, он читается как windows-1251.
/// Строковым инициализаторам угадывать не даём.
public enum HTMLTextDecoder {
    /// `truncated` – ответ обрезан по размеру (`FetchResult.truncated`) и мог кончиться посреди символа (P-747-4).
    public static func decode(_ data: Data, contentType: String?, truncated: Bool = false) -> (text: String, charset: String) {
        if data.isEmpty { return ("", "") }

        // Начало символа в конце обрезанного ответа отбрасываем: это не больше трёх байтов из четырёх.
        func string(_ data: Data, _ encoding: String.Encoding) -> String? {
            for cut in 0...(truncated ? 3 : 0) {
                if let s = String(data: data.dropLast(cut), encoding: encoding) { return s }
            }
            return nil
        }

        if data.starts(with: [0xFF, 0xFE]), let s = string(data, .utf16LittleEndian) {
            return (s.trimmingPrefix("\u{FEFF}").description, "utf-16le")
        }
        if data.starts(with: [0xFE, 0xFF]), let s = string(data, .utf16BigEndian) {
            return (s.trimmingPrefix("\u{FEFF}").description, "utf-16be")
        }
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let data = hasBOM ? data.dropFirst(3) : data

        for name in [hasBOM ? "utf-8" : nil, charset(fromContentType: contentType), sniffMetaCharset(data)] {
            guard let name, let enc = encoding(named: name) else { continue }
            if let s = string(data, enc) { return (s, name.lowercased()) }
            if enc == .utf8, isBrokenUTF8(data, declared: true) { return (String(decoding: data, as: UTF8.self), "utf-8 (с ошибками)") }
        }

        if let s = string(data, .utf8) { return (s, "utf-8") }
        if isBrokenUTF8(data, declared: false) { return (String(decoding: data, as: UTF8.self), "utf-8 (с ошибками)") }
        // В windows-1251 не занят один байт, 0x98, и Foundation из-за него отвергает весь текст.
        let parts = data.split(separator: 0x98, omittingEmptySubsequences: false).map { String(data: $0, encoding: .windowsCP1251) ?? "" }
        return (parts.joined(separator: "\u{FFFD}"), "windows-1251")
    }

    /// Строгая проверка на UTF-8 не прошла: это UTF-8 с битыми байтами или windows-1251? Решает большинство байтов вне ASCII:
    /// в UTF-8 они складываются в верные последовательности, в windows-1251 – почти никогда. Замер 2026-12-21 на русских
    /// текстах репозитория: в windows-1251 складывается 0,1 % таких байтов, в отрывках по 10 знаков прописными – до 29 %,
    /// в таких же отрывках UTF-8 с битым байтом – от 67 % (99 % отрывков). Порог – половина, посередине.
    /// Объявленной UTF-8 верим и тогда, когда битые байты стоят поодиночке: в русском слове их было бы несколько подряд.
    static func isBrokenUTF8(_ data: Data, declared: Bool) -> Bool {
        var valid = 0, broken = 0
        var previousBroken = false, brokenInRow = false
        var parser = Unicode.UTF8.ForwardParser()
        var bytes = data.makeIterator()
        while true {
            switch parser.parseScalar(from: &bytes) {
            case .valid(let scalar):
                if scalar.count > 1 { valid += scalar.count }
                previousBroken = false
            case .error(let length):
                broken += length
                brokenInRow = brokenInRow || previousBroken
                previousBroken = true
            case .emptyInput:
                return valid > broken || (declared && !brokenInRow)
            }
        }
    }

    static func charset(fromContentType ct: String?) -> String? {
        guard let ct, let r = ct.range(of: "charset=", options: .caseInsensitive) else { return nil }
        var v = ct[r.upperBound...]
        if let semi = v.firstIndex(of: ";") { v = v[..<semi] }
        let name = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
        return name.isEmpty ? nil : name
    }

    /// UTF-16 из `<meta>` – это UTF-8, как в браузерах (WHATWG): раз сам тег прочитан как ASCII, страница не в UTF-16 (P-747-38).
    static func sniffMetaCharset(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(4096).map { $0 < 0x80 ? $0 : UInt8(ascii: " ") }, as: UTF8.self)
        let pattern = #"<meta[^>]+charset\s*=\s*["']?\s*([A-Za-z0-9_:.\-]+)"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let r = Range(m.range(at: 1), in: head)
        else { return nil }
        let name = String(head[r])
        let isUTF16 = encoding(named: name).map { [.utf16, .utf16LittleEndian, .utf16BigEndian].contains($0) } == true
        return isUTF16 ? "utf-8" : name
    }

    static func encoding(named name: String) -> String.Encoding? {
        let lower = name.lowercased()
        // Частые ошибочные названия.
        let aliases = ["cp1251": "windows-1251", "win-1251": "windows-1251", "utf8": "utf-8"]
        let canonical = aliases[lower] ?? lower
        let cf = CFStringConvertIANACharSetNameToEncoding(canonical as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}
