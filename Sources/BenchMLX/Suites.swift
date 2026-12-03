import BenchCore
import Foundation
import MLX
import MLXLMCommon

/// Entry points used by both the Mac CLI and the iPhone app.
public enum Suites {
    public static func blocks(for suite: Suite, config: BenchConfig, seed: UInt64) -> [BlockPlan] {
        switch suite {
        case .burst: return Scheduler.burst(config: config, seed: seed)
        case .selfcheck: return Scheduler.selfcheck(config: config)
        case .libraryCheck: return Scheduler.libraryCheck(config: config, seed: seed)
        case .sustained, .quality: return []
        }
    }

    /// Sequence numbers only need to be unique within a block; spacing them
    /// by block ordinal also makes them unique within a suite, which helps
    /// when reading raw files by eye.
    public static func seqBase(for plan: BlockPlan) -> Int { plan.ordinal * 1000 }

    /// Runs every block of a suite in this process (the iPhone app does this;
    /// the Mac script instead starts one process per block, see bench CLI).
    public static func runBlocksInProcess(
        _ suite: Suite, ctx: RunContext, progress: @Sendable (String) -> Void
    ) async throws {
        try ctx.writer.write(ctx.envRecord().json())
        _ = try BlockRunner.recoverFromKill(ctx: ctx)
        let plans = blocks(for: suite, config: ctx.config, seed: ctx.seed)
        for (i, plan) in plans.enumerated() {
            if alreadyDone(plan, ctx: ctx) {
                progress("[\(i + 1)/\(plans.count)] already recorded \(plan.blockID)")
                continue
            }
            // Every variant that was ever killed in this env is skipped, not
            // only the last one: otherwise two variants that do not fit would
            // take turns killing the app.
            if killedVariants(ctx: ctx, kind: "load").contains("\(plan.modelKey)|\(plan.bits)") {
                try ctx.writer.write(
                    LoadRecord(
                        envID: ctx.envID, blockID: plan.blockID, modelKey: plan.modelKey, bits: plan.bits,
                        status: "error", loadS: nil, footprintAfterBytes: nil, osAvailableAfterBytes: nil,
                        error: "not run: an earlier block of this variant was killed"
                    ).json())
                progress("[\(i + 1)/\(plans.count)] skip \(plan.blockID): this variant was killed earlier")
                continue
            }
            progress("[\(i + 1)/\(plans.count)] \(plan.blockID)")
            do {
                try await BlockRunner.run(plan, ctx: ctx, seqBase: seqBase(for: plan))
            } catch {
                // Errors inside a block are already recorded by BlockRunner;
                // what reaches here is a thermal timeout or a write failure.
                progress("  block failed: \(error)")
            }
        }
    }

    /// One block in this process (the Mac CLI runs one process per block),
    /// with the same skip rule as `runBlocksInProcess`.
    public static func runOneBlock(_ plan: BlockPlan, ctx: RunContext, progress: @Sendable (String) -> Void) async throws {
        if killedVariants(ctx: ctx, kind: "load").contains("\(plan.modelKey)|\(plan.bits)") {
            try ctx.writer.write(
                LoadRecord(
                    envID: ctx.envID, blockID: plan.blockID, modelKey: plan.modelKey, bits: plan.bits,
                    status: "error", loadS: nil, footprintAfterBytes: nil, osAvailableAfterBytes: nil,
                    error: "not run: an earlier block of this variant was killed"
                ).json())
            progress("skip \(plan.blockID): this variant was killed earlier")
            return
        }
        try await BlockRunner.run(plan, ctx: ctx, seqBase: seqBase(for: plan))
    }

