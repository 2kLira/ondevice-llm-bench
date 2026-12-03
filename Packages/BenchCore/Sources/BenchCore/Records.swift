import Foundation

/// Records written by the harness, one JSON object per line.
///
/// The field names here are a contract with `analysis/benchkit/schema.py`.
/// `schema/fields.json` is generated from the Python side and
/// `RecordContractTests` fails if the two drift apart.
public enum Schema {
    public static let version = 1
    public static let origin = "harness"
}

public enum Thermal: Int, Sendable {
    case nominal = 0, fair = 1, serious = 2, critical = 3
}

private func header(_ kind: String, _ envID: String) -> [(String, RecordValue)] {
    [
        ("schema", .int(Schema.version)),
        ("origin", .string(Schema.origin)),
        ("kind", .string(kind)),
        ("env_id", .string(envID)),
    ]
}

public struct EnvRecord: Sendable {
    public var envID: String
    public var deviceKind: String  // "mac" | "iphone"
    public var deviceModel: String
    public var osVersion: String
    public var ramBytes: Int
    public var lowPowerMode: Bool
    public var build: BuildInfo
    public var orderSeed: UInt64
    public var configSHA256: String

    public init(
        envID: String, deviceKind: String, deviceModel: String, osVersion: String, ramBytes: Int,
        lowPowerMode: Bool, build: BuildInfo, orderSeed: UInt64, configSHA256: String
    ) {
        self.envID = envID
        self.deviceKind = deviceKind
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.ramBytes = ramBytes
        self.lowPowerMode = lowPowerMode
        self.build = build
        self.orderSeed = orderSeed
        self.configSHA256 = configSHA256
    }

    public func json() -> RecordObject {
        RecordObject(
            header("env", envID) + [
                ("device_kind", .string(deviceKind)),
                ("device_model", .string(deviceModel)),
                ("os_version", .string(osVersion)),
                ("ram_bytes", .int(ramBytes)),
                ("low_power_mode", .bool(lowPowerMode)),
                ("repo_commit", .string(build.repoCommit)),
                ("mlx_swift_version", .string(build.mlxSwiftVersion)),
                ("mlx_swift_lm_version", .string(build.mlxSwiftLMVersion)),
                // Seeds are UInt64; JSON ints above 2^53 lose precision in
                // some readers, so the seed is kept below that (see Schedule).
                ("order_seed", .int(Int(orderSeed))),
                ("config_sha256", .string(configSHA256)),
                ("harness_version", .string(build.harnessVersion)),
            ])
    }
}

public struct BlockRecord: Sendable {
    public var envID: String
    public var plan: BlockPlan
    public var modelID: String
    public var revision: String
    public var cooldownWaitS: Double
    public var thermalAtStart: Thermal
    public var idleStart: Double
    public var idleEnd: Double

    public init(
        envID: String, plan: BlockPlan, modelID: String, revision: String, cooldownWaitS: Double,
        thermalAtStart: Thermal, idleStart: Double, idleEnd: Double
    ) {
        self.envID = envID
        self.plan = plan
        self.modelID = modelID
        self.revision = revision
        self.cooldownWaitS = cooldownWaitS
        self.thermalAtStart = thermalAtStart
        self.idleStart = idleStart
        self.idleEnd = idleEnd
    }

    public func json() -> RecordObject {
        RecordObject(
            header("block", envID) + [
                ("suite", .string(plan.suite.rawValue)),
                ("block_id", .string(plan.blockID)),
                ("model_key", .string(plan.modelKey)),
                ("model_id", .string(modelID)),
                ("revision", .string(revision)),
                ("bits", .int(plan.bits)),
                ("ordinal", .int(plan.ordinal)),
                ("pair_group", .string(plan.pairGroup)),
                ("cooldown_wait_s", .double(cooldownWaitS)),
                ("thermal_at_start", .int(thermalAtStart.rawValue)),
                ("idle_start", .double(idleStart)),
                ("idle_end", .double(idleEnd)),
            ])
    }
}

public struct LoadRecord: Sendable {
    public var envID: String
    public var blockID: String
    public var modelKey: String
    public var bits: Int
    public var status: String  // "ok" | "error" | "killed"
    public var loadS: Double?
    public var footprintAfterBytes: Int?
    public var osAvailableAfterBytes: Int?
    public var error: String?

    public init(
        envID: String, blockID: String, modelKey: String, bits: Int, status: String, loadS: Double?,
        footprintAfterBytes: Int?, osAvailableAfterBytes: Int?, error: String?
    ) {
        self.envID = envID
        self.blockID = blockID
        self.modelKey = modelKey
        self.bits = bits
        self.status = status
        self.loadS = loadS
        self.footprintAfterBytes = footprintAfterBytes
        self.osAvailableAfterBytes = osAvailableAfterBytes
        self.error = error
    }

