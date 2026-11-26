import Testing
@testable import FrameReviewCore

struct PhotoMechanicTemplateVariableGrammarTests {
    private typealias Grammar = PhotoMechanicTemplateVariables

    @Test func documentedAliasesKeepCaptureAndEditorialDatesSeparate() throws {
        let cases: [(String, Grammar.Variable)] = [
            ("state", .state), ("stat", .state), ("province", .state), ("prov", .state),
            ("date", .captureShortDate), ("shot", .captureShortDate),
            ("filenamebase", .filenameBase), ("fbas", .filenameBase),
            ("iptcdate", .editorialDate(.date)), ("idat", .editorialDate(.date)),
            ("iptcday", .editorialDate(.day)), ("iday", .editorialDate(.day)),
            ("iptcday0", .editorialDate(.dayPadded)), ("idy0", .editorialDate(.dayPadded)),
            ("iptcmonth", .editorialDate(.month)), ("imn", .editorialDate(.month)),
            ("iptcmonth0", .editorialDate(.monthPadded)), ("imn0", .editorialDate(.monthPadded)),
            ("iptcmonthname", .editorialDate(.monthName)), ("imnn", .editorialDate(.monthName)),
            ("iptcmonthname3", .editorialDate(.monthNameShort)),
            ("iptcyear2", .editorialDate(.yearShort)), ("iyr2", .editorialDate(.yearShort)),
            ("iptcyear4", .editorialDate(.year)), ("iyr4", .editorialDate(.year)),
            ("year4", .captureYear), ("yr4", .captureYear), ("day0", .captureDay), ("mn0", .captureMonth),
        ]
        for (spelling, expected) in cases {
            #expect(try Grammar.references(in: "{\(spelling)}", field: "Caption") == [expected])
        }
    }

    @Test func indexedCaseConversionsUseOneValueAndDoNotRescanIt() throws {
        let input = "{city}/{city:UC}/{city:0:UC}/{city:0:lc}/{state:0:PC}/{prov:0:UC}/{fbas}"
        #expect(try Grammar.references(in: input, field: "Caption") == [.city, .state, .filenameBase])
        let expanded = try Grammar.expand(input, values: [
            .city: "Québec {date}", .state: "new MÉXICO", .captureShortDate: "10/3/06"
        ], field: "Caption")
        #expect(expanded == "Québec {date}/Québec {date}/QUÉBEC {DATE}/québec {date}/New México/NEW MÉXICO/")
    }

    @Test func unsupportedModifiersAndUnknownTokensStillReportTheField() {
        for token in ["{city:lc}", "{city:0:uc}", "{city:0,2:UC}", "{city:0:UC:lc}", "{Creator/Photographer}"] {
            #expect(throws: Grammar.unsupported("Headline")) {
                try Grammar.references(in: token, field: "Headline")
            }
        }
    }
}
