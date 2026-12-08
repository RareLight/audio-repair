import AVFAudio
import CoreGraphics
import XCTest

final class ShowWorkflowTests: XCTestCase {
    @MainActor
    func testVideoStartMismatchCanBeOverriddenFromTheQueue() throws {
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "DVD Remux.mkv")
        try makeTimedVideo(source, audioFilter: "asetpts=PTS+0.25/TB")

        let app = reviewFixtureApp(source: source, folder: folder)
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }
        let override = app.checkBoxes["repair-video-timestamps"]
        XCTAssertTrue(override.waitForExistence(timeout: 15))
        app.checkBoxes["Restore"].click()
        app.checkBoxes["Balance"].click()

        let delivery = app.descendants(matching: .any)["recording-delivery"]
        let warnings = delivery.staticTexts.matching(identifier: "An audio stream starts at a different time than the video.")
        XCTAssertEqual(warnings.count, 1)
        let warning = warnings.firstMatch
        XCTAssertTrue(delivery.checkBoxes["repair-video-timestamps"].exists)
        XCTAssertEqual(String(describing: deliveryDisclosure(in: app).value ?? ""), "0")
        let blocked = app.buttons["Process 0 Items"]
        let ready = app.buttons["Process 1 Item"]
        XCTAssertTrue(warning.exists)
        XCTAssertEqual(String(describing: override.value ?? ""), "0")
        XCTAssertTrue(blocked.exists)
        XCTAssertFalse(blocked.isEnabled)
        override.click()
        XCTAssertTrue(ready.isEnabled)
        XCTAssertTrue(warning.exists)
        override.click()
        XCTAssertFalse(blocked.isEnabled)
        override.click()
        ready.click()

        let output = folder.appending(path: "DVD Remux.balance.mkv")
        XCTAssertTrue(app.staticTexts["Audio timing metadata repaired."].waitForExistence(timeout: 20))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    @MainActor
    func testAudioTimestampGapCanBeRetriedFromTheQueue() throws {
        continueAfterFailure = false
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Audio Gap.mkv")
        try makeTimedVideo(source, audioFilter: #"asetpts=PTS+0.2/TB*gte(T\,1)"#)
        let app = reviewFixtureApp(source: source, folder: folder)
        app.launchEnvironment["AUDIO_REPAIR_TEST_SLOW_EXPORT_DECODE"] = "1"
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }
        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        restore.click()
        app.checkBoxes["Balance"].click()
        let ready = app.buttons["Process 1 Item"]
        XCTAssertTrue(ready.isEnabled)
        ready.click()

        let warning = app.staticTexts["The audio contains discontinuous or drifting presentation timestamps."]
        XCTAssertTrue(warning.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Process 0 Items"].isEnabled)
        let override = app.checkBoxes["repair-video-timestamps"]
        XCTAssertTrue(override.exists)
        XCTAssertTrue(app.descendants(matching: .any)["recording-delivery"].checkBoxes["repair-video-timestamps"].exists)
        XCTAssertEqual(String(describing: deliveryDisclosure(in: app).value ?? ""), "0")
        override.click()
        XCTAssertTrue(warning.exists)
        XCTAssertTrue(ready.isEnabled)
        ready.click()

        let progress = app.progressIndicators["Queue progress"]
        let step = app.staticTexts["queue-step"]
        let decoding = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (step.value as? String) == "Decoding audio and rebuilding its sample clock" && progress.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [decoding], timeout: 5), .completed, app.debugDescription)
        let initial = try XCTUnwrap(progress.value as? NSNumber).doubleValue
        progress.hover()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard (step.value as? String) == "Decoding audio and rebuilding its sample clock",
                  progress.exists, let value = progress.value as? NSNumber else { return false }
            return value.doubleValue > initial && value.doubleValue < 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 7), .completed)
        let tooltip = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        tooltip.name = "Queue Progress Hover"
        tooltip.lifetime = .keepAlways
        add(tooltip)
        XCTAssertTrue(app.staticTexts["Audio timing metadata repaired."].waitForExistence(timeout: 20))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "Audio Gap.balance.mkv").path))
    }

    private func ffmpegPath() throws -> String {
        try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) })
    }

    private func makeTimedVideo(_ url: URL, audioFilter: String) throws {
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: try ffmpegPath())
        fixture.arguments = [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=32x32:r=25:d=3",
            "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=3",
            "-af", audioFilter, "-c:v", "mpeg2video", "-c:a", "pcm_s24le", "-ac", "2", url.path
        ]
        try fixture.run()
        fixture.waitUntilExit()
        XCTAssertEqual(fixture.terminationStatus, 0)
    }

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
        if displayMode("Timeline", in: app).exists { displayMode("Timeline", in: app).click() }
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
        XCTAssertFalse(displayMode("Waveform", in: app).exists)
        XCTAssertFalse(displayMode("Spectrogram", in: app).exists)
        XCTAssertFalse(app.buttons["Compare Settings"].isEnabled)
        app.buttons["Render Preview"].click()
        waitUntilEnabled(auditionControl("Preview", in: app))

        displayMode("Timeline", in: app).click()
        let previewPosition = app.sliders["Preview Position"]
        XCTAssertTrue(previewPosition.waitForExistence(timeout: 5))
        previewPosition.adjust(toNormalizedSliderPosition: 0.95)
        waitUntilEnabled(auditionControl("Preview", in: app))
        XCTAssertTrue(previewPosition.exists)
        XCTAssertTrue(app.buttons["Render Preview"].exists)
        displayMode("Waveform", in: app).click()
        let waveform = app.descendants(matching: .any)["Preview Position"].firstMatch
        XCTAssertTrue(waveform.waitForExistence(timeout: 5))
        waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
        displayMode("Spectrogram", in: app).click()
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
        displayMode("Timeline", in: app).click()
        XCTAssertTrue(previewPosition.waitForExistence(timeout: 5))
        waitUntilEnabled(auditionControl("Preview", in: app))

        func beginComparison() {
            let compare = app.buttons["Compare Settings"]
            waitUntilEnabled(compare)
            compare.click()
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
    func testDoubleClickResetsIndividualRepairSliders() throws {
        continueAfterFailure = false
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "com.audiorepair.tests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let source = folder.appending(path: "Slider Resets.wav")
        try makeSource(source)
        let app = XCUIApplication()
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = suite
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        let balance = app.checkBoxes["Balance"]
        XCTAssertTrue(balance.waitForExistence(timeout: 15))
        balance.click()
        expand(app.disclosureTriangles["Repair Strength"])
        let strength = app.sliders["repair-strength-Balance"]
        XCTAssertTrue(strength.waitForExistence(timeout: 5), app.debugDescription)
        strength.adjust(toNormalizedSliderPosition: 0.75)
        XCTAssertTrue(app.disclosureTriangles["Repair Strength · Balance High"].exists)
        strength.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).doubleClick()
        XCTAssertTrue(app.disclosureTriangles["Repair Strength · Balance Min"].exists)

        let stems = app.disclosureTriangles.matching(NSPredicate(format: "label BEGINSWITH %@", "Stem Balance")).firstMatch
        expand(stems)
        let vocal = app.sliders["stem-gain-vocals"]
        let bass = app.sliders["stem-gain-bass"]
        XCTAssertTrue(vocal.waitForExistence(timeout: 5), app.debugDescription)
        vocal.adjust(toNormalizedSliderPosition: 0.75)
        bass.adjust(toNormalizedSliderPosition: 0.25)
        XCTAssertTrue(stems.label.contains("Vocals +6 dB"))
        XCTAssertTrue(stems.label.contains("Bass -6 dB"))
        vocal.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).doubleClick()
        XCTAssertFalse(stems.label.contains("Vocals"))
        XCTAssertTrue(stems.label.contains("Bass -6 dB"))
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
        displayMode("Timeline", in: app).click()
        expand(app.disclosureTriangles["Repair Details"])
        XCTAssertTrue(app.staticTexts["Auto EQ · Off"].exists)

        let plot = app.descendants(matching: .any)["preview-plot-ready"].firstMatch
        let play = app.buttons["Play"]
        let pause = app.buttons["Pause"]
        for (index, mode) in ["Waveform", "Spectrogram", "Timeline"].enumerated() {
            displayMode(mode, in: app).click()
            if index < 2 { XCTAssertTrue(plot.waitForExistence(timeout: 15)) }
            if index == 1 { play.click(); XCTAssertTrue(pause.waitForExistence(timeout: 5)) }
            autoEQ.click()
            let enabledResults = ["Auto EQ · Applied", "Auto EQ · Unchanged"]
            let status = index == 1 ? app.staticTexts["Auto EQ · Off"] :
                app.staticTexts.matching(NSPredicate(format: "label IN %@ OR value IN %@", enabledResults, enabledResults)).firstMatch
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
    func testPreviewAndPlotProgressKeepRepairSliderInPlace() throws {
        continueAfterFailure = false
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Stable Preview Layout.wav")
        try makeSource(source)
        let holdPreview = folder.appending(path: "hold-preview")
        let holdArtwork = folder.appending(path: "hold-artwork")
        let previewBlocked = folder.appending(path: "preview-is-blocked")
        let artworkBlocked = folder.appending(path: "artwork-is-blocked")
        try Data().write(to: holdArtwork)
        let app = reviewFixtureApp(source: source, folder: folder)
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREVIEW_GATE"] = folder.path
        app.launch()
        defer { app.terminate() }

        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        restore.click()
        app.checkBoxes["Balance"].click()
        expand(app.disclosureTriangles["Manual EQ"])
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()

        let status = app.staticTexts["playback-status"]
        let previewProgress = app.descendants(matching: .any)["Preview progress"]
        let artworkProgress = app.progressIndicators["Visualization progress"]
        let plot = app.descendants(matching: .any)["preview-plot-ready"].firstMatch
        displayMode("Spectrogram", in: app).click()
        waitForArtwork()

        let gain = app.sliders["manual-eq-gain-0"]
        let viewport = app.scrollViews["recording-detail-scroll"]
        let margin = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.8))
        for _ in 0..<4 where !gain.isHittable { margin.scroll(byDeltaX: 0, deltaY: -25) }
        XCTAssertTrue(gain.isHittable)
        let sliderOrigin = gain.frame.origin
        let statusY = status.frame.midY
        let footerAction = app.buttons["Process 1 Item"]
        let footerActionOrigin = footerAction.frame.origin

        try FileManager.default.removeItem(at: holdArtwork)
        XCTAssertTrue(plot.waitForExistence(timeout: 15))
        checkSliderPosition()

        try FileManager.default.removeItem(at: artworkBlocked)
        try Data().write(to: holdPreview)
        try Data().write(to: holdArtwork)
        gain.adjust(toNormalizedSliderPosition: 0.8)
        let blocked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: previewBlocked.path) && status.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [blocked], timeout: 10), .completed)
        XCTAssertTrue(previewProgress.isHittable, app.debugDescription)
        XCTAssertGreaterThan(previewProgress.frame.width, 100)
        XCTAssertFalse(artworkProgress.exists)
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Preview Progress Footer"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertTrue(app.buttons["Cancel Preview"].exists)
        XCTAssertEqual(status.frame.midY, statusY, accuracy: 1)
        checkSliderPosition()

        try FileManager.default.removeItem(at: holdPreview)
        waitForArtwork()
        XCTAssertEqual(status.frame.midY, statusY, accuracy: 1)
        checkSliderPosition()

        try FileManager.default.removeItem(at: holdArtwork)
        XCTAssertTrue(plot.waitForExistence(timeout: 15))
        XCTAssertFalse(previewProgress.exists)
        XCTAssertFalse(artworkProgress.exists)
        checkSliderPosition()

        func waitForArtwork() {
            let drawing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: artworkBlocked.path) && status.exists
                    && (status.value as? String) == "Drawing spectrogram"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [drawing], timeout: 15), .completed,
                           "Artwork reached gate: \(FileManager.default.fileExists(atPath: artworkBlocked.path)). "
                               + app.debugDescription)
            XCTAssertTrue(artworkProgress.isHittable)
            XCTAssertGreaterThan(artworkProgress.frame.width, 100)
            XCTAssertFalse(previewProgress.exists)
        }

        func checkSliderPosition() {
            XCTAssertEqual(gain.frame.minX, sliderOrigin.x, accuracy: 1)
            XCTAssertEqual(gain.frame.minY, sliderOrigin.y, accuracy: 1)
            XCTAssertEqual(footerAction.frame.minX, footerActionOrigin.x, accuracy: 1)
            XCTAssertEqual(footerAction.frame.minY, footerActionOrigin.y, accuracy: 1)
        }
    }

    @MainActor
    func testManualEQAndNoiseReductionWithPlotAndWindowScrolling() throws {
        continueAfterFailure = false
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "com.audiorepair.tests.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let source = folder.appending(path: "Noise and Manual EQ.wav")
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
        let noise = app.checkBoxes["Noise Reduction"]
        XCTAssertEqual(String(describing: noise.value ?? ""), "0")
        let autoEQ = app.checkBoxes["Auto EQ"]
        let manual = app.disclosureTriangles["Manual EQ"]
        XCTAssertTrue(manual.exists)
        autoEQ.click()
        XCTAssertFalse(manual.exists)
        autoEQ.click()
        expand(manual)
        let gain = app.sliders["manual-eq-gain-0"]
        XCTAssertTrue(gain.exists)
        let frequency = app.textFields["manual-eq-frequency-0"]
        XCTAssertLessThan(frequency.frame.minX, manual.frame.minX + 75)
        gain.adjust(toNormalizedSliderPosition: 0.75)
        noise.click()
        XCTAssertTrue(app.menuButtons["Noise Profile"].exists)
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()
        displayMode("Timeline", in: app).click()

        expand(app.disclosureTriangles["Repair Details"])
        XCTAssertTrue(app.staticTexts["Manual EQ · Applied"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Noise Reduction · 6 dB maximum"].exists)
        let delivery = deliveryDisclosure(in: app)
        let stems = app.disclosureTriangles.matching(NSPredicate(format: "label BEGINSWITH %@", "Stem Balance")).firstMatch
        XCTAssertEqual(delivery.frame.minX, manual.frame.minX, accuracy: 2)
        XCTAssertEqual(stems.frame.minX, manual.frame.minX, accuracy: 2)
        expand(delivery)
        expand(stems)
        XCTAssertTrue(app.sliders["stem-gain-vocals"].exists)

        for display in ["Waveform", "Spectrogram"] {
            displayMode(display, in: app).click()
            let plot = app.descendants(matching: .any)["preview-plot-ready"].firstMatch
            XCTAssertTrue(plot.waitForExistence(timeout: 15))
            let origin = plot.frame.minY
            plot.scroll(byDeltaX: 0, deltaY: 60)
            XCTAssertTrue(app.buttons["Reset Zoom"].exists)
            XCTAssertEqual(plot.frame.minY, origin, accuracy: 1)
            app.buttons["Reset Zoom"].click()
        }

        let window = app.windows.firstMatch
        let oldHeight = window.frame.height
        let resize = oldHeight > 540 ? oldHeight - 520 : 0
        func bottomCorner() -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
                .withOffset(CGVector(dx: -3, dy: -3))
        }
        if resize > 0 {
            let corner = bottomCorner()
            corner.click(forDuration: 0.1, thenDragTo: corner.withOffset(CGVector(dx: 0, dy: -resize)))
            XCTAssertLessThan(window.frame.height, oldHeight - 20)
        }
        defer {
            if resize > 0 {
                let corner = bottomCorner()
                corner.click(forDuration: 0.1, thenDragTo: corner.withOffset(CGVector(dx: 0, dy: resize)))
            }
        }

        let viewport = app.scrollViews["recording-detail-scroll"]
        XCTAssertTrue(viewport.exists)
        let wholeShow = app.staticTexts["Whole Show"]
        let initialY = wholeShow.frame.minY
        // Use the padded left margin, which lies outside the plot even in a compact window.
        let outsidePlot = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.8))
        outsidePlot.scroll(byDeltaX: 0, deltaY: -500)
        XCTAssertLessThan(wholeShow.frame.minY, initialY - 20, "The expanded recording should scroll.")
        outsidePlot.scroll(byDeltaX: 0, deltaY: 500)
        XCTAssertEqual(wholeShow.frame.minY, initialY, accuracy: 8)
        app.buttons["Process 1 Item"].scroll(byDeltaX: 0, deltaY: -500)
        XCTAssertLessThan(wholeShow.frame.minY, initialY - 20, "The wheel over the batch bar should scroll the recording.")
        outsidePlot.scroll(byDeltaX: 0, deltaY: 500)
        XCTAssertEqual(wholeShow.frame.minY, initialY, accuracy: 8)
    }

    @MainActor
    func testRepairInspectorKeepsDisclosuresAndLivePreviewWhenResizing() throws {
        continueAfterFailure = false
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Inspector Preview.wav")
        try makeSource(source)
        let app = reviewFixtureApp(source: source, folder: folder)
        app.launch()
        defer { app.terminate() }

        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        let window = app.windows.firstMatch
        let wideWidth: CGFloat = 1280
        let screen = CGDisplayBounds(CGMainDisplayID())
        try XCTSkipIf(screen.maxX - window.frame.minX < wideWidth && window.frame.width < wideWidth,
                      "The window needs enough desktop width to exercise the three-column layout.")

        func resize(toWidth width: CGFloat, height: CGFloat? = nil) {
            let frame = window.frame
            let delta = CGVector(dx: width - frame.width, dy: (height ?? frame.height) - frame.height)
            let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
                .withOffset(CGVector(dx: -3, dy: -3))
            corner.click(forDuration: 0.1, thenDragTo: corner.withOffset(delta))
        }

        let initialFrame = window.frame
        defer {
            if abs(window.frame.width - initialFrame.width) > 10 || abs(window.frame.height - initialFrame.height) > 10 {
                resize(toWidth: initialFrame.width, height: initialFrame.height)
            }
        }
        if initialFrame.width < wideWidth { resize(toWidth: wideWidth) }
        let toggle = app.buttons["Repair Inspector"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let detail = app.scrollViews["recording-detail-scroll"]
        let inspector = app.scrollViews["repair-inspector-scroll"]
        XCTAssertTrue(detail.disclosureTriangles["Manual EQ"].exists)

        restore.click()
        app.checkBoxes["Balance"].click()
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()
        displayMode("Timeline", in: app).click()
        toggle.click()

        XCTAssertTrue(inspector.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(detail.checkBoxes["Balance"].exists)
        XCTAssertFalse(detail.disclosureTriangles["Manual EQ"].exists)
        let manual = inspector.disclosureTriangles["Manual EQ"]
        XCTAssertTrue(manual.exists)
        expand(manual)
        let gain = inspector.sliders["manual-eq-gain-0"]
        XCTAssertTrue(gain.exists)
        let initialGain = String(describing: try XCTUnwrap(gain.value))
        gain.adjust(toNormalizedSliderPosition: 0.75)

        let stages = detail.disclosureTriangles["Repair Details"]
        expand(stages)
        let result = detail.staticTexts["Manual EQ · Applied"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        let gainValue = String(describing: try XCTUnwrap(gain.value))
        XCTAssertNotEqual(gainValue, initialGain)

        let strength = inspector.disclosureTriangles["Repair Strength"]
        let stems = inspector.disclosureTriangles.matching(NSPredicate(format: "label BEGINSWITH %@", "Stem Balance")).firstMatch
        expand(strength)
        expand(stems)
        if window.frame.height > 460 { resize(toWidth: wideWidth, height: 455) }
        let wholeShow = detail.staticTexts["Whole Show"]
        let showY = wholeShow.frame.minY
        let manualY = manual.frame.minY
        let inspectorMargin = inspector.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.7))
        inspectorMargin.scroll(byDeltaX: 0, deltaY: -400)
        XCTAssertLessThan(manual.frame.minY, manualY - 10)
        XCTAssertEqual(wholeShow.frame.minY, showY, accuracy: 1)

        resize(toWidth: 990)
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 5))
        XCTAssertFalse(toggle.exists)
        let inlineGain = detail.sliders["manual-eq-gain-0"]
        XCTAssertTrue(inlineGain.exists)
        XCTAssertEqual(String(describing: try XCTUnwrap(inlineGain.value)), gainValue)
        resize(toWidth: wideWidth)
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: try XCTUnwrap(gain.value)), gainValue)
        toggle.click()
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 5))
        XCTAssertEqual(String(describing: try XCTUnwrap(inlineGain.value)), gainValue)
    }

    @MainActor
    func testNoiseProfileSuggestionsCanBeAuditionedBeforeSaving() throws {
        continueAfterFailure = false
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Room Noise.wav")
        try makeSource(source, roomNoise: true)
        let app = reviewFixtureApp(source: source, folder: folder)
        app.launch()
        defer { app.terminate() }

        let noise = app.checkBoxes["Noise Reduction"]
        XCTAssertTrue(noise.waitForExistence(timeout: 15))
        app.checkBoxes["Restore"].click()
        noise.click()
        let profile = app.menuButtons["Noise Profile"]
        func find() {
            profile.click()
            app.menuItems["Find Noise Profile…"].click()
        }
        find()
        let sheet = app.sheets.firstMatch
        waitUntilEnabled(sheet.buttons["Play Candidate"])
        sheet.buttons["Play Candidate"].click()
        XCTAssertTrue(sheet.buttons["Stop"].isEnabled)
        sheet.buttons["Prepare Comparison"].click()
        waitUntilEnabled(sheet.buttons["Removed Noise"])
        sheet.buttons["Removed Noise"].click()
        XCTAssertTrue(sheet.buttons["Stop"].isEnabled)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(profile.exists, "Canceling review should leave the saved profile unset.")

        find()
        waitUntilEnabled(sheet.buttons["Use This Profile"])
        sheet.buttons["Use This Profile"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        let saved = app.menuButtons.matching(NSPredicate(format: "label BEGINSWITH %@ OR title BEGINSWITH %@",
                                                          "Noise Profile · ", "Noise Profile · ")).firstMatch
        XCTAssertTrue(saved.exists)
    }

    @MainActor
    func testWholeShowSeekPlaysWhileTheUpdatedPreviewIsBlocked() throws {
        continueAfterFailure = false
        let folder = try reviewFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Seek While Rendering.wav")
        try makeSource(source)
        let held = folder.appending(path: "hold-preview")
        let blocked = folder.appending(path: "preview-is-blocked")
        let app = reviewFixtureApp(source: source, folder: folder)
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREVIEW_GATE"] = folder.path
        app.launch()
        defer { app.terminate() }
        let restore = app.checkBoxes["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 15))
        restore.click()
        app.checkBoxes["Balance"].click()
        app.buttons["Render Preview"].click()
        let preview = auditionControl("Preview", in: app)
        waitUntilEnabled(preview)
        preview.click()
        app.buttons["Play"].click()
        waitUntilEnabled(app.buttons["Pause"])

        try Data().write(to: held)
        let slider = app.sliders["Show Position"]
        slider.adjust(toNormalizedSliderPosition: 0.52)
        let inProgress = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: blocked.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [inProgress], timeout: 10), .completed)
        waitUntilEnabled(app.buttons["Pause"])
        XCTAssertTrue(app.buttons["Cancel Preview"].exists)
        XCTAssertFalse(preview.isEnabled)
        XCTAssertGreaterThan((slider.value as? NSNumber)?.doubleValue ?? 0, 20)
        try FileManager.default.removeItem(at: held)
        waitUntilEnabled(preview)
        XCTAssertTrue(app.buttons["Pause"].exists)
    }

    private func reviewFixtureFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @MainActor
    private func reviewFixtureApp(source: URL, folder: URL) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["AUDIO_REPAIR_TEST_DATA"] = folder.appending(path: "State").path
        app.launchEnvironment["AUDIO_REPAIR_TEST_SOURCE"] = source.path
        app.launchEnvironment["AUDIO_REPAIR_TEST_PREFERENCES"] = "com.audiorepair.tests.\(UUID())"
        return app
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
    private func displayMode(_ title: String, in app: XCUIApplication) -> XCUIElement {
        auditionControl(title, in: app)
    }

    @MainActor
    private func deliveryDisclosure(in app: XCUIApplication) -> XCUIElement {
        app.disclosureTriangles.matching(NSPredicate(format: "label BEGINSWITH %@", "Delivery")).firstMatch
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
    private func expand(_ disclosure: XCUIElement) {
        // The accessibility frame includes a leading inset before the visible chevron.
        disclosure.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 26, dy: 0)).click()
    }

    @MainActor
    private func waitUntilEnabled(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in element.exists && element.isEnabled },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 25), .completed, file: file, line: line)
    }

    private func makeSource(_ source: URL, roomNoise: Bool = false) throws {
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
        if roomNoise {
            let noise = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            noise.frameLength = frames
            let samples = try XCTUnwrap(noise.floatChannelData)
            var state: UInt32 = 37
            for channel in 0..<2 {
                for frame in 0..<Int(frames) {
                    state = 1_664_525 &* state &+ 1_013_904_223
                    samples[channel][frame] = (Float(state) / Float(UInt32.max) - 0.5) * 0.012
                }
            }
            for second in 0..<44 { try file.write(from: (8..<12).contains(second) ? noise : buffer) }
        } else {
            for _ in 0..<44 { try file.write(from: buffer) }
        }
    }
}
