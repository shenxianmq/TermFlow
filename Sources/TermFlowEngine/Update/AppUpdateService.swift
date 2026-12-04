import Darwin
import Foundation

// MARK: - SemanticVersion

public struct SemanticVersion: Comparable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    public init?(_ rawString: String) {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip optional build metadata (+build.1)
        let withoutBuild: Substring
        if let plusIndex = trimmed.firstIndex(of: "+") {
            let buildPart = trimmed[trimmed.index(after: plusIndex)...]
            guard !buildPart.isEmpty else { return nil }
            let buildIds = buildPart.split(separator: ".", omittingEmptySubsequences: false)
            for id in buildIds {
                guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                    return nil
                }
            }
            withoutBuild = trimmed[..<plusIndex]
        } else {
            withoutBuild = trimmed[...]
        }

        // Split core version and optional prerelease (-beta.1)
        let corePart: Substring
        let prereleaseIdentifiers: [String]
        if let dashIndex = withoutBuild.firstIndex(of: "-") {
            corePart = withoutBuild[..<dashIndex]
            let prePart = withoutBuild[withoutBuild.index(after: dashIndex)...]
            guard !prePart.isEmpty else { return nil }
            let rawIds = prePart.split(separator: ".", omittingEmptySubsequences: false)
            var parsedIds: [String] = []
            parsedIds.reserveCapacity(rawIds.count)
            for id in rawIds {
                guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                    return nil
                }
                parsedIds.append(String(id))
            }
            prereleaseIdentifiers = parsedIds
        } else {
            corePart = withoutBuild
            prereleaseIdentifiers = []
        }

        let coreComponents = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard coreComponents.count == 2 || coreComponents.count == 3 else {
            return nil
        }

        var numbers: [Int] = []
        numbers.reserveCapacity(3)
        for component in coreComponents {
            guard !component.isEmpty,
                  component.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(component),
                  value >= 0 else {
                return nil
            }
            numbers.append(value)
        }
        if numbers.count == 2 {
            numbers.append(0)
        }

        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers[2]
        self.prerelease = prereleaseIdentifiers
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        if prerelease.isEmpty {
            return base
        }
        return "\(base)-\(prerelease.joined(separator: "."))"
    }

    public var displayString: String {
        "v\(description)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release has higher precedence than any prerelease
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true):
            return false
        case (true, false):
            return false
        case (false, true):
            return true
        case (false, false):
            let count = min(lhs.prerelease.count, rhs.prerelease.count)
            for index in 0..<count {
                let left = lhs.prerelease[index]
                let right = rhs.prerelease[index]
                if left == right { continue }
                let leftInt = Self.strictDigitsInt(left)
                let rightInt = Self.strictDigitsInt(right)
                switch (leftInt, rightInt) {
                case let (l?, r?):
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return left < right
                }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }

    private static func strictDigitsInt(_ string: String) -> Int? {
        guard !string.isEmpty, string.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(string)
    }
}

// MARK: - AppReleaseInfo

public struct AppReleaseInfo: Equatable, Sendable {
    public let version: SemanticVersion
    public let tagName: String
    public let title: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let publishedAt: Date?
    public let downloadAssetURL: URL?
    public let downloadAssetName: String?
    public let downloadAssetSize: Int64?

    public init(
        version: SemanticVersion,
        tagName: String,
        title: String,
        releaseNotes: String,
        htmlURL: URL,
        publishedAt: Date? = nil,
        downloadAssetURL: URL? = nil,
        downloadAssetName: String? = nil,
        downloadAssetSize: Int64? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.downloadAssetURL = downloadAssetURL
        self.downloadAssetName = downloadAssetName
        self.downloadAssetSize = downloadAssetSize
    }

    public var canAutoInstall: Bool {
        guard let url = downloadAssetURL else { return false }
        let candidateName = (downloadAssetName ?? url.lastPathComponent).lowercased()
        return candidateName.hasSuffix(".zip")
    }
}

// MARK: - AppUpdateError

