import Foundation
import Testing
@testable import LimitGuardCore

@Suite("Diagnostics core")
struct DiagnosticsCoreTests {
    // MARK: - config.toml

    @Test func approvalPolicyNeverIsOk() {
        #expect(DiagnosticsCore.approvalPolicy(inConfig: #"approval_policy = "never""#) == "never")
        #expect(DiagnosticsCore.approvalStatus(policy: "never") == .ok)
    }

    @Test func approvalPolicyInteractiveOrMissingWarns() {
        #expect(DiagnosticsCore.approvalPolicy(inConfig: #"approval_policy = "on-request""#) == "on-request")
        #expect(DiagnosticsCore.approvalStatus(policy: "on-request") == .warning)
        #expect(DiagnosticsCore.approvalPolicy(inConfig: "model = \"x\"\n") == nil)
        #expect(DiagnosticsCore.approvalStatus(policy: nil) == .warning)
    }

    @Test func approvalPolicyParserIgnoresSectionsCommentsAndSpacing() {
        let toml = """
        # approval_policy = "never"
        model = "gpt"
          approval_policy   =   'untrusted'   # comment
        [profiles.fast]
        approval_policy = "never"
        """
        #expect(DiagnosticsCore.approvalPolicy(inConfig: toml) == "untrusted")
        // Only inside a section: not the top-level key.
        #expect(DiagnosticsCore.approvalPolicy(inConfig: "[profiles.x]\napproval_policy = \"never\"\n") == nil)
        #expect(DiagnosticsCore.approvalPolicy(inConfig: "approval_policy_extra = \"never\"") == nil)
    }

    // MARK: - items

    private func inputs(
        codex: Bool = true,
        limits: LimitsProbe = .read(.full),
        config: String? = #"approval_policy = "never""#,
        notifications: PermissionState = .granted,
        keepAwake: Bool = true
    ) -> DiagnosticsCore.Inputs {
        DiagnosticsCore.Inputs(
            codexVersion: codex ? "codex-cli 0.165.0" : nil, codexFound: codex,
            lastTestedCodexVersion: "0.165.0", limits: limits, configText: config,
            notifications: notifications, keepAwakeActive: keepAwake)
    }

    private func status(_ id: DiagnosticItem.ID, _ items: [DiagnosticItem]) -> DiagnosticItem.Status? {
        items.first { $0.id == id }?.status
    }

    @Test func everythingHealthyIsAllOk() {
        let items = DiagnosticsCore.items(inputs())
        #expect(items.allSatisfy { $0.status == .ok })
        #expect(items.allSatisfy { $0.fix == nil })
    }

    @Test func codexNotFoundFailsAndSkipsDependentChecks() {
        let items = DiagnosticsCore.items(inputs(codex: false, limits: .notRun))
        #expect(status(.codexFound, items) == .failed)
        #expect(items.first { $0.id == .codexFound }?.fix != nil)
        #expect(status(.appServer, items) == .failed)
        #expect(status(.signedIn, items) == .warning)
    }

    @Test func readOnlyHealthWarns() {
        let items = DiagnosticsCore.items(inputs(limits: .read(.readOnly(reason: "x"))))
        #expect(status(.rateLimitsDecode, items) == .warning)
        #expect(status(.signedIn, items) == .ok)
        #expect(status(.appServer, items) == .ok)
    }

    @Test func rpcErrorMeansReachableButNotSignedIn() {
        let items = DiagnosticsCore.items(inputs(limits: .rpcError("not signed in")))
        #expect(status(.appServer, items) == .ok)
        #expect(status(.signedIn, items) == .failed)
    }

    @Test func unreachableServerFails() {
        let items = DiagnosticsCore.items(inputs(limits: .unreachable("exit 1")))
        #expect(status(.appServer, items) == .failed)
    }

    @Test func probeFromError() {
        #expect(LimitsProbe(error: AppServerError.rpcError(code: -1, message: "m")) == .rpcError("m"))
        #expect(LimitsProbe(error: AppServerError.timeout) != .rpcError("m"))
    }

    @Test func newerCodexThanTestedWarns() {
        var value = inputs()
        value.codexVersion = "codex-cli 0.170.2"
        #expect(status(.codexFound, DiagnosticsCore.items(value)) == .warning)
        value.codexVersion = "codex-cli 0.165.0"
        #expect(status(.codexFound, DiagnosticsCore.items(value)) == .ok)
    }

    @Test func permissionsAndKeepAwake() {
        let denied = DiagnosticsCore.items(inputs(notifications: .denied, keepAwake: false))
        #expect(status(.notifications, denied) == .warning)
        #expect(status(.keepAwake, denied) == .warning)
        let undecided = DiagnosticsCore.items(inputs(notifications: .notDetermined))
        #expect(status(.notifications, undecided) == .warning)
        #expect(status(.approvalPolicy, DiagnosticsCore.items(inputs(config: nil))) == .warning)
    }

    @Test func reportListsEveryItemWithoutPathsOrSecrets() {
        let items = DiagnosticsCore.items(inputs(limits: .rpcError("secret-token-123 failed")))
        let report = DiagnosticsCore.report(items, appVersion: "0.1.0")
        #expect(report.contains("0.1.0"))
        #expect(report.contains("✗"))
        #expect(!report.contains("secret-token-123"))
        #expect(!report.contains(NSHomeDirectory()))
        #expect(report.split(separator: "\n").count >= items.count)
    }

    // MARK: - ChatGPT desktop

    private func desktopInputs(
        app: DesktopAppStatus = .running, appVersion: String? = "26.1215.41732",
        codexVersion: String? = "codex-cli 0.179.0-alpha.5.1", queue: Bool? = true,
        mode: DesktopContinueMode = .automatic
    ) -> DiagnosticsCore.Inputs {
        var value = inputs()
        value.desktop = DiagnosticsCore.Desktop(
            app: app, appVersion: appVersion, codexVersion: codexVersion, queueSupport: queue, mode: mode)
        return value
    }

