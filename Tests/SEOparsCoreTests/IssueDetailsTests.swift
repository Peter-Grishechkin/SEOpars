import Foundation
import Testing
@testable import SEOparsCore

@Suite struct IssueDetailsTests {
    /// Проверки, у которых в issues.csv заполнена колонка «Подробности». Остальные показывают значение только в таблице проверки, её CSV и ТЗ
    /// (`CrawlConnection.items`, `value`). Список изменился – изменился issues.csv: это видно пользователю, впишите сюда и в описание релиза.
    static let inIssuesCSV: Set<IssueID> = [
        .titleDuplicate, .descriptionDuplicate, .h1Duplicate, .h2Duplicate, .duplicateContent, .urlVariantDuplicate,
        .tooManyInternalOutlinks, .tooManyExternalOutlinks, .localhostLinks, .protocolRelativeLinks, .blankWithoutNoopener,
        .emptyAnchors, .nonDescriptiveAnchors, .insecureLinks, .brokenAnchors,
        .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment, .urlTooLong, .urlParameters, .urlInternalSearch,
        .nearDuplicateContent, .lowWordCount, .mixedContent, .jsonLDInvalid, .schemaFieldMissing,
    ]

    /// Случайные обходы, пока каждая проверка не сработает хоть раз.
    @Test func issuesWithDetailsInCSV() throws {
        var seen: Set<IssueID> = [], found: Set<IssueID> = []
        for seed in UInt64(0)..<150 where seen.count < IssueID.allCases.count {
            let d = StoreAnalyzerTests.random(seed), a = CrawlAnalyzer.analyze(d), details = IssueDetails(d, a)
            for (issue, pages) in a.issues {
                seen.insert(issue)
                for id in pages where !found.contains(issue) { if try details.details(issue, page: id)?.isEmpty == false { found.insert(issue) } }
            }
        }
        #expect(seen == Set(IssueID.allCases))
        #expect(found == Self.inIssuesCSV, "лишние \(found.subtracting(Self.inIssuesCSV)), пропали \(Self.inIssuesCSV.subtracting(found))")
    }
}