public enum AppUpdateError: Error, LocalizedError, Sendable, Equatable {
    case noPublishedRelease
    case rateLimited
    case httpError(statusCode: Int)
    case invalidResponse(String)
    case invalidVersion(String)
    case missingAutoInstallAsset
    case downloadFailed(String)
    case extractionFailed(String)
    case appBundleNotFoundInArchive
    case bundleIdentifierMismatch(expected: String, actual: String?)
    case codeSignatureInvalid(String)
    case notRunningFromAppBundle(stagedAppURL: URL)
    case targetNotWritable(path: String)
    case installerLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noPublishedRelease:
            return "GitHub 仓库暂无已发布的正式版本。"
        case .rateLimited:
            return "GitHub API 请求频率受限，请稍后再试或前往 GitHub 页面手动检查。"
        case .httpError(let statusCode):
            return "检查更新失败，服务器返回状态码 HTTP \(statusCode)。"
        case .invalidResponse(let detail):
            return "解析 GitHub Release 响应失败：\(detail)"
        case .invalidVersion(let raw):
            return "无法解析发布版本号：\(raw)"
        case .missingAutoInstallAsset:
            return "此版本未提供可自动安装的 .zip 更新包，请前往 GitHub 页面手动下载。"
        case .downloadFailed(let detail):
            return "下载更新包失败：\(detail)"
        case .extractionFailed(let detail):
            return "解压更新包失败：\(detail)"
        case .appBundleNotFoundInArchive:
            return "更新压缩包中未找到 TermFlow.app。"
        case .bundleIdentifierMismatch(let expected, let actual):
            return "更新包身份校验失败：期望 \(expected)，实际为 \(actual ?? "空")。"
        case .codeSignatureInvalid(let detail):
            return "更新包代码签名校验未通过：\(detail)"
        case .notRunningFromAppBundle:
            return "当前为开发运行态（未从 .app 应用包启动），无法原地自动替换应用。"
        case .targetNotWritable(let path):
            return "无权写入当前应用目录（\(path)），请前往 GitHub 手动下载替换。"
        case .installerLaunchFailed(let detail):
            return "启动自动更新替换进程失败：\(detail)"
        }
    }
}

// MARK: - Protocol

public protocol AppUpdateServiceProtocol: Sendable {
    var repositoryURL: URL { get }
    var currentVersionString: String { get }
    var currentVersion: SemanticVersion { get }
    var currentAppBundleURL: URL? { get }

    func fetchLatestRelease() async throws -> AppReleaseInfo
    func downloadAndPrepareUpdate(
        from release: AppReleaseInfo,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL
    func launchUpdaterAndReplaceCurrentApp(stagedAppURL: URL) throws
}

// MARK: - GitHub API DTOs

private struct GitHubReleasePayload: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let publishedAt: String?
    let draft: Bool?
    let assets: [GitHubReleaseAssetPayload]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case draft
        case assets
    }
}

private struct GitHubReleaseAssetPayload: Decodable {
    let name: String
    let browserDownloadURL: String
    let size: Int64?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
    }
}

// MARK: - URLSession Download Delegate

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destinationURL: URL
    private let expectedSizeFallback: Int64?
    private let progressHandler: (@Sendable (Double) -> Void)?

    private var continuation: CheckedContinuation<URL, Error>?
    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?
    private var isFinished = false
    private var didMoveFile = false
    private var moveOrStatusError: Error?
    private var lastReportedProgress: Double = -1

    init(
        destinationURL: URL,
        expectedSizeFallback: Int64?,
        progressHandler: (@Sendable (Double) -> Void)?
    ) {
        self.destinationURL = destinationURL
        self.expectedSizeFallback = expectedSizeFallback
        self.progressHandler = progressHandler
    }

    func attach(
        continuation: CheckedContinuation<URL, Error>,
        session: URLSession,
        task: URLSessionDownloadTask
    ) {
        lock.lock()
        if isFinished {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.session = session
        self.downloadTask = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isFinished = true
        let task = downloadTask
        let activeSession = session
        let cont = continuation
        continuation = nil
        downloadTask = nil
        session = nil
        lock.unlock()

        task?.cancel()
        activeSession?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isFinished = true
        let activeSession = session
        let cont = continuation
        continuation = nil
        downloadTask = nil
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let denominator: Int64
        if totalBytesExpectedToWrite > 0 {
            denominator = totalBytesExpectedToWrite
        } else if let fallback = expectedSizeFallback, fallback > 0 {
            denominator = fallback
        } else {
            return
        }

        let fraction = min(max(Double(totalBytesWritten) / Double(denominator), 0.0), 1.0)
        var shouldEmit = false
        lock.lock()
        if !isFinished && (fraction - lastReportedProgress >= 0.005 || fraction >= 1.0) {
            lastReportedProgress = fraction
            shouldEmit = true
        }
        lock.unlock()

        if shouldEmit {
            progressHandler?(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            lock.lock()
            moveOrStatusError = AppUpdateError.downloadFailed("服务器返回状态码 HTTP \(http.statusCode)")
            lock.unlock()
            return
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            lock.lock()
            didMoveFile = true
            lock.unlock()
        } catch {
            lock.lock()
            moveOrStatusError = AppUpdateError.downloadFailed(error.localizedDescription)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let moved = didMoveFile
        let savedError = moveOrStatusError
        lock.unlock()

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(AppUpdateError.downloadFailed(error.localizedDescription)))
            }
            return
        }

        if let savedError {
            finish(with: .failure(savedError))
            return
        }

        if moved {
            progressHandler?(1.0)
            finish(with: .success(destinationURL))
        } else {
            finish(with: .failure(AppUpdateError.downloadFailed("下载完成但未找到临时文件")))
        }
    }
}

