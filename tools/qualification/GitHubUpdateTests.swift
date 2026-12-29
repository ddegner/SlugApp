import Foundation
import Sparkle

/// Exercise the real driver and Sparkle API without a network request or a running installer.
@main
struct GitHubUpdateTests {
    @MainActor
    static func main() throws {
        let driver = UpdateDriver { _ in false }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: driver)
        precondition(updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates)
        precondition(updater.updateCheckInterval == 86_400)
        // start() validates the feed and framework synchronously. No run loop is entered.
        try updater.start()

        let patch = UpdateDriver.Release(version: "0.4.1", build: "87", requiresServerUpgrade: false)
        let upgrade = UpdateDriver.Release(version: "0.5.0", build: "88", requiresServerUpgrade: true)
        let changed = UpdateDriver.Release(version: "0.5.0", build: "89", requiresServerUpgrade: true)
        try driver.validate(patch, for: .updatesInBackground)
        try driver.validate(upgrade, for: .updateInformation)
        precondition((try? driver.validate(upgrade, for: .updatesInBackground)) == nil)
        precondition(driver.phase == .available(upgrade))
        precondition((try? driver.validate(upgrade, for: .updates)) == nil)
        driver.approve(upgrade)
        try driver.validate(upgrade, for: .updates)
        precondition((try? driver.validate(changed, for: .updates)) == nil)
        driver.updater(updater, didFinishUpdateCycleFor: .updates, error: nil)
        precondition((try? driver.validate(upgrade, for: .updates)) == nil)

        let item = SUAppcastItem.empty()
        precondition(!driver.phase.waitForExport)
        driver.updater(updater, willExtractUpdate: item)
        precondition(driver.phase.waitForExport)
        driver.updater(updater, didFinishUpdateCycleFor: .updatesInBackground, error: URLError(.cancelled))
        precondition(!driver.phase.waitForExport)
        let held = driver.updater(updater, willInstallUpdateOnQuit: item) {
            fatalError("The updater attempted immediate installation")
        }
        precondition(held && driver.phase == .ready && driver.phase.waitForExport)
        var choice: SPUUserUpdateChoice?
        driver.showReady { choice = $0 }
        precondition(choice == .dismiss && driver.phase == .ready)
        print("Checked the update schedule, upgrade approval and deferred installation.")
    }
}
