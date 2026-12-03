// bench: Mac command line harness. scripts/run_mac.sh drives it; running it
// by hand is fine too. Every measuring command appends JSONL records to --out.
//
//   bench info
//   bench download                       fetch every enabled variant at its pinned revision
//   bench plan       --suite S --seed N  print the block schedule as JSON lines
//   bench run-block  --suite S --seed N --index I --env-id E --out F
//   bench sustained  --seed N --env-id E --out F
//   bench quality    --seed N --env-id E --out F --tasks quality/tasks.jsonl
//   bench recover    --seed N --env-id E --out F   record a process of env E that died
//
// Common options: --config config/bench.json --prompts prompts/conversation.json
//                 --buildinfo results/buildinfo.json --state results/.state

import BenchCore
import BenchMLX
import Foundation

struct Args {
    var command: String
    var options: [String: String]

    init(_ argv: [String]) throws {
        guard argv.count >= 2 else { throw UsageError("missing command") }
        command = argv[1]
        options = [:]
        var i = 2
        while i < argv.count {
            let key = argv[i]
            guard key.hasPrefix("--"), i + 1 < argv.count else { throw UsageError("bad option \(key)") }
            options[String(key.dropFirst(2))] = argv[i + 1]
            i += 2
        }
    }

    func string(_ k: String, default d: String? = nil) throws -> String {
        if let v = options[k] ?? d { return v }
        throw UsageError("missing --\(k)")
    }

    func int(_ k: String) throws -> Int {
        guard let v = Int(try string(k)) else { throw UsageError("--\(k) must be an integer") }
        return v
    }

    func seed() throws -> UInt64 {
        guard let v = UInt64(try string("seed")), v <= Scheduler.maxSeed else {
            throw UsageError("--seed must be an integer in 0...\(Scheduler.maxSeed)")
        }
        return v
    }

    func url(_ k: String, default d: String) throws -> URL { URL(fileURLWithPath: try string(k, default: d)) }
}

struct UsageError: Error, CustomStringConvertible {
    var description: String
    init(_ s: String) { description = s }
}

func loadBuildInfo(_ url: URL) -> BuildInfo {
    guard let data = try? Data(contentsOf: url), let b = try? JSONDecoder().decode(BuildInfo.self, from: data) else {
        FileHandle.standardError.write(Data("warning: \(url.path) missing, recording build as unknown\n".utf8))
        return .unknown
    }
    return b
}

func makeContext(_ a: Args) throws -> RunContext {
    let (config, sha) = try BenchConfig.load(from: try a.url("config", default: "config/bench.json"))
    let conversation = try ConversationSpec.load(from: try a.url("prompts", default: "prompts/conversation.json"))
    return RunContext(
        config: config, configSHA256: sha, conversation: conversation,
        build: loadBuildInfo(try a.url("buildinfo", default: "results/buildinfo.json")),
        envID: try a.string("env-id"), seed: try a.seed(), writer: try JSONLWriter(url: try a.url("out", default: "")),
        stateDirectory: try a.url("state", default: "results/.state"))
}

func suite(_ a: Args) throws -> Suite {
    guard let s = Suite(rawValue: try a.string("suite")), [.burst, .selfcheck, .libraryCheck].contains(s) else {
        throw UsageError("--suite must be burst, selfcheck or library_check")
    }
    return s
}

let log: @Sendable (String) -> Void = { print($0) }

do {
    let a = try Args(CommandLine.arguments)
    switch a.command {
    case "info":
        print("device_model \(SystemProbe.deviceModel)")
        print("os_version   \(SystemProbe.osVersion)")
        print("ram_bytes    \(SystemProbe.ramBytes)")
        print("thermal      \(SystemProbe.thermal)")
        print("low_power    \(SystemProbe.lowPowerMode)")

    case "download":
        let (config, _) = try BenchConfig.load(from: try a.url("config", default: "config/bench.json"))
        try await Downloads.prefetch(
            config: config, state: try a.url("state", default: "results/.state"), progress: log)

    case "plan":
        let (config, _) = try BenchConfig.load(from: try a.url("config", default: "config/bench.json"))
        for p in Suites.blocks(for: try suite(a), config: config, seed: try a.seed()) {
            print(#"{"index": \#(p.ordinal), "block_id": "\#(p.blockID)", "model_key": "\#(p.modelKey)", "bits": \#(p.bits), "runs": \#(p.warmupPromptTargets.count + p.measuredPromptTargets.count)}"#)
        }

    case "run-block":
        let ctx = try makeContext(a)
        let s = try suite(a)
        let plans = Suites.blocks(for: s, config: ctx.config, seed: ctx.seed)
        let index = try a.int("index")
        guard plans.indices.contains(index) else { throw UsageError("--index out of range 0..<\(plans.count)") }
        try ctx.writer.write(ctx.envRecord().json())
        if let killed = try BlockRunner.recoverFromKill(ctx: ctx) {
            print("previous process died in \(killed.modelKey) \(killed.bits)-bit; recorded as killed")
        }
        print("block \(index + 1)/\(plans.count): \(plans[index].blockID)")
        try await Suites.runOneBlock(plans[index], ctx: ctx, progress: log)

    case "recover":
        let ctx = try makeContext(a)
        if let killed = try BlockRunner.recoverFromKill(ctx: ctx) {
            try ctx.writer.write(ctx.envRecord().json())
            print("a process died in \(killed.modelKey) \(killed.bits)-bit; recorded as killed")
        }

    case "sustained":
        try await Suites.runSustained(ctx: try makeContext(a), progress: log)

    case "quality":
        try await Suites.runQuality(
            ctx: try makeContext(a), tasksURL: try a.url("tasks", default: "quality/tasks.jsonl"), progress: log)

    default:
        throw UsageError("unknown command \(a.command)")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
