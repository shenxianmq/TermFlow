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

    func testPromptDetectionWithoutTrailingSpaceAndRPROMPT() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.observeTerminalOutput("ops@prod:~$")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("[ops@prod /var/log/nginx]$")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log/nginx")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("~/TermFlow ❯")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/TermFlow")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("~/app λ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/app")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("~/srv »")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/srv")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("ops@prod:~/app $             main *")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/app")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("ops@prod:/etc$  ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/etc")
    }

    func testPromptDetectionRejectsREPLAndPS2FalsePositives() {
        let falsePrompts = [
            ">>> ",
            "... ",
            "> ",
            "dquote> ",
            "heredoc> ",
            "Progress: 50%",
            "<html>",
            "C#"
        ]
        for line in falsePrompts {
            let tracker = TerminalInputTracker(minQueryLength: 2)
            tracker.observeTerminalOutput(line)
            XCTAssertFalse(tracker.state.hasObservedShellPrompt, "Unexpected prompt match for '\(line)'")
        }
    }

    func testMultiLinePromptWorkingDirectoryExtraction() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.observeTerminalOutput("~/projects/TermFlow on  main\n❯")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/projects/TermFlow")

        tracker.observeTerminalOutput("┌──(ops㉿prod)-[~/srv/app]\n└─$")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/srv/app")

        tracker.observeTerminalOutput("ops@prod:~/deploy (main)$ ")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/deploy")

        tracker.observeTerminalOutput("ops@prod:~/api git:(release)$ ")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/api")
    }

    func testOSC7AndOSC133PureControlChunksUpdateCWDAndPromptState() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        // Pure OSC 7 chunk without visible text still updates CWD
        tracker.observeTerminalOutput("\u{1b}]7;file://prod.local/srv/app\u{07}")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)

        // Pure OSC 133;A chunk marks prompt observed
        tracker.observeTerminalOutput("\u{1b}]133;A\u{07}")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)

        // Continuation prompt k=c does not falsely mark main prompt observed
        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("\u{1b}]133;A;k=c\u{07}")
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)

        // Password prompt takes precedence over OSC 133 in same chunk
        tracker.observeTerminalOutput("\u{1b}]133;A\u{07}ops@prod's password: ")
        XCTAssertTrue(tracker.state.isPasswordPrompt)
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)
    }

    func testPushdPopdVariableGuardAndMultilineSegments() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.updateWorkingDirectory("/srv/app")

        let pushEffect = tracker.applySubmittedCommand("pushd /var/log")
        XCTAssertTrue(pushEffect.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log")

        let popEffect = tracker.applySubmittedCommand("popd")
        XCTAssertTrue(popEffect.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")

        // Dynamic shell variables and ~user forms must NOT poison CWD
        _ = tracker.applySubmittedCommand("cd $DEPLOY_DIR")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")
        _ = tracker.applySubmittedCommand("cd ${APP_HOME}/bin")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")
        _ = tracker.applySubmittedCommand("cd ~otheruser")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")

        // Multi-line command splits on \n and ignores # comments
        let multiEffect = tracker.applySubmittedCommand("cd /opt/svc\n# mkdir /ignored\nmkdir logs")
        XCTAssertTrue(multiEffect.directoryChanged)
        XCTAssertTrue(multiEffect.mayMutateDirectory)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/opt/svc")

        let commentOnlyMutation = tracker.applySubmittedCommand("# mkdir /ignored\necho ok")
        XCTAssertFalse(commentOnlyMutation.mayMutateDirectory)
    }

    func testHomeDirectoryCanonicalizationAndCdDotDotFromTilde() {
        // Without homeDirectory, cd .. from ~ returns nil safely
        XCTAssertNil(TerminalInputTracker.resolvePath("..", relativeTo: "~"))

        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.setHomeDirectory("/home/ops")
        tracker.updateWorkingDirectory("/home/ops/logs")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/logs")

        _ = tracker.applySubmittedCommand("cd ..")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~")

        _ = tracker.applySubmittedCommand("cd ..")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/home")
    }

    func testResetPreservePromptStateKeepsHasObservedShellPrompt() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.observeTerminalOutput("ops@prod:~$ ")
        tracker.handleUserInputText("dock")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentLine, "dock")

        tracker.reset(preservePromptState: true)
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentLine, "")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~")

        tracker.reset()
        XCTAssertFalse(tracker.state.hasObservedShellPrompt)
    }

    func testUnterminatedOSCSecretAndCSIDoNotSwallowSubsequentLines() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.observeTerminalOutput("\u{1B}]7;file://host/bad\nops@prod:/etc$ ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/etc")

        tracker.clearObservedShellPrompt()
        tracker.observeTerminalOutput("\u{1B}[31\nops@prod:/var$ ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var")
    }

    func testPromptDetectionRejectsProseAndPercentagesWhileKeepingRealPrompts() {
        let falsePrompts = [
            "total price is $ ",
            "total cost is $",
            "50 %",
            "echo foo/bar $    100",
            "email me at a@b for $",
            "[info] total price is $",
            "(note) total price is $",
            "user@host said $ ",
            "ops@prod said # ",
            "alice@example.com 50 %",
            "foo@bar.com costs $ ",
            "/api/v1/price costs $ ",
            "/var/log/app.log size is 50 %",
            "~/work/report.md costs $ ",
            "[info] user@host said $ ",
            "(log) /api/v1/price costs $ ",
            "ops@prod: hello world $ ",
            "https://example.com $ ",
            "Price: $ ",
            "/api/v1/price costs > ",
            "user@host said > ",
            "ops@prod:/var/log/ FAILED # ",
            "user@host:~/app/ ERROR $ ",
            "ops@prod:/ FAILED $ ",
            "user@host:~/ FAILED # ",
            "[2026-12-04 12:00:00 INFO] /var/log/app > ",
            "[2026-12-04 12:00:00 INFO] /var/log/app $ ",
            "[WARN] /var/log/nginx > ",
            "(log) /api/v1/Price > ",
            "(note) /var/log/app > ",
            "(ERROR) ~/app $ ",
            "[2026-12-04 12:00:00] ~/app $ "
        ]
        for line in falsePrompts {
            let tracker = TerminalInputTracker(minQueryLength: 2)
            tracker.observeTerminalOutput(line)
            XCTAssertFalse(tracker.state.hasObservedShellPrompt, "Unexpected prompt match for '\(line)'")
            XCTAssertNil(tracker.state.currentWorkingDirectory, "Unexpected CWD for '\(line)'")
        }

        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("/api/v1/price costs $ "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("~/work/report.md costs $ "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("/var/log/app.log size is 50 %"))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("/api/v1/price costs > "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("user@host said > "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("ops@prod:/var/log/ FAILED # "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("user@host:~/app/ ERROR $ "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("[2026-12-04 12:00:00 INFO] /var/log/app > "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("[2026-12-04 12:00:00 INFO] /var/log/app $ "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("[WARN] /var/log/nginx > "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("(log) /api/v1/Price > "))
        XCTAssertNil(TerminalInputTracker.extractWorkingDirectoryFromPrompt("(note) /var/log/app > "))

        let validPrompts: [(String, String?)] = [
            ("$", nil),
            ("$ ", nil),
            ("%", nil),
            ("# ", nil),
            ("bash-3.2$ ", nil),
            ("macbook% ", nil),
            ("admin@server.io: $ ", nil),
            ("user@host:~$ ", "~"),
            ("user@Mac ~ % ", "~"),
            ("/var/log # ", "/var/log"),
            ("~/My Projects $ ", "~/My Projects"),
            ("ops@prod:~/My Projects $ ", "~/My Projects"),
            ("ops@prod:~$ ", "~"),
            ("ops@prod:/var/log/ (main)# ", "/var/log"),
            ("ops@prod:~/app > ", "~/app"),
            ("/var/log > ", "/var/log"),
            ("[user@host dir]>", nil),
            ("PS > ", nil),
            ("PS ~/app> ", "~/app"),
            ("PS /Users/ops> ", "/Users/ops"),
            ("PS C:\\Users\\ops> ", nil),
            ("repo (main)$ ", nil),
            ("[user@host dir]$", nil),
            ("(venv) ops@prod:~/app $", "~/app"),
            ("(venv) ~/app $ ", "~/app"),
            ("(base) ~/app % ", "~/app"),
            ("(prod) /srv/app $ ", "/srv/app"),
            ("(python3.11) ~/app $ ", "~/app"),
            ("[dev] ~/app $ ", "~/app"),
            ("[ops@prod] ~/app $ ", "~/app"),
            ("[12:34:56] ~/app $ ", "~/app"),
            ("~/TermFlow ❯", "~/TermFlow"),
            ("└─$", nil),
            ("ops@prod:~/app $   main *", "~/app"),
            ("ops@prod:~/app$   12:34:56", "~/app")
        ]
        for (line, expectedCWD) in validPrompts {
            let tracker = TerminalInputTracker(minQueryLength: 2)
            tracker.observeTerminalOutput(line)
            XCTAssertTrue(tracker.state.hasObservedShellPrompt, "Expected prompt match for '\(line)'")
            XCTAssertEqual(tracker.state.currentWorkingDirectory, expectedCWD, "Unexpected CWD for '\(line)'")
        }
    }

    func testMultiLineStarshipPathsContainingOnAndViaExtractEarliestMarker() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.observeTerminalOutput("~/work on Mac on  main [!] via 🦀 v1.75.0\n❯ ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/work on Mac")

        tracker.observeTerminalOutput("~/proj via 🐳 on docker\n❯ ")
        XCTAssertTrue(tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~/proj")
    }

    func testEmptyQuotedCdIsNoOpAndHeredocCdDoesNotMutateCWD() {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.updateWorkingDirectory("/var/log")

        let emptyDouble = tracker.applySubmittedCommand("cd \"\"")
        XCTAssertFalse(emptyDouble.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log")

        let emptySingle = tracker.applySubmittedCommand("cd ''")
        XCTAssertFalse(emptySingle.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log")

        let heredoc = """
        cat <<'EOF'
        cd /wrong
        mkdir /wrongdir
        EOF
        """
        let heredocEffect = tracker.applySubmittedCommand(heredoc)
        XCTAssertFalse(heredocEffect.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log")

        let tabbedHeredoc = "cat <<-EOF\n\tcd /wrong\n\tEOF\ncd /srv/app"
        let tabbedEffect = tracker.applySubmittedCommand(tabbedHeredoc)
        XCTAssertTrue(tabbedEffect.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/app")

        // Bare cd still navigates to ~
        let bareCd = tracker.applySubmittedCommand("cd")
        XCTAssertTrue(bareCd.directoryChanged)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~")
    }

    func testArithmeticBitShiftAndHeredocEdgeCases() {
        let bitShiftCommands = [
            "echo $((1 << 2))\ncd /ok",
            "((1 << 2))\ncd /ok",
            "(( x <<= 2 ))\ncd /ok",
            "echo $(( (1 + (2)) << (3 << 1) ))\ncd /ok",
            "echo $((1 + (2 << 1)))\ncd /ok",
            "for (( i = 1 << 0; i < 8; i <<= 1 )); do\n  cd /ok\ndone",
            "for((i=1<<0;i<8;i<<=1)); do\n  cd /ok\ndone",
            "(( x == 1 && (y << 1) > 0 )) && cd /ok",
            "echo $[1 << 2]\ncd /ok",
            "echo $(( $(echo 1) << 2 ))\ncd /ok",
            "echo $(( $(cat <<EOF\ncd /wrong\nEOF\n) << 2 ))\ncd /ok",
            "cat <<EOF; echo $((1 << 2))\ncd /wrong\nEOF\ncd /ok",
            "(( \n  x = 1 << 2 \n ))\ncd /ok",
            "(( unclosed\ncd /ok",
            "let \"x = 1 << 2\"\ncd /ok",
            "let x=1<<2\ncd /wrong\n2\ncd /ok",
            "cat <<EOF > out.txt\ncd /wrong\nEOF\ncd /ok",
            "cat <<EOF; cd /ok\ncd /wrong\nEOF",
            "cmd <<A <<B\ncd /wrong1\nA\ncd /wrong2\nB\ncd /ok",
            "cat <<- 'EOF'\n\tcd /wrong\n\tEOF\ncd /ok"
        ]
        for command in bitShiftCommands {
            let tracker = TerminalInputTracker(minQueryLength: 2)
            tracker.updateWorkingDirectory("/app")
            let effect = tracker.applySubmittedCommand(command)
            XCTAssertTrue(effect.directoryChanged, "Expected directoryChanged for:\n\(command)")
            XCTAssertEqual(tracker.state.currentWorkingDirectory, "/ok", "Failed for:\n\(command)")
        }
    }

    func testStripANSISequencesHandlesTerminfoSgr0AndSmkx() {
        let sgr0Tracker = TerminalInputTracker(minQueryLength: 2)
        sgr0Tracker.observeTerminalOutput("\u{1B}(B\u{1B}[m~/app $ ")
        XCTAssertTrue(sgr0Tracker.state.hasObservedShellPrompt)
        XCTAssertEqual(sgr0Tracker.state.currentWorkingDirectory, "~/app")

        let smkxTracker = TerminalInputTracker(minQueryLength: 2)
        smkxTracker.observeTerminalOutput("\u{1B}[?1h\u{1B}=~/app $ ")
        XCTAssertTrue(smkxTracker.state.hasObservedShellPrompt)
        XCTAssertEqual(smkxTracker.state.currentWorkingDirectory, "~/app")

        let dcsTracker = TerminalInputTracker(minQueryLength: 2)
        dcsTracker.observeTerminalOutput("\u{1B}Ptmux;\u{1B}\\\u{1B}\\~/srv $ ")
        XCTAssertTrue(dcsTracker.state.hasObservedShellPrompt)
        XCTAssertEqual(dcsTracker.state.currentWorkingDirectory, "~/srv")

        let trailingBareEscTracker = TerminalInputTracker(minQueryLength: 2)
        trailingBareEscTracker.observeTerminalOutput("~/app $ \u{1B}")
        XCTAssertTrue(trailingBareEscTracker.state.hasObservedShellPrompt)
        XCTAssertEqual(trailingBareEscTracker.state.currentWorkingDirectory, "~/app")

        let doubledEscTracker = TerminalInputTracker(minQueryLength: 2)
        doubledEscTracker.observeTerminalOutput("\u{1B}\u{1B}[31m~/app $ ")
        XCTAssertTrue(doubledEscTracker.state.hasObservedShellPrompt)
        XCTAssertEqual(doubledEscTracker.state.currentWorkingDirectory, "~/app")

        let dcsDoubledEscTrailingTracker = TerminalInputTracker(minQueryLength: 2)
        dcsDoubledEscTrailingTracker.observeTerminalOutput("\u{1B}Ptmux;\u{1B}\u{1B}[31m\u{1B}\\~/app $ \u{1B}")
        XCTAssertTrue(dcsDoubledEscTrailingTracker.state.hasObservedShellPrompt)
        XCTAssertEqual(dcsDoubledEscTrailingTracker.state.currentWorkingDirectory, "~/app")

        let bareEscNewlineCases: [(String, String)] = [
            ("~/app $ \u{1B}\n", "~/app"),
            ("~/app $ \u{1B}\r", "~/app"),
            ("ops@prod:/etc $ \u{1B}\r\n", "/etc")
        ]
        for (chunk, expectedCWD) in bareEscNewlineCases {
            let tracker = TerminalInputTracker(minQueryLength: 2)
            tracker.observeTerminalOutput(chunk)
            XCTAssertTrue(tracker.state.hasObservedShellPrompt, "Expected prompt match for \(chunk.debugDescription)")
            XCTAssertEqual(tracker.state.currentWorkingDirectory, expectedCWD, "Unexpected CWD for \(chunk.debugDescription)")
        }
    }
}