    private func item(_ id: DiagnosticItem.ID, _ inputs: DiagnosticsCore.Inputs) -> DiagnosticItem? {
        DiagnosticsCore.items(inputs).first { $0.id == id }
    }

    @Test func withoutDesktopInputsThereIsNoDesktopSection() {
        let items = DiagnosticsCore.items(inputs())
        #expect(!items.contains { $0.id.isDesktop })
        #expect(!DiagnosticsCore.report(items, appVersion: "0.2.0").contains(DiagnosticsCore.desktopSectionTitle))
    }

    @Test func desktopLinesFollowTheExistingOnesUnderOneHeading() {
        let items = DiagnosticsCore.items(desktopInputs())
        #expect(Array(items.prefix(7)) == DiagnosticsCore.items(inputs()))
        #expect(items.dropFirst(7).map(\.id) == [.desktopApp, .desktopRunning, .desktopVersion, .desktopQueue, .desktopMode])
        #expect(items.allSatisfy { $0.status == .ok && $0.fix == nil })
        let lines = DiagnosticsCore.report(items, appVersion: "0.2.0").components(separatedBy: "\n")
        #expect(lines.filter { $0 == DiagnosticsCore.desktopSectionTitle }.count == 1)
        #expect(lines.firstIndex(of: DiagnosticsCore.desktopSectionTitle) == 8)
    }

    @Test func missingChatGPTShowsOnlyInstallAndSetting() {
        let items = DiagnosticsCore.items(desktopInputs(app: .notInstalled, queue: nil)).filter(\.id.isDesktop)
        #expect(items.map(\.id) == [.desktopApp, .desktopMode])
        #expect(items.first?.status == .warning)
        #expect(items.first?.fix != nil)
        #expect(item(.desktopApp, desktopInputs(app: .notInstalled, mode: .off))?.status == .ok)
    }

    @Test func closedChatGPTWarnsOnlyWhenItShouldContinue() {
        #expect(item(.desktopApp, desktopInputs(app: .notRunning))?.status == .ok)
        #expect(item(.desktopRunning, desktopInputs(app: .notRunning))?.status == .warning)
        #expect(item(.desktopRunning, desktopInputs(app: .notRunning))?.fix != nil)
        #expect(item(.desktopRunning, desktopInputs(app: .notRunning, mode: .notifyOnly))?.status == .ok)
        #expect(item(.desktopRunning, desktopInputs(app: .running))?.status == .ok)
    }

    @Test func desktopVersionsAreShownOrSaidToBeUnknown() {
        let full = item(.desktopVersion, desktopInputs())
        #expect(full?.title == "ChatGPT version: 26.1215.41732, bundled Codex: 0.179.0-alpha.5.1")
        #expect(full?.status == .ok)
        let partial = item(.desktopVersion, desktopInputs(codexVersion: nil))
        #expect(partial?.title == "ChatGPT version: 26.1215.41732, bundled Codex: version unknown")
        #expect(partial?.status == .warning)
        let none = item(.desktopVersion, desktopInputs(appVersion: nil, codexVersion: nil))
        #expect(none?.title == "ChatGPT version: version unknown, bundled Codex: version unknown")
        #expect(none?.status == .warning)
    }

    @Test func queueSupportHasThreeAnswers() {
        let yes = item(.desktopQueue, desktopInputs(queue: true))
        let no = item(.desktopQueue, desktopInputs(queue: false))
        let unknown = item(.desktopQueue, desktopInputs(queue: nil))
        #expect(yes?.status == .ok)
        #expect(no?.status == .warning)
        #expect(unknown?.status == .warning)
        #expect(no?.fix != nil)
        #expect(unknown?.fix != nil)
        #expect(Set([yes?.title, no?.title, unknown?.title]).count == 3)
        #expect(item(.desktopQueue, desktopInputs(queue: false, mode: .off))?.status == .ok)
        #expect(item(.desktopQueue, desktopInputs(queue: nil, mode: .notifyOnly))?.status == .ok)
    }

    @Test(arguments: [
        (DesktopContinueMode.automatic, "Continue automatically"),
        (.notifyOnly, "Only notify me"),
        (.off, "Off"),
    ])
    func desktopSettingIsReported(mode: DesktopContinueMode, text: String) {
        let line = item(.desktopMode, desktopInputs(mode: mode))
        #expect(line?.title == "Desktop continue setting: \(text)")
        #expect(line?.status == .ok)
    }

    @Test func desktopReportHoldsNoChatNamesIdsOrPaths() {
        let threadId = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0000"
        let leak = "Secret chat \(threadId) \(NSHomeDirectory())/Projects/shop"
        let value = desktopInputs(
            appVersion: "26.1215.41732 \(leak)", codexVersion: "codex-cli 0.180.0 (\(leak))")
        let report = DiagnosticsCore.report(DiagnosticsCore.items(value), appVersion: "0.2.0")
        #expect(report.contains("26.1215.41732"))
        #expect(report.contains("0.180.0"))
        #expect(!report.contains("Secret chat"))
        #expect(!report.contains(threadId))
        #expect(!report.contains(NSHomeDirectory()))
        #expect(!report.contains("Projects/shop"))
        let unreadable = DiagnosticsCore.report(
            DiagnosticsCore.items(desktopInputs(appVersion: leak.replacingOccurrences(of: "7ccc", with: "x"), codexVersion: "/tmp/codex")),
            appVersion: "0.2.0")
        #expect(!unreadable.contains("Secret chat"))
        #expect(!unreadable.contains("/tmp/codex"))
    }
}
