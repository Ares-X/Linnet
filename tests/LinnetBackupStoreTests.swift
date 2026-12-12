import CryptoKit
import Darwin
import Foundation

@main
struct LinnetBackupStoreTests {
  static func main() async {
    let root = LinnetTestScratch.directory.appending(
      path: "LinnetBackupStoreTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      try makeDirectory(root)
      try testUnchangedWriters(root: root)
      try testCloneIsolation(root: root)
      try testPortableCodec()
      try testLiteralPersonalBackup(root: root.appending(path: "literal-personal-backup"))
      try await testCloudRecoveryArchive(root: root.appending(path: "cloud-recovery", directoryHint: .isDirectory))
      try testForkedCloudRecovery(root: root.appending(path: "forked-cloud-recovery"))
      try testCloudRecoveryIntermediateCleanup(
        root: root.appending(path: "cloud-recovery-cleanup", directoryHint: .isDirectory))
      try testBackupHistory(root: root)
      try testLegacyV3Compatibility(root: root.appending(path: "legacy-v3", directoryHint: .isDirectory))
      try testSymlinkAndVersionGuards(root: root)
      try testRetention(root: root.appending(path: "retention", directoryHint: .isDirectory))
      try testLargeHistory(root: root.appending(path: "history-limit", directoryHint: .isDirectory))
      try await testCancelledHistory(root: root)
      try testRegularFileReader(
        root: root.appending(path: "bounded-reader", directoryHint: .isDirectory)
      )
      try testManualHistoryRecovery(
        root: root.appending(path: "manual-recovery", directoryHint: .isDirectory)
      )
      print("LinnetBackupStoreTests: PASS")
    } catch {
      fail("unexpected error: \(error)")
    }
  }

  @MainActor
  private static func testCancelledHistory(root: URL) async throws {
    let task = Task { @MainActor in
      try LinnetBackupStore.listBackups(in: root)
    }
    task.cancel()
    do {
      _ = try await task.value
      fail("a cancelled history scan returned a history")
    } catch is CancellationError {}
  }

  private static func testUnchangedWriters(root: URL) throws {
    let directory = root.appending(path: "unchanged", directoryHint: .isDirectory)
    try makeDirectory(directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    try LinnetPersonalDataStore.writePersonalFiles(.empty, to: directory)
    try LinnetPersonalDataStore.writeRuntimeSettings(.empty, to: directory)
    try LinnetSettingsDocumentStore.write(.default, to: directory)
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let before = files.map { file -> ino_t in
      var info = stat()
      guard lstat(file.path, &info) == 0 else { fail("unchanged-writer fixture is unavailable") }
      return info.st_ino
    }
    try LinnetPersonalDataStore.writePersonalFiles(.empty, to: directory)
    try LinnetPersonalDataStore.writeRuntimeSettings(.empty, to: directory)
    try LinnetSettingsDocumentStore.write(.default, to: directory)
    for (file, inode) in zip(files, before) {
      var info = stat()
      guard lstat(file.path, &info) == 0, info.st_ino == inode else {
        fail("unchanged writer replaced \(file.lastPathComponent), breaking its COW sharing")
      }
    }
  }

  private static func testCloneIsolation(root: URL) throws {
    let source = root.appending(path: "clone-source", directoryHint: .isDirectory)
    let older = root.appending(path: "clone-older", directoryHint: .isDirectory)
    let newer = root.appending(path: "clone-newer", directoryHint: .isDirectory)
    let restored = root.appending(path: "clone-restored", directoryHint: .isDirectory)
    let database = source.appending(path: "linnet_en.userdb", directoryHint: .isDirectory)
    for directory in [source, older, newer, restored, database] { try makeDirectory(directory) }
    defer {
      for directory in [source, older, newer, restored] { try? FileManager.default.removeItem(at: directory) }
    }
    let bytes = Data(repeating: 0xa7, count: 4 * 1024 * 1024)
    let original = database.appending(path: "000007.ldb")
    try bytes.write(to: original)
    let recovery = database.appending(path: "lost", directoryHint: .isDirectory)
    try makeDirectory(recovery)
    try Data("retired LevelDB recovery bytes".utf8).write(
      to: recovery.appending(path: "000006.log"))
    try LinnetBackupStore.cloneUserDictionaries(
      named: LinnetBackupStore.learningDirectories, from: source, to: older)
    guard !FileManager.default.fileExists(
      atPath: older.appending(path: "linnet_en.userdb/lost").path
    ) else { fail("LevelDB recovery quarantine leaked into the active learning snapshot") }
    try LinnetBackupStore.cloneUserDictionaries(
      named: LinnetBackupStore.learningDirectories, from: source, to: newer)
    let retained = newer.appending(path: "linnet_en.userdb/000007.ldb")
    var originalInfo = stat()
    var cloneInfo = stat()
    guard lstat(original.path, &originalInfo) == 0, lstat(retained.path, &cloneInfo) == 0,
      originalInfo.st_ino != cloneInfo.st_ino,
      originalInfo.st_size == cloneInfo.st_size
    else { fail("local snapshot shares a mutable inode or lost bytes") }
    let writer = try FileHandle(forWritingTo: original)
    try writer.seek(toOffset: 64)
    try writer.write(contentsOf: Data([0x19]))
    try writer.close()
    try FileManager.default.removeItem(at: older)
    try LinnetBackupStore.cloneUserDictionaries(
      named: LinnetBackupStore.learningDirectories, from: newer, to: restored)
    guard try Data(contentsOf: retained) == bytes,
      try Data(contentsOf: restored.appending(path: "linnet_en.userdb/000007.ldb")) == bytes,
      try Data(contentsOf: original) != bytes
    else { fail("snapshot isolation or independent restore depended on a previous backup") }
    let symlink = database.appending(path: "unsafe.ldb")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: original)
    expectFailure(.unsafeArtifact("unsafe.ldb")) {
      try LinnetBackupStore.cloneUserDictionaries(
        named: LinnetBackupStore.learningDirectories, from: source, to: restored)
    }
    try FileManager.default.removeItem(at: symlink)
    let foreign = database.appending(path: "foreign", directoryHint: .isDirectory)
    try makeDirectory(foreign)
    expectFailure(.unsafeArtifact("foreign")) {
      try LinnetBackupStore.cloneUserDictionaries(
        named: LinnetBackupStore.learningDirectories, from: source, to: restored)
    }
    try FileManager.default.removeItem(at: foreign)
    try FileManager.default.removeItem(at: recovery)
    try FileManager.default.createSymbolicLink(
      at: recovery,
      withDestinationURL: original
    )
    expectFailure(.unsafeArtifact("lost")) {
      try LinnetBackupStore.cloneUserDictionaries(
        named: LinnetBackupStore.learningDirectories, from: source, to: restored)
    }
  }

