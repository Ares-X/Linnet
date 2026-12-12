import AppKit
import Combine
import Darwin
import Foundation

/// Runs the real SettingsModel, coordinator and authenticated IPC client. The
/// helper is a separate process because the IPC owner rejects same-PID peers.
@main
struct SettingsAppearanceSchedulingTests {
  @MainActor
  static func main() async throws {
    if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--host" {
      try serve(
        bundleURL: URL(fileURLWithPath: CommandLine.arguments[2]),
        control: URL(fileURLWithPath: CommandLine.arguments[3]))
      return
    }
    let root = LinnetTestScratch.directory.appending(path: "appearance-scheduling")
    try directory(root)
    let product = "LT" + UUID().uuidString.prefix(8)
    let bundle = try makeBundle(at: root, product: String(product))
    defer {
      if let identifier = bundle.bundleIdentifier {
        UserDefaults(suiteName: identifier)?.removePersistentDomain(forName: identifier)
      }
    }
    guard let registry = LinnetSettingsContract.dataRegistry(startingAt: bundle) else {
      throw FixtureFailure(message: "fixture registry unavailable")
    }
    // The production model and IPC derive this unique product root themselves.
    // Only tiny fixture packs live here; the maintainer's product is untouched.
    defer {
      do {
        try registry.verifyCanonicalRoot()
        try FileManager.default.removeItem(at: registry.rootDirectory)
        try FileManager.default.removeItem(at: root)
      } catch { fail("fixture cleanup failed: \(error)") }
    }
    let unavailableModel = SettingsModel(bundle: bundle)
    await unavailableModel.prepareInitialState()
    try require(unavailableModel.grammarModelStatus == .unavailable,
      "an unverified Registry was reported as missing or installed")
    unavailableModel.editCustomWord(value: "retained draft")
    try makeRuntime(registry)
    await unavailableModel.prepareInitialState()
    try require(unavailableModel.configuration.canEdit
      && unavailableModel.configuration.personalDraft.customWords.first?.value == "retained draft",
      "retrying a restored Registry did not recover editability while preserving the draft")
    unavailableModel.discardPendingChanges()
    let historyID = UUID()
    let existingBackup = registry.backupsDirectory
      .appending(path: historyID.uuidString, directoryHint: .isDirectory)
      .appending(path: "backup", directoryHint: .isDirectory)
    let stableBackup = existingBackup.appending(path: "stable", directoryHint: .isDirectory)
    try directory(stableBackup)
    try directory(existingBackup.appending(path: "user-dictionaries"))
    _ = try LinnetBackupStore.snapshotStable(from: registry.userDataDirectory, to: stableBackup)
    let manifest = try LinnetBackupStore.commitBackup(.init(
      backupDirectory: existingBackup, backupID: UUID(), transactionID: historyID,
      operation: .applyPersonalData, createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      appVersion: "1.0.0", dataVersion: "fixture", transactionsRoot: registry.backupsDirectory,
      maximumVerifiedBackups: 5, protectedTransactionIDs: []))
    let personalFile = registry.userDataDirectory.appending(path: LinnetPersonalDataStore.customWordsFile)
    let originalPersonalFile = try? Data(contentsOf: personalFile)
    let unreadableBytes = Data("invalid row without a code\n".utf8)
    try unreadableBytes.write(to: personalFile)
    let unreadableModel = SettingsModel(bundle: bundle)
    await unreadableModel.prepareInitialState()
    try require(unreadableModel.configuration.readiness == .sourceUnreadable,
      "valid Registry data incorrectly unlocked an unreadable personal source")
    unreadableModel.refreshDiagnostics()
    try await wait("the unreadable personal source hid its verified backup") {
      guard !unreadableModel.operationActive,
        case .loaded(let records) = unreadableModel.backupHistory else { return false }
      return records.contains { $0.state == .verified(manifest) }
    }
    try require(unreadableModel.status == .settingsLoadFailed && unreadableModel.diagnostics == nil
      && unreadableModel.canRestoreBackup && !unreadableModel.configuration.canPersist,
      "diagnostics did not distinguish available history from unreadable personal data")
    try require(try Data(contentsOf: personalFile) == unreadableBytes,
      "viewing backups rewrote unreadable personal data")
    let recoveryURL = root.appending(path: "recover.linnet-data")
    for complete in [false, true] {
      let categories: Set<LinnetBackupStore.Category> = complete
        ? [.customWords, .textExpander, .disabledWords] : [.customWords]
      try LinnetBackupStore.encodePortable(
        personalData: .empty, learning: [:], categories: categories,
        createdAt: Date(), appVersion: "1.0.0", dataVersion: "fixture").write(to: recoveryURL)
      var reviewed: SettingsDataCoordinator.PortableImportCandidate?
      unreadableModel.inspectPortableImport(recoveryURL) { reviewed = $0 }
      try await wait("unreadable data blocked archive review") { !unreadableModel.operationActive }
      guard let reviewed else { fail("recovery archive was not presented") }
      try require(unreadableModel.canImportPortable(reviewed) == complete
        && !unreadableModel.configuration.canPersist && (try Data(contentsOf: personalFile)) == unreadableBytes,
        "review changed live data or allowed a partial repair")
    }
    let settingsFile = registry.userDataDirectory.appending(path: LinnetSettingsDocumentStore.fileName)
    let settingsBytes = try Data(contentsOf: settingsFile)
    let repaired = Data("Saved\tsaved\n".utf8)
    try repaired.write(to: personalFile)
    try Data("{".utf8).write(to: settingsFile)
    unreadableModel.refreshDiagnostics()
    try await wait("damaged document diagnosis stalled") { !unreadableModel.operationActive }
    try require(!unreadableModel.configuration.canPersist,
      "diagnostics treated an unreadable document as a valid default")
    try settingsBytes.write(to: settingsFile)
    unreadableModel.refreshDiagnostics()
    try await wait("refresh failed to recover a cold session") {
      !unreadableModel.operationActive && unreadableModel.configuration.canPersist
    }
    try require(unreadableModel.configuration.personalDraft.customWords.first?.value == "Saved",
      "a missing personal baseline recovered as an empty draft")
    unreadableModel.configuration.personalDraft.customWords.append(.init(value: "Local", code: "local"))
    let pending = unreadableModel.configuration.personalDraft
    for changed in [false, true] {
      try unreadableBytes.write(to: personalFile)
      unreadableModel.refreshDiagnostics()
      try await wait("warm session did not detect a broken source") {
        !unreadableModel.operationActive && !unreadableModel.configuration.canEdit
      }
      try (changed ? Data("Remote\tremote\n".utf8) : repaired).write(to: personalFile)
      unreadableModel.refreshDiagnostics()
      try await wait("refresh did not recover a warm session") {
        !unreadableModel.operationActive && unreadableModel.configuration.canEdit
          && !unreadableModel.personalValidationPending
      }
      try require(unreadableModel.configuration.personalDraft == pending
        && unreadableModel.configuration.hasExternalConflict == changed
        && unreadableModel.canApplyChanges == !changed,
        "refresh lost edits or mishandled a real conflict")
    }
    if let originalPersonalFile {
      try originalPersonalFile.write(to: personalFile)
    } else {
      try FileManager.default.removeItem(at: personalFile)
    }
    let offlineModel = SettingsModel(bundle: bundle)
    await offlineModel.prepareInitialState()
    try require(offlineModel.grammarModelStatus == .ltsInstalled,
      "verified LTS data without a Host must be reported as installed")
    offlineModel.installedPacks.removeAll { $0.kind == .lts }
    offlineModel.detectGrammarModel()
    try require(offlineModel.grammarModelStatus == .missing,
      "a verified installation without LTS must report missing data")
    let control = root.appending(path: "control")
    try directory(control)
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    helper.arguments = ["--host", bundle.bundleURL.path, control.path]
    try helper.run()
    defer {
      if helper.isRunning { helper.terminate() }
      helper.waitUntilExit()
    }
    try await wait("IPC helper did not start") { exists(control.appending(path: "ready")) }