    public func json() -> RecordObject {
        RecordObject(
            header("load", envID) + [
                ("block_id", .string(blockID)),
                ("model_key", .string(modelKey)),
                ("bits", .int(bits)),
                ("status", .string(status)),
                ("load_s", .from(loadS)),
                ("footprint_after_bytes", .from(footprintAfterBytes)),
                ("os_available_after_bytes", .from(osAvailableAfterBytes)),
                ("error", .from(error)),
            ])
    }
}

/// One timed generation. All times are unix seconds from the same clock.
public struct RunRecord: Sendable {
    public var envID: String
    public var suite: Suite
    public var blockID: String
    public var phase: String  // "warmup" | "measured"
    public var seq: Int
    public var modelKey: String
    public var bits: Int
    public var promptTarget: Int
    public var promptTokens: Int
    public var genTokens: Int
    public var tStart: Double
    public var tTokenized: Double
    public var tFirstToken: Double
    public var tEnd: Double
    public var peakMLXBytes: Int
    public var footprintStartBytes: Int?
    public var footprintPeakBytes: Int?
    public var osAvailableStartBytes: Int?
    public var thermalStart: Thermal
    public var thermalEnd: Thermal
    public var outputHash64: String
    public var libDecodeTokS: Double?
    public var libPrefillTokS: Double?
    public var libGenTokens: Int?
    public var status: String
    public var error: String?

    public init(
        envID: String, suite: Suite, blockID: String, phase: String, seq: Int, modelKey: String,
        bits: Int, promptTarget: Int, promptTokens: Int, genTokens: Int, tStart: Double,
        tTokenized: Double, tFirstToken: Double, tEnd: Double, peakMLXBytes: Int,
        footprintStartBytes: Int?, footprintPeakBytes: Int?, osAvailableStartBytes: Int?,
        thermalStart: Thermal, thermalEnd: Thermal, outputHash64: String,
        libDecodeTokS: Double? = nil, libPrefillTokS: Double? = nil, libGenTokens: Int? = nil,
        status: String = "ok", error: String? = nil
    ) {
        self.envID = envID
        self.suite = suite
        self.blockID = blockID
        self.phase = phase
        self.seq = seq
        self.modelKey = modelKey
        self.bits = bits
        self.promptTarget = promptTarget
        self.promptTokens = promptTokens
        self.genTokens = genTokens
        self.tStart = tStart
        self.tTokenized = tTokenized
        self.tFirstToken = tFirstToken
        self.tEnd = tEnd
        self.peakMLXBytes = peakMLXBytes
        self.footprintStartBytes = footprintStartBytes
        self.footprintPeakBytes = footprintPeakBytes
        self.osAvailableStartBytes = osAvailableStartBytes
        self.thermalStart = thermalStart
        self.thermalEnd = thermalEnd
        self.outputHash64 = outputHash64
        self.libDecodeTokS = libDecodeTokS
        self.libPrefillTokS = libPrefillTokS
        self.libGenTokens = libGenTokens
        self.status = status
        self.error = error
    }

    /// Time to first token: prompt string to first token id, including the
    /// chat template and tokenization (docs/DECISIONES.md, section 3).
    public var ttftS: Double { tFirstToken - tStart }
    /// Prefill: tokenized prompt to first token id.
    public var prefillS: Double { tFirstToken - tTokenized }
    /// Decode covers genTokens - 1 intervals: the clock starts when the first
    /// token exists, so the first token is not part of the decode interval.
    public var decodeS: Double { tEnd - tFirstToken }
    public var prefillTokS: Double? { prefillS > 0 ? Double(promptTokens) / prefillS : nil }
    /// The library's own figure when this run went through `generate`
    /// (library_check measured runs), otherwise the harness's own timing.
    public var decodeTokS: Double? {
        if let libDecodeTokS { return libDecodeTokS }
        return decodeS > 0 && genTokens > 1 ? Double(genTokens - 1) / decodeS : nil
    }

    public func json() -> RecordObject {
        let ok = status == "ok"
        return RecordObject(
            header("run", envID) + [
                ("suite", .string(suite.rawValue)),
                ("block_id", .string(blockID)),
                ("phase", .string(phase)),
                ("seq", .int(seq)),
                ("model_key", .string(modelKey)),
                ("bits", .int(bits)),
                ("prompt_target", .int(promptTarget)),
                ("prompt_tokens", .int(promptTokens)),
                ("gen_tokens", .int(genTokens)),
                ("t_start", .double(tStart)),
                ("t_tokenized", .double(tTokenized)),
                ("t_first_token", .double(tFirstToken)),
                ("t_end", .double(tEnd)),
                ("ttft_s", ok ? .double(ttftS) : .null),
                ("prefill_s", ok ? .double(prefillS) : .null),
                ("decode_s", ok ? .double(decodeS) : .null),
                ("prefill_tok_s", ok ? .from(prefillTokS) : .null),
                ("decode_tok_s", ok ? .from(decodeTokS) : .null),
                ("peak_mlx_bytes", .int(peakMLXBytes)),
                ("footprint_start_bytes", .from(footprintStartBytes)),
                ("footprint_peak_bytes", .from(footprintPeakBytes)),
                ("os_available_start_bytes", .from(osAvailableStartBytes)),
                ("thermal_start", .int(thermalStart.rawValue)),
                ("thermal_end", .int(thermalEnd.rawValue)),
                ("output_hash64", .string(outputHash64)),
                ("lib_decode_tok_s", .from(libDecodeTokS)),
                ("lib_prefill_tok_s", .from(libPrefillTokS)),
                ("lib_gen_tokens", .from(libGenTokens)),
                ("status", .string(status)),
                ("error", .from(error)),
            ])
    }
}

