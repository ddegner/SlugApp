import Testing
@testable import FrameReviewApp

struct FilenameFindQueryTests {
    @Test func proseSelectsAllWholeNumberMatches() {
        let find = FilenameFindQuery("We’d like 002, 007, 056 and 074.")
        #expect(find.matches(FilenameFindNames(primary: "DSC_0002.ARW", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "Editorial 056 Final.NEF", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "Z8_0056.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "DSC_1002.ARW", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "DSC_00070.ARW", companion: nil)))
    }

    @Test(arguments: ["\n", ", ", "; "])
    func matchesNamesWithSpacesAsCompleteEntries(_ separator: String) {
        let text = ["Café Waterfront 0056.JPG", "Red Hills", "DSC_0007.JPG"].joined(separator: separator)
        let find = FilenameFindQuery(text)
        #expect(find.matches(FilenameFindNames(primary: "Café Waterfront 0056.ARW", companion: "Café Waterfront 0056.JpG")))
        #expect(find.matches(FilenameFindNames(primary: "Red Hills.NEF", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "Red Hills Final.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "Z8_0056.NEF", companion: nil)))
    }

    @Test func handlesSpaceSeparatedNamesAndNumbers() {
        let find = FilenameFindQuery("DSC_0002.ARW Z8_0056 007")
        #expect(find.matches(FilenameFindNames(primary: "DSC_0002.ARW", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "DSC_0002.NEF", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "Z8_0056.NEF", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "D750_0056.NEF", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "IMG_0007.JPG", companion: nil)))
    }

    @Test func preservesOrdinaryFilenameSearch() {
        let names = FilenameFindNames(primary: "Café Take 023.JPG", companion: nil)
        #expect(FilenameFindQuery("CAFE TAKE 0").matches(names))
        #expect(FilenameFindQuery("Frame_1").matches(FilenameFindNames(primary: "Frame_10.JPG", companion: nil)))
        #expect(!FilenameFindQuery("002").matches(FilenameFindNames(primary: "Frame_2.JPG", companion: nil)))
        for name in ["0032.jpg", "0320.jpg", "1032.jpg"] {
            #expect(FilenameFindQuery("32").matches(FilenameFindNames(primary: name, companion: nil)))
        }
        #expect(!FilenameFindQuery("002").matches(FilenameFindNames(primary: "Frame_12.JPG", companion: nil)))
        let commaName = FilenameFindNames(primary: "Wedding, Take.JPG", companion: nil)
        let known = Set(commaName.exactNames)
        #expect(FilenameFindQuery("Wedding, Take.J", containsExactName: known.contains).matches(commaName))
        let exact = FilenameFindQuery("Wedding, Take.JPG", containsExactName: known.contains)
        #expect(exact.matches(commaName))
        #expect(!exact.matches(FilenameFindNames(primary: "Take.JPG", companion: nil)))
        #expect(FilenameFindQuery("  \n").isEmpty)
    }

    @Test func singleFilenameSuffixesMatchLiterallyEvenWhenACompleteNameExists() {
        let padded = FilenameFindNames(primary: "DSC_0056.JPG", companion: nil)
        #expect(FilenameFindQuery("0056.JPG").matches(padded))
        let prefixed = FilenameFindNames(primary: "Beach Sunset.JPG", companion: nil)
        let complete = FilenameFindNames(primary: "Sunset.JPG", companion: nil)
        let known = Set(prefixed.exactNames + complete.exactNames)
        #expect(FilenameFindQuery("Sunset.JPG").matches(prefixed))
        let exact = FilenameFindQuery("Sunset.JPG", containsExactName: known.contains)
        #expect(exact.matches(complete))
        #expect(exact.matches(prefixed))
        let list = FilenameFindQuery("Sunset.JPG, 0056", containsExactName: known.contains)
        #expect(list.matchingReferenceIndices(complete) == [0])
        #expect(list.matchingReferenceIndices(padded) == [1])
        #expect(!list.matches(prefixed))
    }