    /// A relaunched app resumes after the last finished block instead of
    /// repeating it (which ingest would reject as a duplicate anyway). A block
    /// counts as done once it has a block record or a load record (a block
    /// that was skipped or never cooled down has only the latter).
    static func alreadyDone(_ plan: BlockPlan, ctx: RunContext) -> Bool {
        guard let text = try? String(contentsOf: ctx.writer.url, encoding: .utf8) else { return false }
        let needle = "\"block_id\": " + RecordValue.string(plan.blockID).serialized
        let env = "\"env_id\": " + RecordValue.string(ctx.envID).serialized
        return text.split(separator: "\n").contains {
            ($0.contains("\"kind\": \"block\"") || $0.contains("\"kind\": \"load\"")) && $0.contains(needle)
                && $0.contains(env)
        }
    }

    enum SessionState { case notStarted, finished, interrupted }

    /// "model|bits" of every block ("load" records) or session in this env
    /// that ended with the process killed.
    static func killedVariants(ctx: RunContext, kind: String = "session") -> Set<String> {
        guard let text = try? String(contentsOf: ctx.writer.url, encoding: .utf8) else { return [] }
        var out: Set<String> = []
        for line in text.split(separator: "\n")
        where line.contains("\"kind\": \"\(kind)\"") && line.contains("\"status\": \"killed\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                obj["env_id"] as? String == ctx.envID, let m = obj["model_key"] as? String, let b = obj["bits"] as? Int
            else { continue }
            out.insert("\(m)|\(b)")
        }
        return out
    }

    /// A sustained session is finished if its session record exists, and
    /// interrupted if some windows were written but no session record (the
    /// process was killed in the middle).
    static func sessionState(_ sessionID: String, ctx: RunContext) -> SessionState {
        guard let text = try? String(contentsOf: ctx.writer.url, encoding: .utf8) else { return .notStarted }
        let id = "\"session_id\": " + RecordValue.string(sessionID).serialized
        let env = "\"env_id\": " + RecordValue.string(ctx.envID).serialized
        var windows = false
        for line in text.split(separator: "\n") where line.contains(id) && line.contains(env) {
            if line.contains("\"kind\": \"session\"") { return .finished }
            windows = true
        }
        return windows ? .interrupted : .notStarted
    }

    // MARK: Sustained

    public static func runSustained(ctx: RunContext, progress: @Sendable (String) -> Void) async throws {
        try ctx.writer.write(ctx.envRecord().json())
        _ = try BlockRunner.recoverFromKill(ctx: ctx)
        let items = Scheduler.sustained(config: ctx.config, seed: ctx.seed)
        for (i, item) in items.enumerated() {
            let sessionID = makeSessionID(item.modelKey, item.bits, item.rep)
            if killedVariants(ctx: ctx).contains("\(item.modelKey)|\(item.bits)") {
                if sessionState(sessionID, ctx: ctx) == .notStarted {
                    try ctx.writer.write(
                        SessionRecord(
                            envID: ctx.envID, sessionID: sessionID, modelKey: item.modelKey, bits: item.bits,
                            rep: item.rep, dutyOnS: ctx.config.sustained.dutyOnS,
                            dutyOffS: ctx.config.sustained.dutyOffS, durationS: 0, batteryStart: nil,
                            batteryEnd: nil, thermalStart: SystemProbe.thermal, thermalEnd: SystemProbe.thermal,
                            status: "error", error: "not run: an earlier session of this variant was killed"
                        ).json())
                }
                progress("[\(i + 1)/\(items.count)] skip \(sessionID): this variant was killed earlier")
                continue
            }
            switch sessionState(sessionID, ctx: ctx) {
            case .finished:
                progress("[\(i + 1)/\(items.count)] already recorded \(sessionID)")
                continue
            case .interrupted:
                // Windows were written but no session record and no marker:
                // should not happen (the marker is set before any window),
                // but if it does, record it instead of writing duplicates.
                try ctx.writer.write(
                    SessionRecord(
                        envID: ctx.envID, sessionID: sessionID, modelKey: item.modelKey, bits: item.bits,
                        rep: item.rep, dutyOnS: ctx.config.sustained.dutyOnS, dutyOffS: ctx.config.sustained.dutyOffS,
                        durationS: 0, batteryStart: nil, batteryEnd: nil, thermalStart: SystemProbe.thermal,
                        thermalEnd: SystemProbe.thermal, status: "killed",
                        error: "session has windows but never finished"
                    ).json())
                progress("[\(i + 1)/\(items.count)] \(sessionID) was interrupted earlier; recorded, skipping")
                continue
            case .notStarted:
                break
            }
            progress("[\(i + 1)/\(items.count)] \(sessionID)")
            do {
                try await sustainedSession(modelKey: item.modelKey, bits: item.bits, rep: item.rep, ctx: ctx)
            } catch {
                progress("  session failed: \(error)")
            }
        }
    }

