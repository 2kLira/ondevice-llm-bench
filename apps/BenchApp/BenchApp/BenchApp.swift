import BenchCore
import BenchMLX
import SwiftUI
import UIKit

/// iPhone harness. Runs exactly the same BenchMLX code as the Mac CLI.
///
/// Two ways to drive it:
///  * scripts/run_iphone.sh launches it with arguments, e.g.
///      -suite burst -seed 123 -envid iphone-...  (or -suite download)
///    and polls Documents/status.txt until the suite is done.
///  * by hand, with the buttons. Results end up in
///    Documents/results/<env-id>/<suite>.jsonl (visible in Finder's Files tab).
@main
struct BenchApp: App {
    @StateObject private var model = BenchViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear { model.startFromLaunchArguments() }
        }
    }
}

@MainActor
final class BenchViewModel: ObservableObject {
    @Published var log: [String] = []
    @Published var running = false
    @Published var envID: String
    @Published var seed: UInt64

    private var consumedLaunchArguments = false
    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    init() {
        // Stored under keys that launch arguments never use ("-seed" and
        // "-envid" land in UserDefaults' argument domain and would otherwise
        // be shadowed by, or shadow, the stored session).
        let defaults = UserDefaults.standard
        if let e = defaults.string(forKey: "storedEnvID"), let s = defaults.string(forKey: "storedSeed"),
            let v = UInt64(s)
        {
            envID = e
            seed = v
        } else {
            let session = BenchViewModel.newSession()
            envID = session.0
            seed = session.1
            BenchViewModel.store(session.0, session.1)
        }
    }

    static func newSession() -> (String, UInt64) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        return ("iphone-\(SystemProbe.deviceModel)-\(stamp)", UInt64.random(in: 0...Scheduler.maxSeed))
    }

    static func store(_ envID: String, _ seed: UInt64) {
        UserDefaults.standard.set(envID, forKey: "storedEnvID")
        UserDefaults.standard.set(String(seed), forKey: "storedSeed")
    }

    func newSessionTapped() {
        let session = BenchViewModel.newSession()
        envID = session.0
        seed = session.1
        BenchViewModel.store(envID, seed)
        append("new session \(envID), seed \(seed)")
    }

    /// Reads "-suite burst -seed 123 -envid X" launch arguments (they land in
    /// UserDefaults' argument domain) or the BENCH_SUITE / BENCH_SEED /
    /// BENCH_ENV_ID environment variables.
    func startFromLaunchArguments() {
        guard !consumedLaunchArguments else { return }
        consumedLaunchArguments = true
        let args = UserDefaults.standard
        let env = ProcessInfo.processInfo.environment
        guard let suite = args.string(forKey: "suite") ?? env["BENCH_SUITE"] else { return }
        if let e = args.string(forKey: "envid") ?? env["BENCH_ENV_ID"] { envID = e }
        if let s = args.string(forKey: "seed") ?? env["BENCH_SEED"], let v = UInt64(s), v <= Scheduler.maxSeed {
            seed = v
        }
        // Launched by the script: its session becomes the stored one, so the
        // buttons continue the same env.
        BenchViewModel.store(envID, seed)
        run(suite)
    }

    func append(_ line: String) {
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    private func setStatus(_ s: String) {
        try? (s + "\n").write(to: documents.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
    }

    func run(_ suiteName: String) {
        guard !running else { return }
        running = true
        // A sleeping screen suspends the app and its GPU work.
        UIApplication.shared.isIdleTimerDisabled = true
        setStatus("running \(suiteName) \(Int(Date().timeIntervalSince1970))")
        // Heartbeat: run_iphone.sh treats a status older than 5 minutes as a
        // killed app and relaunches it.
        Task { @MainActor in
            while self.running {
                self.setStatus("running \(suiteName) \(Int(Date().timeIntervalSince1970))")
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        let envID = envID
        let seed = seed
        let documents = documents
        append("start \(suiteName) env \(envID)")
        Task.detached(priority: .userInitiated) {
            let progress: @Sendable (String) -> Void = { line in Task { @MainActor in self.append(line) } }
            let status: String
            do {
                try await BenchViewModel.execute(
                    suiteName, envID: envID, seed: seed, documents: documents, progress: progress)
                status = "done \(suiteName)"
            } catch {
                progress("error: \(error)")
                status = "failed \(suiteName): \(error)"
            }
            await MainActor.run {
                self.setStatus(status)
                self.running = false
                UIApplication.shared.isIdleTimerDisabled = false
                self.append(status)
            }
        }
    }

    nonisolated static func execute(
        _ suiteName: String, envID: String, seed: UInt64, documents: URL, progress: @escaping @Sendable (String) -> Void
    ) async throws {
        let bundle = Bundle.main
        guard let configURL = bundle.url(forResource: "bench", withExtension: "json"),
            let promptsURL = bundle.url(forResource: "conversation", withExtension: "json")
        else { throw AppError("config or prompts missing from the app bundle") }
        let (config, sha) = try BenchConfig.load(from: configURL)
        let state = documents.appendingPathComponent("state")

        if suiteName == "download" {
            try await Downloads.prefetch(config: config, state: state, progress: progress)
            return
        }

        var build = BuildInfo.unknown
        if let url = bundle.url(forResource: "buildinfo", withExtension: "json"),
            let b = try? JSONDecoder().decode(BuildInfo.self, from: Data(contentsOf: url))
        {
            build = b
        } else {
            progress("warning: buildinfo.json not bundled; rows will say unknown and cannot be published")
        }
        let out = documents.appendingPathComponent("results/\(envID)/\(suiteName).jsonl")
        let ctx = RunContext(
            config: config, configSHA256: sha, conversation: try ConversationSpec.load(from: promptsURL),
            build: build, envID: envID, seed: seed, writer: try JSONLWriter(url: out), stateDirectory: state)

        switch suiteName {
        case "sustained":
            try await Suites.runSustained(ctx: ctx, progress: progress)
        default:
            guard let suite = Suite(rawValue: suiteName), [.burst, .selfcheck, .libraryCheck].contains(suite) else {
                throw AppError("unknown suite \(suiteName)")
            }
            try await Suites.runBlocksInProcess(suite, ctx: ctx, progress: progress)
        }
    }
}

struct AppError: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

struct ContentView: View {
    @ObservedObject var model: BenchViewModel

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(SystemProbe.deviceModel) · \(SystemProbe.osVersion)").font(.footnote.monospaced())
                Text("session \(model.envID)\nseed \(model.seed)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                Text("Before measuring: airplane mode (Wi-Fi may stay on for the script), not charging, Low Power Mode off, brightness fixed. Keep the app in front.")
                    .font(.caption)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 8) {
                    ForEach(["download", "selfcheck", "burst", "library_check", "sustained"], id: \.self) { s in
                        Button(s) { model.run(s) }.buttonStyle(.bordered).disabled(model.running)
                    }
                    Button("new session") { model.newSessionTapped() }.buttonStyle(.bordered).disabled(model.running)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(model.log.enumerated()), id: \.offset) { i, line in
                                Text(line).font(.caption2.monospaced()).id(i)
                            }
                        }
                    }
                    .onChange(of: model.log.count) { _, n in proxy.scrollTo(n - 1) }
                }
            }
            .padding()
            .navigationTitle("LLM Bench")
        }
    }
}
