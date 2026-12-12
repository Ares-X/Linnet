import AppKit
import os
import SwiftUI
import UniformTypeIdentifiers

private let settingsPresentationLogger = Logger(
  subsystem: Bundle.main.bundleIdentifier ?? "Linnet.Settings",
  category: "Presentation"
)

enum SettingsOutcomeAcceptance {
  case accepted, conflict, rejected
}

struct SettingsOperationAcceptanceContext {
  let personalTicket: SettingsConfigurationSession.PersonalTicket?
  let documentTicket: SettingsConfigurationSession.DocumentTicket?
  let recoveryAfterCommit: Bool
}

@MainActor
extension SettingsModel {
  func observeCurrentConfiguration() -> SettingsConfigurationSession.ObservationResult? {
    guard let userDirectory else { return nil }
    do {
      let personalSnapshot = try LinnetPersonalDataStore.snapshot(from: userDirectory)
      let documentSnapshot = try LinnetSettingsDocumentStore.snapshot(from: userDirectory)
      return configuration.observeSources(
        document: documentSnapshot, personal: personalSnapshot,
        servicesAvailable: dataServicesAvailable)
    } catch {
      configuration.markSourceUnreadable()
      settingsPresentationLogger.error(
        "Personal data could not be reloaded: \(error.localizedDescription, privacy: .private)"
      )
      return nil
    }
  }

  func presentStaleOperation() {
    switch observeCurrentConfiguration() {
    case .reloaded:
      status = .staleDataReloaded
    case .conflict:
      status = .configurationConflict
    default:
      status = .operationFailed(.invalidOperation)
    }
  }

  func presentationFailure(_ error: Error) -> SettingsPresentationFailure {
    if error is LinnetBackupStore.Failure { return .incrementalBackupFailed }
    guard let failure = error as? SettingsDataCoordinator.Failure else { return .unknown }
    return switch failure {
    case .unavailable: .unavailable
    case .invalidOperation: .invalidOperation
    case .staleRevision: .staleHostState
    case .unsafePath: .unsafePath
    case .requestFailed(let code): presentationFailure(code)
    case .appearanceRestoreFailed: .appearanceRecoveryFailed
    case .configurationRestoreFailed: .configurationRecoveryFailed
    case .timedOut: .timedOut
    case .cancelled: .unknown
    }
  }

  func acceptPersonalEffect(
    _ outcome: SettingsDataCoordinator.Outcome,
    ticket: SettingsConfigurationSession.PersonalTicket?
  ) -> SettingsOutcomeAcceptance {
    switch outcome.personalEffect {
    case .observed:
      return configuration.observePersonal(outcome.personalSnapshot) == .conflict
        ? .conflict : .accepted
    case .submittedDraft:
      guard let ticket else { return .rejected }
      return personalCommitAcceptance(
        outcome.personalSnapshot, kind: .submittedDraft, ticket: ticket)
    case .externalReplacement:
      guard let ticket else { return .rejected }
      return personalCommitAcceptance(
        outcome.personalSnapshot, kind: .externalReplacement, ticket: ticket)
    }
  }

  func personalCommitAcceptance(
    _ snapshot: LinnetPersonalDataStore.Snapshot,
    kind: SettingsConfigurationSession.CommitKind,
    ticket: SettingsConfigurationSession.PersonalTicket
  ) -> SettingsOutcomeAcceptance {
    switch configuration.acceptPersonalCommit(snapshot, kind: kind, ticket: ticket) {
    case .conflict: .conflict
    case .rejectedStaleTicket: .rejected
    case .accepted, .pendingEditsPreserved: .accepted
    }
  }

  func acceptDocumentEffect(
    _ outcome: SettingsDataCoordinator.Outcome,
    ticket: SettingsConfigurationSession.DocumentTicket?
  ) -> SettingsOutcomeAcceptance {
    switch outcome.documentEffect {
    case .observed:
      return .accepted
    case .submittedDraft(let snapshot), .externalReplacement(let snapshot):
      guard let ticket else { return .rejected }
      let kind: SettingsConfigurationSession.CommitKind
      if case .externalReplacement = outcome.documentEffect {
        kind = .externalReplacement
      } else {
        kind = .submittedDraft
      }
      switch configuration.acceptDocumentCommit(
        snapshot, kind: kind, ticket: ticket
      ) {
      case .conflict: return .conflict
      case .rejectedStaleTicket: return .rejected
      case .accepted, .pendingEditsPreserved: return .accepted
      }
    case .submittedAppearance:
      return .rejected
    }
  }

