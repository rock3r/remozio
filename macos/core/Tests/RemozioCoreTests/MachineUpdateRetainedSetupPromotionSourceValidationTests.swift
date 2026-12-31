import Darwin
import Foundation
import XCTest

@testable import RemozioCore

struct RetainedPromotionSourceValidationFixture {
  let completion: MachineUpdateRetainedSetupCompletionSnapshot
  let candidate: SignedReleaseEvidence
  let material: RuntimePreparationMaterial
  let plan: RuntimeRetainedSetupActivationPlan
  let publication: RuntimeRetainedSetupCompletionPublication
  let files: [String: RuntimePublishedArtifactValidation.Artifact]
  let boundary: () throws -> AuthorityJournal.MachineUpdatePolicyBoundary
  let verifyCurrent: () throws -> Void
}

final class MachineUpdateRetainedSetupPromotionSourceValidationTests: XCTestCase {
  private typealias Validation = MachineUpdateRetainedSetupPromotionSourceValidation
  private typealias Boundary = Validation.Boundary
  private typealias Completion = Validation.Snapshot
  private typealias Record = MachineUpdateRetainedSetupCompletionIntentRecord
  private typealias Publication = RuntimeRetainedSetupCompletionPublication
  private enum PairReadFailure: Error, Equatable { case unavailable }

  // Only immutable data survives fixture teardown. The plan's backing storage is immutable and Sendable.
  private struct Operands: @unchecked Sendable {
    let completion: Completion
    let candidate: SignedReleaseEvidence
    let material: RuntimePreparationMaterial
    let plan: RuntimeRetainedSetupActivationPlan
    let publicationBytes: Data
    let files: [String: Validation.Artifact]
    let pair: Boundary
    let materialPath: String

    init(_ fixture: RetainedPromotionSourceValidationFixture) throws {
      completion = fixture.completion
      candidate = fixture.candidate
      material = fixture.material
      plan = fixture.plan
      publicationBytes = try fixture.publication.encoded
      files = fixture.files
      pair = try fixture.boundary()
      let paths = try RuntimePreparationPaths(accountID: plan.accountID)
      materialPath =
        paths.privateDirectory + "/" + AdministrativeSetupPublication.File.runtimeRecord.name
    }

    func snapshot(_ intent: Record?) throws -> Completion {
      try .init(activation: completion.activation, intent: intent, candidate: candidate)
    }

    func startupPair() throws -> Boundary {
      let startup = completion.activation.intent
      let policy = try XCTUnwrap(startup.committedPolicy).snapshot()
      let checkpoint = try ContinuityCheckpoint.decode(XCTUnwrap(startup.committedCheckpoint))
      let boundary = Boundary(
        macID: pair.macID, accountID: pair.accountID, policy: policy, checkpoint: checkpoint)
      try completion.activation.requirePair(boundary)
      return boundary
    }

    func preparedRecord(source: Boundary) throws -> Record {
      let recorded = try XCTUnwrap(completion.intent)
      return try .init(
        snapshot: completion.activation, source: source, candidate: candidate, id: recorded.id)
    }

    func writingSnapshot(source: Boundary) throws -> Completion {
      try snapshot(preparedRecord(source: source).preparingWrite(expected: source))
    }

    func capture(
      readPolicyBoundary: () throws -> Boundary, verifyCurrent: Validation.Verify = {},
      read: (Validation.Artifact) throws -> Data
    ) throws -> Publication {
      try Validation.capture(
        expected: completion, material: material, candidate: candidate,
        readPolicyBoundary: readPolicyBoundary, verifyCurrent: verifyCurrent, read: read)
    }

    func read(_ artifact: Validation.Artifact) throws -> Data {
      let source = try XCTUnwrap(files[artifact.path], artifact.path)
      XCTAssertEqual(source.access, artifact.access, artifact.path)
      return source.bytes
    }
  }

  private static let operands = Result { () throws -> Operands in
    var operands: Operands?
    try MachineUpdateReplacementTests.withRetainedPromotionSourceValidationFixture { fixture in
      try fixture.verifyCurrent()
      operands = try Operands(fixture)
    }
    return try XCTUnwrap(operands)
  }

