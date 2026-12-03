import Foundation
import TermFlowCore
import XCTest
@testable import TermFlowEngine

final class AppUpdateServiceTests: XCTestCase {

    // MARK: - 1. SemanticVersion Parsing & Comparison

    func testSemanticVersionParsingValidFormats() throws {
        let v1 = try XCTUnwrap(SemanticVersion("v1.0.0"))
        XCTAssertEqual(v1, SemanticVersion(major: 1, minor: 0, patch: 0))
        XCTAssertEqual(v1.description, "1.0.0")
        XCTAssertEqual(v1.displayString, "v1.0.0")

        let v2 = try XCTUnwrap(SemanticVersion("1.0.1"))
        XCTAssertEqual(v2, SemanticVersion(major: 1, minor: 0, patch: 1))

        let vUpper = try XCTUnwrap(SemanticVersion("  V2.14.3  "))
        XCTAssertEqual(vUpper, SemanticVersion(major: 2, minor: 14, patch: 3))

        let vTwoPart = try XCTUnwrap(SemanticVersion("v1.2"))
        XCTAssertEqual(vTwoPart, SemanticVersion(major: 1, minor: 2, patch: 0))

        let vPre = try XCTUnwrap(SemanticVersion("v1.2.0-beta.1"))
        XCTAssertEqual(vPre, SemanticVersion(major: 1, minor: 2, patch: 0, prerelease: ["beta", "1"]))
        XCTAssertEqual(vPre.description, "1.2.0-beta.1")
        XCTAssertEqual(vPre.displayString, "v1.2.0-beta.1")

        let vBuild1 = try XCTUnwrap(SemanticVersion("1.2.0+build.10"))
        let vBuild2 = try XCTUnwrap(SemanticVersion("1.2.0+build.99"))
        XCTAssertEqual(vBuild1, vBuild2)
    }

    func testSemanticVersionComparison() throws {
        let v100 = try XCTUnwrap(SemanticVersion("v1.0.0"))
        let v101 = try XCTUnwrap(SemanticVersion("1.0.1"))
        let v120 = try XCTUnwrap(SemanticVersion("1.2.0"))
        let v1100 = try XCTUnwrap(SemanticVersion("1.10.0"))
        let v200 = try XCTUnwrap(SemanticVersion("2.0.0"))
        let v1000 = try XCTUnwrap(SemanticVersion("10.0.0"))

        XCTAssertLessThan(v100, v101)
        XCTAssertLessThan(v101, v120)
        XCTAssertLessThan(v120, v1100, "1.10.0 must be greater than 1.2.0 numerically")
        XCTAssertLessThan(v1100, v200)
        XCTAssertLessThan(v200, v1000)

        // Prerelease precedence
        let alpha = try XCTUnwrap(SemanticVersion("1.2.0-alpha"))
        let alpha1 = try XCTUnwrap(SemanticVersion("1.2.0-alpha.1"))
        let beta1 = try XCTUnwrap(SemanticVersion("1.2.0-beta.1"))
        let beta2 = try XCTUnwrap(SemanticVersion("1.2.0-beta.2"))
        let beta10 = try XCTUnwrap(SemanticVersion("1.2.0-beta.10"))
        let rc1 = try XCTUnwrap(SemanticVersion("1.2.0-rc.1"))

        XCTAssertLessThan(alpha, alpha1)
        XCTAssertLessThan(alpha1, beta1)
        XCTAssertLessThan(beta1, beta2)
        XCTAssertLessThan(beta2, beta10)
        XCTAssertLessThan(beta10, rc1)
        XCTAssertLessThan(rc1, v120, "Stable release must be greater than prerelease")
        XCTAssertGreaterThan(v120, beta1)
    }

