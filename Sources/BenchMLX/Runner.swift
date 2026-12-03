import BenchCore
import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Everything one benchmark process needs, shared by the Mac CLI and the iPhone app.
public struct RunContext: Sendable {
    public var config: BenchConfig
    public var configSHA256: String
    public var conversation: ConversationSpec
    public var build: BuildInfo
    public var envID: String
    public var seed: UInt64
    public var writer: JSONLWriter
    /// Holds the in-flight marker (to detect a process killed mid-block) and
    /// models.json (where `bench download` put each pinned snapshot).
    public var stateDirectory: URL

    public init(
        config: BenchConfig, configSHA256: String, conversation: ConversationSpec, build: BuildInfo,
        envID: String, seed: UInt64, writer: JSONLWriter, stateDirectory: URL
    ) {
        self.config = config
        self.configSHA256 = configSHA256
        self.conversation = conversation
        self.build = build
        self.envID = envID
        self.seed = seed
        self.writer = writer
        self.stateDirectory = stateDirectory
    }

    public func envRecord() -> EnvRecord {
        var b = build
        b.repoCommit = build.commitForRecords
        return EnvRecord(
            envID: envID, deviceKind: SystemProbe.deviceKind, deviceModel: SystemProbe.deviceModel,
            osVersion: SystemProbe.osVersion, ramBytes: SystemProbe.ramBytes,
            lowPowerMode: SystemProbe.lowPowerMode, build: b, orderSeed: seed, configSHA256: configSHA256)
    }
}

public enum BenchError: Error, CustomStringConvertible {
    case unknownModel(String)
    case shortGeneration(expected: Int, got: Int)
    case noFirstToken
    case notDownloaded(String)

    public var description: String {
        switch self {
        case .unknownModel(let k): return "model \(k) is not in config/bench.json"
        case .shortGeneration(let e, let g): return "generation stopped after \(g) of \(e) tokens"
        case .noFirstToken: return "iterator produced no token"
        case .notDownloaded(let id): return "\(id) is not downloaded; run `bench download` first"
        }
    }
}

// MARK: - Loading

/// Weights are fetched once by `bench download` (or the app's Download
/// button) and every measured load reads them from that local directory.
/// Loading by repository id would let the Hugging Face client contact the
/// network on each load, which adds latency to load_s and fails in airplane
/// mode on the iPhone.
public enum ModelLoading {
    /// Same file patterns mlx-swift-lm 3.33.0 downloads for a model
    /// (`modelConversionDownloadPatterns`, which is package-internal).
    static let downloadPatterns = ["*.safetensors", "*.json", "*.jsonl", "*.jinja", "*.txt", "*.model", "*.tiktoken", "*.py"]

    struct Index: Codable { var paths: [String: String] }

    static func key(_ v: BenchConfig.Variant) -> String { "\(v.id)@\(v.revision)" }

    static func indexURL(_ state: URL) -> URL { state.appendingPathComponent("models.json") }

    static func readIndex(_ state: URL) -> Index {
        (try? JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL(state)))) ?? Index(paths: [:])
    }

    /// Downloads the pinned revision and records its local directory.
    static func download(_ v: BenchConfig.Variant, state: URL) async throws -> URL {
        let downloader = #hubDownloader()
        let url = try await downloader.download(
            id: v.id, revision: v.revision, matching: downloadPatterns, useLatest: false, progressHandler: { _ in })
        var index = readIndex(state)
        index.paths[key(v)] = portable(url.path)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: indexURL(state), options: .atomic)
        return url
    }

    /// Paths are stored relative to the home directory: on iOS the app's
    /// container path changes when the app is reinstalled.
    static func portable(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~/" + path.dropFirst(home.count + 1) : path
    }

    static func resolve(_ stored: String) -> String {
        stored.hasPrefix("~/") ? NSHomeDirectory() + "/" + stored.dropFirst(2) : stored
    }

    static func localDirectory(_ v: BenchConfig.Variant, state: URL) throws -> URL {
        guard let stored = readIndex(state).paths[key(v)] else { throw BenchError.notDownloaded(key(v)) }
        let path = resolve(stored)
        guard FileManager.default.fileExists(atPath: path) else { throw BenchError.notDownloaded(key(v)) }
        return URL(fileURLWithPath: path)
    }

    static func load(_ model: BenchConfig.Model, bits: Int, state: URL) async throws -> ModelContainer {
        guard let v = model.variant(bits: bits) else { throw BenchError.unknownModel("\(model.key)/\(bits)") }
        let configuration = ModelConfiguration(
            directory: try localDirectory(v, state: state), extraEOSTokens: Set(model.extraEOS))
        // With a directory configuration the downloader is never called.
        return try await loadModelContainer(
            from: #hubDownloader(), using: #huggingFaceTokenizerLoader(), configuration: configuration)
    }
}

