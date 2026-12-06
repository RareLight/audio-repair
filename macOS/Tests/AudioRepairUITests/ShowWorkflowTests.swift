import AVFAudio
import XCTest

final class ShowWorkflowTests: XCTestCase {
    @MainActor
    func testBalancePreviewWholeShowExportAndFinishedPlaybackAfterRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Live Show.wav")
        try makeSource(source)
        let app = XCUIApplication()
        let suite = "com.audiorepair.tests.\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = suite
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        if app.buttons["Show timeline slider"].exists { app.buttons["Show timeline slider"].click() }
        restore.click()
        let balance = app.checkBoxes["Balance"]
        XCTAssertTrue(balance.exists)
        balance.click()
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        if !preview.isEnabled {
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in preview.isEnabled },
                                                               object: nil)], timeout: 15)
        }
        XCTAssertTrue(preview.isEnabled)
        let play = app.buttons["Play"]
        play.click()
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 7))
        preview.click()
        XCTAssertTrue(play.waitForExistence(timeout: 35))
        play.click()
        XCTAssertTrue(pause.waitForExistence(timeout: 7))
        XCTAssertTrue(preview.isEnabled, "Replaying a completed preview should keep A/B available.")
        let original = auditionControl("Original", in: app)
        XCTAssertTrue(original.isEnabled)
        original.click()
        pause.click()
        app.buttons["Process 1 Item"].click()

        let output = folder.appending(path: "Live Show.balance.flac")
        let finished = app.staticTexts["Live Show.balance.flac"]
        XCTAssertTrue(finished.waitForExistence(timeout: 20))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "One item with reopening on should quit without confirmation.")

        app.launchEnvironment.removeValue(forKey: "AUDIO_REPAIR_TEST_SOURCE")
        app.launch()
        XCTAssertTrue(finished.waitForExistence(timeout: 10))
        app.buttons["Play"].click()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10))
        let delivered = auditionControl("Finished", in: app)
        XCTAssertTrue(delivered.isEnabled)
        delivered.click()

        let movedOutput = folder.appending(path: "Moved Output.flac")
        try FileManager.default.moveItem(at: output, to: movedOutput)
        let jump = app.textFields["Jump to Time"]
        jump.click()
        jump.typeKey("a", modifierFlags: .command)
        jump.typeText("5\r")
        let retry = app.buttons["Retry Comparison"]
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Original only"].waitForExistence(timeout: 7))
        XCTAssertTrue(app.buttons["Locate Output…"].exists)
        try FileManager.default.moveItem(at: movedOutput, to: output)
        retry.click()
        waitUntilEnabled(auditionControl("Finished", in: app))

        let movedSource = folder.appending(path: "Moved Source.wav")
        try FileManager.default.moveItem(at: source, to: movedSource)
        jump.click()
        jump.typeKey("a", modifierFlags: .command)
        jump.typeText("10\r")
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Finished only"].waitForExistence(timeout: 7))
        XCTAssertTrue(app.buttons["Locate Original…"].exists)
    }

    @MainActor
    func testComparisonKeepsDraftAcrossPassagesAndAppliesBWhileListeningToA() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "com.audiorepair.tests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let source = folder.appending(path: "Comparison Show.wav")
        try makeSource(source)
        let app = XCUIApplication()
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = suite
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        restore.click()
        app.checkBoxes["Balance"].click()
        XCTAssertFalse(app.buttons["Show waveform"].exists)
        XCTAssertFalse(app.buttons["Show spectrogram"].exists)
        app.buttons["Render Preview"].click()
        waitUntilEnabled(auditionControl("Preview", in: app))

        app.buttons["Show timeline slider"].click()
        let previewPosition = app.sliders["Preview Position"]
        XCTAssertTrue(previewPosition.waitForExistence(timeout: 5))
        previewPosition.adjust(toNormalizedSliderPosition: 0.95)
        waitUntilEnabled(auditionControl("Preview", in: app))
        XCTAssertTrue(previewPosition.exists)
        XCTAssertTrue(app.buttons["Render Preview"].exists)
        app.buttons["Show waveform"].click()
        let waveform = app.descendants(matching: .any)["Preview Position"].firstMatch
        XCTAssertTrue(waveform.waitForExistence(timeout: 5))
        waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
        app.buttons["Show spectrogram"].click()
        XCTAssertTrue(waveform.waitForExistence(timeout: 5))
        let original = auditionControl("Original", in: app)
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()
        original.click()
        let readyPlot = app.descendants(matching: .any)["preview-plot-ready"].firstMatch
        XCTAssertTrue(readyPlot.waitForExistence(timeout: 15), "Original should finish after switching during rendering.")
        preview.click()
        XCTAssertTrue(readyPlot.waitForExistence(timeout: 15), "Preview should also finish and be available on return.")
        app.buttons["Show timeline slider"].click()
        XCTAssertTrue(previewPosition.waitForExistence(timeout: 5))
        waitUntilEnabled(auditionControl("Preview", in: app))

        func beginComparison() {
            app.menuButtons["Playback Options"].click()
            app.menuItems["Compare Settings"].click()
            XCTAssertTrue(app.staticTexts["Editing B"].waitForExistence(timeout: 5))
        }

        beginComparison()
        let autoEQ = app.checkBoxes["Auto EQ"]
        let apply = app.buttons["Use B Settings"]
        autoEQ.click()
        let jump = app.textFields["Jump to Time"]
        jump.click()
        jump.typeKey("a", modifierFlags: .command)
        jump.typeText("5\r")
        XCTAssertEqual(String(describing: autoEQ.value ?? ""), "1")
        waitUntilEnabled(apply)
        XCTAssertEqual(jump.value as? String, "0:05")
        let aTake = auditionControl("A, queued settings", in: app, alternative: "A")
        let bTake = auditionControl("B, new settings", in: app, alternative: "B")
        waitUntilEnabled(bTake)
        bTake.click()
        aTake.click()
        waitUntilEnabled(apply)
        apply.click()
        XCTAssertTrue(app.staticTexts["Editing B"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(String(describing: autoEQ.value ?? ""), "1")
        waitUntilEnabled(auditionControl("Preview", in: app))

        beginComparison()
        autoEQ.click()
        waitUntilEnabled(apply)
        waitUntilEnabled(bTake)
        bTake.click()
        app.buttons["Cancel Comparison"].click()
        XCTAssertEqual(String(describing: autoEQ.value ?? ""), "1")
        waitUntilEnabled(auditionControl("Preview", in: app))
    }

    @MainActor
    func testLivePreviewRefreshesAudioAndVisiblePlotsAfterEdits() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "com.audiorepair.tests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let source = folder.appending(path: "Live Preview.wav")
        try makeSource(source)
        let app = XCUIApplication()
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = suite
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        XCTAssertTrue(app.checkBoxes["Restore"].waitForExistence(timeout: 15))
        app.checkBoxes["Restore"].click()
        let balance = app.checkBoxes["Balance"]
        let autoEQ = app.checkBoxes["Auto EQ"]
        balance.click()
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()
        app.disclosureTriangles["Repair Details"].click()

        let plot = app.descendants(matching: .any)["preview-plot-ready"].firstMatch
        let play = app.buttons["Play"]
        let pause = app.buttons["Pause"]
        for (index, mode) in ["Show waveform", "Show spectrogram", "Show timeline slider"].enumerated() {
            app.buttons[mode].click()
            if index < 2 { XCTAssertTrue(plot.waitForExistence(timeout: 15)) }
            if index == 1 { play.click(); XCTAssertTrue(pause.waitForExistence(timeout: 5)) }
            autoEQ.click()
            let status = index == 1 ? app.staticTexts["Auto EQ · Off"] :
                app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@ AND label != %@", "Auto EQ · ", "Auto EQ · Off")).firstMatch
            XCTAssertTrue(status.waitForExistence(timeout: 15), "The stage report must follow the new recipe automatically.")
            if index < 2 { XCTAssertTrue(plot.waitForExistence(timeout: 15)) }
            if index == 1 { XCTAssertTrue(pause.exists); pause.click() }
        }
        autoEQ.click()
        balance.click()
        XCTAssertTrue(app.staticTexts["Balance · Off"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Auto EQ · Off"].exists)
        waitUntilEnabled(preview)
    }

    @MainActor
    func testQuitRemembersReopeningPreferenceAndClearsTheQueue() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "com.audiorepair.tests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let source = folder.appending(path: "Queued Show.wav")
        try makeSource(source)
        let second = folder.appending(path: "Second Show.wav")
        try FileManager.default.copyItem(at: source, to: second)
        let app = XCUIApplication()
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = suite
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = folder.path
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        let row = app.staticTexts["Queued Show.wav"].firstMatch
        let secondRow = app.staticTexts["Second Show.wav"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        let reopen = app.checkBoxes["Reopen queue on next launch"].firstMatch
        let quit = app.buttons["Quit"]
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(quit.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: reopen.value ?? ""), "1")
        reopen.click()
        app.buttons["Cancel"].click()
        XCTAssertTrue(quit.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row.exists)

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(quit.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: reopen.value ?? ""), "1")
        reopen.click()
        quit.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))

        app.launchEnvironment.removeValue(forKey: "AUDIO_REPAIR_TEST_SOURCE")
        app.launch()
        XCTAssertTrue(app.staticTexts["Add a Recording"].waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
        XCTAssertFalse(secondRow.exists)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(reopen.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: reopen.value ?? ""), "0")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(reopen.waitForNonExistence(timeout: 5))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "An empty queue with reopening off should quit without confirmation.")

        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = folder.path
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(quit.waitForExistence(timeout: 5), "Two items still require confirmation with reopening off.")
        XCTAssertEqual(String(describing: reopen.value ?? ""), "0")
        quit.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))

        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "One item with reopening off should quit without confirmation.")

        app.launchEnvironment.removeValue(forKey: "AUDIO_REPAIR_TEST_SOURCE")
        app.launch()
        XCTAssertTrue(app.staticTexts["Add a Recording"].waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(reopen.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: reopen.value ?? ""), "0")
        reopen.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(reopen.waitForNonExistence(timeout: 5))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "An empty queue with reopening on should quit without confirmation.")
    }

    @MainActor
    private func auditionControl(_ title: String, in app: XCUIApplication, alternative: String? = nil) -> XCUIElement {
        let titles = [title, alternative].compactMap { $0 }
        return app.descendants(matching: .any).matching(NSPredicate(
            format: "(elementType == %d OR elementType == %d) AND label IN %@",
            XCUIElement.ElementType.radioButton.rawValue, XCUIElement.ElementType.button.rawValue, titles
        )).firstMatch
    }

    @MainActor
    private func waitUntilEnabled(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in element.exists && element.isEnabled },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 25), .completed, file: file, line: line)
    }

    private func makeSource(_ source: URL) throws {
        let rate = 48000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let file = try AVAudioFile(forWriting: source, settings: format.settings)
        let frames = AVAudioFrameCount(rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frames) {
            let t = Double(frame) / rate
            let sample = Float(0.07 * (sin(2 * .pi * 230 * t) + sin(2 * .pi * 440 * t) + sin(2 * .pi * 1430 * t)))
            channels[0][frame] = sample
            channels[1][frame] = sample * 0.9
        }
        for _ in 0..<44 { try file.write(from: buffer) }
    }
}
