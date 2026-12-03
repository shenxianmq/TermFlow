import XCTest
@testable import TermFlowCore

final class TerminalInputTrackerTests: XCTestCase {
    func testNormalTypingThresholdAndReplacementPayload() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.handleUserInputText("p")
        XCTAssertEqual(tracker.state.currentLine, "p")
        XCTAssertFalse(tracker.state.shouldShowPopup)
        XCTAssertEqual(tracker.state.activeQuery, "")

        tracker.handleUserInputText("u")
        XCTAssertEqual(tracker.state.currentLine, "pu")
        XCTAssertTrue(tracker.state.shouldShowPopup)
        XCTAssertEqual(tracker.state.activeQuery, "pu")

        let execPayload = tracker.buildReplacementPayload(for: "git pull origin main", execute: true)
        XCTAssertEqual(execPayload, "\u{7f}\u{7f}git pull origin main\r")

        let insertOnlyPayload = tracker.buildReplacementPayload(for: "git pull origin main", execute: false)
        XCTAssertEqual(insertOnlyPayload, "\u{7f}\u{7f}git pull origin main")
    }

    func testBackspaceWordBackspaceAndClearLine() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.handleUserInputText("docker pull")
        XCTAssertEqual(tracker.state.currentLine, "docker pull")

        tracker.handleBackspace()
        XCTAssertEqual(tracker.state.currentLine, "docker pul")

        tracker.handleWordBackspace()
        XCTAssertEqual(tracker.state.currentLine, "docker ")

        tracker.handleClearLine()
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertFalse(tracker.state.shouldShowPopup)
    }

    func testDismissCurrentLineAndNavigationInterrupt() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.handleUserInputText("dock")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        tracker.dismissCurrentLine()
        XCTAssertTrue(tracker.state.isDismissedForCurrentLine)
        XCTAssertFalse(tracker.state.shouldShowPopup)

        // Additional typing stays dismissed until Enter or line clear
        tracker.handleUserInputText("er")
        XCTAssertFalse(tracker.state.shouldShowPopup)

        tracker.handleEnter()
        XCTAssertFalse(tracker.state.isDismissedForCurrentLine)
        tracker.handleUserInputText("pu")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        tracker.handleNavigationInterrupt()
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertTrue(tracker.state.isDismissedForCurrentLine)
        XCTAssertFalse(tracker.state.shouldShowPopup)
    }

    func testAlternateScreenSuppression() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.handleUserInputText("pu")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        tracker.updateAlternateScreen(true)
        XCTAssertTrue(tracker.state.isAlternateScreen)
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertFalse(tracker.state.shouldShowPopup)

        tracker.handleUserInputText("vimcmd")
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertFalse(tracker.state.shouldShowPopup)

        tracker.updateAlternateScreen(false)
        tracker.handleUserInputText("pu")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        // Also test ANSI escape sequence detection
        tracker.observeTerminalOutput("\u{1b}[?1049h")
        XCTAssertTrue(tracker.state.isAlternateScreen)
        tracker.observeTerminalOutput("\u{1b}[?1049l")
        XCTAssertFalse(tracker.state.isAlternateScreen)
    }

    func testPasswordPromptDetectionAndRecovery() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.observeTerminalOutput("\u{1b}[33m[sudo] password for ubuntu:\u{1b}[0m ")
        XCTAssertTrue(tracker.state.isPasswordPrompt)

        tracker.handleUserInputText("supersecret")
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertFalse(tracker.state.shouldShowPopup)

        tracker.handleEnter()
        XCTAssertFalse(tracker.state.isPasswordPrompt)

        tracker.observeTerminalOutput("Enter passphrase for key '/Users/test/.ssh/id_ed25519': ")
        XCTAssertTrue(tracker.state.isPasswordPrompt)

        // Normal shell prompt clears password state
        tracker.observeTerminalOutput("\nubuntu@cloud-vps:~$ ")
        XCTAssertFalse(tracker.state.isPasswordPrompt)

        tracker.handleUserInputText("pu")
        XCTAssertTrue(tracker.state.shouldShowPopup)
    }

    func testCtrlAAndCtrlETriggerNavigationInterrupt() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.handleUserInputText("docker")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        tracker.handleUserInputText("\u{01}") // Ctrl+A
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertTrue(tracker.state.isDismissedForCurrentLine)
        XCTAssertFalse(tracker.state.shouldShowPopup)

        tracker.handleEnter()
        tracker.handleUserInputText("git")
        XCTAssertTrue(tracker.state.shouldShowPopup)

        tracker.handleUserInputText("\u{05}") // Ctrl+E
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertTrue(tracker.state.isDismissedForCurrentLine)
        XCTAssertFalse(tracker.state.shouldShowPopup)
    }

    func testSameChunkAltScreenOrderingUsesLastSequence() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        // Exit followed by enter in same chunk -> must end in alternate screen
        tracker.observeTerminalOutput("\u{1b}[?1049lhello\u{1b}[?1049h")
        XCTAssertTrue(tracker.state.isAlternateScreen)

        // Enter followed by exit in same chunk -> must end in normal screen
        tracker.observeTerminalOutput("\u{1b}[?1049hworld\u{1b}[?1049l")
        XCTAssertFalse(tracker.state.isAlternateScreen)
    }

    func testLargeOutputChunkFastPathAndTailPromptDetection() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        // Large plain-text output without ESC should take fast path without corrupting state
        let largePlain = String(repeating: "2026-12-01 INFO request completed in 2ms\n", count: 1000)
        tracker.handleUserInputText("git")
        tracker.observeTerminalOutput(largePlain)
        XCTAssertFalse(tracker.state.isAlternateScreen)
        XCTAssertFalse(tracker.state.isPasswordPrompt)
        XCTAssertEqual(tracker.state.currentLine, "git")

        // Large colored output ending with a password prompt in the trailing window
        let coloredTail = largePlain + "\u{1b}[31m[sudo] password for ops:\u{1b}[0m "
        tracker.observeTerminalOutput(coloredTail)
        XCTAssertTrue(tracker.state.isPasswordPrompt)
        XCTAssertEqual(tracker.state.currentLine, "")

        // Normal shell prompt clears password state
        tracker.observeTerminalOutput("output line 1\nops@prod:~$ ")
        XCTAssertFalse(tracker.state.isPasswordPrompt)
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
    }

    func testHasObservedShellPromptLifecycleAndReset() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)

        // Password prompt must NOT mark shell prompt as observed
        tracker.observeTerminalOutput("ops@prod's password: ")
        XCTAssertTrue(tracker.state.isPasswordPrompt)
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)

        // Plain non-prompt output must NOT mark shell prompt as observed
        tracker.observeTerminalOutput("Welcome to Ubuntu 24.04 LTS\n")
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)

        // Normal shell prompt marks hasObservedShellPrompt = true
        tracker.observeTerminalOutput("ops@prod:~$ ")
        XCTAssertFalse(tracker.state.isPasswordPrompt)
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)

        // clearObservedShellPrompt() resets only hasObservedShellPrompt without wiping currentLine
        tracker.handleUserInputText("git")
        tracker.clearObservedShellPrompt()
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentLine, "git")

        // reset() clears hasObservedShellPrompt back to false
        tracker.observeTerminalOutput("ops@prod:~$ ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        tracker.reset()
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)
    }
}