  func testOwnedCapturePinsTheActualPairAndAllSourceBytes() throws {
    try MachineUpdateReplacementTests.withRetainedPromotionSourceValidationFixture { fixture in
      let before = try fixture.boundary()
      var reads: [String] = []
      let publication = try Validation.capture(
        expected: fixture.completion, material: fixture.material,
        candidate: fixture.candidate, readPolicyBoundary: fixture.boundary,
        verifyCurrent: fixture.verifyCurrent,
        read: { artifact in
          reads.append(artifact.path)
          let source = try XCTUnwrap(fixture.files[artifact.path], artifact.path)
          XCTAssertEqual(source.access, artifact.access, artifact.path)
          return source.bytes
        })
      XCTAssertEqual(try publication.encoded, try fixture.publication.encoded)
      XCTAssertEqual(try fixture.boundary(), before)
      try fixture.verifyCurrent()
      XCTAssertEqual(reads.count, 33)
      XCTAssertEqual(Set(reads), Set(fixture.files.keys))
      for artifact in try Validation.activationArtifacts(fixture.plan) {
        XCTAssertEqual(reads.filter { $0 == artifact.path }.count, 2, artifact.path)
      }
    }
  }

  func testCompletionRuntimePinsAnotherValidRecoveredGlobalRevisionAtEveryRead() throws {
    let f = try Self.operands.get()
    let writing = try f.writingSnapshot(source: f.startupPair())
    let revised = Boundary(
      macID: f.pair.macID, accountID: f.pair.accountID,
      policy: .init(
        revision: UUID(), policy: f.pair.policy.policy, roleRevisions: f.pair.policy.roleRevisions),
      checkpoint: f.pair.checkpoint)
    XCTAssertNotEqual(revised, f.pair)
    XCTAssertEqual(try Validation.kind(writing.classifyPair(f.pair)), .receiptPending)
    XCTAssertEqual(try Validation.kind(writing.classifyPair(revised)), .receiptPending)

    func validate(readPair: () throws -> Boundary, read: (Validation.Artifact) throws -> Data)
      throws
    {
      try writing.activation.validateCompletionRuntime(
        plan: f.plan, material: f.material, completion: writing,
        readPolicyBoundary: readPair, candidate: f.candidate, verifyCurrent: {}, read: read)
    }
    var successfulReads = 0
    try validate(
      readPair: { f.pair },
      read: { artifact in
        successfulReads += 1
        return try f.read(artifact)
      })
    XCTAssertEqual(successfulReads, 11)
    for position in 1...11 {
      var reads = 0
      XCTAssertThrowsError(
        try validate(
          readPair: { reads >= position ? revised : f.pair },
          read: { artifact in
            reads += 1
            return try f.read(artifact)
          }), "read \(position)"
      ) { XCTAssertEqual($0 as? PreparationStoreError, .staleRevision, "read \(position)") }
      XCTAssertEqual(reads, position)
    }
  }

  func testPairFenceRejectsRoleRevisionAndCheckpointChanges() throws {
    let f = try Self.operands.get()
    let source = try f.startupPair()
    let writing = try f.writingSnapshot(source: source)
    var roleRevisions = f.pair.policy.roleRevisions
    let changedRole = try XCTUnwrap(
      source.policy.policy.entries.map(\.role).first {
        source.policy.roleRevisions[$0] != f.pair.policy.roleRevisions[$0]
      })
    roleRevisions[changedRole] = UUID()
    let revised = Boundary(
      macID: f.pair.macID, accountID: f.pair.accountID,
      policy: .init(
        revision: f.pair.policy.revision, policy: f.pair.policy.policy, roleRevisions: roleRevisions
      ),
      checkpoint: f.pair.checkpoint)
    XCTAssertEqual(try Validation.kind(writing.classifyPair(revised)), .receiptPending)

    let originalCheckpoint = f.pair.checkpoint
    let checkpoint = try ContinuityCheckpoint(
      generation: originalCheckpoint.generation,
      authorityDigest: originalCheckpoint.authorityDigest,
      ledgerDigest: changedBytes(originalCheckpoint.ledgerDigest),
      journalEpoch: originalCheckpoint.journalEpoch, journalHead: originalCheckpoint.journalHead,
      authorityGeneration: originalCheckpoint.authorityGeneration)
    XCTAssertEqual(try ContinuityCheckpoint.decode(checkpoint.bytes), checkpoint)
    let updatedCheckpoint = Boundary(
      macID: f.pair.macID, accountID: f.pair.accountID, policy: f.pair.policy,
      checkpoint: checkpoint)
    for substituted in [revised, updatedCheckpoint] {
      assertFenceRejectsChange(writing, original: f.pair, substituted: substituted)
    }
  }

