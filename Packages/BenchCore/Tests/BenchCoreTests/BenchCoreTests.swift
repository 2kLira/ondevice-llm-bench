import Foundation
import XCTest

@testable import BenchCore

/// Repository root, found from this file's location.
private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // BenchCoreTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // BenchCore
    .deletingLastPathComponent()  // Packages
    .deletingLastPathComponent()  // repo

final class JSONTests: XCTestCase {
    func testNullsAreWrittenNotDropped() {
        let o = RecordObject([("a", .null), ("b", .int(1))])
        XCTAssertEqual(o.serialized, #"{"a": null, "b": 1}"#)
    }

    func testEscaping() {
        XCTAssertEqual(RecordValue.string("a\"b\\c\nd\u{01}").serialized, #""a\"b\\c\nd\u0001""#)
    }

    func testNonFiniteDoublesBecomeNull() {
        XCTAssertEqual(RecordValue.double(.nan).serialized, "null")
        XCTAssertEqual(RecordValue.double(.infinity).serialized, "null")
    }

    func testDoublesRoundTripThroughFoundation() throws {
        for d in [0.1, 1e-5, 60.0, 1_733_040_000.123456, 123_456_789.0] {
            let text = "[" + RecordValue.double(d).serialized + "]"
            let back = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [Double]
            XCTAssertEqual(back[0], d)
        }
    }

    func testKeyOrderIsStable() {
        var o = RecordObject()
        o["z"] = .int(1)
        o["a"] = .int(2)
        o["z"] = .int(3)
        XCTAssertEqual(o.keys, ["z", "a"])
    }
}

/// The field names written by the harness must match what the analysis
/// expects. schema/fields.json is generated from analysis/benchkit/schema.py.
final class RecordContractTests: XCTestCase {
    struct Contract: Decodable {
        let schema_version: Int
        let kinds: [String: [String]]
    }

    func contract() throws -> Contract {
        try JSONDecoder().decode(Contract.self, from: Data(contentsOf: repoRoot.appendingPathComponent("schema/fields.json")))
    }

    let build = BuildInfo(repoCommit: "c", repoDirty: false, mlxSwiftVersion: "m", mlxSwiftLMVersion: "l", harnessVersion: "h")

    func samples() -> [String: RecordObject] {
        let plan = BlockPlan(
            suite: .burst, blockID: "b", ordinal: 0, modelKey: "m", bits: 4, pairGroup: "g",
            measuredPromptTargets: [128], warmupPromptTargets: [128])
        return [
            "env": EnvRecord(
                envID: "e", deviceKind: "mac", deviceModel: "x", osVersion: "y", ramBytes: 1, lowPowerMode: false,
                build: build, orderSeed: 1, configSHA256: "z"
            ).json(),
            "block": BlockRecord(
                envID: "e", plan: plan, modelID: "id", revision: "r", cooldownWaitS: 0, thermalAtStart: .nominal,
                idleStart: 1, idleEnd: 2
            ).json(),
            "load": LoadRecord(
                envID: "e", blockID: "b", modelKey: "m", bits: 4, status: "ok", loadS: 1, footprintAfterBytes: nil,
                osAvailableAfterBytes: nil, error: nil
            ).json(),
            "run": RunRecord(
                envID: "e", suite: .burst, blockID: "b", phase: "measured", seq: 0, modelKey: "m", bits: 4,
                promptTarget: 128, promptTokens: 127, genTokens: 256, tStart: 1, tTokenized: 1.01, tFirstToken: 1.2,
                tEnd: 6.2, peakMLXBytes: 1, footprintStartBytes: 1, footprintPeakBytes: 2, osAvailableStartBytes: nil,
                thermalStart: .nominal, thermalEnd: .fair, outputHash64: "h"
            ).json(),
            "session": SessionRecord(
                envID: "e", sessionID: "s", modelKey: "m", bits: 8, rep: 0, dutyOnS: 20, dutyOffS: 10, durationS: 600,
                batteryStart: nil, batteryEnd: nil, thermalStart: .nominal, thermalEnd: .serious, status: "ok",
                error: nil
            ).json(),
            "sustained": SustainedRecord(
                envID: "e", sessionID: "s", modelKey: "m", bits: 8, windowIndex: 0, tOffsetS: 0, genTokens: 100,
                genS: 2, thermal: .fair, footprintBytes: nil
            ).json(),
            "quality": QualityRecord(
                envID: "e", taskID: "t", modelKey: "m", bits: 4, output: "o", genTokens: 3, status: "ok"
            ).json(),
        ]
    }

    func testEveryKindMatchesTheAnalysisSchemaExactly() throws {
        let c = try contract()
        XCTAssertEqual(c.schema_version, Schema.version)
        let s = samples()
        XCTAssertEqual(Set(s.keys), Set(c.kinds.keys))
        for (kind, obj) in s {
            XCTAssertEqual(Set(obj.keys), Set(c.kinds[kind]!), "field mismatch for \(kind)")
            XCTAssertEqual(obj["kind"], .string(kind))
            XCTAssertEqual(obj["origin"], .string("harness"))
        }
    }

    func testRunDerivedNumbersMatchTheirDefinitions() {
        let r = samples()["run"]!
        XCTAssertEqual(r["ttft_s"], .double(1.2 - 1))
        XCTAssertEqual(r["prefill_s"], .double(1.2 - 1.01))
        XCTAssertEqual(r["decode_s"], .double(6.2 - 1.2))
        XCTAssertEqual(r["decode_tok_s"], .double(255 / (6.2 - 1.2)))
    }

    func testFailedRunHasNullMetrics() {
        var run = RunRecord(
            envID: "e", suite: .burst, blockID: "b", phase: "measured", seq: 0, modelKey: "m", bits: 8,
            promptTarget: 128, promptTokens: 0, genTokens: 0, tStart: 0, tTokenized: 0, tFirstToken: 0, tEnd: 0,
            peakMLXBytes: 0, footprintStartBytes: nil, footprintPeakBytes: nil, osAvailableStartBytes: nil,
            thermalStart: .nominal, thermalEnd: .nominal, outputHash64: "")
        run.status = "error"
        run.error = "boom"
        let j = run.json()
        XCTAssertEqual(j["decode_tok_s"], .null)
        XCTAssertEqual(j["error"], .string("boom"))
    }

    func testDirtyTreeIsMarked() {
        var b = build
        b.repoDirty = true
        XCTAssertEqual(b.commitForRecords, "c-dirty")
    }
}

final class HashTests: XCTestCase {
    // Vectors computed with Python's hashlib and an independent FNV-1a.
    func testSHA256Vectors() {
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(
            SHA256.hex(Data(repeating: UInt8(ascii: "a"), count: 1000)),
            "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testFNVVectors() {
        XCTAssertEqual(TokenHash.fnv1a64([]), "cbf29ce484222325")
        XCTAssertEqual(TokenHash.fnv1a64([1, 2, 3]), "fd1f0f4381eb0395")
        XCTAssertEqual(TokenHash.fnv1a64([128000, 9906, -1]), "58ae076bb8fe1dfc")
    }
}

final class ScheduleTests: XCTestCase {
    func testSplitMix64ReferenceVector() {
        var r = SplitMix64(seed: 0)
        XCTAssertEqual([r.next(), r.next(), r.next()], [0xe220_a839_7b1d_cdaf, 0x6e78_9e6a_a1b9_65f4, 0x06c4_5d18_8009_454f])
    }

    func testShuffleMatchesPythonReference() {
        var r = SplitMix64(seed: 42)
        XCTAssertEqual(r.shuffled(Array(0..<10)), [0, 9, 5, 8, 6, 4, 7, 2, 1, 3])
    }

    func loadConfig() throws -> BenchConfig {
        try BenchConfig.load(from: repoRoot.appendingPathComponent("config/bench.json")).0
    }

    func testRepositoryConfigIsValid() throws {
        let c = try loadConfig()
        XCTAssertEqual(c.enabledModels.count, 4)
    }

    func testBurstIsDeterministicAndBalanced() throws {
        let c = try loadConfig()
        let a = Scheduler.burst(config: c, seed: 7)
        XCTAssertEqual(a, Scheduler.burst(config: c, seed: 7))
        XCTAssertNotEqual(a.map(\.modelKey), Scheduler.burst(config: c, seed: 8).map(\.modelKey))
        XCTAssertEqual(a.count, c.enabledModels.count * c.burst.pairsPerModel * 2)
        for m in c.enabledModels {
            let blocks = a.filter { $0.modelKey == m.key }
            // Every pair has exactly one 4-bit and one 8-bit block, adjacent.
            let groups = Dictionary(grouping: blocks, by: \.pairGroup)
            XCTAssertEqual(groups.count, c.burst.pairsPerModel)
            for (_, g) in groups {
                XCTAssertEqual(Set(g.map(\.bits)), [4, 8])
                XCTAssertEqual(abs(g[0].ordinal - g[1].ordinal), 1)
            }
            // Order alternates, so 4-bit goes first in exactly half the pairs.
            let fourFirst = groups.values.filter { $0.min(by: { $0.ordinal < $1.ordinal })!.bits == 4 }.count
            XCTAssertEqual(fourFirst, c.burst.pairsPerModel / 2)
            // Each block runs every prompt length the same number of times.
            for b in blocks {
                for t in c.burst.promptTargets {
                    XCTAssertEqual(b.measuredPromptTargets.filter { $0 == t }.count, c.burst.runsPerBlockPerLength)
                }
            }
        }
        // Models occupy contiguous slots (one load series per model).
        let keys = a.map(\.modelKey)
        var seen: [String] = []
        for k in keys where seen.last != k {
            XCTAssertFalse(seen.contains(k), "model \(k) appears in two separate stretches")
            seen.append(k)
        }
        XCTAssertEqual(a.map(\.ordinal), Array(0..<a.count))
        // Every block warms up at every prompt length it will measure.
        for b in a { XCTAssertEqual(Set(b.warmupPromptTargets), Set(b.measuredPromptTargets)) }
        XCTAssertEqual(Set(a.map(\.blockID)).count, a.count)
    }

    func testConfigRejectsUnpinnedRevision() throws {
        var c = try loadConfig()
        c.models[0].variants["4"]!.revision = "main"
        XCTAssertThrowsError(try c.validate())
    }

    func testConfigRejectsTooFewPairs() throws {
        var c = try loadConfig()
        c.burst.pairsPerModel = 2
        XCTAssertThrowsError(try c.validate())
    }

    func testSustainedCoversEveryVariantRepsTimes() throws {
        let c = try loadConfig()
        let s = Scheduler.sustained(config: c, seed: 3)
        XCTAssertEqual(s.count, c.enabledModels.count * 2 * c.sustained.reps)
        XCTAssertEqual(Set(s.map { "\($0.modelKey)-\($0.bits)-\($0.rep)" }).count, s.count)
    }
}

final class ClockTests: XCTestCase {
    func testNowIsMonotonicAndUnixAligned() {
        var last = SystemProbe.now()
        XCTAssertLessThan(abs(last - Date().timeIntervalSince1970), 1.0)
        for _ in 0..<10_000 {
            let t = SystemProbe.now()
            XCTAssertGreaterThanOrEqual(t, last)
            last = t
        }
    }

    func testDecodeRateUsesLibraryFigureOnlyWhenPresent() {
        var r = RunRecord(
            envID: "e", suite: .libraryCheck, blockID: "b", phase: "warmup", seq: 0, modelKey: "m", bits: 4,
            promptTarget: 512, promptTokens: 500, genTokens: 101, tStart: 0, tTokenized: 0.1, tFirstToken: 0.5,
            tEnd: 2.5, peakMLXBytes: 1, footprintStartBytes: nil, footprintPeakBytes: nil,
            osAvailableStartBytes: nil, thermalStart: .nominal, thermalEnd: .nominal, outputHash64: "")
        XCTAssertEqual(r.decodeTokS, 50.0)  // warmup through the harness: 100 intervals / 2 s
        r.libDecodeTokS = 48.0
        XCTAssertEqual(r.decodeTokS, 48.0)
    }
}

final class PromptTests: XCTestCase {
    func testFitterFindsLargestPrefixUnderTarget() async throws {
        // Fake tokenizer: 20 template tokens + 1.3 tokens per word.
        let count: (Int) -> Int = { 20 + Int((Double($0) * 1.3).rounded(.up)) }
        let r = try await PromptFitter.fit(target: 512, maxWords: 2000, tokenCount: count)
        XCTAssertLessThanOrEqual(r.tokens, 512)
        XCTAssertGreaterThan(count(r.words + 1), 512)
    }

    func testFitterRefusesWhenTextIsTooShort() async {
        do {
            _ = try await PromptFitter.fit(target: 2048, maxWords: 100, tokenCount: { 20 + $0 })
            XCTFail("expected PromptFitError")
        } catch {}
    }

    func testFitterRefusesWhenTemplateAloneIsTooLong() async {
        do {
            _ = try await PromptFitter.fit(target: 10, maxWords: 100, tokenCount: { 20 + $0 })
            XCTFail("expected PromptFitError")
        } catch {}
    }

    func testRepositoryConversationIsLongEnoughForTheLargestTarget() throws {
        let spec = try ConversationSpec.load(from: repoRoot.appendingPathComponent("prompts/conversation.json"))
        let config = try BenchConfig.load(from: repoRoot.appendingPathComponent("config/bench.json")).0
        // Conservative: real tokenizers give ~1.3 tokens per English word.
        let needed = config.burst.promptTargets.max()!  // >= 1 token per word
        XCTAssertGreaterThan(spec.noteWords.count, needed)
    }

    func testMessagesShape() throws {
        let spec = try ConversationSpec.load(from: repoRoot.appendingPathComponent("prompts/conversation.json"))
        let m = spec.messages(noteWordCount: 3)
        XCTAssertEqual(m.map(\.role), [.system, .user, .assistant, .user])
        XCTAssertTrue(m[1].content.hasSuffix(spec.noteWords.prefix(3).joined(separator: " ")))
    }
}
