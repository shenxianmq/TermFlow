import XCTest
@testable import TermFlowCore

final class SnippetBenchmarkTests: XCTestCase {
    private struct QueryMetric: Codable {
        let query: String
        let iterations: Int
        let matchCount: Int
        let p50Ms: Double
        let p95Ms: Double
        let maxMs: Double
        let meanMs: Double
    }

    private struct BenchmarkReport: Codable {
        let generatedAt: String
        let buildConfiguration: String
        let snippetCount: Int
        let queries: [String]
        let iterationsPerQuery: Int
        let overallP50Ms: Double
        let overallP95Ms: Double
        let overallMaxMs: Double
        let overallMeanMs: Double
        let thresholdP95Ms: Double
        let passed: Bool
        let perQuery: [QueryMetric]
    }

    func testSnippetMatcher5000BenchmarkUnder5msP95() throws {
        let snippets = generateBenchmarkSnippets(totalCount: 5_000)
        XCTAssertEqual(snippets.count, 5_000)

        let queries = ["pu", "dock", "gitp", "id_rsa", "sync"]
        try runBenchmark(
            suiteName: "ASCII-5000",
            reportFileName: "core-benchmark.json",
            snippets: snippets,
            queries: queries
        )
    }

    func testSnippetMatcherChinese5000BenchmarkUnder5msP95() throws {
        let snippets = generateChineseBenchmarkSnippets(totalCount: 5_000)
        XCTAssertEqual(snippets.count, 5_000)

        let queries = ["部署", "日志", "重启", "容器", "备份"]
        try runBenchmark(
            suiteName: "Chinese-5000",
            reportFileName: "core-benchmark-zh.json",
            snippets: snippets,
            queries: queries
        )
    }

    private func runBenchmark(
        suiteName: String,
        reportFileName: String,
        snippets: [Snippet],
        queries: [String]
    ) throws {
        let matcher = SnippetMatcher()
        let warmupIterations = 3
        let measuredIterations = 25

        // Warmup
        for _ in 0..<warmupIterations {
            for q in queries {
                _ = matcher.match(query: q, in: snippets, limit: 8)
            }
        }

        var allTimingsMs: [Double] = []
        allTimingsMs.reserveCapacity(queries.count * measuredIterations)
        var perQueryMetrics: [QueryMetric] = []

        for query in queries {
            var timings: [Double] = []
            timings.reserveCapacity(measuredIterations)
            var lastCount = 0

            for _ in 0..<measuredIterations {
                let start = CFAbsoluteTimeGetCurrent()
                let results = matcher.match(query: query, in: snippets, limit: 8)
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                lastCount = results.count
                timings.append(elapsedMs)
                allTimingsMs.append(elapsedMs)
            }

            timings.sort()
            let metric = QueryMetric(
                query: query,
                iterations: measuredIterations,
                matchCount: lastCount,
                p50Ms: percentile(timings, 0.50),
                p95Ms: percentile(timings, 0.95),
                maxMs: timings.last ?? 0,
                meanMs: timings.reduce(0, +) / Double(timings.count)
            )
            perQueryMetrics.append(metric)
            XCTAssertGreaterThan(lastCount, 0, "Query '\(query)' should match at least one snippet")
        }

        allTimingsMs.sort()
        let overallP50 = percentile(allTimingsMs, 0.50)
        let overallP95 = percentile(allTimingsMs, 0.95)
        let overallMax = allTimingsMs.last ?? 0
        let overallMean = allTimingsMs.reduce(0, +) / Double(allTimingsMs.count)
        #if DEBUG
        let buildConfig = "debug"
        let threshold = 15.0 // Debug -Onone allows headroom under parallel CPU contention; Release enforces < 5.0ms strictly
        #else
        let buildConfig = "release"
        let threshold = 5.0
        #endif

        let report = BenchmarkReport(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            buildConfiguration: buildConfig,
            snippetCount: snippets.count,
            queries: queries,
            iterationsPerQuery: measuredIterations,
            overallP50Ms: round3(overallP50),
            overallP95Ms: round3(overallP95),
            overallMaxMs: round3(overallMax),
            overallMeanMs: round3(overallMean),
            thresholdP95Ms: threshold,
            passed: overallP95 < threshold,
            perQuery: perQueryMetrics.map {
                QueryMetric(
                    query: $0.query,
                    iterations: $0.iterations,
                    matchCount: $0.matchCount,
                    p50Ms: round3($0.p50Ms),
                    p95Ms: round3($0.p95Ms),
                    maxMs: round3($0.maxMs),
                    meanMs: round3($0.meanMs)
                )
            }
        )

        print(
            "[SnippetBenchmark][\(suiteName)][\(buildConfig)] " +
            "p50=\(round3(overallP50))ms p95=\(round3(overallP95))ms " +
            "mean=\(round3(overallMean))ms max=\(round3(overallMax))ms (threshold < \(threshold)ms)"
        )

        // Only write report into repository when explicitly opted-in; otherwise write to temp dir to keep git clean.
        let reportURL: URL
        if ProcessInfo.processInfo.environment["TERMFLOW_WRITE_BENCHMARK_REPORT"] == "1" {
            reportURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("reports", isDirectory: true)
                .appendingPathComponent(reportFileName, isDirectory: false)
        } else {
            reportURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("termflow-\(reportFileName)", isDirectory: false)
        }

        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        try data.write(to: reportURL, options: .atomic)

        XCTAssertLessThan(
            overallP95,
            threshold,
            "Expected \(suiteName) p95 < \(threshold)ms, got p50=\(round3(overallP50))ms p95=\(round3(overallP95))ms max=\(round3(overallMax))ms"
        )
    }

