//
//  SettingsMain.swift
//  Native, offline settings surface embedded in the input-method bundle.
//  The window has four tabs: Appearance, Input, Dictionary, and Data & Updates.
//  Smart English belongs to the Input tab.
//  Theme, typeface, and size are published immediately. Candidate count,
//  layouts, input, English, and personal-data changes remain explicit Apply
//  Changes operations.
//

import AppKit
import Combine
import os
import SwiftUI
import UniformTypeIdentifiers

private let settingsModelLogger = Logger(
  subsystem: Bundle.main.bundleIdentifier ?? "Linnet.Settings",
  category: "Model"
)

@MainActor
final class SettingsModel: ObservableObject {
  @Published var selectedTab = 0
  @Published var customWordToEdit: UUID?
  @Published var backupRetentionPolicy: LinnetSettingsContract.BackupRetentionPolicy
  @Published var configuration: SettingsConfigurationSession {
    didSet {
      if oldValue.personalDraft != configuration.personalDraft {
        schedulePersonalValidation()
      }
    }
  }
  @Published var exportCategories = Set(LinnetBackupStore.Category.allCases)
  @Published var status: SettingsPresentationStatus = .ready
  @Published private(set) var activeOperation: SettingsActiveOperation?
  @Published private(set) var backupHistory: SettingsBackupHistoryState
  @Published private(set) var legacyImportState: SettingsLegacyImportState
  @Published private(set) var personalValidation: LinnetPersonalDataValidation
  @Published private(set) var personalValidationPending = false
  @Published private(set) var diagnostics: SettingsDataCoordinator.Diagnostics?
  @Published var installedPacks: [LinnetDataRegistry.ActivePack]
  @Published var dataEdition: LinnetDataRegistry.Edition?
  @Published var grammarModelStatus: GrammarModelStatus = .checking
  @Published var packDownloadProgress: Double = 0
  @Published var languageDataUpdateTarget: SettingsLanguageDataUpdateTarget?
  @Published var downloadSourceMode = LinnetSettingsDownloadSource.Mode.github
  @Published var downloadMirrorPrefix = ""
  @Published var activeDownloadSource: LinnetSettingsDownloadSource? = .direct
  @Published var downloadSourceFailure: LinnetSettingsDownloadSource.Failure?
  @Published private(set) var appearancePublishActive = false
  @Published private(set) var cloudSyncEnabled = false
  @Published private(set) var cloudSyncPreparing = false
  @Published var cloudSyncStatus: LinnetSettingsContract.CloudSyncStatus?

  let productName: String
  @Published private(set) var dataServicesAvailable: Bool
  let updateChecker: LinnetSettingsUpdateChecker

  let coordinator: SettingsDataCoordinator
  let downloadSessionConfiguration: URLSessionConfiguration
  let dataRegistry: LinnetDataRegistry?
  let userDirectory: URL?
  private let backupsRoot: URL?
  private let hallelujahDatabase: URL?
  private let legacyRimeDirectory: URL?
  private var operationTask: Task<Void, Never>?
  var packDownloadTask: Task<Void, Never>?
  var languageDataDownloadID: UUID?
  private var appearanceDebounceTask: Task<Void, Never>?
  private var appearancePublishTask: Task<Void, Never>?
  private var backupRefreshTask: Task<Void, Never>?
  private var legacyInspectionTask: Task<Void, Never>?
  private var updateObservation: AnyCancellable?
  private let personalValidationExecutor = SettingsPersonalValidationExecutor()
  private var pendingAppearance: LinnetSettingsDocument.Appearance?
  private var initialStatePrepared = false
  private var initialStatePreparing = false