  private static func testCloudRecoveryArchive(root: URL) async throws {
    let fileManager = FileManager.default
    try makeDirectory(root)
    defer { try? fileManager.removeItem(at: root) }
    let first = try LinnetBackupStore.encodePortable(
      personalData: .init(
        customWords: [.init(value: "one", code: "one")], disabledWords: [], expansions: []),
      learning: [:], categories: [.customWords],
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      appVersion: "1.0.0", dataVersion: "2026.08.31")
    let baseline = try LinnetCloudRecoveryArchive.publish(portable: first, in: root)
    guard baseline.kind == LinnetCloudRecoveryArchive.Outcome.Kind.uploaded else {
      fail("first cloud recovery did not create its base")
    }
    let publishedRoot = LinnetCloudRecoveryArchive.root(in: root)
    let publishedBases = try fileManager.contentsOfDirectory(
      at: publishedRoot.appending(path: "bases"), includingPropertiesForKeys: nil)
    guard let publishedBase = publishedBases.first else {
      fail("first cloud recovery did not publish a base directory")
    }
    let publishedPayload = publishedBase.appending(path: "payload.linnet-data")
    try fileManager.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: publishedBase.path)
    try fileManager.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: publishedPayload.path)
    let fileProviderWorkspace = root.appending(
      path: "file-provider-inspect", directoryHint: .isDirectory)
    try makeDirectory(fileProviderWorkspace)
    guard let fileProviderMaterialized = try LinnetCloudRecoveryArchive.materialize(
      in: root, workspace: fileProviderWorkspace),
      try Data(contentsOf: fileProviderMaterialized) == first
    else {
      fail("FileProvider permission normalization invalidated cloud recovery")
    }
    let sameContentLater = try LinnetBackupStore.encodePortable(
      personalData: .init(
        customWords: [.init(value: "one", code: "one")], disabledWords: [], expansions: []),
      learning: [:], categories: [.customWords],
      createdAt: Date(timeIntervalSince1970: 1_800_000_000),
      appVersion: "1.0.0", dataVersion: "2026.08.31")
    let unchanged = try LinnetCloudRecoveryArchive.publish(
      portable: sameContentLater, in: root)
    guard unchanged.kind == LinnetCloudRecoveryArchive.Outcome.Kind.unchanged,
      unchanged.verifiedAt == baseline.verifiedAt else {
      fail("portable createdAt defeated cloud recovery no-op")
    }
    let changed = try LinnetBackupStore.encodePortable(
      personalData: .init(
        customWords: [.init(value: "two", code: "two")], disabledWords: [], expansions: []),
      learning: [:], categories: [.customWords],
      createdAt: Date(timeIntervalSince1970: 1_800_000_001),
      appVersion: "1.0.0", dataVersion: "2026.08.31")
    let update = try LinnetCloudRecoveryArchive.publish(portable: changed, in: root)
    guard update.kind == LinnetCloudRecoveryArchive.Outcome.Kind.uploaded else {
      fail("cloud recovery did not publish a delta")
    }
    let bases = try fileManager.contentsOfDirectory(
      at: LinnetCloudRecoveryArchive.root(in: root).appending(path: "bases"),
      includingPropertiesForKeys: nil)
    guard bases.count == 1 else { fail("ordinary cloud update wrote another full base") }
    let deltaFiles = try fileManager.contentsOfDirectory(
      at: LinnetCloudRecoveryArchive.root(in: root).appending(path: "deltas"),
      includingPropertiesForKeys: nil)
    guard let delta = deltaFiles.first else { fail("cloud recovery did not publish a delta object") }
    // A valid history must remain readable after the former 1024-delta limit.
    // Reuse a no-change batch so this checks history traversal, not 1025 writes.
    let headsDirectory = publishedRoot.appending(path: "heads")
    let newestHead = try fileManager.contentsOfDirectory(
      at: headsDirectory, includingPropertiesForKeys: nil)
      .sorted { $0.lastPathComponent > $1.lastPathComponent }[0]
    let originalHead = try Data(contentsOf: newestHead)
    var headDocument = try JSONSerialization.jsonObject(with: originalHead) as! [String: Any]
    let firstHead = try fileManager.contentsOfDirectory(
      at: headsDirectory, includingPropertiesForKeys: nil)
      .sorted { $0.lastPathComponent < $1.lastPathComponent }[0]
    let firstHeadDocument = try JSONSerialization.jsonObject(
      with: Data(contentsOf: firstHead)) as! [String: Any]
    let noChange = root.appending(path: "no-change.linnetdelta")
    try LinnetDirectoryDelta.build(base: publishedBase, target: publishedBase, output: noChange)
    let noChangeData = try Data(contentsOf: noChange)
    let noChangeHash = SHA256.hash(data: noChangeData).map { String(format: "%02x", $0) }.joined()
    let noChangeName = "no-change.linnetdelta"
    try fileManager.copyItem(at: noChange, to: publishedRoot.appending(path: "deltas/" + noChangeName))
    let step: [String: Any] = ["name": noChangeName, "sha256": noChangeHash,
      "targetDigest": firstHeadDocument["targetDigest"]!]
    let originalSteps = headDocument["deltas"] as! [[String: Any]]
    headDocument["deltas"] = Array(repeating: step, count: 1024) + originalSteps
    try JSONSerialization.data(withJSONObject: headDocument).write(to: newestHead)
    let longWorkspace = root.appending(path: "long-history")
    try makeDirectory(longWorkspace)
    guard let longResult = try LinnetCloudRecoveryArchive.materialize(
      in: root, workspace: longWorkspace), try Data(contentsOf: longResult) == changed else {
      fail("valid recovery history beyond 1024 steps was rejected")
    }
    let retainedGenerations = try fileManager.contentsOfDirectory(
      at: longResult.deletingLastPathComponent().deletingLastPathComponent(),
      includingPropertiesForKeys: nil)
    guard retainedGenerations == [longResult.deletingLastPathComponent()],
      try Data(contentsOf: publishedPayload) == first else {
      fail("long recovery retained consumed generations or changed the original base")
    }
    let cancelledWorkspace = root.appending(path: "cancelled-history")
    try makeDirectory(cancelledWorkspace)
    let cancelledReview = Task.detached {
      try LinnetCloudRecoveryArchive.materialize(in: root, workspace: cancelledWorkspace)
    }
    let cancellationDeadline = Date().addingTimeInterval(5)
    while try fileManager.contentsOfDirectory(
      at: cancelledWorkspace, includingPropertiesForKeys: nil).isEmpty,
      Date() < cancellationDeadline {
      try await Task.sleep(nanoseconds: 1_000_000)
    }
    cancelledReview.cancel()
    do {
      _ = try await cancelledReview.value
      fail("a cancelled recovery tried an older head or returned an archive")
    } catch is CancellationError {}
    guard try fileManager.contentsOfDirectory(
      at: cancelledWorkspace, includingPropertiesForKeys: nil).isEmpty,
      try Data(contentsOf: publishedPayload) == first else {
      fail("cancelled recovery retained workspace data or changed its cloud base")
    }
    try originalHead.write(to: newestHead)
    try fileManager.removeItem(at: longWorkspace)
    let direct = root.appending(path: "direct-delta", directoryHint: .isDirectory)
    try LinnetDirectoryDelta.apply(base: bases[0], delta: delta, output: direct)
    guard try Data(contentsOf: direct.appending(path: "payload.linnet-data")) == changed else {
      fail("published delta did not reconstruct the staged portable payload")
    }
    let inspect = root.appending(path: "inspect", directoryHint: .isDirectory)
    try makeDirectory(inspect)
    let materialized = try LinnetCloudRecoveryArchive.materialize(in: root, workspace: inspect)
    guard let materialized else { fail("cloud recovery chain did not materialize") }
    let reconstructed = try Data(contentsOf: materialized)
    guard reconstructed == changed else {
      let words = try LinnetBackupStore.decodePortable(reconstructed).personal
        .flatMap(\.rows).map(\.value).joined(separator: ",")
      fail("cloud recovery chain chose \(words), not the updated recovery payload")
    }
    let cloudRoot = LinnetCloudRecoveryArchive.root(in: root)
    let deltas = try fileManager.contentsOfDirectory(
      at: cloudRoot.appending(path: "deltas"), includingPropertiesForKeys: nil)
    for delta in deltas { try fileManager.removeItem(at: delta) }
    let fallbackWorkspace = root.appending(path: "fallback", directoryHint: .isDirectory)
    try makeDirectory(fallbackWorkspace)
    let fallback = try LinnetCloudRecoveryArchive.materialize(
      in: root, workspace: fallbackWorkspace)
    guard let fallback, try Data(contentsOf: fallback) == first else {
      fail("a broken latest chain blocked a valid older recovery head")
    }
    try fileManager.removeItem(at: cloudRoot.appending(path: "heads"))
    let repaired = try LinnetCloudRecoveryArchive.publish(portable: changed, in: root)
    guard repaired.kind == .uploaded,
      fileManager.fileExists(atPath: publishedBase.path) else {
      fail("unusable history blocked backup creation or removed previous objects")
    }
    let unchangedRepair = try LinnetCloudRecoveryArchive.publish(portable: changed, in: root)
    guard unchangedRepair.kind == .unchanged else {
      fail("unchanged recovery data created another baseline")
    }
    let heads = try fileManager.contentsOfDirectory(
      at: cloudRoot.appending(path: "heads"), includingPropertiesForKeys: nil)
      .sorted { $0.lastPathComponent > $1.lastPathComponent }
    guard let head = heads.first,
      let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: head)) as? [String: Any],
      let deltas = metadata["deltas"] as? [Any], deltas.isEmpty else {
      fail("recovery publication did not start a fresh baseline")
    }
  }

  private static func testForkedCloudRecovery(root: URL) throws {
    let fileManager = FileManager.default
    defer { try? fileManager.removeItem(at: root) }
    let firstMac = root.appending(path: "first")
    let secondMac = root.appending(path: "second")
    try makeDirectory(firstMac)
    try makeDirectory(secondMac)

    func archive(_ name: String) throws -> Data {
      try LinnetBackupStore.encodePortable(
        personalData: .init(
          customWords: [.init(value: name, code: name)], disabledWords: [], expansions: []),
        learning: [:], categories: [.customWords],
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        appVersion: "1.0.0", dataVersion: "fixture")
    }
    let base = try archive("base")
    let firstChanges = try archive("first")
    let secondChanges = try archive("second")
    _ = try LinnetCloudRecoveryArchive.publish(portable: base, in: firstMac)
    let firstRoot = LinnetCloudRecoveryArchive.root(in: firstMac)
    let secondRoot = LinnetCloudRecoveryArchive.root(in: secondMac)
    try fileManager.copyItem(at: firstRoot, to: secondRoot)

    // Each Mac appends independently while it still sees only the shared base.
    _ = try LinnetCloudRecoveryArchive.publish(portable: firstChanges, in: firstMac)
    _ = try LinnetCloudRecoveryArchive.publish(portable: secondChanges, in: secondMac)
    for name in ["heads", "deltas"] {
      let destination = firstRoot.appending(path: name)
      for file in try fileManager.contentsOfDirectory(
        at: secondRoot.appending(path: name), includingPropertiesForKeys: nil
      ) {
        let mergedObject = destination.appending(path: file.lastPathComponent)
        if !fileManager.fileExists(atPath: mergedObject.path) {
          try fileManager.copyItem(at: file, to: mergedObject)
        }
      }
    }

    let snapshots = try LinnetCloudRecoveryArchive.snapshots(in: firstMac)
    guard snapshots.count == 3 else {
      fail("the shared base and both independently uploaded heads did not survive")
    }
    let workspace = root.appending(path: "inspect")
    try makeDirectory(workspace)
    func selectedArchive(_ snapshot: LinnetCloudRecoveryArchive.Snapshot? = nil) throws -> Data {
      guard let file = try LinnetCloudRecoveryArchive.materialize(
        in: firstMac, workspace: workspace, snapshot: snapshot)
      else { fail("recovery choice did not materialize an archive") }
      return try Data(contentsOf: file)
    }
    let selected = try snapshots.map { try selectedArchive($0) }
    guard Set(selected) == [base, firstChanges, secondChanges],
      try selectedArchive() == selected[0]
    else {
      fail("explicit choice did not recover both branches or changed the latest default")
    }

    // An explicitly selected head becoming unavailable must not import another.
    let heads = firstRoot.appending(path: "heads")
    try fileManager.removeItem(at: heads.appending(path: snapshots[1].id))
    do {
      _ = try selectedArchive(snapshots[1])
      fail("a removed selection fell back to a different recovery snapshot")
    } catch LinnetCloudRecoveryArchive.Failure.invalid(_) {}
    guard try selectedArchive() == selected[0] else {
      fail("an unsuccessful explicit review changed the latest recovery")
    }
  }

  private static func testCloudRecoveryIntermediateCleanup(root: URL) throws {
    let fileManager = FileManager.default
    try makeDirectory(root)
    defer { try? fileManager.removeItem(at: root) }
    var payloads: [Data] = []
    for generation in 0...3 {
      let payload = try LinnetBackupStore.encodePortable(
        personalData: .init(
          customWords: [.init(value: "generation-\(generation)", code: "generation")],
          disabledWords: [], expansions: []),
        learning: [:], categories: [.customWords],
        createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(generation)),
        appVersion: "1.0.0", dataVersion: "2026.08.31")
      payloads.append(payload)
      _ = try LinnetCloudRecoveryArchive.publish(portable: payload, in: root)
    }
    let cloudRoot = LinnetCloudRecoveryArchive.root(in: root)
    let heads = try fileManager.contentsOfDirectory(
      at: cloudRoot.appending(path: "heads"), includingPropertiesForKeys: nil)
      .sorted { $0.lastPathComponent > $1.lastPathComponent }
    let original = try Data(contentsOf: heads[0])
    let newestHead = try JSONSerialization.jsonObject(with: original) as! [String: Any]
    let steps = newestHead["deltas"] as! [[String: Any]]
    // Keep the actual batches and their SHA-256 values intact. Select the
    // snapshot after editing, so selection identity cannot mask a bad digest.
    for alterMiddleStep in [true, false] {
      var modified = newestHead
      if alterMiddleStep {
        var deltas = steps
        deltas[1]["targetDigest"] = newestHead["baseDigest"]
        modified["deltas"] = deltas
      } else {
        modified["targetDigest"] = newestHead["baseDigest"]
      }
      try JSONSerialization.data(withJSONObject: modified).write(to: heads[0])
      guard let selection = try LinnetCloudRecoveryArchive.snapshots(in: root).first,
        selection.id == heads[0].lastPathComponent else { fail("wrong recovery head selected") }
      let review = root.appending(path: "review")
      try makeDirectory(review)
      do {
        _ = try LinnetCloudRecoveryArchive.materialize(in: root, workspace: review, snapshot: selection)
        fail("selected recovery accepted inconsistent target metadata")
      } catch LinnetCloudRecoveryArchive.Failure.invalid(let detail) {
        guard detail == (alterMiddleStep ? "delta target" : "head target") else {
          fail("unexpected target verification failure: \(detail)")
        }
      }
      guard let older = try LinnetCloudRecoveryArchive.materialize(in: root, workspace: review),
        try Data(contentsOf: older) == payloads[2] else {
        fail("invalid target metadata blocked the previous recovery")
      }
      try fileManager.removeItem(at: review)
    }
    try original.write(to: heads[0])
    let corruptDelta = cloudRoot.appending(path: "deltas/" + (steps[1]["name"] as! String))
    let corruptBytes = Data("corrupt middle delta".utf8)
    try corruptBytes.write(to: corruptDelta)
    var cloudBytes: [URL: Data] = [:]
    for case let file as URL in fileManager.enumerator(
      at: cloudRoot, includingPropertiesForKeys: [.isRegularFileKey])! {
      if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        cloudBytes[file] = try Data(contentsOf: file)
      }
    }
    let workspace = root.appending(path: "fallback", directoryHint: .isDirectory)
    try makeDirectory(workspace)
    guard let result = try LinnetCloudRecoveryArchive.materialize(
      in: root, workspace: workspace), try Data(contentsOf: result) == payloads[1] else {
      fail("corrupt middle delta blocked the last valid older head")
    }
    let candidates = try fileManager.contentsOfDirectory(
      at: workspace, includingPropertiesForKeys: nil)
    let generation = result.deletingLastPathComponent()
    guard candidates == [generation.deletingLastPathComponent()],
      try fileManager.contentsOfDirectory(
        at: candidates[0], includingPropertiesForKeys: nil) == [generation] else {
      fail("failed recovery candidates or consumed generations were retained")
    }
    for (file, bytes) in cloudBytes {
      guard try Data(contentsOf: file) == bytes else {
        fail("workspace cleanup changed cloud recovery objects or corruption evidence")
      }
    }
    let attributes = try fileManager.attributesOfItem(atPath: result.path)
    let directoryAttributes = try fileManager.attributesOfItem(atPath: generation.path)
    guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
      (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
      try LinnetBackupStore.decodePortable(Data(contentsOf: result)).categories == [.customWords] else {
      fail("recovery cleanup changed portable categories or private file permissions")
    }
  }

  private static func testLiteralPersonalBackup(root: URL) throws {
    try makeDirectory(root)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = LinnetPersonalData(
      customWords: [
        .init(value: "银行", code: "yinhang"),
        .init(value: "银航", code: "yinhang"),
        .init(value: "#标签", code: "tag"),
      ], disabledWords: [], expansions: [
        .init(value: "# TODO", trigger: "x;todo"),
        .init(value: "  Best regards, ", trigger: "x;br"),
      ])
    let revision = try LinnetPersonalDataStore.revision(for: original)
    let encoded = try LinnetBackupStore.encodePortable(
      personalData: original, learning: [:], categories: [.customWords, .textExpander],
      createdAt: Date(timeIntervalSince1970: 0), appVersion: "1", dataVersion: "1")
    let archive = try LinnetBackupStore.decodePortable(encoded)
    let replacement = try LinnetBackupStore.replacement(currentPersonalData: .empty, archive: archive)
    guard try LinnetPersonalDataStore.revision(for: replacement.personalData) == revision else {
      fail("portable backup changed literal personal text or same-code entries")
    }
    let source = root.appending(path: "source")
    let stable = root.appending(path: "stable")
    let restored = root.appending(path: "restored")
    for directory in [source, stable, restored] { try makeDirectory(directory) }
    try LinnetPersonalDataStore.writePersonalFiles(replacement.personalData, to: source)
    try LinnetPersonalDataStore.writeRuntimeSettings(replacement.personalData, to: source)
    let snapshot = try LinnetBackupStore.snapshotStable(from: source, to: stable)
    try LinnetBackupStore.copyStable(from: stable, to: restored)
    guard snapshot.revision == revision,
      try LinnetPersonalDataStore.snapshot(from: restored).revision == revision
    else { fail("stable backup restore changed literal personal content") }
  }

  private static func testPortableCodec() throws {
    let exportedPersonal = LinnetPersonalData(
      customWords: [.init(value: "Linnet", code: "rime duo")],
      disabledWords: ["exported-disabled"],
      expansions: [.init(value: "Exported expansion", trigger: "x;exported")]
    )
    let categories: Set<LinnetBackupStore.Category> = [
      .customWords,
      .englishLearning,
    ]
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    let learning = [
      "linnet_zh": "# export\n你好\tni hao\t5\n",
      "linnet_en": "# export\nhello\thello\t4\n",
    ]
    let encoded = try LinnetBackupStore.encodePortable(
      personalData: exportedPersonal,
      learning: learning,
      categories: categories,
      createdAt: timestamp,
      appVersion: "1.0.0",
      dataVersion: "2026.08.06"
    )
    let sameContentNewIDs = LinnetPersonalData(
      customWords: [.init(value: "Linnet", code: "rime duo")],
      disabledWords: ["exported-disabled"],
      expansions: [.init(value: "Exported expansion", trigger: "x;exported")]
    )
    let encodedAgain = try LinnetBackupStore.encodePortable(
      personalData: sameContentNewIDs,
      learning: learning,
      categories: categories,
      createdAt: timestamp,
      appVersion: "1.0.0",
      dataVersion: "2026.08.06"
    )
    guard encoded == encodedAgain else {
      fail("portable encoding depended on transient row identifiers")
    }
    guard let portableText = String(data: encoded, encoding: .utf8),
      !portableText.contains("exported-disabled"),
      !portableText.contains("Exported expansion")
    else {
      fail("portable encoding leaked unselected personal categories")
    }

    let archive = try LinnetBackupStore.decodePortable(encoded)
    let currentPersonal = LinnetPersonalData(
      customWords: [.init(value: "Old", code: "old")],
      disabledWords: ["keep-disabled"],
      expansions: [.init(value: "Keep expansion", trigger: "x;keep")]
    )
    let replacement = try LinnetBackupStore.replacement(
      currentPersonalData: currentPersonal,
      archive: archive
    )
    guard replacement.personalData.customWords.map(\.value) == ["Linnet"],
      replacement.personalData.disabledWords.map(\.value) == ["keep-disabled"],
      replacement.personalData.expansions.map(\.trigger) == ["x;keep"],
      replacement.learning["linnet_zh"] == nil,
      replacement.learning["linnet_en"] == learning["linnet_en"]
    else {
      fail("portable replacement did not leave unselected categories untouched")
    }
    let second = try LinnetBackupStore.replacement(
      currentPersonalData: replacement.personalData,
      archive: archive
    )
    guard
      try LinnetPersonalDataStore.revision(for: second.personalData)
        == LinnetPersonalDataStore.revision(for: replacement.personalData),
      second.learning == replacement.learning
    else {
      fail("portable replacement was not idempotent")
    }

    let clearedData = try LinnetBackupStore.encodePortable(
      personalData: .empty,
      learning: [:],
      categories: [.textExpander],
      createdAt: timestamp,
      appVersion: "1.0.0",
      dataVersion: "2026.08.06"
    )
    let cleared = try LinnetBackupStore.replacement(
      currentPersonalData: currentPersonal,
      archive: LinnetBackupStore.decodePortable(clearedData)
    )
    guard cleared.personalData.expansions.isEmpty,
      cleared.personalData.customWords.map(\.value) == ["Old"],
      cleared.personalData.disabledWords.map(\.value) == ["keep-disabled"]
    else {
      fail("an explicitly selected empty category did not replace current data")
    }

    guard let first = archive.personal.first else { fail("portable fixture has no payload") }
    let corrupt = LinnetBackupStore.PortableArchive(
      formatVersion: archive.formatVersion,
      createdAt: archive.createdAt,
      appVersion: archive.appVersion,
      dataVersion: archive.dataVersion,
      categories: archive.categories,
      personal: [
        .init(
          category: first.category,
          rowCount: first.rowCount,
          sha256: String(repeating: "0", count: 64),
          rows: first.rows
        )
      ],
      learning: archive.learning
    )
    expectFailure(.invalidHash("customWords")) {
      _ = try LinnetBackupStore.decodePortable(try encode(corrupt))
    }
    let invalidKeys: [(LinnetBackupStore.Category, String)] = [
      (.customWords, "rime duo\n"),
      (.textExpander, "x;Exported\r\n"),
    ]
    for (category, key) in invalidKeys {
      let rows = [LinnetBackupStore.PortableRow(value: "Linnet", key: key)]
      let malformed = LinnetBackupStore.PortableArchive(
        formatVersion: archive.formatVersion,
        createdAt: archive.createdAt,
        appVersion: archive.appVersion,
        dataVersion: archive.dataVersion,
        categories: [category],
        personal: [.init(
          category: category,
          rowCount: rows.count,
          sha256: LinnetBackupStore.sha256(try LinnetBackupStore.encoder().encode(rows)),
          rows: rows
        )],
        learning: []
      )
      expectFailure(.invalidDocument("personal data")) {
        _ = try LinnetBackupStore.decodePortable(try encode(malformed))
      }
    }
    let unsupported = LinnetBackupStore.PortableArchive(
      formatVersion: 99,
      createdAt: archive.createdAt,
      appVersion: archive.appVersion,
      dataVersion: archive.dataVersion,
      categories: archive.categories,
      personal: archive.personal,
      learning: archive.learning
    )
    expectFailure(.unsupportedVersion(99)) {
      _ = try LinnetBackupStore.decodePortable(try encode(unsupported))
    }
    let missingPayload = LinnetBackupStore.PortableArchive(
      formatVersion: archive.formatVersion,
      createdAt: archive.createdAt,
      appVersion: archive.appVersion,
      dataVersion: archive.dataVersion,
      categories: archive.categories + [.disabledWords],
      personal: archive.personal,
      learning: archive.learning
    )
    expectFailure(.invalidCategory("payload does not match selected categories")) {
      _ = try LinnetBackupStore.decodePortable(try encode(missingPayload))
    }
    guard let learningArtifact = archive.learning.first else {
      fail("portable fixture has no learning payload")
    }
    let wrongSchema = LinnetBackupStore.PortableArchive(
      formatVersion: archive.formatVersion,
      createdAt: archive.createdAt,
      appVersion: archive.appVersion,
      dataVersion: archive.dataVersion,
      categories: archive.categories,
      personal: archive.personal,
      learning: [
        .init(
          category: learningArtifact.category,
          schema: "unknown",
          rowCount: learningArtifact.rowCount,
          sha256: learningArtifact.sha256,
          contents: learningArtifact.contents
        )
      ]
    )
    expectFailure(.invalidCategory("unknown")) {
      _ = try LinnetBackupStore.decodePortable(try encode(wrongSchema))
    }
    let longLearning = String(repeating: "a", count: 17 * 1024 * 1024) + "\tcode\tc=1\n"
    let largeArchive = try LinnetBackupStore.encodePortable(
      personalData: .empty, learning: ["linnet_en": longLearning],
      categories: [.englishLearning], createdAt: timestamp,
      appVersion: "1.0.0", dataVersion: "fixture")
    guard try LinnetBackupStore.decodePortable(largeArchive).learning.first?.contents == longLearning else {
      fail("valid learning data still hits the former backup quota")
    }
  }

  private static func testBackupHistory(root: URL) throws {
    let verifiedTransaction = UUID()
    let verified = try makeBackup(
      root: root,
      transactionID: verifiedTransaction,
      customValue: "Verified"
    )
    let manifest = try commit(
      verified,
      transactionID: verifiedTransaction,
      operation: .applyPersonalData,
      createdAt: Date(timeIntervalSince1970: 200)
    )
    guard manifest.formatVersion == 4,
      manifest.artifacts.contains(where: { $0.path == "user-dictionaries/linnet_en.userdb/000001.ldb" && $0.rowCount == nil }),
      try LinnetBackupStore.verifyBackup(at: verified) == manifest
    else {
      fail("a newly written native manifest-v4 backup did not verify")
    }
    expectFailure(.backupAlreadyComplete) {
      _ = try commit(
        verified,
        transactionID: verifiedTransaction,
        operation: .applyPersonalData,
        createdAt: .now
      )
    }
    guard try LinnetBackupStore.verifyBackup(at: verified) == manifest else {
      fail("a duplicate commit changed an existing verified backup")
    }

    let incompleteTransaction = UUID()
    _ = try makeBackup(
      root: root,
      transactionID: incompleteTransaction,
      customValue: "Incomplete"
    )
    let emptyTransaction = UUID()
    try makeDirectory(
      root.appending(path: emptyTransaction.uuidString, directoryHint: .isDirectory)
    )

    let corruptTransaction = UUID()
    let corrupt = try makeBackup(
      root: root,
      transactionID: corruptTransaction,
      customValue: "Cloud"
    )
    _ = try commit(
      corrupt,
      transactionID: corruptTransaction,
      operation: .restore,
      createdAt: Date(timeIntervalSince1970: 100)
    )
    let customFile = corrupt.appending(
      path: "stable/\(LinnetPersonalDataStore.customWordsFile)"
    )
    let original = try String(contentsOf: customFile, encoding: .utf8)
    try original.replacingOccurrences(of: "Cloud", with: "Claud").write(
      to: customFile,
      atomically: true,
      encoding: .utf8
    )
    expectFailure(.invalidHash("stable/\(LinnetPersonalDataStore.customWordsFile)")) {
      _ = try LinnetBackupStore.verifyBackup(at: corrupt)
    }

    let history = try LinnetBackupStore.listBackups(in: root)
    guard history.count == 4,
      history.contains(where: {
        $0.transactionID == verifiedTransaction && isVerified($0.state)
      }),
      history.contains(where: {
        $0.transactionID == incompleteTransaction && $0.state == .incomplete
      }),
      history.contains(where: {
        $0.transactionID == emptyTransaction && $0.state == .incomplete
      }),
      history.contains(where: {
        $0.transactionID == corruptTransaction && isCorrupt($0.state)
      })
    else {
      fail("backup history did not preserve verified, incomplete, and corrupt states")
    }
  }

  private static func testSymlinkAndVersionGuards(root: URL) throws {
    let symlinkTransaction = UUID()
    let symlinkBackup = try makeBackup(
      root: root,
      transactionID: symlinkTransaction,
      customValue: "Symlink"
    )
    let custom = symlinkBackup.appending(
      path: "stable/\(LinnetPersonalDataStore.customWordsFile)"
    )
    let outside = root.appending(path: "outside.txt")
    try "outside".write(to: outside, atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(at: custom)
    try FileManager.default.createSymbolicLink(at: custom, withDestinationURL: outside)
    expectFailure(.unsafeArtifact(LinnetPersonalDataStore.customWordsFile)) {
      _ = try commit(
        symlinkBackup,
        transactionID: symlinkTransaction,
        operation: .clearLearning,
        createdAt: .now
      )
    }
    guard !FileManager.default.fileExists(
      atPath: root.appending(path: symlinkTransaction.uuidString).path
    ), try Data(contentsOf: outside) == Data("outside".utf8) else {
      fail("an unsafe-artifact commit did not remove only its own transaction")
    }

    let versionTransaction = UUID()
    let versionBackup = try makeBackup(
      root: root,
      transactionID: versionTransaction,
      customValue: "Version"
    )
    let manifest = try commit(
      versionBackup,
      transactionID: versionTransaction,
      operation: .importPortable,
      createdAt: .now
    )
    for unsupportedVersion in [2, 99] {
      let unsupported = LinnetBackupStore.BackupManifest(
        formatVersion: unsupportedVersion,
        complete: manifest.complete,
        backupID: manifest.backupID,
        transactionID: manifest.transactionID,
        operation: manifest.operation,
        createdAt: manifest.createdAt,
        appVersion: manifest.appVersion,
        dataVersion: manifest.dataVersion,
        personalRevision: manifest.personalRevision,
        artifacts: manifest.artifacts
      )
      try encode(unsupported).write(
        to: versionBackup.appending(path: "manifest.json"),
        options: .atomic
      )
      expectFailure(.unsupportedVersion(unsupportedVersion)) {
        _ = try LinnetBackupStore.verifyBackup(at: versionBackup)
      }
    }
  }

  private static func testRetention(root: URL) throws {
    try makeDirectory(root)
    var verifiedTransactions: [UUID] = []
    for index in 0..<13 {
      let transactionID = UUID()
      verifiedTransactions.append(transactionID)
      let backup = try makeBackup(
        root: root,
        transactionID: transactionID,
        customValue: "Retention \(index)"
      )
      _ = try commit(
        backup,
        transactionID: transactionID,
        operation: .applyPersonalData,
        createdAt: Date(timeIntervalSince1970: TimeInterval(index + 1))
      )
    }

    let incompleteTransaction = UUID()
    _ = try makeBackup(
      root: root,
      transactionID: incompleteTransaction,
      customValue: "Incomplete retention"
    )
    let corruptTransaction = UUID()
    let corruptBackup = try makeBackup(
      root: root,
      transactionID: corruptTransaction,
      customValue: "Corrupt retention"
    )
    _ = try commit(
      corruptBackup,
      transactionID: corruptTransaction,
      operation: .restore,
      createdAt: Date(timeIntervalSince1970: 100)
    )
    try "changed\n".write(
      to: corruptBackup.appending(
        path: "stable/\(LinnetPersonalDataStore.customWordsFile)"
      ),
      atomically: true,
      encoding: .utf8
    )

    let invalidLimit = UUID()
    let invalidLimitBackup = try makeBackup(
      root: root, transactionID: invalidLimit, customValue: "Invalid limit"
    )
    expectFailure(.invalidRetentionLimit) {
      _ = try commit(
        invalidLimitBackup,
        transactionID: invalidLimit,
        operation: .applyPersonalData,
        createdAt: .now,
        keepingMostRecent: 0
      )
    }
    guard !FileManager.default.fileExists(
      atPath: root.appending(path: invalidLimit.uuidString).path)
    else { fail("an invalid retention commit leaked its current transaction") }

    let current = UUID()
    let currentBackup = try makeBackup(
      root: root, transactionID: current, customValue: "Retention current"
    )
    _ = try commit(
      currentBackup,
      transactionID: current,
      operation: .applyPersonalData,
      createdAt: Date(timeIntervalSince1970: 200),
      keepingMostRecent: 10,
      preserving: [verifiedTransactions[0], verifiedTransactions[1]]
    )
    guard
      FileManager.default.fileExists(
        atPath: root.appending(path: verifiedTransactions[0].uuidString).path
      ),
      FileManager.default.fileExists(
        atPath: root.appending(path: verifiedTransactions[1].uuidString).path
      ),
      FileManager.default.fileExists(
        atPath: root.appending(path: incompleteTransaction.uuidString).path
      ),
      FileManager.default.fileExists(
        atPath: root.appending(path: corruptTransaction.uuidString).path
      ),
      FileManager.default.fileExists(atPath: root.appending(path: current.uuidString).path),
      verifiedTransactions[2...5].allSatisfy({
        !FileManager.default.fileExists(atPath: root.appending(path: $0.uuidString).path)
      })
    else {
      fail("commit retention deleted an invalid/protected record or kept an expired record")
    }

    let history = try LinnetBackupStore.listBackups(in: root)
    guard history.filter({ isVerified($0.state) }).count == 10,
      history.contains(where: {
        $0.transactionID == incompleteTransaction && $0.state == .incomplete
      }),
      history.contains(where: {
        $0.transactionID == corruptTransaction && isCorrupt($0.state)
      })
    else {
      fail("commit retention did not converge to ten verified backups")
    }
  }

  private static func testLargeHistory(root: URL) throws {
    try makeDirectory(root)
    for _ in 0...128 {
      try makeDirectory(
        root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
      )
    }
    guard try LinnetBackupStore.listBackups(in: root).count == 129 else {
      fail("backup listing still stops at the old history limit")
    }
  }

  private static func testRegularFileReader(root: URL) throws {
    try makeDirectory(root)
    let regular = root.appending(path: "regular.data")
    let payload = Data(repeating: 0x5a, count: 2 * 1024 * 1024 + 17)
    try payload.write(to: regular)
    guard try LinnetBackupStore.readRegularFile(regular) == payload else {
      fail("the bounded regular-file reader changed legal bytes")
    }

    let symlink = root.appending(path: "symlink.data")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: regular)
    expectFailure(.unsafeArtifact(symlink.lastPathComponent)) {
      _ = try LinnetBackupStore.readRegularFile(symlink)
    }
    try expectConcurrentSizeMutationRejected(
      file: root.appending(path: "grow.data"), grow: true)
    try expectConcurrentSizeMutationRejected(
      file: root.appending(path: "shrink.data"), grow: false)
  }

  private static func expectConcurrentSizeMutationRejected(file: URL, grow: Bool) throws {
    let initialBytes = 64 * 1024 * 1024
    FileManager.default.createFile(atPath: file.path, contents: nil)
    let initial = try FileHandle(forWritingTo: file)
    try initial.truncate(atOffset: UInt64(initialBytes))
    try initial.close()

    let descriptor = open(file.path, O_WRONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { fail("could not open the bounded-reader mutation probe") }
    let started = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      started.signal()
      for index in 0..<20_000 {
        let delta = index.isMultiple(of: 2) ? 0 : (grow ? 1 : -1)
        _ = ftruncate(descriptor, off_t(initialBytes + delta))
        usleep(10)
      }
      close(descriptor)
      finished.signal()
    }
    started.wait()
    var rejected = false
    do {
      _ = try LinnetBackupStore.readRegularFile(file)
    } catch is LinnetBackupStore.Failure {
      rejected = true
    }
    finished.wait()
    guard rejected else {
      fail("a file that \(grow ? "grew" : "shrank") during a bounded read was accepted")
    }
  }

  private static func testManualHistoryRecovery(root: URL) throws {
    try makeDirectory(root)

    let verifiedID = UUID()
    let verifiedBackup = try makeBackup(
      root: root, transactionID: verifiedID, customValue: "Verified"
    )
    _ = try commit(
      verifiedBackup,
      transactionID: verifiedID,
      operation: .applyPersonalData,
      createdAt: Date(timeIntervalSince1970: 1)
    )
    let incompleteID = UUID()
    let incompleteDirectory = root.appending(
      path: incompleteID.uuidString, directoryHint: .isDirectory)
    try makeDirectory(incompleteDirectory)
    let incompleteSentinel = incompleteDirectory.appending(path: "incomplete.txt")
    try Data("incomplete".utf8).write(to: incompleteSentinel)

    let initial = try LinnetBackupStore.listBackups(in: root)
    guard let verified = initial.first(where: { $0.transactionID == verifiedID }),
      let incomplete = initial.first(where: { $0.transactionID == incompleteID })
    else { fail("manual-recovery fixtures were not classified") }
    let verifiedManifest = try Data(
      contentsOf: verifiedBackup.appending(path: "manifest.json"))
    expectFailure(.backupAlreadyComplete) {
      try LinnetBackupStore.removeNonverifiedBackup(
        verified, in: root, preserving: [])
    }
    guard try Data(contentsOf: verifiedBackup.appending(path: "manifest.json"))
      == verifiedManifest
    else { fail("manual recovery changed a verified backup") }

    expectFailure(.unsafeArtifact(incompleteID.uuidString)) {
      try LinnetBackupStore.removeNonverifiedBackup(
        incomplete, in: root, preserving: [incompleteID])
    }
    guard try Data(contentsOf: incompleteSentinel) == Data("incomplete".utf8) else {
      fail("manual recovery changed a protected incomplete backup")
    }

    let nested = root.appending(path: "nested", directoryHint: .isDirectory)
      .appending(path: incompleteID.uuidString, directoryHint: .isDirectory)
    try makeDirectory(nested)
    let nestedSentinel = nested.appending(path: "nested.txt")
    try Data("nested".utf8).write(to: nestedSentinel)
    let forged = LinnetBackupStore.BackupRecord(
      transactionDirectory: nested,
      backupDirectory: nested.appending(path: "backup", directoryHint: .isDirectory),
      transactionID: incompleteID,
      state: .incomplete,
      transactionIdentity: incomplete.transactionIdentity
    )
    expectFailure(.unsafeArtifact(incompleteID.uuidString)) {
      try LinnetBackupStore.removeNonverifiedBackup(forged, in: root, preserving: [])
    }
    guard try Data(contentsOf: nestedSentinel) == Data("nested".utf8) else {
      fail("manual recovery accepted a non-direct-child path")
    }

    try LinnetBackupStore.removeNonverifiedBackup(incomplete, in: root, preserving: [])
    guard !FileManager.default.fileExists(atPath: incompleteDirectory.path),
      FileManager.default.fileExists(atPath: verifiedBackup.path)
    else { fail("manual recovery did not remove only the selected UUID") }

    let corruptID = UUID()
    let corruptBackup = try makeBackup(
      root: root, transactionID: corruptID, customValue: "Corrupt"
    )
    _ = try commit(
      corruptBackup,
      transactionID: corruptID,
      operation: .importPortable,
      createdAt: Date(timeIntervalSince1970: 1.5)
    )
    let corruptFile = corruptBackup.appending(
      path: "stable/\(LinnetPersonalDataStore.customWordsFile)")
    try Data("changed".utf8).write(to: corruptFile)
    guard let corrupt = try LinnetBackupStore.listBackups(in: root).first(where: {
      $0.transactionID == corruptID && isCorrupt($0.state)
    }) else { fail("invalid manual-recovery fixture was not classified") }
    try LinnetBackupStore.removeNonverifiedBackup(corrupt, in: root, preserving: [])
    guard !FileManager.default.fileExists(
      atPath: corruptBackup.deletingLastPathComponent().path),
      FileManager.default.fileExists(atPath: verifiedBackup.path)
    else { fail("manual recovery did not remove only the invalid UUID") }

    let staleID = UUID()
    let staleBackup = try makeBackup(root: root, transactionID: staleID, customValue: "Stale")
    guard let stale = try LinnetBackupStore.listBackups(in: root).first(where: {
      $0.transactionID == staleID
    }) else { fail("stale manual-recovery fixture was not listed") }
    _ = try commit(
      staleBackup,
      transactionID: staleID,
      operation: .restore,
      createdAt: Date(timeIntervalSince1970: 2)
    )
    expectFailure(.backupAlreadyComplete) {
      try LinnetBackupStore.removeNonverifiedBackup(stale, in: root, preserving: [])
    }
    guard FileManager.default.fileExists(atPath: staleBackup.path) else {
      fail("a stale record deleted a newly verified backup")
    }

    let replacedID = UUID()
    let replacedDirectory = root.appending(
      path: replacedID.uuidString, directoryHint: .isDirectory)
    try makeDirectory(replacedDirectory)
    guard let replaced = try LinnetBackupStore.listBackups(in: root).first(where: {
      $0.transactionID == replacedID
    }) else { fail("replacement fixture was not listed") }
    try FileManager.default.removeItem(at: replacedDirectory)
    try makeDirectory(replacedDirectory)
    let replacementSentinel = replacedDirectory.appending(path: "replacement.txt")
    try Data("replacement".utf8).write(to: replacementSentinel)
    expectFailure(.unsafeArtifact(replacedID.uuidString)) {
      try LinnetBackupStore.removeNonverifiedBackup(replaced, in: root, preserving: [])
    }
    guard try Data(contentsOf: replacementSentinel) == Data("replacement".utf8) else {
      fail("manual recovery accepted a concurrently replaced directory")
    }

    let outside = root.appending(path: "outside", directoryHint: .isDirectory)
    try makeDirectory(outside)
    let outsideSentinel = outside.appending(path: "outside.txt")
    try Data("outside".utf8).write(to: outsideSentinel)
    let linkedID = UUID()
    let linked = root.appending(path: linkedID.uuidString)
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
    guard let linkedRecord = try LinnetBackupStore.listBackups(in: root).first(where: {
      $0.transactionID == linkedID
    }) else { fail("symlink fixture was not listed") }
    expectFailure(.unsafeArtifact(linkedID.uuidString)) {
      try LinnetBackupStore.removeNonverifiedBackup(linkedRecord, in: root, preserving: [])
    }
    guard try Data(contentsOf: outsideSentinel) == Data("outside".utf8) else {
      fail("manual recovery followed a transaction symlink")
    }
  }

  private static func makeBackup(
    root: URL,
    transactionID: UUID,
    customValue: String,
    legacyTable: Bool = false
  ) throws -> URL {
    let transaction = root.appending(
      path: transactionID.uuidString,
      directoryHint: .isDirectory
    )
    let backup = transaction.appending(path: "backup", directoryHint: .isDirectory)
    let stable = backup.appending(path: "stable", directoryHint: .isDirectory)
    let learning = backup.appending(
      path: "user-dictionaries",
      directoryHint: .isDirectory
    )
    for directory in [transaction, backup, stable, learning] { try makeDirectory(directory) }
    let personal = LinnetPersonalData(
      customWords: [.init(value: customValue, code: "custom")],
      disabledWords: ["disabled"],
      expansions: [.init(value: "Expansion", trigger: "x;test")]
    )
    try LinnetPersonalDataStore.writePersonalFiles(personal, to: stable)
    try LinnetPersonalDataStore.writeRuntimeSettings(personal, to: stable)
    try LinnetSettingsDocumentStore.write(.default, to: stable)
    try "# user\n".write(
      to: stable.appending(path: "user.yaml"),
      atomically: true,
      encoding: .utf8
    )
    if legacyTable {
      try "# Rime user dictionary export\nhello\thello\t3\n".write(
        to: learning.appending(path: "linnet_en.txt"), atomically: true, encoding: .utf8)
    } else {
      let database = learning.appending(path: "linnet_en.userdb", directoryHint: .isDirectory)
      try makeDirectory(database)
      try Data([0, 0x91, 0xff, 0x0a]).write(to: database.appending(path: "000001.ldb"))
    }
    return backup
  }

  private static func testLegacyV3Compatibility(root: URL) throws {
    try makeDirectory(root)
    let transactionID = UUID()
    let backup = try makeBackup(root: root, transactionID: transactionID, customValue: "Legacy V3", legacyTable: true)
    let stable = backup.appending(path: "stable", directoryHint: .isDirectory)
    let manifest = LinnetBackupStore.BackupManifest(
      formatVersion: LinnetBackupStore.tableBackupFormatVersion,
      complete: true, backupID: UUID(), transactionID: transactionID,
      operation: .applyPersonalData, createdAt: Date(timeIntervalSince1970: 301),
      appVersion: "0.1.10", dataVersion: "fixture-v3",
      personalRevision: try LinnetPersonalDataStore.snapshot(from: stable).revision,
      artifacts: try LinnetBackupStore.collectBackupArtifacts(
        backup, formatVersion: LinnetBackupStore.tableBackupFormatVersion))
    try encode(manifest).write(to: backup.appending(path: "manifest.json"))
    guard try LinnetBackupStore.verifyBackup(at: backup) == manifest,
      manifest.artifacts.contains(where: { $0.path == "user-dictionaries/linnet_en.txt" && $0.rowCount == 1 })
    else { fail("a shipped v3 table backup cannot be verified") }
    let candidate = root.appending(path: "candidate", directoryHint: .isDirectory)
    try makeDirectory(candidate)
    try LinnetBackupStore.copyStable(from: stable, to: candidate)
    guard try LinnetPersonalDataStore.snapshot(from: candidate).revision == manifest.personalRevision else {
      fail("v3 stable restore changed the personal data")
    }
  }

  @discardableResult
  private static func commit(
    _ backup: URL,
    transactionID: UUID,
    operation: LinnetBackupStore.BackupOperation,
    createdAt: Date,
    keepingMostRecent: Int = 100,
    preserving: Set<UUID> = []
  ) throws -> LinnetBackupStore.BackupManifest {
    try LinnetBackupStore.commitBackup(.init(
      backupDirectory: backup,
      backupID: UUID(),
      transactionID: transactionID,
      operation: operation,
      createdAt: createdAt,
      appVersion: "1.0.0",
      dataVersion: "2026.08.06",
      transactionsRoot: backup.deletingLastPathComponent().deletingLastPathComponent(),
      maximumVerifiedBackups: keepingMostRecent,
      protectedTransactionIDs: preserving.union([transactionID])
    ))
  }

  private static func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
  }

  private static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }

  private static func expectFailure(
    _ expected: LinnetBackupStore.Failure,
    operation: () throws -> Void
  ) {
    do {
      try operation()
      fail("expected failure was not raised: \(expected)")
    } catch let error as LinnetBackupStore.Failure {
      guard error == expected else { fail("unexpected failure: \(error), expected: \(expected)") }
    } catch {
      fail("unexpected error type: \(error)")
    }
  }

  private static func isVerified(_ state: LinnetBackupStore.BackupState) -> Bool {
    if case .verified = state { return true }
    return false
  }

  private static func isCorrupt(_ state: LinnetBackupStore.BackupState) -> Bool {
    if case .corrupt = state { return true }
    return false
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("LinnetBackupStoreTests: FAIL: \(message)\n".utf8))
    exit(EXIT_FAILURE)
  }
}