  private func presentationFailure(
    _ code: LinnetSettingsContract.RuntimeReplyCode
  ) -> SettingsPresentationFailure {
    return switch code {
    case .transactionBusy: .hostBusy
    case .appearanceDeployFailed: .deploymentFailed
    case .staleCandidate: .staleHostState
    case .learningSyncUnavailable: .cloudSyncUnavailable
    case .learningSyncFailed: .cloudSyncFailed
    default: .hostRejected
    }
  }

  var operationActive: Bool {
    activeOperation != nil || packDownloadActive || appearancePublishActive
      || updateChecker.activationInProgress
  }

  var migrationAvailable: Bool {
    if case .compatible = legacyImportState { return true }
    return false
  }

  var pendingChanges: Bool { configuration.pendingChanges }
  var canApplyChanges: Bool {
    configuration.canPersist && !personalValidationPending
      && personalValidation.isValid && !operationActive && pendingChanges
  }

  var displayedStatus: SettingsPresentationStatus {
    switch configuration.readiness {
    case .ready: status
    case .sourceUnreadable: .settingsLoadFailed
    case .servicesUnavailable: .operationFailed(.unavailable)
    }
  }

  var packDownloadActive: Bool { languageDataUpdateTarget != nil }
  var languageDataTransferActive: Bool {
    switch status {
    case .pack(_, .downloading), .pack(_, .downloadingCompletePack): true
    default: false
    }
  }
  func canImportPortable(_ candidate: SettingsDataCoordinator.PortableImportCandidate) -> Bool {
    configuration.canPersist || (dataServicesAvailable
      && configuration.readiness == .sourceUnreadable
      && configuration.documentBaseline != nil && !configuration.hasExternalConflict
      && candidate.archive.coversAllPersonalData)
  }

  var canRestoreBackup: Bool {
    dataServicesAvailable
      && (configuration.canPersist || configuration.readiness == .sourceUnreadable)
  }

  func saveBackupRetentionPolicy() {
    status = LinnetSettingsContract.setBackupRetentionPolicy(backupRetentionPolicy)
      ? .backupRetentionSaved
      : .hostUnavailable
  }