  init(
    bundle: Bundle = .main,
    downloadSessionConfiguration: URLSessionConfiguration = .ephemeral
  ) {
    self.downloadSessionConfiguration = downloadSessionConfiguration
    let host = LinnetSettingsContract.hostBundle(startingAt: bundle)
    productName =
      host?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
      ?? "Input Method"
    let registry = LinnetSettingsContract.dataRegistry(startingAt: bundle)
    dataRegistry = registry
    installedPacks = []
    dataEdition = nil
    dataServicesAvailable = false
    updateChecker = LinnetSettingsUpdateChecker(
      edition: nil, installedPacks: [], bundle: bundle)
    let downloadPreference = LinnetSettingsDownloadSource.load()
    downloadSourceMode = downloadPreference.mode
    downloadMirrorPrefix = downloadPreference.mirrorPrefix
    activeDownloadSource = downloadPreference.source
    downloadSourceFailure = downloadPreference.failure
    backupRetentionPolicy = LinnetSettingsContract.backupRetentionPolicy(startingAt: bundle)
    coordinator = SettingsDataCoordinator(bundle: bundle)
    userDirectory = registry?.userDataDirectory
    backupsRoot = registry?.backupsDirectory
    backupHistory = SettingsBackupHistoryState(rootAvailable: backupsRoot != nil)
    let personalSnapshot: LinnetPersonalDataStore.Snapshot?
    do {
      personalSnapshot =
        try userDirectory.map(LinnetPersonalDataStore.snapshot)
        ?? LinnetPersonalDataStore.Snapshot(
          data: .empty,
          revision: try LinnetPersonalDataStore.revision(for: .empty)
        )
    } catch {
      personalSnapshot = nil
      settingsModelLogger.error(
        "Personal settings could not be loaded: \(error.localizedDescription, privacy: .private)"
      )
    }
    hallelujahDatabase = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first?
    .appending(path: "hallelujah", directoryHint: .isDirectory)
    .appending(path: "substitutions.sqlite3", directoryHint: .notDirectory)
    legacyRimeDirectory = FileManager.default.urls(
      for: .libraryDirectory,
      in: .userDomainMask
    ).first?.appending(path: "Rime", directoryHint: .isDirectory)
    let loadedDocument: LinnetSettingsDocumentStore.Snapshot?
    do {
      loadedDocument = try userDirectory.map(LinnetSettingsDocumentStore.snapshot)
        ?? LinnetSettingsDocumentStore.defaultSnapshot()
    } catch {
      loadedDocument = nil
      settingsModelLogger.error(
        "Settings document could not be loaded: \(error.localizedDescription, privacy: .private)"
      )
    }
    let initialConfiguration = SettingsConfigurationSession(
      document: loadedDocument,
      personal: personalSnapshot,
      servicesAvailable: false
    )
    configuration = initialConfiguration
    personalValidation = .valid(initialConfiguration.personalDraft)
    legacyImportState = .unavailable
    cloudSyncEnabled = LinnetSettingsContract.cloudSyncEnabled(startingAt: bundle)
    cloudSyncStatus = LinnetSettingsContract.cloudSyncStatus(startingAt: bundle)
    schedulePersonalValidation()
    updateObservation = updateChecker.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
  }
}

extension SettingsModel {
  func prepareInitialState() async {
    guard !initialStatePrepared, !initialStatePreparing else { return }
    initialStatePreparing = true
    defer { initialStatePreparing = false }
    updateChecker.refreshRuntime()
    let registry = dataRegistry
    let result = await Task.detached(priority: .userInitiated) {
      Result { try registry?.runtimeSnapshot() }
    }.value
    let snapshot: LinnetDataRegistry.RuntimeSnapshot?
    do {
      snapshot = try result.get()
    } catch {
      snapshot = nil
      settingsModelLogger.error(
        "Language data could not be verified: \(error.localizedDescription, privacy: .private)")
    }
    dataServicesAvailable = snapshot != nil
    initialStatePrepared = dataServicesAvailable
    installedPacks = snapshot?.state.packs ?? []
    dataEdition = snapshot?.state.edition
    configuration.setServicesAvailable(dataServicesAvailable)
    legacyImportState = dataServicesAvailable ? .checking : .unavailable
    detectGrammarModel()
    updateChecker.refreshInstalledData(edition: dataEdition, packs: installedPacks)
  }

  private func schedulePersonalValidation() {
    let draft = configuration.personalDraft
    personalValidationPending = true
    personalValidationExecutor.submit(draft) { [weak self] result in
      guard let self, self.configuration.personalDraft == draft else { return }
      self.personalValidation = result
      self.personalValidationPending = false
    }
  }

