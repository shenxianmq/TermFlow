import Darwin
import Foundation

@main
struct HarnessCLI {
    static func main() async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        let args = Array(CommandLine.arguments.dropFirst())
        guard let tier = args.first else {
            fputs("Usage: TermFlowE2EHarness <tier1|tier2|tier3|tier4|bench> --sshd-env <path> [--bastion-env <path>] --tmp-root <path> --data-dir <path> --ephemeral-root <path> --known-hosts <path> --project-root <path> --mock-responders <path> --app-bundle <path> --report <path>\n", stderr)
            Foundation.exit(2)
        }

        func argValue(_ flag: String) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        guard let sshdEnvPath = argValue("--sshd-env"),
              let tmpRootPath = argValue("--tmp-root"),
              let dataDirPath = argValue("--data-dir"),
              let ephemeralRootPath = argValue("--ephemeral-root"),
              let knownHostsPath = argValue("--known-hosts"),
              let projectRootPath = argValue("--project-root"),
              let mockRespondersPath = argValue("--mock-responders"),
              let appBundlePath = argValue("--app-bundle"),
              let reportPath = argValue("--report") else {
            fputs("Missing required CLI flag\n", stderr)
            Foundation.exit(2)
        }

        do {
            let sshdEnv = try JSONDecoder().decode(SSHDEnv.self, from: try Data(contentsOf: URL(fileURLWithPath: sshdEnvPath)))
            let bastionEnv: SSHDEnv? = try argValue("--bastion-env").map {
                try JSONDecoder().decode(SSHDEnv.self, from: try Data(contentsOf: URL(fileURLWithPath: $0)))
            }

            let ctx = E2EContext(
                projectRoot: URL(fileURLWithPath: projectRootPath),
                tmpRoot: URL(fileURLWithPath: tmpRootPath),
                sshdEnv: sshdEnv,
                bastionEnv: bastionEnv,
                dataDir: URL(fileURLWithPath: dataDirPath),
                ephemeralRoot: URL(fileURLWithPath: ephemeralRootPath),
                knownHostsURL: URL(fileURLWithPath: knownHostsPath),
                mockRespondersPath: URL(fileURLWithPath: mockRespondersPath),
                appBundleURL: URL(fileURLWithPath: appBundlePath)
            )

            var results: [TestCaseResult] = []
            var benchmarks: HarnessBenchmarks? = nil

            switch tier {
            case "tier1":
                results = await runTier1Features(ctx: ctx)
            case "tier2":
                results = await runTier2Boundaries(ctx: ctx)
            case "tier3":
                results = await runTier3Pairwise(ctx: ctx)
            case "tier4":
                results = await runTier4Workloads(ctx: ctx)
                benchmarks = await runTier4Benchmarks(ctx: ctx)
            case "bench":
                benchmarks = await runTier4Benchmarks(ctx: ctx)
            default:
                fputs("Unknown tier: \(tier)\n", stderr)
                Foundation.exit(2)
            }

            let passedCount = results.filter(\.passed).count
            let failedCount = results.count - passedCount
            let isoDate = ISO8601DateFormatter().string(from: Date())
            let report = HarnessReport(
                tier: tier,
                timestamp: isoDate,
                total: results.count,
                passed: passedCount,
                failed: failedCount,
                results: results,
                benchmarks: benchmarks
            )
            try writeHarnessReport(report, to: URL(fileURLWithPath: reportPath))

            let benchOK = benchmarks.map { b in
                (b.bm01?.passed ?? true) && (b.bm02?.passed ?? true) && (b.bm03?.passed ?? true) && (b.bm04?.passed ?? true)
            } ?? true

            if failedCount > 0 || !benchOK {
                Foundation.exit(1)
            }
            Foundation.exit(0)
        } catch {
            fputs("Harness fatal error: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }
}