    private func generateBenchmarkSnippets(totalCount: Int) -> [Snippet] {
        var snippets = SampleDataFactory.defaultSnapshot().snippets
        let prefixes = [
            "kubectl get pods -n",
            "systemctl restart",
            "journalctl -u",
            "nginx -s reload && curl -I https://",
            "tar -czf /backup/",
            "find /var/log -name",
            "rsync -avz /srv/",
            "helm upgrade --install",
            "terraform plan -target=",
            "ansible-playbook -i hosts",
            "psql -U postgres -d",
            "redis-cli -h 127.0.0.1 -p",
            "tmux attach -t",
            "ln -sfn /opt/releases/",
            "git checkout -b feature/",
            "docker logs --tail=200",
            "chmod 600 ~/.ssh/"
        ]
        let services = [
            "api-gateway", "auth-worker", "media-indexer", "billing-cron",
            "edge-proxy", "cache-node", "metrics-agent", "search-engine",
            "scheduler", "webhook-relay", "artifact-sync", "media-worker",
            "license-api", "backup-runner", "cert-manager"
        ]
        let categories = ["Docker", "Git", "Systemd", "Network", "Linux", "Nginx", "SSH"]

        let now = Date()
        var idx = 0
        while snippets.count < totalCount {
            let prefix = prefixes[idx % prefixes.count]
            let svc = services[(idx / prefixes.count + idx) % services.count]
            let cat = categories[idx % categories.count]
            let cmd = "\(prefix) \(svc)-\(idx)"
            let label = "\(cat) \(svc) task #\(idx)"
            snippets.append(
                Snippet(
                    label: label,
                    command: cmd,
                    category: cat,
                    tags: [cat.lowercased()],
                    autoExecute: true,
                    usageCount: idx % 15,
                    lastUsedAt: (idx % 5 == 0) ? now.addingTimeInterval(Double(-(idx % 50) * 3600)) : nil
                )
            )
            idx += 1
        }
        return snippets
    }

    private func generateChineseBenchmarkSnippets(totalCount: Int) -> [Snippet] {
        var snippets: [Snippet] = []
        snippets.reserveCapacity(totalCount)

        let actions = [
            ("部署生产服务", "docker compose -f /srv/prod/compose.yml up -d"),
            ("查看实时日志", "journalctl -u app-service -f --lines=200"),
            ("重启网关节点", "systemctl restart nginx && nginx -t"),
            ("清理容器缓存", "docker system prune -af --volumes"),
            ("定时备份数据库", "pg_dump -U postgres prod_db | gzip > /backup/db.sql.gz"),
            ("同步证书文件", "rsync -avz /etc/letsencrypt/ remote:/etc/ssl/"),
            ("检查磁盘空间", "df -hT && du -sh /var/log/* | sort -hr"),
            ("排查端口占用", "lsof -iTCP -sTCP:LISTEN -nP"),
            ("拉取最新镜像", "docker pull ghcr.io/org/service:latest"),
            ("监控内存负载", "htop -d 10")
        ]
        let envs = ["主节点", "备节点", "华东集群", "华南集群", "香港节点", "测试环境", "预发环境", "边缘节点"]
        let categories = ["运维", "容器", "数据库", "网络", "日志", "备份"]

        let now = Date()
        for idx in 0..<totalCount {
            let (title, cmdPrefix) = actions[idx % actions.count]
            let env = envs[(idx / actions.count + idx) % envs.count]
            let cat = categories[idx % categories.count]
            let label = "\(env) \(title) #\(idx)"
            let cmd = "\(cmdPrefix) # \(env)-\(idx)"
            snippets.append(
                Snippet(
                    label: label,
                    command: cmd,
                    category: cat,
                    tags: [cat],
                    autoExecute: true,
                    usageCount: idx % 15,
                    lastUsedAt: (idx % 5 == 0) ? now.addingTimeInterval(Double(-(idx % 50) * 3600)) : nil
                )
            )
        }
        return snippets
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
        return sorted[index]
    }

    private func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }
}