  /// Coalesces continuous controls briefly, then publishes only the latest
  /// appearance through the existing lightweight Host refresh boundary.
  func publishAppearance(_ appearance: LinnetSettingsDocument.Appearance) {
    guard configuration.canPersist, let baseline = configuration.documentBaseline else { return }
    let projectedAppearance = appearance.livePanelProjection(over: baseline.appearance)
    // A selection equal to the old baseline is still work when another
    // appearance is in flight. Its commit will advance that baseline.
    guard projectedAppearance != baseline.appearance || appearancePublishActive else {
      cancelPendingAppearancePublish()
      return
    }
    pendingAppearance = projectedAppearance
    appearanceDebounceTask?.cancel()
    appearanceDebounceTask = Task { [weak self] in
      do {
        try await Task.sleep(nanoseconds: 75_000_000)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      self?.startPendingAppearancePublish()
    }
  }

  /// Applies the pending document and personal data through one revision-
  /// checked coordinator, which selects live config reload or a staged data
  /// transaction from the authoritative change scope.
  func applyConfiguration(completion: (@MainActor (Bool) -> Void)? = nil) {
    guard canApplyChanges,
      let personalTicket = configuration.makePersonalTicket(),
      let documentTicket = configuration.makeDocumentTicket()
    else {
      completion?(false)
      return
    }
    let stagedDocument = documentTicket.submittedDraft
    run(
      .apply,
      operation: .applyConfiguration(
        personal: personalTicket.submittedDraft,
        document: stagedDocument,
        basePersonalRevision: personalTicket.baselineRevision,
        baseDocumentRevision: documentTicket.baselineRevision
      ),
      personalTicket: personalTicket,
      documentTicket: documentTicket,
      completion: completion
    ) { outcome in
      return .applied(backupName: outcome.backupDirectory?.lastPathComponent)
    }
  }

  func discardPendingChanges() {
    cancelPendingAppearancePublish()
    customWordToEdit = nil
    configuration.discardPendingChanges()
  }

  func refreshLegacyImportCandidate() {
    guard dataServicesAvailable else {
      legacyImportState = .unavailable
      return
    }
    legacyInspectionTask?.cancel()
    legacyImportState = .checking
    let hallelujahDatabase = hallelujahDatabase
    let legacyRimeDirectory = legacyRimeDirectory
    legacyInspectionTask = Task { [weak self] in
      guard let self else { return }
      do {
        let candidate = try await coordinator.inspectLegacy(
          hallelujahDatabase: hallelujahDatabase,
          legacyUserDirectory: legacyRimeDirectory
        )
        guard !Task.isCancelled else { return }
        legacyImportState = candidate.map(SettingsLegacyImportState.compatible) ?? .none
      } catch SettingsDataCoordinator.Failure.cancelled {
        return
      } catch {
        guard !Task.isCancelled else { return }
        legacyImportState = .failed
        settingsModelLogger.error(
          "Legacy import inspection failed: \(error.localizedDescription, privacy: .private)"
        )
      }
      legacyInspectionTask = nil
    }
  }

  func importExistingData(_ candidate: SettingsDataCoordinator.LegacyImportCandidate) {
    guard configuration.canPersist, let ticket = configuration.makePersonalTicket() else { return }
    run(
      .legacy,
      operation: .importLegacy(candidate),
      personalTicket: ticket
    ) { outcome in
      let substitutions = outcome.importReport?.importedCount ?? 0
      return .legacyImported(
        substitutions: substitutions,
        learningRecords: outcome.legacyImportedCount
      )
    }
  }

  func choosePortableExport(locale: Locale) {
    guard !exportCategories.isEmpty, !operationActive else { return }
    let panel = NSSavePanel()
    panel.title = SettingsFilePanelTitle.portableExport.text(
      productName: productName, locale: locale)
    panel.canCreateDirectories = true
    panel.allowedContentTypes = [
      UTType(filenameExtension: LinnetBackupStore.portableExtension) ?? .data
    ]
    panel.nameFieldStringValue = "\(productName)-Data"
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    run(
      .portableExport,
      operation: .exportPortable(categories: exportCategories, destination: destination)
    ) { _ in .portableExported(productName: self.productName) }
  }

  func setCloudSyncEnabled(_ enabled: Bool) async {
    guard !operationActive, !cloudSyncPreparing else { return }
    cloudSyncPreparing = true
    defer { cloudSyncPreparing = false }
    let bundle = coordinator.bundle
    if enabled {
      do {
        _ = try await coordinator.prepareCloudSyncLocation()
        guard !Task.isCancelled else { return }
        guard LinnetSettingsContract.setCloudSyncEnabled(true, startingAt: bundle) else {
          status = .operationFailed(.unavailable)
          return
        }
        cloudSyncEnabled = true
      } catch {
        settingsModelLogger.error(
          "Linnet iCloud Drive folder is unavailable: \(error.localizedDescription, privacy: .private)"
        )
        status = .operationFailed(.unavailable)
        return
      }
    } else {
      guard LinnetSettingsContract.setCloudSyncEnabled(false, startingAt: bundle) else {
        status = .operationFailed(.unavailable)
        return
      }
      cloudSyncEnabled = false
    }
    do {
      try await coordinator.reloadLearningSyncConfiguration()
      status = enabled ? .cloudSyncEnabled : .cloudSyncDisabled
    } catch {
      settingsModelLogger.error(
        "Learning sync configuration reload failed: \(error.localizedDescription, privacy: .private)"
      )
      status = .cloudSyncPreferenceSaved(presentationFailure(error))
    }
  }

  func synchronizeLearningNow() {
    guard cloudSyncEnabled, !operationActive, !cloudSyncPreparing else { return }
    cloudSyncPreparing = true
    Task { [weak self] in
      guard let self else { return }
      defer {
        self.cloudSyncPreparing = false
        self.cloudSyncStatus = LinnetSettingsContract.cloudSyncStatus(startingAt: self.coordinator.bundle)
      }
      do {
        let completed = try await self.coordinator.synchronizeLearningNow()
        self.status = completed ? .cloudSyncCompleted : .cloudSyncDeferred
      } catch {
        settingsModelLogger.error(
          "Immediate learning sync request failed: \(error.localizedDescription, privacy: .private)"
        )
        self.status = .operationFailed(self.presentationFailure(error))
      }
    }
  }
  func uploadCloudBackupArchive() async {
    guard !operationActive, !cloudSyncPreparing else { return }
    cloudSyncPreparing = true
    defer { cloudSyncPreparing = false }
    let location: LinnetCloudSyncLocation
    do {
      location = try await coordinator.prepareCloudSyncLocation()
      guard !Task.isCancelled else { status = .operationCancelled; return }
    } catch {
      settingsModelLogger.error(
        "Cloud recovery folder preparation failed: \(error.localizedDescription, privacy: .private)"
      )
      status = .operationFailed(.cloudSyncUnavailable)
      return
    }
    guard !operationActive else { return }
    run(
      .cloudBackup,
      operation: .exportCloudRecovery(
        categories: Set(LinnetBackupStore.Category.allCases),
        cloudFolder: location.folder
      )
    ) { outcome in
      guard let recovery = outcome.cloudRecovery else { return .operationFailed(.unknown) }
      return switch recovery.kind {
      case .uploaded: .cloudBackupUploaded(recovery.verifiedAt)
      case .unchanged: .cloudBackupUnchanged(recovery.verifiedAt)
      }
    }
  }

  func listCloudRecoverySnapshots(
    _ completion: @escaping @MainActor ([LinnetCloudRecoveryArchive.Snapshot]) -> Void
  ) {
    guard !cloudSyncPreparing else { return }
    inspectArchive({ coordinator in
      let location = try await coordinator.prepareCloudSyncLocation()
      let snapshots = try await coordinator.cloudRecoverySnapshots(in: location.folder)
      return snapshots.isEmpty ? nil : snapshots
    }, completion: completion)
  }

  func inspectCloudBackupArchive(
    snapshot: LinnetCloudRecoveryArchive.Snapshot? = nil,
    completion: @escaping @MainActor (SettingsDataCoordinator.PortableImportCandidate) -> Void
  ) {
    guard !cloudSyncPreparing else { return }
    inspectArchive({ coordinator in
      let location = try await coordinator.prepareCloudSyncLocation()
      return try await coordinator.inspectCloudRecovery(in: location.folder, snapshot: snapshot)
    }, completion: completion)
  }

  func inspectPortableImport(
    _ source: URL,
    completion: @escaping @MainActor (SettingsDataCoordinator.PortableImportCandidate) -> Void
  ) {
    inspectArchive({ coordinator in
      try await coordinator.inspectPortable(source)
    }, completion: completion)
  }

  private func inspectArchive<Result>(
    _ inspect: @escaping @MainActor (SettingsDataCoordinator) async throws -> Result?,
    completion: @escaping @MainActor (Result) -> Void
  ) {
    guard !operationActive else {
      status = .operationFailed(.hostBusy)
      return
    }
    startOperation(.archiveInspection, cancellationAvailable: true, work: { model in
      do {
        let candidate = try await inspect(model.coordinator)
        try Task.checkCancellation()
        model.status = candidate == nil ? .cloudBackupNotFound : .ready
        return candidate
      } catch SettingsDataCoordinator.Failure.cancelled {
        model.status = .operationCancelled
      } catch is CancellationError {
        model.status = .operationCancelled
      } catch LinnetCloudRecoveryArchive.Failure.invalid(_) {
        model.status = .operationFailed(.incrementalBackupFailed)
      } catch {
        settingsModelLogger.error(
          "Recovery archive inspection failed: \(error.localizedDescription, privacy: .private)"
        )
        model.status = .operationFailed(error is LinnetCloudSyncLocation.Failure
          ? .cloudSyncUnavailable : model.presentationFailure(error))
      }
      return nil
    }, completion: { _, candidate in
      if let candidate { completion(candidate) }
    })
  }

  func importPortable(_ candidate: SettingsDataCoordinator.PortableImportCandidate) {
    guard !operationActive else {
      status = .operationFailed(.hostBusy)
      return
    }
    guard canImportPortable(candidate) else {
      status = .operationFailed(.unavailable)
      return
    }
    let ticket = configuration.makePersonalTicket()
    run(
      .portableImport,
      operation: .importPortable(candidate, baseRevision: ticket?.baselineRevision),
      personalTicket: ticket,
      recoveryAfterCommit: ticket == nil
    ) { _ in .portableImported }
  }

  func restore(_ record: LinnetBackupStore.BackupRecord) {
    guard case .verified = record.state, canRestoreBackup, !operationActive else { return }
    if let personalTicket = configuration.makePersonalTicket(),
      let documentTicket = configuration.makeDocumentTicket() {
      run(
        .restore,
        operation: .restoreBackup(record.backupDirectory),
        personalTicket: personalTicket,
        documentTicket: documentTicket
      ) { _ in
        .backupRestored
      }
      return
    }
    guard configuration.readiness == .sourceUnreadable else { return }
    run(
      .restore,
      operation: .restoreBackup(record.backupDirectory),
      recoveryAfterCommit: true
    ) { _ in
      .backupRestored
    }
  }

  func removeBackupRecord(_ record: LinnetBackupStore.BackupRecord) {
    guard !operationActive, record.transactionID != nil else { return }
    if case .verified = record.state { return }
    run(
      .removeBackup,
      operation: .removeBackupRecord(record)
    ) { _ in .backupRecordRemoved }
  }

  func clearLearning(_ domains: Set<SettingsDataCoordinator.LearningDomain>) {
    run(.clearLearning, operation: .clearLearning(domains)) { _ in .learningCleared }
  }

  func refreshDiagnostics() {
    guard operationTask == nil else { return }
    backupRefreshTask?.cancel()
    backupRefreshTask = nil
    backupHistory.beginLoading()
    run(.diagnostics, operation: .diagnose) { [weak self] outcome in
      self?.diagnostics = outcome.diagnostics
      return outcome.diagnostics?.reachability == .unreachable ? .diagnosticsUnreachable : .diagnosticsRefreshed
    }
  }

  func cancelArchiveInspection() -> Bool {
    guard activeOperation?.kind == .archiveInspection else { return false }
    cancelActiveOperation()
    return true
  }

  func cancelActiveOperation() {
    guard activeOperation?.cancellable == true else { return }
    activeOperation?.cancellationAvailable = false
    activeOperation?.cancellationRequested = true
    status = .cancellingOperation
    operationTask?.cancel()
  }

  private func run(
    _ kind: SettingsOperationKind,
    operation: SettingsDataCoordinator.DataOperation,
    personalTicket: SettingsConfigurationSession.PersonalTicket? = nil,
    documentTicket: SettingsConfigurationSession.DocumentTicket? = nil,
    recoveryAfterCommit: Bool = false,
    completion: (@MainActor (Bool) -> Void)? = nil,
    success: @escaping @MainActor (SettingsDataCoordinator.Outcome) -> SettingsPresentationStatus
  ) {
    let acceptance = SettingsOperationAcceptanceContext(
      personalTicket: personalTicket,
      documentTicket: documentTicket,
      recoveryAfterCommit: recoveryAfterCommit
    )
    startOperation(kind, work: { model in
      let acceptedForCompletion = await model.perform(
        kind,
        operation: operation,
        acceptance: acceptance,
        success: success
      )
      switch kind {
      case .apply, .legacy, .portableImport, .restore, .removeBackup, .clearLearning:
        model.refreshBackups()
      case .diagnostics, .portableExport, .cloudBackup, .archiveInspection:
        break
      }
      return acceptedForCompletion
    }, completion: { model, accepted in
      completion?(accepted && !model.pendingChanges)
    })
  }

  private func startOperation<Result>(
    _ kind: SettingsOperationKind,
    cancellationAvailable: Bool = false,
    work: @escaping @MainActor (SettingsModel) async -> Result,
    completion: @escaping @MainActor (SettingsModel, Result) -> Void
  ) {
    guard operationTask == nil else { return }
    activeOperation = .init(
      kind: kind,
      phase: .preflight,
      cancellationAvailable: cancellationAvailable,
      cancellationRequested: false
    )
    status = .operationProgress(kind, .preflight)
    operationTask = Task { [weak self] in
      guard let self else { return }
      let result = await work(self)
      activeOperation = nil
      operationTask = nil
      startPendingAppearancePublish()
      completion(self, result)
    }
  }

  private func perform(
    _ kind: SettingsOperationKind,
    operation: SettingsDataCoordinator.DataOperation,
    acceptance: SettingsOperationAcceptanceContext,
    success: @escaping @MainActor (SettingsDataCoordinator.Outcome) -> SettingsPresentationStatus
  ) async -> Bool {
    do {
      if kind == .diagnostics { await prepareInitialState() }
      let outcome = try await coordinator.run(operation) { [weak self] update in
        Task { @MainActor [weak self] in self?.setProgress(update, for: kind) }
      }
      return present(
        outcome,
        for: kind,
        acceptance: acceptance,
        success: success
      )
    } catch let error as SettingsDataCoordinator.DiagnosticPersonalDataError {
      configuration.markSourceUnreadable()
      diagnostics = nil
      status = .settingsLoadFailed
      settingsModelLogger.error(
        "Personal data could not be read for diagnostics: \(error.localizedDescription, privacy: .private)"
      )
      refreshBackups()
      return false
    } catch SettingsDataCoordinator.Failure.staleRevision {
      presentStaleOperation()
    } catch SettingsDataCoordinator.Failure.cancelled {
      status = .operationCancelled
    } catch {
      settingsModelLogger.error(
        "Settings operation failed: \(error.localizedDescription, privacy: .private)"
      )
      status = kind == .removeBackup
        ? .backupRecordRemovalFailed
        : .operationFailed(presentationFailure(error))
    }
    if kind == .diagnostics { backupHistory.failLoading() }
    return false
  }

  private func present(
    _ outcome: SettingsDataCoordinator.Outcome,
    for kind: SettingsOperationKind,
    acceptance: SettingsOperationAcceptanceContext,
    success: @escaping @MainActor (SettingsDataCoordinator.Outcome) -> SettingsPresentationStatus
  ) -> Bool {
    switch accept(
      outcome,
      personalTicket: acceptance.personalTicket,
      documentTicket: acceptance.documentTicket,
      recoveryAfterCommit: acceptance.recoveryAfterCommit
    ) {
    case .accepted:
      switch outcome.documentEffect {
      case .submittedDraft, .externalReplacement:
        refreshPendingAppearancePublish()
      case .observed, .submittedAppearance:
        break
      }
      status = success(outcome)
      return true
    case .conflict:
      status = .configurationConflict
    case .rejected:
      status = .operationFailed(.invalidOperation)
    }
    return false
  }

  /// Discard cancels queued work, including its debounce wake-up. An in-flight
  /// commit still reconciles against the resulting draft when it completes.
  private func cancelPendingAppearancePublish() {
    appearanceDebounceTask?.cancel()
    appearanceDebounceTask = nil
    pendingAppearance = nil
  }

  private func refreshPendingAppearancePublish() {
    guard configuration.canPersist, let baseline = configuration.documentBaseline else {
      cancelPendingAppearancePublish()
      return
    }
    let appearance = configuration.documentDraft.appearance.livePanelProjection(
      over: baseline.appearance)
    if appearance == baseline.appearance {
      cancelPendingAppearancePublish()
    } else {
      pendingAppearance = appearance
    }
  }

  func startPendingAppearancePublish() {
    appearanceDebounceTask = nil
    guard let context = pendingAppearancePublishContext() else { return }

    pendingAppearance = nil
    appearancePublishActive = true
    status = .publishingAppearance
    appearancePublishTask = Task { [weak self] in
      guard let self else { return }
      do {
        let outcome = try await coordinator.run(
          .publishAppearance(
            appearance: context.appearance,
            basePersonalRevision: context.personalRevision,
            baseDocumentRevision: context.documentTicket.baselineRevision)
        )
        guard case .submittedAppearance(let snapshot) = outcome.documentEffect,
          configuration.acceptAppearanceCommit(snapshot, ticket: context.documentTicket)
        else {
          status = .configurationConflict
          appearancePublishActive = false
          appearancePublishTask = nil
          return
        }
        refreshPendingAppearancePublish()
        if configuration.canPersist, pendingAppearance == nil {
          status = .appearanceLive
        }
      } catch SettingsDataCoordinator.Failure.staleRevision {
        presentStaleAppearancePublish()
      } catch SettingsDataCoordinator.Failure.cancelled {
        refreshPendingAppearancePublish()
      } catch {
        settingsModelLogger.error(
          "Candidate appearance publish failed: \(error.localizedDescription, privacy: .private)"
        )
        status = .appearanceFailed(presentationFailure(error))
      }
      appearancePublishActive = false
      appearancePublishTask = nil
      startPendingAppearancePublish()
    }
  }

  private func pendingAppearancePublishContext() -> (
    appearance: LinnetSettingsDocument.Appearance,
    personalRevision: String,
    documentTicket: SettingsConfigurationSession.DocumentTicket
  )? {
    guard appearancePublishTask == nil else { return nil }
    guard operationTask == nil else { return nil }
    guard !packDownloadActive else { return nil }
    guard configuration.canPersist else { return nil }
    guard let appearance = pendingAppearance else { return nil }
    guard let baseline = configuration.documentBaseline else { return nil }
    guard let personalRevision = configuration.personalBaselineRevision else { return nil }
    guard let documentTicket = configuration.makeDocumentTicket() else { return nil }
    guard appearance != baseline.appearance else {
      pendingAppearance = nil
      return nil
    }
    return (appearance, personalRevision, documentTicket)
  }

  private func presentStaleAppearancePublish() {
    let observation = observeCurrentConfiguration()
    if configuration.canPersist,
      observation == .reloaded || observation == .unchanged,
      let baseline = configuration.documentBaseline {
      pendingAppearance = configuration.documentDraft.appearance.livePanelProjection(
        over: baseline.appearance)
      status = .appearanceStaleRetry
    } else if observation == .conflict {
      status = .configurationConflict
    } else {
      status = .operationFailed(.invalidOperation)
    }
  }

  private func setProgress(
    _ update: SettingsDataCoordinator.OperationProgress,
    for kind: SettingsOperationKind
  ) {
    guard activeOperation?.kind == kind else { return }
    switch update.phase {
    case .completed, .cancelled, .failed: return
    default: break
    }
    let cancellationRequested = activeOperation?.cancellationRequested ?? false
    activeOperation = .init(
      kind: kind,
      phase: update.phase,
      cancellationAvailable: update.cancellation == .available,
      cancellationRequested: cancellationRequested
    )
    if !cancellationRequested {
      status = .operationProgress(kind, update.phase)
    }
  }

  private func accept(
    _ outcome: SettingsDataCoordinator.Outcome,
    personalTicket: SettingsConfigurationSession.PersonalTicket?,
    documentTicket: SettingsConfigurationSession.DocumentTicket?,
    recoveryAfterCommit: Bool
  ) -> SettingsOutcomeAcceptance {
    if let records = outcome.backupRecords { backupHistory.finishLoading(records) }
    if let result = outcome.diagnostics {
      diagnostics = result
      return observeConfiguration(document: result.document, personal: outcome.personalSnapshot)
    }
    if recoveryAfterCommit {
      guard case .externalReplacement = outcome.personalEffect else { return .rejected }
      if case .observed = outcome.documentEffect, let userDirectory {
        return observeConfiguration(
          document: try? LinnetSettingsDocumentStore.snapshot(from: userDirectory),
          personal: outcome.personalSnapshot)
      }
      guard case .externalReplacement(let document) = outcome.documentEffect else { return .rejected }
      let previousDraft = configuration.personalDraft
      configuration = SettingsConfigurationSession(
        document: document, personal: outcome.personalSnapshot, servicesAvailable: dataServicesAvailable)
      if previousDraft == configuration.personalDraft { schedulePersonalValidation() }
      return configuration.canPersist ? .accepted : .rejected
    }

    let personalAcceptance = acceptPersonalEffect(outcome, ticket: personalTicket)
    guard personalAcceptance != .rejected else { return .rejected }
    let documentAcceptance = acceptDocumentEffect(outcome, ticket: documentTicket)
    guard documentAcceptance != .rejected else { return .rejected }
    return personalAcceptance == .conflict || documentAcceptance == .conflict
      ? .conflict : .accepted
  }

  private func observeConfiguration(
    document: LinnetSettingsDocumentStore.Snapshot?,
    personal: LinnetPersonalDataStore.Snapshot
  ) -> SettingsOutcomeAcceptance {
    guard let document else {
      configuration.markSourceUnreadable()
      return .rejected
    }
    return configuration.observeSources(
      document: document, personal: personal, servicesAvailable: dataServicesAvailable
    ) == .conflict ? .conflict : .accepted
  }

  func refreshBackups() {
    guard let backupsRoot else {
      backupHistory = .unavailable
      return
    }
    backupRefreshTask?.cancel()
    backupHistory.beginLoading()
    backupRefreshTask = Task { [weak self] in
      let work = Task.detached(priority: .utility) {
        Result { try LinnetBackupStore.listBackups(in: backupsRoot) }
      }
      let result = await withTaskCancellationHandler {
        await work.value
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled, let self else { return }
      switch result {
      case .success(let records):
        backupHistory.finishLoading(records)
      case .failure(let error):
        // An unreadable history is not evidence that no backups exist.
        backupHistory.failLoading()
        settingsModelLogger.error(
          "Backups could not be read: \(error.localizedDescription, privacy: .private)")
      }
      backupRefreshTask = nil
    }
  }

}

struct SettingsActiveOperation: Equatable {
  let kind: SettingsOperationKind
  var phase: SettingsOperationPhase
  var cancellationAvailable: Bool
  var cancellationRequested: Bool

  var cancellable: Bool { cancellationAvailable && !cancellationRequested }
}

enum SettingsLegacyImportState {
  case unavailable
  case checking
  case none
  case compatible(SettingsDataCoordinator.LegacyImportCandidate)
  case failed
}

enum SettingsLanguageDataUpdateTarget: Equatable {
  case currentEdition
  case completeOffline

  var presentationPack: SettingsPresentationPack {
    self == .completeOffline ? .longTailDictionaries : .languageData
  }
}
