import SlugTestSupport

// Bookmarks use /private/tmp. Foundation URL comparisons use /tmp.
let testPrivateDirectory = TestScratch.directory
let testTemporaryDirectory = testPrivateDirectory.resolvingSymlinksInPath()
