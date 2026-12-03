import Foundation

/// What a build was made from. Written by `scripts/gen_buildinfo.sh` into
/// `results/buildinfo.json` before every run, and copied into each record's
/// env. The report refuses to publish rows whose commit is "unknown".
public struct BuildInfo: Codable, Sendable, Equatable {
    public var repoCommit: String
    public var repoDirty: Bool
    public var mlxSwiftVersion: String
    public var mlxSwiftLMVersion: String
    public var harnessVersion: String

    public static let unknown = BuildInfo(
        repoCommit: "unknown", repoDirty: true, mlxSwiftVersion: "unknown",
        mlxSwiftLMVersion: "unknown", harnessVersion: BenchCoreInfo.harnessVersion)

    public init(
        repoCommit: String, repoDirty: Bool, mlxSwiftVersion: String, mlxSwiftLMVersion: String,
        harnessVersion: String
    ) {
        self.repoCommit = repoCommit
        self.repoDirty = repoDirty
        self.mlxSwiftVersion = mlxSwiftVersion
        self.mlxSwiftLMVersion = mlxSwiftLMVersion
        self.harnessVersion = harnessVersion
    }

    enum CodingKeys: String, CodingKey {
        case repoCommit = "repo_commit"
        case repoDirty = "repo_dirty"
        case mlxSwiftVersion = "mlx_swift_version"
        case mlxSwiftLMVersion = "mlx_swift_lm_version"
        case harnessVersion = "harness_version"
    }

    /// Commit string as stored in records: a dirty tree is marked so a number
    /// can never claim to come from a commit it did not come from.
    public var commitForRecords: String { repoDirty ? repoCommit + "-dirty" : repoCommit }
}

public enum BenchCoreInfo {
    public static let harnessVersion = "0.1.0"
}

/// `config/bench.json`. One file drives the Mac CLI and the iPhone app.
public struct BenchConfig: Codable, Sendable, Equatable {
    public struct Variant: Codable, Sendable, Equatable {
        public var id: String
        public var revision: String
    }

    public struct Model: Codable, Sendable, Equatable {
        public var key: String
        public var family: String
        public var paramsB: Double
        public var enabled: Bool
        /// Values passed to the chat template, e.g. {"enable_thinking": false}
        /// for Qwen3. Only booleans are needed today.
        public var templateFlags: [String: Bool]
        /// End-of-turn tokens, as in mlx-swift-lm's LLMRegistry. Only used
        /// where text is generated for reading (quality, library check);
        /// timed burst runs ignore EOS on purpose (DECISIONES, section 1).
        public var extraEOS: [String]
        public var variants: [String: Variant]  // "4" and "8"

        enum CodingKeys: String, CodingKey {
            case key, family, enabled, variants
            case paramsB = "params_b"
            case templateFlags = "template_flags"
            case extraEOS = "extra_eos"
        }

        public func variant(bits: Int) -> Variant? { variants[String(bits)] }
    }

    public struct Burst: Codable, Sendable, Equatable {
        public var promptTargets: [Int]
        public var genTokens: Int
        public var warmupRuns: Int
        /// Number of (4-bit block, 8-bit block) pairs per model. The pair is
        /// the statistical unit for the 4 vs 8 bit comparison.
        public var pairsPerModel: Int
        public var runsPerBlockPerLength: Int
        public var cooldownS: Double
        public var idleBaselineS: Double
        public var nominalTimeoutS: Double

        enum CodingKeys: String, CodingKey {
            case promptTargets = "prompt_targets"
            case genTokens = "gen_tokens"
            case warmupRuns = "warmup_runs"
            case pairsPerModel = "pairs_per_model"
            case runsPerBlockPerLength = "runs_per_block_per_length"
            case cooldownS = "cooldown_s"
            case idleBaselineS = "idle_baseline_s"
            case nominalTimeoutS = "nominal_timeout_s"
        }
    }

    public struct Sustained: Codable, Sendable, Equatable {
        public var promptTarget: Int
        public var durationS: Double
        public var dutyOnS: Double
        public var dutyOffS: Double
        public var reps: Int
        public var maxTokensPerWindow: Int

        enum CodingKeys: String, CodingKey {
            case promptTarget = "prompt_target"
            case durationS = "duration_s"
            case dutyOnS = "duty_on_s"
            case dutyOffS = "duty_off_s"
            case reps
            case maxTokensPerWindow = "max_tokens_per_window"
        }
    }

    public struct SelfCheck: Codable, Sendable, Equatable {
        public var modelKey: String
        public var bits: Int
        public var promptTarget: Int
        public var runs: Int
        public var tolerance: Double

        enum CodingKeys: String, CodingKey {
            case modelKey = "model_key"
            case bits
            case promptTarget = "prompt_target"
            case runs
            case tolerance
        }
    }

    public var models: [Model]
    public var burst: Burst
    public var sustained: Sustained
    public var selfcheck: SelfCheck
    public var hashTokens: Int

    enum CodingKeys: String, CodingKey {
        case models, burst, sustained, selfcheck
        case hashTokens = "hash_tokens"
    }

    public var enabledModels: [Model] { models.filter(\.enabled) }

    public func model(_ key: String) -> Model? { models.first { $0.key == key } }

    public static func load(from url: URL) throws -> (BenchConfig, sha256: String) {
        let data = try Data(contentsOf: url)
        let config = try JSONDecoder().decode(BenchConfig.self, from: data)
        try config.validate()
        return (config, SHA256.hex(data))
    }

    public func validate() throws {
        func fail(_ msg: String) -> Error { BenchConfigError(message: msg) }
        if enabledModels.isEmpty { throw fail("no enabled models") }
        let keys = models.map(\.key)
        if Set(keys).count != keys.count { throw fail("duplicate model keys") }
        for m in models {
            for bits in [4, 8] where m.variant(bits: bits) == nil {
                throw fail("model \(m.key) has no \(bits)-bit variant")
            }
            for (_, v) in m.variants where v.revision.isEmpty || v.revision == "main" {
                // A moving branch is not reproducible.
                throw fail("model \(m.key) variant \(v.id) must pin a commit, not \"\(v.revision)\"")
            }
        }
        if burst.genTokens < 2 { throw fail("gen_tokens must be >= 2") }
        if burst.pairsPerModel < 3 {
            throw fail("pairs_per_model must be >= 3: fewer pairs give no confidence interval")
        }
        if burst.promptTargets.isEmpty { throw fail("prompt_targets is empty") }
        if model(selfcheck.modelKey) == nil { throw fail("selfcheck model not found") }
        if sustained.dutyOnS <= 0 || sustained.durationS <= 0 { throw fail("bad sustained timing") }
        if hashTokens < 1 || hashTokens > burst.genTokens { throw fail("hash_tokens out of range") }
    }
}

public struct BenchConfigError: Error, CustomStringConvertible {
    public var message: String
    public var description: String { "config error: \(message)" }
}