    let model = SettingsModel(bundle: bundle)
    await model.prepareInitialState()
    try await wait("configuration did not become ready") {
      model.configuration.canPersist && !model.personalValidationPending
    }
    let personalBeforeEdit = try LinnetPersonalDataStore.snapshot(from: registry.userDataDirectory)
    model.editCustomWord(value: "候选一")
    let firstWordID = model.customWordToEdit
    model.editCustomWord(value: "候选二")
    try require(model.selectedTab == 2 && model.customWordToEdit != firstWordID
      && model.customWordToEdit == model.configuration.personalDraft.customWords.first?.id
      && model.configuration.personalDraft.customWords.prefix(2).map(\.value) == ["候选二", "候选一"]
      && model.configuration.personalDraft.customWords.prefix(2).allSatisfy { $0.code.isEmpty },
      "candidate requests did not retain distinct draft rows and the latest editing target")
    try require(try LinnetPersonalDataStore.snapshot(from: registry.userDataDirectory) == personalBeforeEdit,
      "candidate requests saved personal data without Apply")
    model.discardPendingChanges()
    try require(model.customWordToEdit == nil && !model.pendingChanges,
      "Discard retained a candidate editing request or its draft")
    for locale in [Locale(identifier: "en"), Locale(identifier: "zh-Hans")] {
      var summaries: [String] = []
      for timestamp: TimeInterval in [1_700_000_000, 1_700_086_400] {
        let data = try LinnetBackupStore.encodePortable(
          personalData: .empty, learning: [:], categories: [.customWords],
          createdAt: Date(timeIntervalSince1970: timestamp), appVersion: "1.0.0", dataVersion: "fixture")
        let archive = try LinnetBackupStore.decodePortable(data)
        let candidate = SettingsDataCoordinator.PortableImportCandidate(
          categories: [.customWords], recordCount: 0, appVersion: archive.appVersion,
          dataVersion: archive.dataVersion, archive: archive)
        summaries.append(model.portableImportSummary(candidate, locale: locale))
      }
      try require(summaries[0] != summaries[1] && summaries.allSatisfy { $0.contains("2023") },
        "recovery confirmation could not distinguish otherwise identical archives from different dates")
    }
    let portableFile = root.appending(path: "review.linnet-data")
    try LinnetBackupStore.encodePortable(
      personalData: .empty, learning: [:], categories: [.customWords],
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      appVersion: "1.0.0", dataVersion: "fixture").write(to: portableFile)
    model.configuration.documentDraft.input.capsLockUppercase.toggle()
    try await wait("fixture did not prepare a valid settings draft") { model.canApplyChanges }
    var inspectedArchive: SettingsDataCoordinator.PortableImportCandidate?
    model.inspectPortableImport(portableFile) { inspectedArchive = $0 }
    try require(model.activeOperation?.kind == .archiveInspection
      && model.activeOperation?.cancellable == true && !model.canApplyChanges,
      "archive review did not use Settings operation and cancellation state")
    model.refreshDiagnostics()
    try require(model.activeOperation?.kind == .archiveInspection,
      "diagnostics interrupted an archive review")
    model.cancelActiveOperation()
    try await wait("canceled archive review remained active") { !model.operationActive }
    try require(model.status == .operationCancelled && inspectedArchive == nil && model.canApplyChanges,
      "canceled review presented an archive or lost the pending draft")
    model.inspectPortableImport(portableFile) { inspectedArchive = $0 }
    try await wait("archive review did not restart") { inspectedArchive != nil }
    try require(!model.operationActive && model.canApplyChanges
      && inspectedArchive?.categories == [.customWords],
      "restarted archive review did not release Settings state before presenting its result")
    model.discardPendingChanges()
    let live = registry.userDataDirectory
    var requests = 0
    var prematureLiveSuccess = false
    let observation = model.$status.sink { status in
      guard status == .appearanceLive, let baseline = model.configuration.documentBaseline else {
        return
      }
      if model.configuration.documentDraft.appearance.livePanelProjection(over: baseline.appearance)
        != baseline.appearance { prematureLiveSuccess = true }
    }
    defer { observation.cancel() }