    /// Fixed duty cycle by time, the same for every model: `dutyOnS` seconds
    /// generating, `dutyOffS` seconds idle (DECISIONES, section 5). A cycle
    /// defined in tokens would let fast models rest more than slow ones.
    static func makeSessionID(_ modelKey: String, _ bits: Int, _ rep: Int) -> String {
        "sustained-\(modelKey)-\(bits)b-r\(rep)"
    }

    static func sustainedSession(modelKey: String, bits: Int, rep: Int, ctx: RunContext) async throws {
        guard let model = ctx.config.model(modelKey) else { throw BenchError.unknownModel(modelKey) }
        let s = ctx.config.sustained
        let sessionID = makeSessionID(modelKey, bits, rep)
        let marker = InFlightMarker(directory: ctx.stateDirectory, envID: ctx.envID)
        try marker.set(.init(kind: "session", id: sessionID, modelKey: modelKey, bits: bits, rep: rep))
        defer { marker.clear() }
        var started = SystemProbe.now()
        let thermalStart = SystemProbe.thermal
        let batteryStart = await SystemProbe.batteryLevel()

        func finish(status: String, error: String?) async throws {
            let batteryEnd = await SystemProbe.batteryLevel()
            try ctx.writer.write(
                SessionRecord(
                    envID: ctx.envID, sessionID: sessionID, modelKey: modelKey, bits: bits, rep: rep,
                    dutyOnS: s.dutyOnS, dutyOffS: s.dutyOffS, durationS: SystemProbe.now() - started,
                    batteryStart: batteryStart, batteryEnd: batteryEnd,
                    thermalStart: thermalStart, thermalEnd: SystemProbe.thermal, status: status, error: error
                ).json())
        }

        do {
            _ = try await SystemProbe.waitForNominal(
                cooldown: ctx.config.burst.cooldownS, timeout: ctx.config.burst.nominalTimeoutS)
        } catch {
            try await finish(status: "error", error: "session not run: \(error)")
            return
        }
        started = SystemProbe.now()
        let container: ModelContainer
        do {
            container = try await ModelLoading.load(model, bits: bits, state: ctx.stateDirectory)
        } catch {
            try await finish(status: "error", error: String(describing: error))
            return
        }
        let builder = PromptBuilder(conversation: ctx.conversation, templateFlags: model.templateFlags)
        let writer = ctx.writer
        let envID = ctx.envID
        let sessionStart = started  // a let, so the @Sendable closure below can capture it
        do {
            try await container.perform { context in
                let words = try await builder.fit(target: s.promptTarget, context: context).words
                var window = 0
                while SystemProbe.now() - sessionStart < s.durationS {
                    let windowStart = SystemProbe.now()
                    let input = try await context.processor.prepare(input: builder.userInput(noteWords: words))
                    var iterator = try TokenIterator(
                        input: input, model: context.model,
                        parameters: GenerateParameters(maxTokens: s.maxTokensPerWindow, temperature: 0))
                    guard iterator.next() != nil else { throw BenchError.noFirstToken }
                    let tFirst = SystemProbe.now()
                    var tLast = tFirst
                    var after = 0
                    while SystemProbe.now() - windowStart < s.dutyOnS, iterator.next() != nil {
                        after += 1
                        tLast = SystemProbe.now()
                    }
                    Stream.gpu.synchronize()
                    try writer.write(
                        SustainedRecord(
                            envID: envID, sessionID: sessionID, modelKey: modelKey, bits: bits, windowIndex: window,
                            tOffsetS: windowStart - sessionStart, genTokens: after, genS: tLast - tFirst,
                            thermal: SystemProbe.thermal, footprintBytes: SystemProbe.physFootprint
                        ).json())
                    window += 1
                    // Idle for the same wall time whatever the model's speed.
                    let rest = s.dutyOffS - max(0, (SystemProbe.now() - windowStart) - s.dutyOnS)
                    if rest > 0 { try await Task.sleep(nanoseconds: UInt64(rest * 1e9)) }
                }
            }
            try await finish(status: "ok", error: nil)
        } catch {
            try await finish(status: "error", error: String(describing: error))
        }
        Memory.clearCache()
    }

