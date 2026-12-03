import Foundation

public enum Suite: String, Sendable, CaseIterable {
    case burst
    case selfcheck
    case libraryCheck = "library_check"
    case sustained
    case quality
}

/// One model load followed by a fixed list of runs.
public struct BlockPlan: Sendable, Equatable {
    public var suite: Suite
    public var blockID: String
    public var ordinal: Int
    public var modelKey: String
    public var bits: Int
    /// Blocks sharing a pair group are the A and B halves of one ABBA pair.
    public var pairGroup: String
    /// Prompt lengths for the measured runs, already shuffled.
    public var measuredPromptTargets: [Int]
    /// Warmup runs, one per distinct prompt length (cycled if there are more
    /// warmup runs than lengths). Kernels differ by sequence length, so a
    /// warmup at 512 tokens does not warm the 2048-token prefill.
    public var warmupPromptTargets: [Int]

    public static func warmups(count: Int, targets: [Int]) -> [Int] {
        let distinct = Array(Set(targets)).sorted()
        guard !distinct.isEmpty else { return [] }
        let n = max(count, distinct.count)
        return (0..<n).map { distinct[$0 % distinct.count] }
    }
}

/// SplitMix64: tiny, fully specified, identical on every platform. The
/// standard library's generator is not guaranteed to be stable across Swift
/// versions, which would make a published seed meaningless.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Unbiased integer in 0..<upper (rejection sampling, platform independent).
    public mutating func below(_ upper: Int) -> Int {
        precondition(upper > 0)
        let u = UInt64(upper)
        let limit = UInt64.max - (UInt64.max % u)
        while true {
            let x = next()
            if x < limit { return Int(x % u) }
        }
    }

    /// Fisher-Yates with `below`, so the permutation depends only on the seed.
    public mutating func shuffled<T>(_ items: [T]) -> [T] {
        var a = items
        guard a.count > 1 else { return a }
        for i in stride(from: a.count - 1, to: 0, by: -1) {
            let j = below(i + 1)
            a.swapAt(i, j)
        }
        return a
    }
}

public enum Scheduler {
    /// Seeds are kept below 2^53 so they survive a round trip through JSON
    /// readers that parse numbers as doubles.
    public static let maxSeed: UInt64 = (1 << 53) - 1

    /// Burst schedule (docs/DECISIONES.md, sections 5 and 6).
    ///
    /// Model order is shuffled. Each model gets `pairsPerModel` consecutive
    /// pairs of blocks, one 4-bit and one 8-bit, and the order inside a pair
    /// alternates (4-8, 8-4, 4-8, ...) starting from a seeded coin flip, so
    /// slow thermal drift hits both quantizations equally. Inside each block
    /// every prompt length appears `runsPerBlockPerLength` times, shuffled.
    public static func burst(config: BenchConfig, seed: UInt64) -> [BlockPlan] {
        var rng = SplitMix64(seed: seed)
        var plans: [BlockPlan] = []
        let models = rng.shuffled(config.enabledModels.map(\.key))
        for key in models {
            let fourFirst = rng.below(2) == 0
            for pair in 0..<config.burst.pairsPerModel {
                let order = (pair % 2 == 0) == fourFirst ? [4, 8] : [8, 4]
                for bits in order {
                    var targets: [Int] = []
                    for t in config.burst.promptTargets {
                        targets += Array(repeating: t, count: config.burst.runsPerBlockPerLength)
                    }
                    plans.append(
                        BlockPlan(
                            suite: .burst,
                            blockID: "burst-\(plans.count)-\(key)-\(bits)b",
                            ordinal: plans.count,
                            modelKey: key,
                            bits: bits,
                            pairGroup: "\(key)-p\(pair)",
                            measuredPromptTargets: rng.shuffled(targets),
                            warmupPromptTargets: BlockPlan.warmups(
                                count: config.burst.warmupRuns, targets: config.burst.promptTargets)
                        ))
                }
            }
        }
        return plans
    }

    /// Self-check: the same variant twice, back to back. The report refuses
    /// to publish if the two medians differ by more than the tolerance.
    public static func selfcheck(config: BenchConfig) -> [BlockPlan] {
        let sc = config.selfcheck
        return (0..<2).map { i in
            BlockPlan(
                suite: .selfcheck,
                blockID: "selfcheck-\(i)-\(sc.modelKey)-\(sc.bits)b",
                ordinal: i,
                modelKey: sc.modelKey,
                bits: sc.bits,
                pairGroup: "selfcheck",
                measuredPromptTargets: Array(repeating: sc.promptTarget, count: sc.runs),
                warmupPromptTargets: Array(repeating: sc.promptTarget, count: config.burst.warmupRuns)
            )
        }
    }

    /// Library check: one block per variant, a single run through the public
    /// `generate` API after warmup, compared against the harness median.
    public static func libraryCheck(config: BenchConfig, seed: UInt64) -> [BlockPlan] {
        var rng = SplitMix64(seed: seed ^ 0x1B)
        var plans: [BlockPlan] = []
        for key in rng.shuffled(config.enabledModels.map(\.key)) {
            for bits in rng.shuffled([4, 8]) {
                plans.append(
                    BlockPlan(
                        suite: .libraryCheck,
                        blockID: "libcheck-\(plans.count)-\(key)-\(bits)b",
                        ordinal: plans.count,
                        modelKey: key,
                        bits: bits,
                        pairGroup: "libcheck",
                        measuredPromptTargets: [512, 512, 512],
                        warmupPromptTargets: Array(repeating: 512, count: config.burst.warmupRuns)
                    ))
            }
        }
        return plans
    }

    /// Sustained sessions: every variant `reps` times, fully shuffled.
    public static func sustained(config: BenchConfig, seed: UInt64) -> [(modelKey: String, bits: Int, rep: Int)] {
        var rng = SplitMix64(seed: seed ^ 0x5)
        var items: [(String, Int, Int)] = []
        for m in config.enabledModels {
            for bits in [4, 8] {
                for rep in 0..<config.sustained.reps { items.append((m.key, bits, rep)) }
            }
        }
        return rng.shuffled(items).map { (modelKey: $0.0, bits: $0.1, rep: $0.2) }
    }
}