    @Test(arguments: [
        "Red Hills, DSC_0007.JPG", "Red Hills\nDSC_0007.JPG", "Red Hills, 007", "Red Hills, 7",
        "Red Hills, Blue Lake", "Red Hills\nBlue Lake",
    ])
    func matchesTwoEntryListsUsingKnownNames(_ text: String) {
        let first = FilenameFindNames(primary: "Red Hills.NEF", companion: nil)
        let second = FilenameFindNames(primary: text.contains("Blue Lake") ? "Blue Lake.NEF" : "DSC_0007.JPG", companion: nil)
        let known = Set(first.exactNames + second.exactNames)
        let find = FilenameFindQuery(text, containsExactName: known.contains)
        #expect(find.referenceCount == 2)
        #expect(find.matchingReferenceIndices(first) == [0])
        #expect(find.matchingReferenceIndices(second) == [1])
        #expect(!find.matches(FilenameFindNames(primary: "Red Hills Final.JPG", companion: nil)))
    }

    @Test(arguments: ["002, 007, thanks!", "Hi Alex, we’d like 002, 007", "We’d like 002, 007, thanks!", "Hi Alex,\nPlease send Red Hills, 007.\nThanks again!"])
    func omitsGreetingsAndSignOffsFromReferenceCounts(_ text: String) {
        let first = FilenameFindNames(primary: text.contains("Red Hills") ? "Red Hills.NEF" : "DSC_0002.NEF", companion: nil)
        let second = FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)
        let known = Set(first.exactNames + second.exactNames)
        let find = FilenameFindQuery(text, containsExactName: known.contains)
        #expect(find.referenceCount == 2)
        #expect(find.matchingReferenceIndices(first) == [0])
        #expect(find.matchingReferenceIndices(second) == [1])
    }

    @Test func treatsGreetingLikeFilenamesAsReferencesEvenWhenMissing() {
        let second = FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)
        let known = Set(second.exactNames)
        let find = FilenameFindQuery("Hello World.JPG, 007", containsExactName: known.contains)
        #expect(find.referenceCount == 2)
        #expect(find.matchingReferenceIndices(second) == [1])
    }

    @Test func groupsContiguousNamesWithSpacesByTheirImageExtensions() {
        let find = FilenameFindQuery("Café Take.JPG Blue and Gold.NEF 007")
        #expect(find.matches(FilenameFindNames(primary: "Café Take.JPG", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "Blue and Gold.NEF", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "Gold.NEF", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "IMG_0007.JPG", companion: nil)))
    }

    @Test func findsExactFilenamesIntroducedByProse() {
        let find = FilenameFindQuery("Please use Portrait Alex 003.jpg, DSC_0007.JPG, and DSC_0056.JPG.")
        #expect(find.matches(FilenameFindNames(primary: "Portrait Alex 003.JPG", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)))
        #expect(find.matches(FilenameFindNames(primary: "DSC_0056.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "003.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "Z8_0007.JPG", companion: nil)))
    }

    @Test func distinguishesAnExplicitNumberInProseFromAnOrdinaryQuery() {
        let names = FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)
        #expect(FilenameFindQuery("We’d like photo 007.").matches(names))
        #expect(!FilenameFindQuery("Photo 007").matches(names))
    }

    @Test func skipsQuantitiesAndDatesAroundThePhotoList() {
        let find = FilenameFindQuery("Please send 3 copies from 2026-11-27 at 12:30, frames 002 007.")
        #expect(find.matches(FilenameFindNames(primary: "Shoot_2026-11-27_0002.ARW", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "DSC_0003.JPG", companion: nil)))
        #expect(!find.matches(FilenameFindNames(primary: "DSC_0030.JPG", companion: nil)))
        #expect(!FilenameFindQuery("027").matches(FilenameFindNames(primary: "Shoot_2026-11-27_0002.ARW", companion: nil)))
    }

    @Test func exactStemsDoNotAddTheirTrailingNumbersToTheList() {
        let query = FilenameFindQuery("Café Waterfront 0056, 0074, #074")
        let exact = FilenameFindNames(primary: "Café Waterfront 0056.ARW", companion: "Café Waterfront 0056.JPG")
        #expect(query.referenceCount == 2)
        #expect(query.matchingReferenceIndices(exact) == [0])
        #expect(query.matchingReferenceIndices(FilenameFindNames(primary: "DSC_0074.JPG", companion: nil)) == [1])
        #expect(!query.matches(FilenameFindNames(primary: "Z8_0056.NEF", companion: nil)))
    }

    @Test(arguments: [
        "June 12, 2026", "Player #23", "Round 1 and 2", "Round 1, 2, 3", "Round 1, 02, 03", "Take 2 005",
        "Highway 101, 2026", "Flight 101, Gate 204", "Photos 2026", "Frames 100",
    ])
    func ordinaryTextDoesNotSelectLoosePhotoNumbers(_ text: String) {
        let query = FilenameFindQuery(text)
        #expect(query.referenceCount == 0)
        for filename in ["DSC_0012.JPG", "DSC_2026.JPG", "DSC_0023.JPG", "DSC_0002.JPG", "DSC_0005.JPG", "DSC_0100.JPG", "DSC_0101.JPG"] {
            #expect(!query.matches(FilenameFindNames(primary: filename, companion: nil)))
        }
    }

    @Test(arguments: [
        "1. DSC_0007.JPG\n2. DSC_0056.JPG",
        "2) DSC_0007.JPG, 1) DSC_0056.JPG",
        "- DSC_0007.JPG\n* DSC_0056.JPG",
        "• 007, - 056",
        "Client picks: DSC_0007.JPG, DSC_0056.JPG",
        "June 12, 2026: We’d like 007, 056",
    ])
    func ignoresListMarkersAndRecognizesPhotoListIntroductions(_ text: String) {
        let query = FilenameFindQuery(text)
        #expect(query.referenceCount == 2)
        #expect(query.matches(FilenameFindNames(primary: "DSC_0007.JPG", companion: nil)))
        #expect(query.matches(FilenameFindNames(primary: "DSC_0056.JPG", companion: nil)))
        for filename in ["DSC_0001.JPG", "DSC_0002.JPG", "DSC_0012.JPG", "DSC_2026.JPG"] {
            #expect(!query.matches(FilenameFindNames(primary: filename, companion: nil)))
        }
    }

    @Test func preservesParenthesesThatArePartOfAFileStem() {
        let query = FilenameFindQuery("Portrait (1), Portrait (2)")
        #expect(query.referenceCount == 2)
        #expect(query.matches(FilenameFindNames(primary: "Portrait (1).JPG", companion: nil)))
        #expect(query.matches(FilenameFindNames(primary: "Portrait (2).JPG", companion: nil)))
        #expect(!query.matches(FilenameFindNames(primary: "DSC_0001.JPG", companion: nil)))
    }

    @Test func listNumbersExcludeCameraPrefixesAndValidCalendarDates() {
        var nikon = FilenameFindNames(primary: "Z8_0056.NEF", companion: "Z8_0056.JPG")
        nikon.indexFrameNumbers()
        #expect(!FilenameFindQuery("008,").matches(nikon))
        #expect(FilenameFindQuery("0056,").matchingReferenceIndices(nikon) == [0])
        let dated = FilenameFindNames(primary: "2026_11_27_0002.ARW", companion: nil)
        for dateComponent in ["2026", "11", "027"] {
            #expect(!FilenameFindQuery(dateComponent + ",").matches(dated))
        }
        #expect(FilenameFindQuery("002,").matches(dated))
        for filename in ["01-02-0056.JPG", "2026-11-56.JPG", "2025_02_29_0056.JPG"] {
            #expect(FilenameFindQuery("0056,").matches(FilenameFindNames(primary: filename, companion: nil)))
        }
        #expect(!FilenameFindQuery("029,").matches(FilenameFindNames(primary: "2024_02_29_0056.JPG", companion: nil)))
    }

    @Test func detectsCameraModelTokensAndKeepsPaddedFramesWithCopySuffixes() {
        for (filename, camera) in [("2026-11-27_Z8_0056.NEF", "008"), ("Shoot_Z8_0056.NEF", "008"), ("GFX100_0056.RAF", "100")] {
            let names = FilenameFindNames(primary: filename, companion: nil)
            #expect(!FilenameFindQuery(camera + ",").matches(names))
            #expect(FilenameFindQuery("0056").matches(names))
        }
        for filename in ["A0056_2.JPG", "C0056-2.JPG", "R0056_1.JPG"] {
            #expect(FilenameFindQuery("0056").matches(FilenameFindNames(primary: filename, companion: nil)))
        }
    }
}
