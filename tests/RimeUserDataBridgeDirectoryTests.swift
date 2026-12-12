import Darwin
import Foundation

@main
struct RimeUserDataBridgeDirectoryTests {
  static func main() throws {
    let root = LinnetTestScratch.directory.appending(
      path: "RimeUserDataBridgeDirectoryTests-\(UUID().uuidString)",
      directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try makeDirectory(root)
    let bridge = RimeUserDataBridge()
    let product = "LinnetDirectoryTests"

    let empty = root.appending(path: "empty", directoryHint: .isDirectory)
    try makeDirectory(empty)
    let preparedEmpty = try bridge.prepareLegacyDirectory(
      empty, shared: root, product: product)
    guard preparedEmpty.recognizedDictionaryCount == 0 else {
      fail("empty legacy directory reported importable dictionaries")
    }
    try RimeUserDataBridge.validatePreparedUserDirectory(preparedEmpty)

    let legal = root.appending(path: "legal", directoryHint: .isDirectory)
    try makeDirectory(legal)
    try seedDictionary("rime_ice", row: "你好\tni hao\t7", directory: legal, root: root)
    try seedDictionary("melt_eng", row: "hello\thello\t6", directory: legal, root: root)
    let preparedLegal = try bridge.prepareLegacyDirectory(
      legal, shared: root, product: product)
    guard preparedLegal.recognizedDictionaryCount == 2 else {
      fail("logical Rime dictionaries were not recognized through Levers")
    }
    try RimeUserDataBridge.validatePreparedUserDirectory(preparedLegal)

    let overflow = root.appending(path: "overflow", directoryHint: .isDirectory)
    try makeDirectory(overflow)
    for index in 0...512 {
      FileManager.default.createFile(
        atPath: overflow.appending(path: "entry-\(index)").path,
        contents: Data())
    }
    _ = try bridge.prepareLegacyDirectory(overflow, shared: root, product: product)

    let linked = root.appending(path: "linked", directoryHint: .isDirectory)
    try makeDirectory(linked)
    try FileManager.default.createSymbolicLink(
      at: linked.appending(path: "rime_ice.userdb"),
      withDestinationURL: legal.appending(path: "rime_ice.userdb"))
    expectFailure {
      _ = try bridge.prepareLegacyDirectory(linked, shared: root, product: product)
    }

    let replaced = root.appending(path: "replaced", directoryHint: .isDirectory)
    try makeDirectory(replaced)
    let preparedReplaced = try bridge.prepareLegacyDirectory(
      replaced, shared: root, product: product)
    try FileManager.default.removeItem(at: replaced)
    try makeDirectory(replaced)
    expectFailure {
      try RimeUserDataBridge.validatePreparedUserDirectory(preparedReplaced)
    }

    let baseline = LinnetPersonalData(
      customWords: [.init(value: "Linnet", code: "linnet")],
      disabledWords: ["teh"],
      expansions: [.init(value: "Address", trigger: "x;addr")]
    )
    var expansionOnly = baseline
    expansionOnly.expansions[0].value = "New address"
    guard RimeUserDataBridge.changedPersonalDictionaries(
      from: baseline, to: expansionOnly) == [.textExpander]
    else { fail("an expansion edit rebuilt an unrelated personal dictionary") }

    var customOnly = baseline
    customOnly.customWords[0].code = "lin net"
    guard RimeUserDataBridge.changedPersonalDictionaries(
      from: baseline, to: customOnly) == [.customWords]
    else { fail("a custom-word edit rebuilt an unrelated personal dictionary") }

    var settingsOnly = baseline
    settingsOnly.disabledWords[0].value = "the"
    guard RimeUserDataBridge.changedPersonalDictionaries(
      from: baseline, to: settingsOnly).isEmpty
    else { fail("a disabled-word edit rebuilt personal table dictionaries") }

    let personal = root.appending(path: "personal", directoryHint: .isDirectory)
    try makeDirectory(personal)
    try LinnetPersonalDataStore.writePersonalFiles(baseline, to: personal)
    try LinnetPersonalDataStore.writeRuntimeSettings(baseline, to: personal)
    try bridge.preparePersonalDictionaries(
      candidate: personal,
      shared: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appending(path: "data/linnet", directoryHint: .isDirectory),
      product: product,
      dictionaries: Set(RimeUserDataBridge.PersonalDictionary.allCases)
    )
    for dictionary in RimeUserDataBridge.PersonalDictionary.allCases {
      guard FileManager.default.fileExists(
        atPath: personal.appending(
          path: "\(dictionary.rawValue).userdb", directoryHint: .isDirectory
        ).path
      ) else {
        fail("preparing both personal tables omitted \(dictionary.rawValue)")
      }
    }
    try testPersonalTableEngine(in: root.appending(path: "table-engine"), bridge: bridge)
    print("RimeUserDataBridgeDirectoryTests: PASS")
  }

  private static func testPersonalTableEngine(in directory: URL, bridge: RimeUserDataBridge) throws {
    try makeDirectory(directory)
    let original = LinnetPersonalData(
      customWords: [
        .init(value: "银行", code: "yinhang"),
        .init(value: "银航", code: "yinhang"),
        .init(value: "#标签", code: "biaoqian"),
      ], disabledWords: [], expansions: [
        .init(value: "# TODO", trigger: "x;todo"),
        .init(value: "  A B ", trigger: "x;space"),
        .init(value: "Uppercase shortcut", trigger: "x;Key"),
        .init(value: "Lowercase shortcut", trigger: "x;key"),
        .init(value: "caf\u{00E9}", trigger: "x;cafe"),
      ])
    try LinnetPersonalDataStore.writePersonalFiles(original, to: directory)
    try """
      schema:
        schema_id: personal_table_test
        name: Personal Table Test
        version: '1'
      engine:
        processors: [speller, selector, express_editor]
        segmentors: [abc_segmentor]
        translators: [table_translator@custom_words, table_translator@text_expander]
      speller:
        alphabet: abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ;
        delimiter: " '"
      custom_words:
        dictionary: ''
        user_dict: linnet_custom_words
        db_class: stabledb
        enable_user_dict: true
        enable_completion: false
        enable_sentence: false
      text_expander:
        dictionary: ''
        user_dict: linnet_text_expander
        db_class: stabledb
        enable_user_dict: true
        enable_completion: false
        enable_sentence: false
      """.appending("\n").write(
        to: directory.appending(path: "personal_table_test.schema.yaml"),
        atomically: true, encoding: .utf8)
    try bridge.preparePersonalDictionaries(
      candidate: directory, shared: directory, product: "LinnetPersonalTableTests",
      dictionaries: Set(RimeUserDataBridge.PersonalDictionary.allCases))

    let decomposed = "cafe\u{0301}"
    var updated = try LinnetPersonalDataStore.snapshot(from: directory).data
    guard RimeUserDataBridge.changedPersonalDictionaries(from: original, to: updated).isEmpty
    else { fail("fresh row IDs caused a needless table rebuild") }
    updated.expansions[4].value = decomposed
    let changed = RimeUserDataBridge.changedPersonalDictionaries(from: original, to: updated)
    guard changed == [.textExpander],
      RimeUserDataBridge.changedPersonalDictionaries(from: updated, to: original) == changed
    else { fail("changed expansion bytes did not select just the expansion database") }
    try LinnetPersonalDataStore.writePersonalFiles(updated, to: directory)
    try bridge.preparePersonalDictionaries(
      candidate: directory, shared: directory, product: "LinnetPersonalTableTests",
      dictionaries: changed)

    let rime = rime_get_api_stdbool().pointee
    directory.path.withCString { path in
      var traits = RimeTraits()
      traits.data_size = Int32(MemoryLayout<RimeTraits>.size - MemoryLayout<Int32>.size)
      traits.shared_data_dir = path
      traits.user_data_dir = path
      traits.staging_dir = path
      traits.prebuilt_data_dir = path
      traits.min_log_level = 2
      rime.setup(&traits)
      rime.initialize(nil)
    }
    defer { rime.finalize() }
    guard let module = "levers_stdbool".withCString({ rime.find_module($0) }),
      let raw = module.pointee.get_api?()
    else { fail("native Levers API is unavailable") }
    let levers = UnsafeMutableRawPointer(raw).assumingMemoryBound(
      to: RimeLeversApi_stdbool.self).pointee
    for (name, expectedRows) in [("linnet_custom_words", 3), ("linnet_text_expander", 5)] {
      let output = directory.appending(path: "\(name)-export.txt")
      let rows = name.withCString { name in
        output.path.withCString { levers.export_user_dict(name, $0) }
      }
      guard rows == expectedRows else { fail("Levers lost personal rows for \(name): \(rows)") }
      let contents = try Data(contentsOf: output)
      let expected = name == "linnet_custom_words"
        ? ["银行\tyinhang\t", "银航\tyinhang\t", "#标签\tbiaoqian\t"]
        : [
          "# TODO\tx;todo\t", "  A B \tx;space\t",
          "Uppercase shortcut\tx;Key\t", "Lowercase shortcut\tx;key\t", "\(decomposed)\tx;cafe\t",
        ]
      guard expected.allSatisfy({ contents.range(of: Data($0.utf8)) != nil }) else {
        fail("Levers export changed personal text for \(name)")
      }
    }
    for (input, expected) in [
      ("yinhang", ["银行", "银航"]),
      ("biaoqian", ["#标签"]),
      ("x;todo", ["# TODO"]),
      ("x;space", ["  A B "]),
      ("x;Key", ["Uppercase shortcut"]),
      ("x;key", ["Lowercase shortcut"]),
      ("x;cafe", [decomposed]),
    ] {
      // Reopen for every selection to verify persistence and independent
      // sessions instead of relying on a previously built menu.
      for value in expected {
        let session = rime.create_session()
        guard session != 0,
          "personal_table_test".withCString({ rime.select_schema(session, $0) }),
          input.withCString({ rime.simulate_key_sequence(session, $0) })
        else { fail("could not open native personal-table input \(input)") }
        defer { _ = rime.destroy_session(session) }
        var context = RimeContext_stdbool()
        context.data_size = Int32(MemoryLayout<RimeContext_stdbool>.size - MemoryLayout<Int32>.size)
        guard rime.get_context(session, &context) else { fail("missing native table context") }
        let candidates = (0..<Int(context.menu.num_candidates)).compactMap { index in
          context.menu.candidates.map { String(cString: $0[index].text) }
        }
        _ = rime.free_context(&context)
        guard Set(expected).isSubset(of: Set(candidates)),
          let index = candidates.firstIndex(where: { $0.utf8.elementsEqual(value.utf8) }),
          rime.select_candidate(session, index), rime.commit_composition(session)
        else { fail("native table candidates did not preserve \(input): \(candidates)") }
        var commit = RimeCommit()
        commit.data_size = Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size)
        guard rime.get_commit(session, &commit) else { fail("native table did not commit") }
        let committed = String(cString: commit.text)
        _ = rime.free_commit(&commit)
        guard committed.utf8.elementsEqual(value.utf8) else { fail("native table changed commit bytes") }
      }
    }
  }

  private static func seedDictionary(
    _ name: String,
    row: String,
    directory: URL,
    root: URL
  ) throws {
    let source = root.appending(path: "seed-\(name).txt")
    try "# Rime user dictionary export\n\(row)\n".write(
      to: source,
      atomically: true,
      encoding: .utf8
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appending(path: "bin/rime_dict_manager")
    process.arguments = ["--import", name, source.path]
    process.currentDirectoryURL = directory
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      fail("could not seed logical Rime dictionary \(name)")
    }
  }

  private static func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  }

  private static func expectFailure(_ body: () throws -> Void) {
    do {
      try body()
      fail("unsafe user-dictionary directory was accepted")
    } catch is RimeUserDataBridge.Failure {
      return
    } catch {
      fail("unexpected failure: \(error)")
    }
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(
      Data("RimeUserDataBridgeDirectoryTests: FAIL: \(message)\n".utf8))
    _Exit(EXIT_FAILURE)
  }
}