    // MARK: Quality

    struct QualityTask: Decodable {
        var task_id: String
        var prompt: String
        var max_tokens: Int
    }

    /// Tasks already answered in this env (so a relaunch resumes instead of
    /// writing duplicates that ingest would reject).
    static func doneQualityTasks(ctx: RunContext) -> Set<String> {
        guard let text = try? String(contentsOf: ctx.writer.url, encoding: .utf8) else { return [] }
        var done: Set<String> = []
        for line in text.split(separator: "\n") where line.contains("\"kind\": \"quality\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                obj["env_id"] as? String == ctx.envID,
                let m = obj["model_key"] as? String, let b = obj["bits"] as? Int, let t = obj["task_id"] as? String
            else { continue }
            done.insert("\(m)|\(b)|\(t)")
        }
        return done
    }

    /// Greedy generation for every task in quality/tasks.jsonl, every variant.
    /// Scoring happens in Python (benchkit.quality), not here.
    public static func runQuality(ctx: RunContext, tasksURL: URL, progress: @Sendable (String) -> Void) async throws {
        try ctx.writer.write(ctx.envRecord().json())
        _ = try BlockRunner.recoverFromKill(ctx: ctx)
        let tasks = try String(contentsOf: tasksURL, encoding: .utf8)
            .split(separator: "\n").filter { !$0.isEmpty }
            .map { try JSONDecoder().decode(QualityTask.self, from: Data($0.utf8)) }
        var rng = SplitMix64(seed: ctx.seed ^ 0x9)
        var variants: [(BenchConfig.Model, Int)] = []
        for m in ctx.config.enabledModels { for b in [4, 8] { variants.append((m, b)) } }
        let done = doneQualityTasks(ctx: ctx)
        for (model, bits) in rng.shuffled(variants) {
            let pending = tasks.filter { !done.contains("\(model.key)|\(bits)|\($0.task_id)") }
            progress("quality \(model.key) \(bits)-bit: \(pending.count) of \(tasks.count) tasks to run")
            if pending.isEmpty { continue }
            let container = try await ModelLoading.load(model, bits: bits, state: ctx.stateDirectory)
            let flags = model.templateFlags
            let writer = ctx.writer
            let envID = ctx.envID
            try await container.perform { context in
                for task in pending {
                    let additional = PromptBuilder.context(flags)
                    var output = ""
                    var count = 0
                    var status = "ok"
                    do {
                        let input = try await context.processor.prepare(
                            input: UserInput(chat: [.user(task.prompt)], additionalContext: additional))
                        let stream = try generate(
                            input: input, parameters: GenerateParameters(maxTokens: task.max_tokens, temperature: 0),
                            context: context)
                        for await item in stream {
                            switch item {
                            case .chunk(let text): output += text
                            case .info(let info): count = info.generationTokenCount
                            default: break
                            }
                        }
                    } catch {
                        status = "error"
                        output = String(describing: error)
                    }
                    try writer.write(
                        QualityRecord(
                            envID: envID, taskID: task.task_id, modelKey: model.key, bits: bits, output: output,
                            genTokens: count, status: status
                        ).json())
                }
            }
            Memory.clearCache()
        }
    }
}