public struct SessionRecord: Sendable {
    public var envID: String
    public var sessionID: String
    public var modelKey: String
    public var bits: Int
    public var rep: Int
    public var dutyOnS: Double
    public var dutyOffS: Double
    public var durationS: Double
    public var batteryStart: Double?
    public var batteryEnd: Double?
    public var thermalStart: Thermal
    public var thermalEnd: Thermal
    public var status: String
    public var error: String?

    public init(
        envID: String, sessionID: String, modelKey: String, bits: Int, rep: Int, dutyOnS: Double,
        dutyOffS: Double, durationS: Double, batteryStart: Double?, batteryEnd: Double?,
        thermalStart: Thermal, thermalEnd: Thermal, status: String, error: String?
    ) {
        self.envID = envID
        self.sessionID = sessionID
        self.modelKey = modelKey
        self.bits = bits
        self.rep = rep
        self.dutyOnS = dutyOnS
        self.dutyOffS = dutyOffS
        self.durationS = durationS
        self.batteryStart = batteryStart
        self.batteryEnd = batteryEnd
        self.thermalStart = thermalStart
        self.thermalEnd = thermalEnd
        self.status = status
        self.error = error
    }

    public func json() -> RecordObject {
        RecordObject(
            header("session", envID) + [
                ("session_id", .string(sessionID)),
                ("model_key", .string(modelKey)),
                ("bits", .int(bits)),
                ("rep", .int(rep)),
                ("duty_on_s", .double(dutyOnS)),
                ("duty_off_s", .double(dutyOffS)),
                ("duration_s", .double(durationS)),
                ("battery_start", .from(batteryStart)),
                ("battery_end", .from(batteryEnd)),
                ("thermal_start", .int(thermalStart.rawValue)),
                ("thermal_end", .int(thermalEnd.rawValue)),
                ("status", .string(status)),
                ("error", .from(error)),
            ])
    }
}

public struct SustainedRecord: Sendable {
    public var envID: String
    public var sessionID: String
    public var modelKey: String
    public var bits: Int
    public var windowIndex: Int
    public var tOffsetS: Double
    public var genTokens: Int
    public var genS: Double
    public var thermal: Thermal
    public var footprintBytes: Int?

    public init(
        envID: String, sessionID: String, modelKey: String, bits: Int, windowIndex: Int,
        tOffsetS: Double, genTokens: Int, genS: Double, thermal: Thermal, footprintBytes: Int?
    ) {
        self.envID = envID
        self.sessionID = sessionID
        self.modelKey = modelKey
        self.bits = bits
        self.windowIndex = windowIndex
        self.tOffsetS = tOffsetS
        self.genTokens = genTokens
        self.genS = genS
        self.thermal = thermal
        self.footprintBytes = footprintBytes
    }

    public func json() -> RecordObject {
        RecordObject(
            header("sustained", envID) + [
                ("session_id", .string(sessionID)),
                ("model_key", .string(modelKey)),
                ("bits", .int(bits)),
                ("window_index", .int(windowIndex)),
                ("t_offset_s", .double(tOffsetS)),
                ("gen_tokens", .int(genTokens)),
                ("gen_s", .double(genS)),
                ("tok_s", genS > 0 ? .double(Double(genTokens) / genS) : .null),
                ("thermal", .int(thermal.rawValue)),
                ("footprint_bytes", .from(footprintBytes)),
            ])
    }
}

public struct QualityRecord: Sendable {
    public var envID: String
    public var taskID: String
    public var modelKey: String
    public var bits: Int
    public var output: String
    public var genTokens: Int
    public var status: String

    public init(
        envID: String, taskID: String, modelKey: String, bits: Int, output: String, genTokens: Int,
        status: String
    ) {
        self.envID = envID
        self.taskID = taskID
        self.modelKey = modelKey
        self.bits = bits
        self.output = output
        self.genTokens = genTokens
        self.status = status
    }

    public func json() -> RecordObject {
        RecordObject(
            header("quality", envID) + [
                ("task_id", .string(taskID)),
                ("model_key", .string(modelKey)),
                ("bits", .int(bits)),
                ("output", .string(output)),
                ("gen_tokens", .int(genTokens)),
                ("status", .string(status)),
            ])
    }
}