    func select(_ font: Double) {
      model.configuration.documentDraft.appearance.fontPoint = font
      model.publishAppearance(model.configuration.documentDraft.appearance)
    }
    func nextRequest(_ command: LinnetSettingsContract.DataCommand) async throws {
      requests += 1
      let file = control.appending(path: "request-\(requests).json")
      try await wait("missing request \(requests) (\(command))") { exists(file) }
      let request = try JSONDecoder().decode(
        LinnetSettingsContract.DataRequest.self, from: Data(contentsOf: file))
      try require(request.command == command, "unexpected request \(request.command), wanted \(command)")
    }
    func release(_ action: String = "accept") throws {
      try Data(action.utf8).write(
        to: control.appending(path: "release-\(requests)"), options: .atomic)
    }
    func settled(_ font: Double) async throws {
      try await wait("appearance did not settle to \(font)") {
        !model.operationActive && model.status == .appearanceLive
          && model.configuration.documentBaseline?.appearance.fontPoint == font
      }
      let persisted = try LinnetSettingsDocumentStore.load(from: live)
      let host = try JSONDecoder().decode(
        LinnetSettingsDocument.self, from: Data(contentsOf: control.appending(path: "host.json")))
      try require(model.configuration.documentDraft.appearance.fontPoint == font
        && persisted.appearance.fontPoint == font && host.appearance.fontPoint == font,
        "draft, disk and fixture Host did not converge")
    }