  func testWritingPairCannotChangeItsValidClassificationDuringTheScope() throws {
    let f = try Self.operands.get()
    let startup = try f.startupPair()
    let writing = try f.writingSnapshot(source: startup)
    XCTAssertEqual(try Validation.kind(writing.classifyPair(f.pair)), .receiptPending)
    XCTAssertEqual(try Validation.kind(writing.classifyPair(startup)), .startup)
    assertFenceRejectsChange(writing, original: f.pair, substituted: startup)
  }

  private func assertFenceRejectsChange(
    _ writing: Completion, original: Boundary, substituted: Boundary,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertNotEqual(original, substituted, file: file, line: line)
    var pair = original
    var verifiedOriginal = false
    XCTAssertThrowsError(
      try Validation.withPinnedPair(
        completion: writing, readPolicyBoundary: { pair },
        verifyCurrent: {}
      ) { pinned, kind, current in
        XCTAssertEqual(pinned, original, file: file, line: line)
        XCTAssertEqual(kind, .receiptPending, file: file, line: line)
        try current()
        verifiedOriginal = true
        pair = substituted
        try current()
        XCTFail(
          "The first fence after substitution accepted the changed pair", file: file, line: line)
      }, file: file, line: line
    ) {
      XCTAssertEqual($0 as? PreparationStoreError, .staleRevision, file: file, line: line)
    }
    XCTAssertTrue(verifiedOriginal, file: file, line: line)
  }

  func testRegeneratedProposalRevisionsDoNotChangeThePinnedPairKind() throws {
    let f = try Self.operands.get()
    let writing = try f.writingSnapshot(source: f.startupPair())
    guard case .completionReceiptPending(let first) = try writing.classifyPair(f.pair),
      case .completionReceiptPending(let second) = try writing.classifyPair(f.pair)
    else {
      return XCTFail("Expected two recovered receipt proposals")
    }
    XCTAssertNotEqual(first.revision, second.revision)
    XCTAssertEqual(first.committedPolicy, second.committedPolicy)
    XCTAssertEqual(first.committedCheckpoint, second.committedCheckpoint)
    let escaped = try Validation.withPinnedPair(
      completion: writing, readPolicyBoundary: { f.pair },
      verifyCurrent: {},
      perform: { pinned, kind, current in
        XCTAssertEqual(pinned, f.pair)
        XCTAssertEqual(kind, .receiptPending)
        try current()
        try current()
        return current
      })
    XCTAssertThrowsError(try escaped()) { XCTAssertEqual($0 as? JournalLeaseError, .invalidated) }
  }

  func testOriginalHostAndBothJobManifestsRejectChangesAfterAValidRead() throws {
    let f = try Self.operands.get()
    let paths = try Validation.activationArtifacts(f.plan).map(\.path)
    try assertChangedSecondReadsFail(f, paths: paths)
  }

  func testRuntimeClientsAndMaterialRejectChangesAfterAValidRead() throws {
    let f = try Self.operands.get()
    let originals = Set(try Validation.activationArtifacts(f.plan).map(\.path))
    let paths = Set(f.files.keys).subtracting(originals)
    let owner = f.completion.activation.runtime.preparation.ownerUID
    let clients: [AdministrativeSetupPublication.File] = [
      .presenceClient(ownerUID: owner), .pairingClient(ownerUID: owner),
      .frontendClient(ownerUID: owner),
    ]
    XCTAssertTrue(paths.contains(f.materialPath))
    for client in clients {
      XCTAssertTrue(paths.contains(RuntimePreparationPaths.sharedDirectory + "/" + client.name))
    }
    try assertChangedSecondReadsFail(f, paths: paths.sorted())
  }