// MARK: - AppUpdateService

public final class AppUpdateService: AppUpdateServiceProtocol, Sendable {
    public static let defaultRepositoryOwner = "shenxianmq"
    public static let defaultRepositoryName = "TermFlow"
    public static let expectedBundleIdentifier = "com.shenxian.termflow"
    public static let defaultRepositoryURL = URL(string: "https://github.com/shenxianmq/TermFlow")!
    public static let defaultLatestReleaseAPIURL = URL(string: "https://api.github.com/repos/shenxianmq/TermFlow/releases/latest")!

    private static let stagingDirectoryPrefix = "com.shenxian.termflow.update-"

    public let repositoryURL: URL
    public let latestReleaseAPIURL: URL
    public let expectedBundleIdentifier: String
    public let currentVersionString: String
    public let currentVersion: SemanticVersion
    public let currentAppBundleURL: URL?

    private let urlSession: URLSession

    public init(
        repositoryURL: URL = AppUpdateService.defaultRepositoryURL,
        latestReleaseAPIURL: URL = AppUpdateService.defaultLatestReleaseAPIURL,
        expectedBundleIdentifier: String = AppUpdateService.expectedBundleIdentifier,
        currentVersionString: String? = nil,
        currentAppBundleURL: URL? = AppUpdateService.detectCurrentAppBundleURL(),
        urlSession: URLSession = .shared
    ) {
        self.repositoryURL = repositoryURL
        self.latestReleaseAPIURL = latestReleaseAPIURL
        self.expectedBundleIdentifier = expectedBundleIdentifier
        let rawVersion = (currentVersionString ?? Self.detectCurrentVersionString())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVersion = rawVersion.isEmpty ? "1.0.0" : rawVersion
        self.currentVersionString = resolvedVersion
        self.currentVersion = SemanticVersion(resolvedVersion) ?? SemanticVersion(major: 1, minor: 0, patch: 0)
        self.currentAppBundleURL = currentAppBundleURL
        self.urlSession = urlSession
    }

    public static func detectCurrentVersionString(bundle: Bundle = .main) -> String {
        if let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = short.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "1.0.0"
    }