// MARK: - Prompts

struct PromptBuilder: Sendable {
    let conversation: ConversationSpec
    let templateFlags: [String: Bool]

    func userInput(noteWords: Int) -> UserInput {
        let chat: [Chat.Message] = conversation.messages(noteWordCount: noteWords).map { m in
            switch m.role {
            case .system: return .system(m.content)
            case .user: return .user(m.content)
            case .assistant: return .assistant(m.content)
            }
        }
        return UserInput(chat: chat, additionalContext: Self.context(templateFlags))
    }

    static func context(_ flags: [String: Bool]) -> [String: any Sendable]? {
        flags.isEmpty ? nil : Dictionary(uniqueKeysWithValues: flags.map { ($0.key, $0.value as any Sendable) })
    }

    /// Words of the notes to include so the rendered prompt has `target` tokens.
    func fit(target: Int, context: ModelContext) async throws -> (words: Int, tokens: Int) {
        try await PromptFitter.fit(target: target, maxWords: conversation.noteWords.count) { n in
            let input = try await context.processor.prepare(input: userInput(noteWords: n))
            return input.text.tokens.size
        }
    }
}

// MARK: - One timed run

struct Timing {
    var tStart: Double
    var tTokenized: Double
    var tFirst: Double
    var tEnd: Double
    var promptTokens: Int
    var genTokens: Int
    var peakMLX: Int
    var footprintStart: Int?
    var footprintPeak: Int?
    var osAvailableStart: Int?
    var thermalStart: Thermal
    var thermalEnd: Thermal
    var hash: String
}

enum Measure {
    /// Timed generation of exactly `genTokens` tokens, ignoring EOS.
    ///
    /// The clock is read only when `TokenIterator.next()` returns. `next()`
    /// queues the following step with `asyncEval` and then blocks on
    /// `.item()` of the previous token, so no extra `eval` is added and the
    /// CPU/GPU pipelining an app would get is preserved (DECISIONES, 2).
    static func timedRun(
        context: ModelContext, builder: PromptBuilder, noteWords: Int, genTokens: Int, hashTokens: Int
    ) async throws -> Timing {
        Memory.clearCache()
        Memory.peakMemory = 0  // the setter resets the peak counter
        let footprintStart = SystemProbe.physFootprint
        let osAvailableStart = SystemProbe.osAvailableMemory
        let thermalStart = SystemProbe.thermal
        let sampler = FootprintSampler()

        let tStart = SystemProbe.now()
        let input = try await context.processor.prepare(input: builder.userInput(noteWords: noteWords))
        let promptTokens = input.text.tokens.size
        let tTokenized = SystemProbe.now()

        var iterator = try TokenIterator(
            input: input, model: context.model, parameters: GenerateParameters(maxTokens: genTokens, temperature: 0))
        guard let first = iterator.next() else {
            _ = sampler.stop()
            throw BenchError.noFirstToken
        }
        let tFirst = SystemProbe.now()

        var hashed = [first]
        hashed.reserveCapacity(hashTokens)
        var count = 1
        while count < genTokens, let token = iterator.next() {
            count += 1
            if hashed.count < hashTokens { hashed.append(token) }
        }
        let tEnd = SystemProbe.now()
        // The last next() queued one more step; finish it outside the timed
        // window so it does not leak into the next run.
        Stream.gpu.synchronize()
        let footprintPeak = sampler.stop()
        guard count == genTokens else { throw BenchError.shortGeneration(expected: genTokens, got: count) }

        return Timing(
            tStart: tStart, tTokenized: tTokenized, tFirst: tFirst, tEnd: tEnd, promptTokens: promptTokens,
            genTokens: count, peakMLX: Memory.peakMemory, footprintStart: footprintStart,
            footprintPeak: footprintPeak, osAvailableStart: osAvailableStart, thermalStart: thermalStart,
            thermalEnd: SystemProbe.thermal, hash: TokenHash.fnv1a64(hashed))
    }

