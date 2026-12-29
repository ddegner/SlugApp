import Sparkle
import SwiftUI

/// Only the GitHub target links this file. Sparkle owns the schedule, preferences and installer.
@MainActor @Observable
final class GitHubUpdates {
    private let updater: SPUUpdater
    let driver: UpdateDriver
    var automatic: Bool {
        didSet {
            updater.automaticallyChecksForUpdates = automatic
            if automatic { updater.automaticallyDownloadsUpdates = true }
        }
    }

    init(requiresServerUpgrade: @escaping (String) -> Bool) {
        driver = UpdateDriver(requiresServerUpgrade: requiresServerUpgrade)
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: driver)
        automatic = updater.automaticallyChecksForUpdates
    }

    func start() {
        do {
            try updater.start()
            if automatic { updater.checkForUpdatesInBackground() }
        } catch {
            driver.phase = .message(error.localizedDescription)
        }
    }

    func check() {
        guard !updater.sessionInProgress, updater.canCheckForUpdates, !driver.phase.waitForExport else { return }
        driver.phase = .checking
        updater.checkForUpdateInformation()
    }

    func download() {
        guard case .available(let release) = driver.phase, !updater.sessionInProgress, updater.canCheckForUpdates else { return }
        driver.approve(release)
        updater.checkForUpdates()
    }
}

/// Manual checks report in Settings. Neither update path ever requests termination or a relaunch.
@MainActor @Observable
final class UpdateDriver: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    struct Release: Equatable {
        let version: String
        let build: String
        let requiresServerUpgrade: Bool
    }

    enum Phase: Equatable {
        case idle, checking, downloading, preparing, ready
        case available(Release), message(String)

        var waitForExport: Bool { self == .preparing || self == .ready }

        var status: String {
            switch self {
            case .idle: "No update check yet."
            case .checking: "Checking for updates…"
            case .available(let release) where release.requiresServerUpgrade:
                "Version \(release.version) needs a matching Slug Server upgrade. Coordinate with the server owner before updating this Mac."
            case .available(let release): "Version \(release.version) is available."
            case .downloading: "Downloading the update…"
            case .preparing: "Preparing the update…"
            case .ready: "The update will install when you quit, after your work finishes."
            case .message(let text): text
            }
        }
    }

    var phase: Phase = .idle
    private var approved: Release?
    private let requiresServerUpgrade: (String) -> Bool

    init(requiresServerUpgrade: @escaping (String) -> Bool) {
        self.requiresServerUpgrade = requiresServerUpgrade
    }

    private func release(_ item: SUAppcastItem) -> Release {
        Release(version: item.displayVersionString, build: item.versionString,
                requiresServerUpgrade: requiresServerUpgrade(item.displayVersionString))
    }

    func approve(_ release: Release) {
        approved = release
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if phase != .ready { phase = .checking }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        try validate(release(item), for: updateCheck)
    }

    func validate(_ candidate: Release, for check: SPUUpdateCheck) throws {
        // A manual download checks the feed again. Consent applies only to the build shown.
        switch check {
        case .updateInformation: return
        case .updates where approved == candidate: return
        case .updatesInBackground where !candidate.requiresServerUpgrade: return
        default:
            phase = .available(candidate)
            throw NSError(domain: "SlugUpdate", code: 1, userInfo: [NSLocalizedDescriptionKey: phase.status])
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if phase != .ready { phase = .available(release(item)) }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        phase = .downloading
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        phase = .preparing
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock: @escaping () -> Void) -> Bool {
        // The installer already waits for process exit. Suppress reminders, including
        // the impatient check, and deliberately leave the immediate handler unused.
        phase = .ready
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        approved = nil
        if let error { report(error) }
    }

    private func report(_ error: Error) {
        if (error as NSError).domain != "SlugUpdate" {
            phase = .message(error.localizedDescription)
        }
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage == .installing {
            // .install at this stage would send the app a quit event.
            phase = .ready
            reply(.dismiss)
        } else if state.userInitiated && approved == release(appcastItem) && !appcastItem.isInformationOnlyUpdate {
            reply(.install)
        } else {
            reply(.dismiss)
        }
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        phase = .ready
        reply(.dismiss) // Keep the prepared installation until normal quit.
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { phase = .checking }
    func showUpdateNotFoundWithError(_ error: Error) async { phase = .message(error.localizedDescription) }
    func showUpdaterError(_ error: Error) async { report(error) }
    func showDownloadInitiated(cancellation: @escaping () -> Void) { phase = .downloading }
    func showDownloadDidStartExtractingUpdate() { phase = .preparing }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {}
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    func dismissUpdateInstallation() {}
}

struct GitHubUpdateSettings: View {
    @Bindable var updates: GitHubUpdates

    var body: some View {
        let phase = updates.driver.phase
        Section {
            Toggle("Automatically download updates", isOn: $updates.automatic)
            HStack {
                Text(phase.status)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if case .available(let release) = phase {
                    Button(release.requiresServerUpgrade ? "Update This Mac" : "Download Update", action: updates.download)
                        .fixedSize()
                } else if phase != .ready {
                    Button("Check for Updates", action: updates.check)
                        .disabled(phase == .checking || phase == .downloading || phase == .preparing)
                }
            }
        } header: {
            Text("Software Update")
        } footer: {
            Text(updates.automatic
                 ? "Slug checks GitHub at launch and daily while open. Updates install on quit."
                 : "Automatic checks are off. Downloaded updates install on quit.")
        }
    }
}