    public static func detectCurrentAppBundleURL(bundle: Bundle = .main) -> URL? {
        let bundleURL = bundle.bundleURL.standardizedFileURL
        guard bundleURL.pathExtension.lowercased() == "app" else {
            return nil
        }
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            return nil
        }
        return bundleURL
    }

    // MARK: - Fetch Latest Release

    public func fetchLatestRelease() async throws -> AppReleaseInfo {
        var request = URLRequest(url: latestReleaseAPIURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("TermFlow/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse("非 HTTP 响应")
        }

        switch http.statusCode {
        case 200...299:
            return try Self.parseRelease(from: data)
        case 404:
            throw AppUpdateError.noPublishedRelease
        case 403, 429:
            throw AppUpdateError.rateLimited
        default:
            throw AppUpdateError.httpError(statusCode: http.statusCode)
        }
    }

    // MARK: - JSON Parsing & Asset Selection

    public static func parseRelease(from data: Data) throws -> AppReleaseInfo {
        let payload: GitHubReleasePayload
        do {
            payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw AppUpdateError.invalidResponse(error.localizedDescription)
        }

        if payload.draft == true {
            throw AppUpdateError.noPublishedRelease
        }

        guard let htmlURL = URL(string: payload.htmlURL),
              htmlURL.scheme?.lowercased() == "https",
              htmlURL.host?.isEmpty == false else {
            throw AppUpdateError.invalidResponse("无效的 Release 页面链接")
        }

        let trimmedTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty ? payload.tagName : trimmedTitle

        guard let version = SemanticVersion(payload.tagName) ?? SemanticVersion(resolvedTitle) else {
            throw AppUpdateError.invalidVersion(payload.tagName)
        }

        let publishedAt = payload.publishedAt.flatMap(parseISO8601Date)
        let selectedAsset = selectPreferredAsset(from: payload.assets ?? [])

        return AppReleaseInfo(
            version: version,
            tagName: payload.tagName,
            title: resolvedTitle,
            releaseNotes: payload.body ?? "",
            htmlURL: htmlURL,
            publishedAt: publishedAt,
            downloadAssetURL: selectedAsset?.url,
            downloadAssetName: selectedAsset?.name,
            downloadAssetSize: selectedAsset?.size
        )
    }

    private struct ResolvedAsset {
        let name: String
        let url: URL
        let size: Int64?
    }

    private static func selectPreferredAsset(from assets: [GitHubReleaseAssetPayload]) -> ResolvedAsset? {
        let valid: [ResolvedAsset] = assets.compactMap { asset in
            let trimmedName = asset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty,
                  let url = URL(string: asset.browserDownloadURL),
                  url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false else {
                return nil
            }
            return ResolvedAsset(name: trimmedName, url: url, size: asset.size)
        }

        // Priority 1: zip containing "TermFlow"
        if let preferredZip = valid.first(where: {
            let lower = $0.name.lowercased()
            return lower.contains("termflow") && lower.hasSuffix(".zip")
        }) {
            return preferredZip
        }

        // Priority 2: any zip
        if let anyZip = valid.first(where: { $0.name.lowercased().hasSuffix(".zip") }) {
            return anyZip
        }

        // Priority 3: dmg containing "TermFlow"
        if let preferredDmg = valid.first(where: {
            let lower = $0.name.lowercased()
            return lower.contains("termflow") && lower.hasSuffix(".dmg")
        }) {
            return preferredDmg
        }

        // Priority 4: any dmg
        if let anyDmg = valid.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) {
            return anyDmg
        }

        return nil
    }

    private static func parseISO8601Date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    // MARK: - Download, Extract & Verify

    public func downloadAndPrepareUpdate(
        from release: AppReleaseInfo,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard release.canAutoInstall, let assetURL = release.downloadAssetURL else {
            throw AppUpdateError.missingAutoInstallAsset
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent(
            "\(Self.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let rawAssetName = release.downloadAssetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let leafName = URL(fileURLWithPath: rawAssetName).lastPathComponent
        let safeZipName = (!leafName.isEmpty && leafName != "." && leafName != ".." && !rawAssetName.contains("/") && !rawAssetName.contains("\\"))
            ? leafName
            : "TermFlow-update.zip"
        let zipURL = stagingDir.appendingPathComponent(safeZipName, isDirectory: false)
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)

        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        do {
            _ = try await downloadFile(
                from: assetURL,
                to: zipURL,
                expectedSize: release.downloadAssetSize,
                progress: progress
            )

            try Task.checkCancellation()

            let dittoResult = try await ProcessRunner.run(
                executablePath: "/usr/bin/ditto",
                arguments: ["-xk", zipURL.path, extractDir.path],
                timeout: 120
            )
            guard dittoResult.exitCode == 0 else {
                let stderr = dittoResult.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AppUpdateError.extractionFailed(stderr.isEmpty ? "ditto 退出码 \(dittoResult.exitCode)" : stderr)
            }

            try? fm.removeItem(at: zipURL)

            guard let appURL = Self.locateAppBundle(in: extractDir) else {
                throw AppUpdateError.appBundleNotFoundInArchive
            }

            try verifyAppBundleInfoPlist(at: appURL)
            try await verifyAppBundleCodeSignature(at: appURL)

            return appURL
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    private func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        expectedSize: Int64?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let delegate = UpdateDownloadDelegate(
            destinationURL: destinationURL,
            expectedSizeFallback: expectedSize,
            progressHandler: progress
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 600
                config.httpAdditionalHeaders = [
                    "User-Agent": "TermFlow/\(currentVersionString)",
                    "Accept": "application/octet-stream"
                ]

                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                var request = URLRequest(url: remoteURL)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let task = session.downloadTask(with: request)
                delegate.attach(continuation: continuation, session: session, task: task)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private static func locateAppBundle(in extractDir: URL) -> URL? {
        let fm = FileManager.default
        let direct = extractDir.appendingPathComponent("TermFlow.app", isDirectory: true)
        let directValues = try? direct.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if directValues?.isSymbolicLink != true, directValues?.isDirectory == true {
            return direct
        }

        // Search up to 3 levels deep (ignoring __MACOSX and symlinks) for TermFlow.app first, then any .app bundle
        guard let enumerator = fm.enumerator(
            at: extractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var fallbackApp: URL?
        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            let name = itemURL.lastPathComponent
            if name == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }
            if enumerator.level > 3 {
                enumerator.skipDescendants()
                continue
            }
            if itemURL.pathExtension.lowercased() == "app" && values?.isDirectory == true {
                enumerator.skipDescendants()
                if name == "TermFlow.app" {
                    return itemURL
                }
                if fallbackApp == nil {
                    fallbackApp = itemURL
                }
            }
        }
        return fallbackApp
    }

    private func verifyAppBundleInfoPlist(at appURL: URL) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let plistData = try? Data(contentsOf: plistURL),
              let plistObject = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let dict = plistObject as? [String: Any] else {
            throw AppUpdateError.bundleIdentifierMismatch(expected: expectedBundleIdentifier, actual: nil)
        }

        let actualId = dict["CFBundleIdentifier"] as? String
        guard actualId == expectedBundleIdentifier else {
            throw AppUpdateError.bundleIdentifierMismatch(expected: expectedBundleIdentifier, actual: actualId)
        }
    }

    private func verifyAppBundleCodeSignature(at appURL: URL) async throws {
        let result = try await ProcessRunner.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", appURL.path],
            timeout: 60
        )
        guard result.exitCode == 0 else {
            let detail = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdateError.codeSignatureInvalid(
                detail.isEmpty ? "codesign 退出码 \(result.exitCode)" : detail
            )
        }
    }

    // MARK: - Self-Replace & Relaunch

    public func launchUpdaterAndReplaceCurrentApp(stagedAppURL: URL) throws {
        guard let targetAppURL = currentAppBundleURL else {
            throw AppUpdateError.notRunningFromAppBundle(stagedAppURL: stagedAppURL)
        }

        let fm = FileManager.default
        let stagedPlistURL = stagedAppURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard fm.fileExists(atPath: stagedAppURL.path),
              fm.fileExists(atPath: stagedPlistURL.path) else {
            throw AppUpdateError.appBundleNotFoundInArchive
        }

        let targetParent = targetAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: targetParent.path) else {
            throw AppUpdateError.targetNotWritable(path: targetParent.path)
        }

        let stagingRootURL = Self.resolveStagingRoot(for: stagedAppURL)
        let scriptDirectory = stagingRootURL ?? fm.temporaryDirectory
        let scriptURL = scriptDirectory.appendingPathComponent("apply-update-\(UUID().uuidString).sh", isDirectory: false)

        let scriptContents = """
        #!/bin/sh
        set -eu
        trap '' HUP

        PARENT_PID="$1"
        STAGED_APP="$2"
        TARGET_APP="$3"
        STAGING_ROOT="$4"

        WAITED=0
        while kill -0 "$PARENT_PID" 2>/dev/null; do
            if [ "$WAITED" -ge 300 ]; then
                exit 1
            fi
            sleep 0.1
            WAITED=$((WAITED + 1))
        done

        TARGET_DIR="$(dirname "$TARGET_APP")"
        TARGET_NAME="$(basename "$TARGET_APP")"
        BACKUP_APP="${TARGET_DIR}/.${TARGET_NAME}.update-backup-$$"
        TEMP_TARGET="${TARGET_DIR}/.${TARGET_NAME}.update-staging-$$"

        cleanup_temp() {
            rm -rf "$TEMP_TARGET" 2>/dev/null || true
        }
        trap cleanup_temp EXIT

        rm -rf "$BACKUP_APP" "$TEMP_TARGET"

        /usr/bin/ditto "$STAGED_APP" "$TEMP_TARGET"
        /usr/bin/xattr -dr com.apple.quarantine "$TEMP_TARGET" 2>/dev/null || true

        if [ -e "$TARGET_APP" ]; then
            mv "$TARGET_APP" "$BACKUP_APP"
        fi

        if ! mv "$TEMP_TARGET" "$TARGET_APP"; then
            if [ -e "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
            fi
            exit 1
        fi

        rm -rf "$BACKUP_APP" 2>/dev/null || true
        /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP" 2>/dev/null || true

        /usr/bin/open -n "$TARGET_APP"

        if [ -n "$STAGING_ROOT" ]; then
            rm -rf "$STAGING_ROOT" 2>/dev/null || true
        fi
        rm -f "$0" 2>/dev/null || true
        """

        do {
            try scriptContents.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                scriptURL.path,
                "\(getpid())",
                stagedAppURL.path,
                targetAppURL.path,
                stagingRootURL?.path ?? ""
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            throw AppUpdateError.installerLaunchFailed(error.localizedDescription)
        }
    }

    private static func resolveStagingRoot(for stagedAppURL: URL) -> URL? {
        var cursor = stagedAppURL.standardizedFileURL.deletingLastPathComponent()
        for _ in 0..<4 {
            if cursor.lastPathComponent.hasPrefix(stagingDirectoryPrefix) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        return nil
    }
}