    /// One run through the library's public `generate` API, which stops at
    /// EOS and reports its own timings (GenerateCompletionInfo). Used only as
    /// a cross-check of the harness; docs/METHODOLOGY.md explains how the
    /// two figures are compared.
    static func libraryRun(
        context: ModelContext, builder: PromptBuilder, noteWords: Int, maxTokens: Int
    ) async throws -> (Timing, GenerateCompletionInfo) {
        Memory.clearCache()
        Memory.peakMemory = 0
        let footprintStart = SystemProbe.physFootprint
        let osAvailableStart = SystemProbe.osAvailableMemory
        let thermalStart = SystemProbe.thermal
        let sampler = FootprintSampler()
        let tStart = SystemProbe.now()
        let input = try await context.processor.prepare(input: builder.userInput(noteWords: noteWords))
        let promptTokens = input.text.tokens.size
        let tTokenized = SystemProbe.now()
        let stream = try generate(
            input: input, parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0), context: context)
        var tFirst: Double?
        var info: GenerateCompletionInfo?
        for await item in stream {
            switch item {
            case .chunk:
                if tFirst == nil { tFirst = SystemProbe.now() }
            case .info(let i):
                info = i
            default:
                break
            }
        }
        let tEnd = SystemProbe.now()
        let footprintPeak = sampler.stop()
        guard let info, let tFirst else { throw BenchError.noFirstToken }
        let timing = Timing(
            tStart: tStart, tTokenized: tTokenized, tFirst: tFirst, tEnd: tEnd, promptTokens: promptTokens,
            genTokens: info.generationTokenCount, peakMLX: Memory.peakMemory, footprintStart: footprintStart,
            footprintPeak: footprintPeak, osAvailableStart: osAvailableStart, thermalStart: thermalStart,
            thermalEnd: SystemProbe.thermal, hash: "")
        return (timing, info)
    }
}

// MARK: - Blocks

public enum BlockRunner {
    /// Runs one block: cooldown, idle power baseline, load, warmup, measured
    /// runs. Every outcome, including failures, is written as a record, and
    /// errors inside the block are recorded rather than thrown, so one bad
    /// block never stops a suite.
    public static func run(_ plan: BlockPlan, ctx: RunContext, seqBase: Int) async throws {
        guard let model = ctx.config.model(plan.modelKey) else { throw BenchError.unknownModel(plan.modelKey) }
        let variant = model.variant(bits: plan.bits)!

        let cooldownWait: Double
        do {
            cooldownWait = try await SystemProbe.waitForNominal(
                cooldown: ctx.config.burst.cooldownS, timeout: ctx.config.burst.nominalTimeoutS)
        } catch {
            // A block that never cooled down is recorded, not silently
            // dropped: dropping it would bias results toward a cool chip.
            try ctx.writer.write(
                LoadRecord(
                    envID: ctx.envID, blockID: plan.blockID, modelKey: plan.modelKey, bits: plan.bits,
                    status: "error", loadS: nil, footprintAfterBytes: SystemProbe.physFootprint,
                    osAvailableAfterBytes: SystemProbe.osAvailableMemory,
                    error: "block not run: \(error)"
                ).json())
            return
        }
        let thermalAtStart = SystemProbe.thermal
        let idleStart = SystemProbe.now()
        try await Task.sleep(nanoseconds: UInt64(ctx.config.burst.idleBaselineS * 1e9))
        let idleEnd = SystemProbe.now()
        try ctx.writer.write(
            BlockRecord(
                envID: ctx.envID, plan: plan, modelID: variant.id, revision: variant.revision,
                cooldownWaitS: cooldownWait, thermalAtStart: thermalAtStart, idleStart: idleStart, idleEnd: idleEnd
            ).json())

        let marker = InFlightMarker(directory: ctx.stateDirectory, envID: ctx.envID)
        try marker.set(.init(kind: "block", id: plan.blockID, modelKey: plan.modelKey, bits: plan.bits))
        defer { marker.clear() }
        do {
            // Kept in its own function so the model is released before the
            // cache is cleared and before the next block loads.
            try await runLoaded(plan, model: model, ctx: ctx, seqBase: seqBase)
        } catch {
            try ctx.writer.write(
                failedRun(
                    plan: plan, phase: "measured", seq: seqBase + 999,
                    target: plan.measuredPromptTargets.first ?? 0, envID: ctx.envID, error: error))
        }
        Memory.clearCache()
    }

