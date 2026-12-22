import Foundation
import zlib

/// ТЗ в Word (docx): тот же текст, что собирает `Brief.swift`, с заголовками, списками и ссылками. Понимает только ту разметку,
/// которую пишет `Brief.swift`: заголовки, списки «-» и «1.», `**`, `*`, код и ссылки. Чужие знаки в тексте уже экранированы.
enum BriefDocument {
    static func docx(_ markdown: String) throws -> Data {
        var body = "", links: [String] = []
        for line in markdown.components(separatedBy: "\n") where !line.isEmpty {
            let (properties, text) = paragraph(line)
            body += "<w:p><w:pPr>\(properties)</w:pPr>\(runs(text, &links))</w:p>"
        }
        return try zip([
            ("[Content_Types].xml", """
                <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/><Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/></Types>
                """),
            ("_rels/.rels", "<Relationships xmlns=\"\(package)\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"word/document.xml\"/></Relationships>"),
            ("word/document.xml", """
                <w:document xmlns:w="\(word)" xmlns:r="\(office)"><w:body>\(body)<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134" w:header="709" w:footer="709" w:gutter="0"/></w:sectPr></w:body></w:document>
                """),
            ("word/_rels/document.xml.rels", "<Relationships xmlns=\"\(package)\"><Relationship Id=\"styles\" Type=\"\(office)/styles\" Target=\"styles.xml\"/><Relationship Id=\"numbering\" Type=\"\(office)/numbering\" Target=\"numbering.xml\"/>"
                + links.enumerated().map { "<Relationship Id=\"link\($0.offset)\" Type=\"\(office)/hyperlink\" Target=\"\(xml($0.element))\" TargetMode=\"External\"/>" }.joined() + "</Relationships>"),
            ("word/styles.xml", styles),
            ("word/numbering.xml", """
                <w:numbering xmlns:w="\(word)"><w:abstractNum w:abstractNumId="0"><w:multiLevelType w:val="hybridMultilevel"/>\(bullet(0, 360))\(bullet(1, 840))</w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>
                """),
        ].map { ($0.0, Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" + $0.1).utf8)) })
    }

    private static let word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let package = "http://schemas.openxmlformats.org/package/2006/relationships"

    /// Стиль абзаца и его текст без знака разметки. Номер пункта – текстом: автоматическую нумерацию, начатую заново в каждом списке,
    /// просмотр macOS продолжает насквозь.
    private static func paragraph(_ line: String) -> (properties: String, text: Substring) {
        func item(_ level: Int, _ text: Substring) -> (String, Substring) {
            ("<w:pStyle w:val=\"ListParagraph\"/><w:numPr><w:ilvl w:val=\"\(level)\"/><w:numId w:val=\"1\"/></w:numPr>", text)
        }
        for level in 1...3 where line.hasPrefix(String(repeating: "#", count: level) + " ") {
            return ("<w:pStyle w:val=\"Heading\(level)\"/>", line.dropFirst(level + 1))
        }
        if line.hasPrefix("- ") { return item(0, line.dropFirst(2)) }
        if line.hasPrefix("   - ") { return item(1, line.dropFirst(5)) }
        let isNumbered = line.range(of: "^[0-9]+\\. ", options: .regularExpression) != nil
        return (isNumbered ? "<w:pStyle w:val=\"ListParagraph\"/><w:ind w:left=\"360\" w:hanging=\"360\"/>" : "", line[...])
    }

    /// Куски текста с одним оформлением. Адреса ссылок копятся в `links`: в документе стоят только их номера.
    private static func runs(_ text: Substring, _ links: inout [String]) -> String {
        var out = "", plain = "", bold = false, italic = false, rest = text
        func run(_ s: String, _ style: String = "") -> String {
            s.isEmpty ? "" : "<w:r><w:rPr>\(style)\(bold ? "<w:b/>" : "")\(italic ? "<w:i/>" : "")</w:rPr><w:t xml:space=\"preserve\">\(xml(s))</w:t></w:r>"
        }
        func flush() { out += run(plain); plain = "" }
        /// Текст до `end`, перед которым нет «\».
        func take(until end: Character) -> String {
            var s = ""
            while let c = rest.popFirst(), c != end { s.append(c == "\\" ? rest.popFirst() ?? c : c) }
            return s
        }
        while let c = rest.first {
            switch c {
            case "\\":
                rest.removeFirst()
                if let next = rest.popFirst() { plain.append(next) }
            case "`":
                let fence = rest.prefix { $0 == "`" }
                rest = rest.dropFirst(fence.count)
                var code = ""
                while !rest.isEmpty {
                    let ticks = rest.prefix { $0 == "`" }
                    rest = rest.dropFirst(max(ticks.count, 1))
                    if ticks.count == fence.count { break }
                    code += ticks.isEmpty ? String(text[text.index(before: rest.startIndex)]) : String(ticks)
                }
                flush()
                out += run(fence.count > 1 ? code.trimmingCharacters(in: .whitespaces) : code, "<w:rStyle w:val=\"Code\"/>")
            case "*":
                flush()
                if rest.hasPrefix("**") { bold.toggle(); rest = rest.dropFirst(2) } else { italic.toggle(); rest.removeFirst() }
            case "[":
                flush()
                rest.removeFirst()
                let title = take(until: "]")
                rest.removeFirst()
                links.append(take(until: ")"))
                out += "<w:hyperlink r:id=\"link\(links.count - 1)\">\(run(title, "<w:rStyle w:val=\"Hyperlink\"/>"))</w:hyperlink>"
            default:
                plain.append(c)
                rest.removeFirst()
            }
        }
        flush()
        return out
    }

    /// Управляющий знак из чужого title в XML не допускается: Word не открыл бы весь документ.
    static func xml(_ s: String) -> String {
        var out = ""
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\t", "\n", "\r", "\u{20}"..."\u{FFFD}", "\u{10000}"...: out.unicodeScalars.append(u)
            default: break
            }
        }
        return out
    }

    private static func bullet(_ level: Int, _ left: Int) -> String {
        "<w:lvl w:ilvl=\"\(level)\"><w:start w:val=\"1\"/><w:numFmt w:val=\"bullet\"/><w:lvlText w:val=\"•\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"\(left)\" w:hanging=\"300\"/></w:pPr></w:lvl>"
    }

    private static let styles: String = {
        func heading(_ n: Int, _ size: Int, _ before: Int) -> String {
            "<w:style w:type=\"paragraph\" w:styleId=\"Heading\(n)\"><w:name w:val=\"heading \(n)\"/><w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before=\"\(before)\" w:after=\"120\"/><w:outlineLvl w:val=\"\(n - 1)\"/></w:pPr><w:rPr><w:b/><w:sz w:val=\"\(size)\"/><w:szCs w:val=\"\(size)\"/></w:rPr></w:style>"
        }
        return """
            <w:styles xmlns:w="\(word)"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="Arial" w:cs="Arial"/><w:sz w:val="21"/><w:szCs w:val="21"/><w:lang w:val="ru-RU"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="120" w:line="276" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="Arial" w:cs="Arial"/><w:sz w:val="21"/><w:szCs w:val="21"/></w:rPr></w:style>\(heading(1, 36, 0))\(heading(2, 30, 480))\(heading(3, 24, 360))<w:style w:type="paragraph" w:styleId="ListParagraph"><w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:after="40"/></w:pPr></w:style><w:style w:type="character" w:styleId="Hyperlink"><w:name w:val="Hyperlink"/><w:rPr><w:color w:val="0563C1"/><w:u w:val="single"/></w:rPr></w:style><w:style w:type="character" w:styleId="Code"><w:name w:val="Code"/><w:rPr><w:rFonts w:ascii="Courier New" w:hAnsi="Courier New" w:cs="Courier New"/><w:sz w:val="19"/><w:szCs w:val="19"/></w:rPr></w:style></w:styles>
            """
    }()

    /// docx – это zip. Своей упаковки у Foundation нет, а формат для нескольких небольших файлов короткий. Дата у всех – 1980-01-01.
    private static func zip(_ files: [(name: String, data: Data)]) throws -> Data {
        var out = Data(), directory = Data()
        func bytes(_ values: [(UInt32, size: Int)]) -> Data { values.reduce(into: Data()) { d, v in for i in 0..<v.size { d.append(UInt8(truncatingIfNeeded: v.0 >> (8 * i))) } } }
        for (name, data) in files {
            var packed = Data(count: Int(compressBound(uLong(data.count)))), size = uLong(packed.count)
            let status = packed.withUnsafeMutableBytes { to in
                data.withUnsafeBytes { compress2(to.bindMemory(to: Bytef.self).baseAddress, &size, $0.bindMemory(to: Bytef.self).baseAddress, uLong(data.count), Z_DEFAULT_COMPRESSION) }
            }
            guard status == Z_OK else { throw StoreError(description: "Не удалось собрать docx (zlib: \(status))") }
            // У zlib вокруг тех же данных свой заголовок, 2 байта, и сумма, 4 байта. В zip их нет.
            let raw = packed.prefix(Int(size)).dropFirst(2).dropLast(4)
            let crc = data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count))) }
            // Версия 2.0, без флагов, deflate, время, дата, сумма, размеры, длина имени, без дополнений.
            let common = bytes([(20, 2), (0, 2), (8, 2), (0, 2), (33, 2), (crc, 4), (UInt32(raw.count), 4), (UInt32(data.count), 4), (UInt32(name.utf8.count), 2), (0, 2)])
            directory += bytes([(0x0201_4b50, 4), (20, 2)]) + common + bytes([(0, 2), (0, 2), (0, 2), (0, 4), (UInt32(out.count), 4)]) + Data(name.utf8)
            out += bytes([(0x0403_4b50, 4)]) + common + Data(name.utf8) + raw
        }
        return out + directory + bytes([(0x0605_4b50, 4), (0, 2), (0, 2), (UInt32(files.count), 2), (UInt32(files.count), 2), (UInt32(directory.count), 4), (UInt32(out.count), 4), (0, 2)])
    }
}