    let a = model.configuration.documentDraft.appearance.fontPoint
    let b: Double = a == 23 ? 24 : 23
    let c: Double = 27
    // A -> B in flight -> A. The second A equals the old baseline.
    select(b)
    try await nextRequest(.refresh)
    select(a)
    try release()
    try await nextRequest(.refresh)
    try require(model.status != .appearanceLive, "B was reported as live while A remained pending")
    try release()
    try await settled(a)

    // Coalescing retains C rather than the B snapshot or intermediate values.
    select(b)
    try await nextRequest(.refresh)
    select(25)
    select(c)
    try release()
    try await nextRequest(.refresh)
    try release()
    try await settled(c)

    // An ordinary Apply must not erase a later panel-only selection. A later
    // input/page-size/layout draft must still wait for its own explicit Apply.
    model.configuration.documentDraft.input.capsLockUppercase.toggle()
    let appliedInput = model.configuration.documentDraft.input
    model.applyConfiguration()
    try await nextRequest(.reloadConfiguration)
    model.configuration.documentDraft.input.capsLockUppercase.toggle()
    model.configuration.documentDraft.appearance.pageSize = 9
    model.configuration.documentDraft.appearance.chineseCandidateLayout = .vertical
    model.configuration.documentDraft.appearance.englishCandidateLayout = .vertical
    model.configuration.documentDraft.appearance.candidateBrowsingMode = .scrollingOnly
    let appliedAppearance = model.configuration.documentBaseline!.appearance
    select(b)
    try release()
    try await nextRequest(.refresh)
    try release()
    try await settled(b)
    let afterApply = try LinnetSettingsDocumentStore.load(from: live)
    try require(afterApply.input == appliedInput, "live appearance published an Apply-only input draft")
    try require(afterApply.appearance.pageSize == appliedAppearance.pageSize
      && afterApply.appearance.chineseCandidateLayout == appliedAppearance.chineseCandidateLayout
      && afterApply.appearance.englishCandidateLayout == appliedAppearance.englishCandidateLayout
      && afterApply.appearance.candidateBrowsingMode == appliedAppearance.candidateBrowsingMode,
      "live appearance published Apply-only candidate fields")
    try require(model.pendingChanges, "Apply-only changes were discarded")
    model.discardPendingChanges()

    // Discard removes an unstarted debounce; an already active B still needs
    // compensation to the appearance the user retained when discarding.
    select(c)
    model.discardPendingChanges()
    try await Task.sleep(nanoseconds: 150_000_000)
    try require(!exists(control.appending(path: "request-\(requests + 1).json")),
      "Discard left an old debounce able to publish")
    select(c)
    try await nextRequest(.refresh)
    model.discardPendingChanges()
    try release()
    try await nextRequest(.refresh)
    try release()
    try await settled(b)

    // A rejected publication rolls back and reports failure without retrying
    // the same failed selection. A new intent can still publish normally.
    select(c)
    try await nextRequest(.refresh)
    try release("fail")
    try await nextRequest(.reloadConfiguration)
    try release()
    try await wait("appearance failure was not retained") {
      if case .appearanceFailed = model.status { return !model.operationActive }
      return false
    }
    try require(try LinnetSettingsDocumentStore.load(from: live).appearance.fontPoint == b,
      "failed publication did not preserve the live appearance")
    try require(!exists(control.appending(path: "request-\(requests + 1).json")),
      "failed appearance automatically retried")
    select(a)
    try await nextRequest(.refresh)
    try release()
    try await settled(a)