    func testSemanticVersionRejectsInvalidStrings() {
        let invalidInputs = [
            "",
            "   ",
            "v",
            "abc",
            "1",
            "vv1.0.0",
            "1.2.3.4",
            "1..0",
            "-1.0.0",
            "1.-2.0",
            "1.2.3-",
            "1.2.3-beta..1",
            "1.2.3+",
            "1.2.beta"
        ]

        for input in invalidInputs {
            XCTAssertNil(SemanticVersion(input), "Expected '\(input)' to fail SemanticVersion parsing")
        }
    }

    // MARK: - 2. GitHub Releases JSON Parsing & Asset Selection

    func testParseReleasePrefersTermFlowZipAsset() throws {
        let json = """
        {
          "tag_name": "v1.2.0",
          "name": "TermFlow v1.2.0",
          "body": "### Highlights\\n- Auto updater\\n- Better SFTP",
          "html_url": "https://github.com/shenxianmq/TermFlow/releases/tag/v1.2.0",
          "published_at": "2026-12-01T10:30:00Z",
          "assets": [
            {
              "name": "TermFlow-1.2.0.dmg",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.2.0/TermFlow-1.2.0.dmg",
              "size": 15000000
            },
            {
              "name": "release-bundle.zip",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.2.0/release-bundle.zip",
              "size": 12000000
            },
            {
              "name": "TermFlow-1.2.0-macOS.zip",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.2.0/TermFlow-1.2.0-macOS.zip",
              "size": 14200000
            }
          ]
        }
        """

        let release = try AppUpdateService.parseRelease(from: Data(json.utf8))
        XCTAssertEqual(release.version, SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(release.tagName, "v1.2.0")
        XCTAssertEqual(release.title, "TermFlow v1.2.0")
        XCTAssertTrue(release.releaseNotes.contains("Auto updater"))
        XCTAssertEqual(release.htmlURL.absoluteString, "https://github.com/shenxianmq/TermFlow/releases/tag/v1.2.0")
        XCTAssertNotNil(release.publishedAt)
        XCTAssertEqual(release.downloadAssetName, "TermFlow-1.2.0-macOS.zip")
        XCTAssertEqual(
            release.downloadAssetURL?.absoluteString,
            "https://github.com/shenxianmq/TermFlow/releases/download/v1.2.0/TermFlow-1.2.0-macOS.zip"
        )
        XCTAssertEqual(release.downloadAssetSize, 14200000)
        XCTAssertTrue(release.canAutoInstall)
    }

    func testParseReleaseFallsBackToAnyZipBeforeDmg() throws {
        let json = """
        {
          "tag_name": "v1.3.0",
          "name": "",
          "body": null,
          "html_url": "https://github.com/shenxianmq/TermFlow/releases/tag/v1.3.0",
          "published_at": "2026-12-02T08:15:30.123Z",
          "assets": [
            {
              "name": "TermFlow-1.3.0.dmg",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.3.0/TermFlow-1.3.0.dmg",
              "size": 16000000
            },
            {
              "name": "macos-universal.zip",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.3.0/macos-universal.zip",
              "size": 13500000
            }
          ]
        }
        """

        let release = try AppUpdateService.parseRelease(from: Data(json.utf8))
        XCTAssertEqual(release.title, "v1.3.0")
        XCTAssertEqual(release.releaseNotes, "")
        XCTAssertNotNil(release.publishedAt)
        XCTAssertEqual(release.downloadAssetName, "macos-universal.zip")
        XCTAssertTrue(release.canAutoInstall)
    }

    func testParseReleaseFallsBackToDmgAndDisablesAutoInstall() throws {
        let json = """
        {
          "tag_name": "v1.4.0",
          "name": "TermFlow v1.4.0",
          "body": "DMG only release",
          "html_url": "https://github.com/shenxianmq/TermFlow/releases/tag/v1.4.0",
          "assets": [
            {
              "name": "checksums.txt",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.4.0/checksums.txt",
              "size": 128
            },
            {
              "name": "installer.dmg",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.4.0/installer.dmg",
              "size": 17000000
            },
            {
              "name": "TermFlow-1.4.0.dmg",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.4.0/TermFlow-1.4.0.dmg",
              "size": 17500000
            }
          ]
        }
        """

        let release = try AppUpdateService.parseRelease(from: Data(json.utf8))
        XCTAssertEqual(release.downloadAssetName, "TermFlow-1.4.0.dmg")
        XCTAssertFalse(release.canAutoInstall)
    }

    func testParseReleaseWithNoMatchingAssets() throws {
        let json = """
        {
          "tag_name": "v1.5.0-beta.2",
          "name": "Beta 2",
          "body": "Source only",
          "html_url": "https://github.com/shenxianmq/TermFlow/releases/tag/v1.5.0-beta.2",
          "assets": [
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/shenxianmq/TermFlow/releases/download/v1.5.0-beta.2/SHA256SUMS.txt",
              "size": 64
            }
          ]
        }
        """

        let release = try AppUpdateService.parseRelease(from: Data(json.utf8))
        XCTAssertEqual(release.version, SemanticVersion(major: 1, minor: 5, patch: 0, prerelease: ["beta", "2"]))
        XCTAssertNil(release.downloadAssetURL)
        XCTAssertNil(release.downloadAssetName)
        XCTAssertFalse(release.canAutoInstall)
    }

    func testParseReleaseRejectsInvalidTagVersion() {
        let json = """
        {
          "tag_name": "nightly-latest",
          "name": "Nightly Build",
          "body": "",
          "html_url": "https://github.com/shenxianmq/TermFlow/releases/tag/nightly-latest",
          "assets": []
        }
        """

        XCTAssertThrowsError(try AppUpdateService.parseRelease(from: Data(json.utf8))) { error in
            XCTAssertEqual(error as? AppUpdateError, .invalidVersion("nightly-latest"))
        }
    }

    // MARK: - 3. AppSettings Backward-Compatible Decoding

    func testAppSettingsDecodesLegacyJSONWithoutUpdateFields() throws {
        let legacyJSON = """
        {
          "themeId": "clean-light",
          "appearanceMode": "light",
          "fontFamily": "JetBrains Mono",
          "fontSize": 14.0,
          "lineHeight": 1.3,
          "cursorStyle": "bar",
          "inlineSnippetsEnabled": false,
          "inlineSnippetMinChars": 3,
          "inlineSnippetMaxResults": 6,
          "snippetEnterBehavior": "insertOnly",
          "defaultShell": "/bin/bash",
          "showHostAddress": true,
          "showLocalTerminalCard": false
        }
        """

        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.themeId, "clean-light")
        XCTAssertEqual(decoded.appearanceMode, "light")
        XCTAssertEqual(decoded.fontFamily, "JetBrains Mono")
        XCTAssertEqual(decoded.cursorStyle, .bar)
        XCTAssertFalse(decoded.inlineSnippetsEnabled)
        XCTAssertEqual(decoded.defaultShell, "/bin/bash")
        XCTAssertTrue(decoded.showHostAddress)
        XCTAssertFalse(decoded.showLocalTerminalCard)

        // New update fields default safely when absent
        XCTAssertTrue(decoded.automaticallyCheckForUpdates)
        XCTAssertNil(decoded.lastUpdateCheckAt)
        XCTAssertNil(decoded.skippedUpdateVersion)
    }

    func testAppSettingsRoundTripWithUpdateFields() throws {
        let checkDate = Date(timeIntervalSince1970: 1_764_640_000)
        let original = AppSettings(
            automaticallyCheckForUpdates: false,
            lastUpdateCheckAt: checkDate,
            skippedUpdateVersion: "v1.2.0"
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AppSettings.self, from: data)

        XCTAssertFalse(decoded.automaticallyCheckForUpdates)
        XCTAssertEqual(decoded.lastUpdateCheckAt, checkDate)
        XCTAssertEqual(decoded.skippedUpdateVersion, "v1.2.0")
    }
}