  private func assertChangedSecondReadsFail(
    _ f: Operands, paths: [String],
    file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let control = try f.capture(readPolicyBoundary: { f.pair }, read: f.read)
    XCTAssertEqual(try control.encoded, f.publicationBytes, file: file, line: line)
    for path in paths {
      var targetReads = 0
      XCTAssertThrowsError(
        try f.capture(
          readPolicyBoundary: { f.pair },
          read: { artifact in
            let bytes = try f.read(artifact)
            guard artifact.path == path else { return bytes }
            targetReads += 1
            return targetReads == 2 ? try changedBytes(bytes) : bytes
          }), path, file: file, line: line
      ) {
        XCTAssertEqual(
          $0 as? AdministrativeSetupPublicationError, .conflictingConfiguration, path,
          file: file, line: line)
      }
      XCTAssertEqual(targetReads, 2, path, file: file, line: line)
    }
  }

  private func changedBytes(_ bytes: Data) throws -> Data {
    var changed = bytes
    let first = try XCTUnwrap(changed.indices.first)
    changed[first] ^= 0x80
    return changed
  }

  func testMaterialMustMatchBeforeAnyClientRead() throws {
    let f = try Self.operands.get()
    var reads: [String] = []
    XCTAssertThrowsError(
      try f.capture(
        readPolicyBoundary: { f.pair },
        read: { artifact in
          reads.append(artifact.path)
          return try changedBytes(f.read(artifact))
        })
    ) { XCTAssertEqual($0 as? RuntimePreparationError, .conflictingMaterial) }
    XCTAssertEqual(reads, [f.materialPath])
  }

  func testAValidChangedCompletionRowIsRejectedAfterEverySourceRead() throws {
    let f = try Self.operands.get()
    let recorded = try XCTUnwrap(f.completion.intent)
    var fields = try XCTUnwrap(
      JSONSerialization.jsonObject(with: recorded.encoded) as? [String: Any])
    fields["revision"] = UUID().uuidString
    let changed = try Record.decode(
      JSONSerialization.data(
        withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]))
    XCTAssertNotEqual(changed.revision, recorded.revision)
    let replacement = try f.snapshot(changed)
    XCTAssertEqual(try f.completion.classifyPair(f.pair), .completionRecorded(recorded))
    XCTAssertEqual(try replacement.classifyPair(f.pair), .completionRecorded(changed))