    private static func runLoaded(_ plan: BlockPlan, model: BenchConfig.Model, ctx: RunContext, seqBase: Int) async throws {
        let loadStart = SystemProbe.now()
        let container: ModelContainer
        do {
            container = try await ModelLoading.load(model, bits: plan.bits, state: ctx.stateDirectory)
        } catch {
            try ctx.writer.write(
                LoadRecord(
                    envID: ctx.envID, blockID: plan.blockID, modelKey: plan.modelKey, bits: plan.bits,
                    status: "error", loadS: nil, footprintAfterBytes: SystemProbe.physFootprint,
                    osAvailableAfterBytes: SystemProbe.osAvailableMemory, error: String(describing: error)
                ).json())
            return
        }
        try ctx.writer.write(
            LoadRecord(
                envID: ctx.envID, blockID: plan.blockID, modelKey: plan.modelKey, bits: plan.bits, status: "ok",
                loadS: SystemProbe.now() - loadStart, footprintAfterBytes: SystemProbe.physFootprint,
                osAvailableAfterBytes: SystemProbe.osAvailableMemory, error: nil
            ).json())

        let builder = PromptBuilder(conversation: ctx.conversation, templateFlags: model.templateFlags)
        let config = ctx.config
        let envID = ctx.envID
        let writer = ctx.writer

        try await container.perform { context in
            // Fit each prompt length once per block (tokenizer only, not timed).
            var words: [Int: Int] = [:]
            for t in Set(plan.measuredPromptTargets + plan.warmupPromptTargets) {
                words[t] = try await builder.fit(target: t, context: context).words
            }
            var seq = seqBase
            let runs: [(String, Int)] =
                plan.warmupPromptTargets.map { ("warmup", $0) } + plan.measuredPromptTargets.map { ("measured", $0) }
            for (phase, target) in runs {
                defer { seq += 1 }
                if plan.suite == .libraryCheck && phase == "measured" {
                    try await writeLibraryRun(
                        context: context, builder: builder, plan: plan, target: target, words: words[target]!,
                        seq: seq, config: config, envID: envID, writer: writer)
                    continue
                }
                do {
                    let t = try await Measure.timedRun(
                        context: context, builder: builder, noteWords: words[target]!,
                        genTokens: config.burst.genTokens, hashTokens: config.hashTokens)
                    try writer.write(
                        RunRecord(
                            envID: envID, suite: plan.suite, blockID: plan.blockID, phase: phase, seq: seq,
                            modelKey: plan.modelKey, bits: plan.bits, promptTarget: target,
                            promptTokens: t.promptTokens, genTokens: t.genTokens, tStart: t.tStart,
                            tTokenized: t.tTokenized, tFirstToken: t.tFirst, tEnd: t.tEnd, peakMLXBytes: t.peakMLX,
                            footprintStartBytes: t.footprintStart, footprintPeakBytes: t.footprintPeak,
                            osAvailableStartBytes: t.osAvailableStart, thermalStart: t.thermalStart,
                            thermalEnd: t.thermalEnd, outputHash64: t.hash
                        ).json())
                } catch {
                    try writer.write(
                        failedRun(plan: plan, phase: phase, seq: seq, target: target, envID: envID, error: error))
                }
            }
        }
    }