    // Cancel a full Apply at its supported paused boundary. Its personal
    // draft stays unapplied while a newer appearance still converges.
    model.configuration.personalDraft.customWords.append(.init(value: "fixture", code: "fixture"))
    try await wait("personal draft validation did not finish") { model.canApplyChanges }
    let personalBeforeCancel = try LinnetPersonalDataStore.snapshot(from: live)
    model.applyConfiguration()
    try await nextRequest(.pause)
    try await wait("paused Apply was not cancellable") {
      model.activeOperation?.cancellable == true
    }
    select(b)
    model.cancelActiveOperation()
    try release()
    try await nextRequest(.cancel)
    try release()
    try await nextRequest(.refresh)
    try release()
    try await settled(b)
    try require(try LinnetPersonalDataStore.snapshot(from: live) == personalBeforeCancel,
      "cancelled Apply committed its personal data")
    try require(model.configuration.personalDataDirty, "cancelled Apply erased its personal draft")
    model.discardPendingChanges()

    // External changes are a conflict, not permission to publish the draft.
    var external = try LinnetSettingsDocumentStore.load(from: live)
    external.appearance.fontPoint = c
    try LinnetSettingsDocumentStore.write(external, to: live)
    select(a)
    try await wait("external change was not retained as a conflict") {
      model.status == .configurationConflict && !model.operationActive
    }
    try require(model.configuration.hasExternalConflict,
      "external settings conflict was lost")
    try require(!exists(control.appending(path: "request-\(requests + 1).json")),
      "conflicting draft reached Host")
    model.discardPendingChanges()
    try require(model.configuration.documentDraft == external && !model.pendingChanges,
      "Discard did not accept the external baseline")
    try require(!prematureLiveSuccess, "live success was shown before the latest selection converged")

    // A diagnostic result contains the same verified records as its counts.
    // Insert an entry after the scan but before the Host reply: an unsolicited
    // second scan would change the history (or leave it loading).
    let holdDiagnostics = control.appending(path: "hold-diagnostics")
    try Data().write(to: holdDiagnostics)
    model.refreshDiagnostics()
    try await nextRequest(.diagnose)
    let lateID = UUID()
    let lateEntry = registry.backupsDirectory.appending(path: lateID.uuidString)
    try directory(lateEntry)
    try release()
    try await wait("diagnostics did not finish") { !model.operationActive }
    if case .loaded(let records) = model.backupHistory {
      try require(!records.contains { $0.transactionID == lateID },
        "diagnostics scheduled another history verification after its own scan")
    } else {
      throw FixtureFailure(message: "diagnostics did not publish its verified history")
    }
    try FileManager.default.removeItem(at: holdDiagnostics)
    model.refreshBackups()
    try await wait("explicit history refresh did not observe the new entry") {
      if case .loaded(let records) = model.backupHistory {
        return records.contains { $0.transactionID == lateID }
      }
      return false
    }
    try FileManager.default.removeItem(at: lateEntry)