    for position in 1...33 {
      var reads = 0
      XCTAssertThrowsError(
        try f.capture(
          readPolicyBoundary: {
            XCTAssertLessThan(
              reads, position, "pair read after completion row changed at source read \(position)")
            return f.pair
          },
          verifyCurrent: {
            if reads >= position { try f.completion.requireSame(as: replacement) }
          },
          read: { artifact in
            reads += 1
            return try f.read(artifact)
          }), "read \(position)"
      ) { XCTAssertEqual($0 as? PreparationStoreError, .staleRevision, "read \(position)") }
      XCTAssertEqual(reads, position)
    }
  }

  func testUnrecordedCompletionIsRejectedBeforeReadingThePair() throws {
    let f = try Self.operands.get()
    let source = try f.startupPair()
    let prepared = try f.preparedRecord(source: source)
    let writing = try prepared.preparingWrite(expected: source)
    for intent in [nil, prepared, writing] as [Record?] {
      let completion = try f.snapshot(intent)
      var pairReads = 0
      var fileReads = 0
      XCTAssertThrowsError(
        try Validation.capture(
          expected: completion, material: f.material, candidate: f.candidate,
          readPolicyBoundary: {
            pairReads += 1
            return f.pair
          }, verifyCurrent: {},
          read: { artifact in
            fileReads += 1
            return try f.read(artifact)
          })
      ) { XCTAssertEqual($0 as? RuntimeActivationError, .incomplete) }
      XCTAssertEqual(pairReads, 0)
      XCTAssertEqual(fileReads, 0)
    }
  }

  func testPairReadFailureCannotReachTheFiles() throws {
    let f = try Self.operands.get()
    var fileReads = 0
    XCTAssertThrowsError(
      try f.capture(
        readPolicyBoundary: { throw PairReadFailure.unavailable },
        read: { artifact in
          fileReads += 1
          return try f.read(artifact)
        })
    ) { XCTAssertEqual($0 as? PairReadFailure, .unavailable) }
    XCTAssertEqual(fileReads, 0)
  }

  func testPairFailureAfterAReadCannotReturnPublication() throws {
    let f = try Self.operands.get()
    var reads: [String] = []
    var publication: Publication?
    func capture() throws {
      publication = try f.capture(
        readPolicyBoundary: {
          guard reads.isEmpty else { throw PairReadFailure.unavailable }
          return f.pair
        },
        read: { artifact in
          let bytes = try f.read(artifact)
          reads.append(artifact.path)
          return bytes
        })
    }
    XCTAssertThrowsError(try capture()) { XCTAssertEqual($0 as? PairReadFailure, .unavailable) }
    XCTAssertEqual(reads, [f.materialPath])
    XCTAssertNil(publication)
  }

  func testActivationArtifactsKeepTheExactOriginalHostAndTwoCheckedJobs() throws {
    let f = try Self.operands.get()
    let jobs = [f.plan.authorityJob, f.plan.transportJob]
    let paths = try RuntimePreparationPaths(accountID: f.plan.accountID)
    let artifacts = try Validation.activationArtifacts(f.plan)
    XCTAssertEqual(
      artifacts.map(\.path), [paths.privateDirectory + "/command-host.cbor"] + jobs.map(\.path))
    XCTAssertEqual(artifacts.map(\.access), [.privateRoot, .publicRoot, .publicRoot])
    XCTAssertEqual(artifacts.map(\.bytes), [f.plan.host.canonicalBytes] + jobs.map(\.bytes))
    for artifact in artifacts {
      XCTAssertEqual(try f.read(artifact), artifact.bytes, artifact.path)
    }

    let root = URL(fileURLWithPath: "/private/tmp/remozio-retained-source-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: root)) }
    guard chmod(root.path, 0o755) == 0 else { throw JournalLeaseError.system(errno) }
    let owner = getuid()
    let directory = try ProtectedSetupDirectory(
      anchor: root.path, relativePath: "Jobs", owner: owner,
      visibility: .sharedMetadata)
    defer { directory.close() }
    for job in jobs {
      let file = AdministrativeSetupPublication.File.accountJob(
        accountID: f.plan.accountID, role: job.declaration.role)
      let url = URL(fileURLWithPath: directory.path).appendingPathComponent(file.name)
      XCTAssertEqual(
        try AdministrativeSetupPublication.publish(
          job.bytes, file: file, directory: directory, owner: owner), .created)
      XCTAssertEqual(
        try Validation.retainedJobBytes(job, directory: directory, owner: owner), job.bytes)

      try changedBytes(job.bytes).write(to: url)
      XCTAssertThrowsError(try Validation.retainedJobBytes(job, directory: directory, owner: owner))
      {
        XCTAssertEqual($0 as? AdministrativeSetupPublicationError, .conflictingConfiguration)
      }
      try job.bytes.write(to: url)
      guard chmod(url.path, 0o600) == 0 else { throw JournalLeaseError.system(errno) }
      XCTAssertThrowsError(try Validation.retainedJobBytes(job, directory: directory, owner: owner))
      {
        XCTAssertEqual($0 as? JournalLeaseError, .unsafeMetadata)
      }
      guard chmod(url.path, 0o644) == 0 else { throw JournalLeaseError.system(errno) }
      try FileManager.default.removeItem(at: url)
      XCTAssertThrowsError(try Validation.retainedJobBytes(job, directory: directory, owner: owner))
      {
        XCTAssertEqual($0 as? JournalLeaseError, .system(ENOENT))
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
  }
}