  func openDataFolder() {
    guard let directory = userDirectory else {
      status = .dataFolderUnavailable
      return
    }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      NSWorkspace.shared.open(directory)
    } catch {
      status = .dataFolderOpenFailed
    }
  }

  @discardableResult
  func addCustomWord() -> UUID {
    insertCustomWord(value: "", at: configuration.personalDraft.customWords.count)
  }

  func editCustomWord(value: String) {
    customWordToEdit = insertCustomWord(value: value, at: 0)
    selectedTab = 2
  }

  private func insertCustomWord(value: String, at index: Int) -> UUID {
    let row = LinnetPersonalData.CustomWord(value: value, code: "")
    configuration.personalDraft.customWords.insert(row, at: index)
    return row.id
  }

  func customWordBinding(
    _ row: LinnetPersonalData.CustomWord,
    at index: Int
  ) -> Binding<LinnetPersonalData.CustomWord> {
    Binding(
      get: {
        let rows = self.configuration.personalDraft.customWords
        guard rows.indices.contains(index), rows[index].id == row.id else { return row }
        return rows[index]
      },
      set: { updatedRow in
        guard self.configuration.personalDraft.customWords.indices.contains(index),
          self.configuration.personalDraft.customWords[index].id == row.id
        else { return }
        self.configuration.personalDraft.customWords[index] = updatedRow
      }
    )
  }

  func removeCustomWord(id wordID: UUID) {
    configuration.personalDraft.customWords.removeAll { $0.id == wordID }
  }

  @discardableResult
  func addDisabledWord() -> UUID {
    let row = LinnetPersonalData.DisabledWord(value: "")
    configuration.personalDraft.disabledWords.append(row)
    return row.identifier
  }

  func disabledWordBinding(
    _ row: LinnetPersonalData.DisabledWord,
    at index: Int
  ) -> Binding<LinnetPersonalData.DisabledWord> {
    Binding(
      get: {
        let rows = self.configuration.personalDraft.disabledWords
        guard rows.indices.contains(index), rows[index].identifier == row.identifier else {
          return row
        }
        return rows[index]
      },
      set: { updatedRow in
        guard self.configuration.personalDraft.disabledWords.indices.contains(index),
          self.configuration.personalDraft.disabledWords[index].identifier == row.identifier
        else { return }
        self.configuration.personalDraft.disabledWords[index] = updatedRow
      }
    )
  }

  func removeDisabledWord(id wordID: UUID) {
    configuration.personalDraft.disabledWords.removeAll { $0.identifier == wordID }
  }

  @discardableResult
  func addExpansion() -> UUID {
    let row = LinnetPersonalData.Expansion(value: "", trigger: "x;")
    configuration.personalDraft.expansions.append(row)
    return row.id
  }

  func expansionBinding(
    _ row: LinnetPersonalData.Expansion,
    at index: Int
  ) -> Binding<LinnetPersonalData.Expansion> {
    Binding(
      get: {
        let rows = self.configuration.personalDraft.expansions
        guard rows.indices.contains(index), rows[index].id == row.id else { return row }
        return rows[index]
      },
      set: { updatedRow in
        guard self.configuration.personalDraft.expansions.indices.contains(index),
          self.configuration.personalDraft.expansions[index].id == row.id
        else { return }
        self.configuration.personalDraft.expansions[index] = updatedRow
      }
    )
  }

  func removeExpansion(id expansionID: UUID) {
    configuration.personalDraft.expansions.removeAll { $0.id == expansionID }
  }

  func reloadExternalChanges() {
    guard configuration.resolveExternalConflictByReloading() else { return }
    status = .ready
  }

  func keepPendingDrafts() {
    guard configuration.resolveExternalConflictKeepingPending() else { return }
    status = .ready
  }

  func personalValidationMessage(locale: Locale) -> String? {
    guard let issue = personalValidation.firstIssue else { return nil }
    let chinese = locale.usesSimplifiedChineseSettingsCopy
    let location = personalValidationLocation(issue.location, chinese: chinese)
    let reason = switch issue.reason {
    case .missing: chinese ? "不能为空。" : "is required."
    case .invalid: chinese ? "格式无效。" : "has an invalid format."
    case .duplicate: chinese ? "与另一行重复。" : "duplicates another row."
    }
    return chinese ? "\(location)\(reason)" : "\(location) \(reason)"
  }

  private func personalValidationLocation(
    _ issue: LinnetPersonalDataValidation.Location,
    chinese: Bool
  ) -> String {
    switch issue {
    case .customWord(let wordID, let field):
      return customWordLocation(wordID: wordID, field: field, chinese: chinese)
    case .disabledWord(let wordID):
      let row = configuration.personalDraft.disabledWords.firstIndex {
        $0.identifier == wordID
      }.map { $0 + 1 }
      return chinese ? "禁用词第 \(row ?? 0) 行" : "Disabled word row \(row ?? 0)"
    case .expansion(let expansionID, let field):
      return expansionLocation(expansionID: expansionID, field: field, chinese: chinese)
    }
  }

  private func customWordLocation(
    wordID: UUID,
    field: LinnetPersonalDataValidation.CustomField,
    chinese: Bool
  ) -> String {
    let row = configuration.personalDraft.customWords.firstIndex {
      $0.id == wordID
    }.map { $0 + 1 }
    let fieldName = switch field {
    case .value: chinese ? "词条" : "value"
    case .code: chinese ? "编码" : "code"
    }
    return chinese
      ? "自定义词第 \(row ?? 0) 行的\(fieldName)"
      : "Custom word row \(row ?? 0) \(fieldName)"
  }

  private func expansionLocation(
    expansionID: UUID,
    field: LinnetPersonalDataValidation.ExpansionField,
    chinese: Bool
  ) -> String {
    let row = configuration.personalDraft.expansions.firstIndex {
      $0.id == expansionID
    }.map { $0 + 1 }
    let fieldName = switch field {
    case .value: chinese ? "展开内容" : "expansion"
    case .trigger: chinese ? "触发码" : "trigger"
    }
    return chinese
      ? "文本展开第 \(row ?? 0) 行的\(fieldName)"
      : "Text Expander row \(row ?? 0) \(fieldName)"
  }

  func legacyImportSummary(
    _ candidate: SettingsDataCoordinator.LegacyImportCandidate,
    locale: Locale
  ) -> String {
    let chinese = locale.usesSimplifiedChineseSettingsCopy
    let sourceNames = candidate.sources.map {
      switch $0 {
      case .hallelujah: "Hallelujah"
      case .rime: chinese ? "旧 Rime 用户词典" : "legacy Rime user dictionaries"
      }
    }.joined(separator: chinese ? "、" : ", ")
    if chinese {
      return "已验证来源：\(sourceNames)。将合并 \(candidate.substitutionCount) 条替换规则和 "
        + "\(candidate.recognizedLearningDictionaryCount) 个已识别学习词典；操作前会自动备份当前状态。"
    }
    return "Verified sources: \(sourceNames). This will merge \(candidate.substitutionCount) "
      + "substitutions and \(candidate.recognizedLearningDictionaryCount) recognized learning "
      + "dictionaries after backing up the current state."
  }

  func portableImportSummary(
    _ candidate: SettingsDataCoordinator.PortableImportCandidate,
    locale: Locale
  ) -> String {
    let chinese = locale.usesSimplifiedChineseSettingsCopy
    let createdAt = candidate.archive.createdAt.formatted(
      Date.FormatStyle(date: .long, time: .complete).locale(locale))
    let categories = candidate.categories.map { category in
      switch category {
      case .customWords: chinese ? "自定义词" : "Custom words"
      case .disabledWords: chinese ? "禁用词" : "Disabled words"
      case .textExpander: chinese ? "文本展开" : "Text Expander"
      case .chineseLearning: chinese ? "中文学习" : "Chinese learning"
      case .englishLearning: chinese ? "英文学习" : "English learning"
      }
    }.joined(separator: chinese ? "、" : ", ")
    if configuration.readiness == .sourceUnreadable {
      let summary = chinese
        ? "备份创建时间：\(createdAt)。包含：\(categories)（共 \(candidate.recordCount) 条记录）。"
        : "Backup created: \(createdAt). Includes \(categories) (\(candidate.recordCount) records). "
      guard candidate.archive.coversAllPersonalData else {
        return summary + (chinese
          ? "本机数据无法读取。请选择同时包含自定义词、禁用词和文本展开的备份。"
          : "Local data is unreadable. Choose a backup with custom words, disabled words and Text Expander.")
      }
      return summary + (chinese
        ? "恢复需要可读取的设置文件。将保留原始文件并替换所列类别，原始文件无法作为已验证备份恢复。"
        : "Recovery requires readable settings. Original files will be kept as unverified copies before replacing the listed categories.")
    }
    if chinese {
      return "备份创建时间：\(createdAt)。归档版本：应用 \(candidate.appVersion)，数据 \(candidate.dataVersion)。将替换："
        + "\(categories)（共 \(candidate.recordCount) 条记录）；其他类别保持不变，操作前会自动备份。"
    }
    return "Backup created: \(createdAt). Archive version: app \(candidate.appVersion), data \(candidate.dataVersion). "
      + "Replace \(categories) (\(candidate.recordCount) records); preserve all other categories "
      + "and back up the current state first."
  }

  var legacyImportCandidate: SettingsDataCoordinator.LegacyImportCandidate? {
    guard case .compatible(let candidate) = legacyImportState else { return nil }
    return candidate
  }

  func choosePortableImportSource(locale: Locale) -> URL? {
    guard !operationActive else { return nil }
    let panel = NSOpenPanel()
    panel.title = SettingsFilePanelTitle.portableImport.text(
      productName: productName, locale: locale)
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = [
      UTType(filenameExtension: LinnetBackupStore.portableExtension) ?? .data
    ]
    guard panel.runModal() == .OK else { return nil }
    return panel.url
  }

  func reveal(_ record: LinnetBackupStore.BackupRecord) {
    let target = FileManager.default.fileExists(atPath: record.backupDirectory.path)
      ? record.backupDirectory : record.transactionDirectory
    NSWorkspace.shared.activateFileViewerSelecting([target])
  }

  func copyDiagnostics() {
    guard let report = diagnostics?.redactedReport else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(report, forType: .string)
    status = .diagnosticsCopied
  }

  func saveDiagnostics(locale: Locale) {
    guard let report = diagnostics?.redactedReport else { return }
    let panel = NSSavePanel()
    panel.title = SettingsFilePanelTitle.diagnosticsExport.text(
      productName: productName, locale: locale)
    panel.nameFieldStringValue = "\(productName)-diagnostics.txt"
    panel.canCreateDirectories = true
    panel.allowedContentTypes = [.plainText]
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    do {
      try report.write(to: destination, atomically: true, encoding: .utf8)
      status = .diagnosticsSaved
    } catch {
      status = .diagnosticsSaveFailed
    }
  }

  func categorySelected(_ category: LinnetBackupStore.Category) -> Binding<Bool> {
    Binding(
      get: { self.exportCategories.contains(category) },
      set: { selected in
        if selected {
          self.exportCategories.insert(category)
        } else {
          self.exportCategories.remove(category)
        }
      }
    )
  }

}