    // The toggle reflects the saved preference; only a Host acknowledgement
    // establishes that the running scheduler applied it. Disabling requires no
    // cloud filesystem access and keeps this fixture isolated from real iCloud.
    for action in ["fail", "timeout", "accept"] {
      try require(LinnetSettingsContract.setCloudSyncEnabled(true, startingAt: bundle),
        "fixture learning preference unavailable")
      let syncModel = SettingsModel(bundle: bundle)
      try require(syncModel.cloudSyncEnabled, "model did not read its product preference")
      let change = Task { await syncModel.setCloudSyncEnabled(false) }
      try await nextRequest(.reloadLearningSync)
      try require(syncModel.cloudSyncPreparing && !syncModel.cloudSyncEnabled
        && syncModel.status != .cloudSyncDisabled,
        "saved preference was reported as an applied scheduler change")
      try release(action)
      await change.value
      try require(!syncModel.cloudSyncPreparing && !syncModel.cloudSyncEnabled
        && !LinnetSettingsContract.cloudSyncEnabled(startingAt: bundle),
        "unconfirmed reload rolled back or lost the saved preference")
      let expected: SettingsPresentationStatus = switch action {
      case "fail": .cloudSyncPreferenceSaved(.cloudSyncUnavailable)
      case "timeout": .cloudSyncPreferenceSaved(.timedOut)
      default: .cloudSyncDisabled
      }
      try require(syncModel.status == expected,
        "toggle did not distinguish Host acknowledgement, failure and timeout")
    }
    try require(LinnetSettingsContract.setCloudSyncEnabled(true, startingAt: bundle),
      "fixture learning preference unavailable")
    // No iCloud folder has been prepared in Settings. Host handles each retry.
    let syncModel = SettingsModel(bundle: bundle)
    for (action, expected) in [
      ("fail", SettingsPresentationStatus.operationFailed(.cloudSyncUnavailable)),
      ("defer", .cloudSyncDeferred),
      ("accept", .cloudSyncCompleted)
    ] {
      syncModel.synchronizeLearningNow()
      try await nextRequest(.synchronizeLearning)
      try release(action)
      try await wait("manual sync did not finish") { !syncModel.cloudSyncPreparing }
      try require(syncModel.status == expected,
        "manual sync did not present the Host result after retrying")
    }
    let disableSync = Task { await syncModel.setCloudSyncEnabled(false) }
    try await nextRequest(.reloadLearningSync)
    try release()
    await disableSync.value
    syncModel.synchronizeLearningNow()
    try require(!syncModel.cloudSyncPreparing && !syncModel.cloudSyncEnabled,
      "manual sync started with the preference disabled")
    try await SettingsLanguageDataIntegrationTests.run(bundle: bundle, registry: registry)
    print("SettingsAppearanceSchedulingTests: PASS")
  }

  private static func serve(bundleURL: URL, control: URL) throws {
    guard let bundle = Bundle(url: bundleURL),
      let registry = LinnetSettingsContract.dataRegistry(startingAt: bundle)
    else { fail("helper bundle unavailable") }
    var sequence = 0
    var active = try LinnetSettingsDocumentStore.load(from: registry.userDataDirectory)
    func health() throws -> LinnetSettingsContract.RuntimeHealth {
      .init(
        productIdentity: .init(version: "1.0.0", build: 1, revision: String(repeating: "a", count: 40)),
        state: .running, phase: .running, rimeVersion: "fixture", smartEnglishAvailable: true,
        octagramAvailable: true, availableSchemaCount: 9, requiredSchemaCount: 9,
        activeTransactionID: nil,
        activeSettingsRevision: try LinnetSettingsDocumentStore.snapshot(from: registry.userDataDirectory).revision)
    }
    let host = try LinnetSettingsTransactionIPC.Host(startingAt: bundle) { request, reply in
      do {
        if request.command == .diagnose && !exists(control.appending(path: "hold-diagnostics")) {
          reply(.init(transactionID: request.transactionID, status: .running,
            code: .diagnosticsReady, detail: "fixture running", health: try health()))
          return
        }
        guard [.refresh, .reloadConfiguration, .pause, .cancel, .reloadLearningSync,
          .synchronizeLearning, .diagnose]
          .contains(request.command)
        else { fail("unexpected helper command") }
        sequence += 1
        try JSONEncoder().encode(request).write(
          to: control.appending(path: "request-\(sequence).json"), options: .atomic)
        let release = control.appending(path: "release-\(sequence)")
        let deadline = Date().addingTimeInterval(5)
        while !exists(release), Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
        guard exists(release) else { fail("fixture reply was not released") }
        let action = try String(contentsOf: release, encoding: .utf8)
        if request.command == .diagnose {
          reply(.init(transactionID: request.transactionID, status: .running,
            code: .diagnosticsReady, detail: "fixture running", health: try health()))
          return
        }
        if request.command == .reloadLearningSync {
          if action == "timeout" {
            // Keep the channel open beyond the client's real IPC deadline.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
              withExtendedLifetime(reply) {}
            }
            return
          }
          reply(.init(transactionID: request.transactionID,
            status: action == "fail" ? .rejected : .running,
            code: action == "fail" ? .learningSyncUnavailable : .learningSyncConfigurationReloaded,
            detail: "fixture learning sync configuration result", health: try health()))
          return
        }
        if request.command == .synchronizeLearning {
          let code: LinnetSettingsContract.RuntimeReplyCode = switch action {
          case "fail": .learningSyncUnavailable
          case "defer": .learningSyncDeferred
          default: .learningSyncCompleted
          }
          reply(.init(transactionID: request.transactionID,
            status: action == "fail" ? .rejected : .running,
            code: code, detail: "fixture manual learning sync result", health: try health()))
          return
        }
        if request.command == .pause || request.command == .cancel {
          let pausing = request.command == .pause
          reply(.init(transactionID: request.transactionID,
            status: pausing ? .paused : .cancelled,
            code: pausing ? .runtimePaused : .runtimeResumed,
            detail: "fixture pause/cancel", health: try health()))
          return
        }
        if action == "fail" {
          reply(.init(transactionID: request.transactionID, status: .failed,
            code: .appearanceDeployFailed, detail: "fixture rejected appearance", health: try health()))
          return
        }
        guard let candidate = request.candidate else { fail("missing fixture candidate") }
        active = try LinnetSettingsDocumentStore.load(from: candidate)
        try LinnetSettingsDocumentStore.write(active, to: registry.userDataDirectory)
        try JSONEncoder().encode(active).write(
          to: control.appending(path: "host.json"), options: .atomic)
        reply(.init(transactionID: request.transactionID, status: .activated,
          code: .activationVerified, detail: "fixture published settings", health: try health()))
      } catch { fail("IPC fixture failed: \(error)") }
    }
    try host.start()
    // Process.terminate() is the explicit handle owned by the test parent.
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler {
      host.stop()
      exit(0)
    }
    termination.resume()
    try Data().write(to: control.appending(path: "ready"))
    withExtendedLifetime((host, termination)) { RunLoop.main.run() }
  }

  private static func makeBundle(at root: URL, product: String) throws -> Bundle {
    let app = root.appending(path: "Host.app")
    try directory(app.appending(path: "Contents"))
    let plist: [String: Any] = [
      "CFBundleDisplayName": product, "CFBundleExecutable": "Fixture",
      "CFBundleIdentifier": "io.github.linnet.appearance.\(product)",
      "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.0",
      "InputMethodConnectionName": product,
    ]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      .write(to: app.appending(path: "Contents/Info.plist"))
    guard let bundle = Bundle(url: app) else { fail("bundle unavailable") }
    return bundle
  }

  private static func makeRuntime(_ registry: LinnetDataRegistry) throws {
    let active = registry.activeSharedDataDirectory
    try directory(active.appending(path: "build"))
    var packs: [LinnetDataRegistry.ActivePack] = []
    let fixtureFiles: [(LinnetPackContract.Kind, [String])] = [
      (.chinese, ["default.yaml", "linnet_zh.dict.yaml", "linnet_zh.schema.yaml"]),
      (.english, ["linnet_en.schema.yaml"]), (.lts, ["wanxiang-lts-zh-hans.gram"]),
    ]
    for (kind, files) in fixtureFiles {
      let entries = files.sorted().map {
        LinnetPackContract.FileEntry(path: $0, bytes: UInt64($0.utf8.count),
          sha256: LinnetPackContract.sha256(Data($0.utf8)))
      }
      let manifest = LinnetPackContract.Manifest(
        format: LinnetPackContract.manifestFormat, product: LinnetPackContract.productIdentifier,
        packID: kind.packID, kind: kind, version: "fixture", sequence: 1, dataABI: 1,
        minCore: "1.0.0", contentSHA256: String(repeating: "a", count: 64),
        requires: kind == .lts ? [.init(kind: .chinese, dataABI: 1)] : [], files: entries)
      let bytes = try LinnetPackContract.canonicalManifestData(manifest)
      let pack = LinnetDataRegistry.activePack(
        from: manifest, manifestSHA256: LinnetPackContract.sha256(bytes))
      packs.append(pack)
      let installed = registry.rootDirectory.appending(path: pack.relativePath)
      try directory(installed)
      try bytes.write(to: installed.appending(path: "manifest.json"))
      for name in files {
        let file = installed.appending(path: name)
        try Data(name.utf8).write(to: file)
        try FileManager.default.createSymbolicLink(
          at: active.appending(path: name), withDestinationURL: file)
      }
    }
    try Data("grammar:\n  language: wanxiang-lts-zh-hans\n".utf8)
      .write(to: active.appending(path: "linnet_grammar_active.yaml"))
    try JSONEncoder().encode(LinnetDataRegistry.ActiveState(
      format: LinnetDataRegistry.stateFormat, edition: .standard, generation: 1,
      activeView: "Runtime/Active", packs: packs))
      .write(to: active.appending(path: "activation.json"))
    _ = try registry.runtimeSnapshot()
    try LinnetSettingsDocumentStore.write(.default, to: registry.userDataDirectory)
  }

  private static func directory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  }
  private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
  @MainActor
  private static func wait(_ message: String, until ready: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !ready(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
    try require(ready(), message)
  }
  private static func require(_ value: Bool, _ message: String) throws {
    if !value { throw FixtureFailure(message: message) }
  }
  private struct FixtureFailure: Error { let message: String }
  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
  }
}