    private static func writeLibraryRun(
        context: ModelContext, builder: PromptBuilder, plan: BlockPlan, target: Int, words: Int, seq: Int,
        config: BenchConfig, envID: String, writer: JSONLWriter
    ) async throws {
        do {
            let (t, info) = try await Measure.libraryRun(
                context: context, builder: builder, noteWords: words, maxTokens: config.burst.genTokens)
            guard info.generationTokenCount >= 2, info.generateTime > 0 else {
                throw BenchError.shortGeneration(expected: 2, got: info.generationTokenCount)
            }
            let libDecode = Double(info.generationTokenCount) / info.generateTime
            let libPrefill = info.promptTime > 0 ? Double(info.promptTokenCount) / info.promptTime : nil
            try writer.write(
                RunRecord(
                    envID: envID, suite: .libraryCheck, blockID: plan.blockID, phase: "measured", seq: seq,
                    modelKey: plan.modelKey, bits: plan.bits, promptTarget: target, promptTokens: t.promptTokens,
                    genTokens: t.genTokens, tStart: t.tStart, tTokenized: t.tTokenized, tFirstToken: t.tFirst,
                    tEnd: t.tEnd, peakMLXBytes: t.peakMLX, footprintStartBytes: t.footprintStart,
                    footprintPeakBytes: t.footprintPeak, osAvailableStartBytes: t.osAvailableStart,
                    thermalStart: t.thermalStart, thermalEnd: t.thermalEnd, outputHash64: "",
                    libDecodeTokS: libDecode, libPrefillTokS: libPrefill, libGenTokens: info.generationTokenCount
                ).json())
        } catch {
            try writer.write(failedRun(plan: plan, phase: "measured", seq: seq, target: target, envID: envID, error: error))
        }
    }

    static func failedRun(plan: BlockPlan, phase: String, seq: Int, target: Int, envID: String, error: Error) -> RecordObject {
        RunRecord(
            envID: envID, suite: plan.suite, blockID: plan.blockID, phase: phase, seq: seq, modelKey: plan.modelKey,
            bits: plan.bits, promptTarget: target, promptTokens: 0, genTokens: 0, tStart: 0, tTokenized: 0,
            tFirstToken: 0, tEnd: 0, peakMLXBytes: Memory.peakMemory, footprintStartBytes: nil,
            footprintPeakBytes: SystemProbe.physFootprint, osAvailableStartBytes: SystemProbe.osAvailableMemory,
            thermalStart: SystemProbe.thermal, thermalEnd: SystemProbe.thermal, outputHash64: "",
            status: "error", error: String(describing: error)
        ).json()
    }

    /// If an earlier process of this env died inside a block or session,
    /// record that and return the variant. Only a process death leaves the
    /// marker behind (every thrown error clears it). The cause is not known
    /// here: on iPhone it is usually an out-of-memory kill, but a crash, a
    /// Ctrl-C or the script terminating a suspended app look the same, so
    /// the record says "killed", not "oom".
    public static func recoverFromKill(ctx: RunContext) throws -> (modelKey: String, bits: Int)? {
        let marker = InFlightMarker(directory: ctx.stateDirectory, envID: ctx.envID)
        guard let m = marker.read() else { return nil }
        let message = "process ended during this \(m.kind) (on iPhone usually an out-of-memory kill; see the device log)"
        if m.kind == "session" {
            try ctx.writer.write(
                SessionRecord(
                    envID: ctx.envID, sessionID: m.id, modelKey: m.modelKey, bits: m.bits, rep: m.rep ?? 0,
                    dutyOnS: ctx.config.sustained.dutyOnS, dutyOffS: ctx.config.sustained.dutyOffS, durationS: 0,
                    batteryStart: nil, batteryEnd: nil, thermalStart: SystemProbe.thermal,
                    thermalEnd: SystemProbe.thermal, status: "killed", error: message
                ).json())
        } else {
            try ctx.writer.write(
                LoadRecord(
                    envID: ctx.envID, blockID: m.id, modelKey: m.modelKey, bits: m.bits, status: "killed",
                    loadS: nil, footprintAfterBytes: nil, osAvailableAfterBytes: nil, error: message
                ).json())
        }
        marker.clear()
        return (m.modelKey, m.bits)
    }
}

// MARK: - In-flight marker

/// Written before a block or session starts and removed when it ends,
/// whatever the outcome. Only a process that dies leaves it behind. The file
/// name includes the env id, so a marker left by one run (a smoke test, say)
/// can never be attributed to another.
struct InFlightMarker {
    struct State: Codable {
        var kind: String  // "block" | "session"
        var id: String
        var modelKey: String
        var bits: Int
        var rep: Int?
    }

    let url: URL

    init(directory: URL, envID: String) {
        let safe = envID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        url = directory.appendingPathComponent("inflight-\(String(safe)).json")
    }

    func set(_ state: State) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    func read() -> State? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    func clear() { try? FileManager.default.removeItem(at: url) }
}
