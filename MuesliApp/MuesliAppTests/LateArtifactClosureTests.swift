import XCTest
import ScreenCaptureKit

/// A long screen video can still be finalising when Stop's artifact deadline
/// expires (30 Nov 2026: 2h03m, 19 GB). The original owner stays alive; when
/// it closes, that observed closure must be able to clear a degraded status
/// that the deadline alone caused, and nothing else.
@MainActor
final class LateArtifactClosureTests: XCTestCase {
    private let source = UUID().uuidString

    private func status(pending: Int = 0, finished: Int = 1, error: String? = nil, closed: Bool = true,
                        captureEnd: Double? = 75) -> SessionArtifactStatus {
        SessionArtifactStatus(sourceSessionID: source, pendingVideos: pending, finishedVideos: finished,
            committedScreenshots: 2, error: error, mediaEndSeconds: 70, captureEndSeconds: captureEnd, closed: closed)
    }

    private func manifest(dropped: Int64 = 0) -> LocalAudioRecorder.Manifest {
        let stream = LocalAudioRecorder.StreamState(sample_rate: 16_000, channels: 1,
            committed_bytes: 10 * 32_000, captured_frames: 10 * 16_000, gap_frames: 0, overlap_frames: 0,
            dropped_frames: dropped)
        return LocalAudioRecorder.Manifest(schema_version: 1, session_id: source, timeline_offset_us: 60_000_000,
            committed_at: Date(), revision: 1, completed: true, streams: ["mic": stream, "system": stream],
            problem_count: 0, last_problem: nil, losses: [], loss_details_omitted: 0)
    }

    private func recording() -> MeetingMetadata {
        let created = Date(timeIntervalSince1970: 1_000_000)
        var session = MeetingSessionMetadata(sessionID: 1, startedAt: created, endedAt: nil,
                                             audioFolder: "audio", streams: [:])
        session.sourceSessionID = source
        session.artifactsFolder = "artifacts/\(source)"
        return MeetingMetadata(version: 1, title: "Long meeting", createdAt: created, updatedAt: created,
            durationSeconds: 0, lastTimestamp: 0, status: .recording, sessions: [session],
            segmentCount: 0, speakerNames: [:])
    }

    /// Stop-time save with a timed-out artifact owner, as on 30 Nov.
    private func stoppedWithTimeout(incomplete: Bool = false, dropped: Int64 = 0) -> MeetingMetadata {
        recording().finalized(segments: [], sourceManifest: manifest(dropped: dropped),
            artifactResult: .timedOut(status(pending: 1, finished: 0, closed: false, captureEnd: nil)),
            incomplete: incomplete)
    }

    func testTimeoutAloneIsRecordedAsTheOnlyReasonForDegraded() {
        let saved = stoppedWithTimeout()
        XCTAssertEqual(saved.status, .degraded)
        XCTAssertEqual(saved.sessions[0].finalizationStatus, "degraded")
        XCTAssertEqual(saved.sessions[0].nonArtifactFinalizationStatus, "completed")
        XCTAssertEqual(saved.sessions[0].artifactFinalization?.outcome, "timed_out")
    }

    func testLateClosureClearsDegradedAndKeepsTheDeadlineOutcome() throws {
        let stopped = stoppedWithTimeout()
        let later = Date(timeIntervalSince1970: 2_000_000)
        let late = try XCTUnwrap(stopped.reconcilingLateArtifactClosure(.completed(status()), now: later))
        XCTAssertEqual(late.status, .completed)
        let session = late.sessions[0]
        XCTAssertEqual(session.finalizationStatus, "completed")
        XCTAssertEqual(session.artifactFinalization?.outcome, "completed")
        XCTAssertEqual(session.artifactFinalization?.deadlineOutcome, "timed_out")
        XCTAssertEqual(session.artifactFinalization?.finishedVideos, 1)
        XCTAssertEqual(session.artifactFinalization?.pendingVideos, 0)
        XCTAssertTrue(session.artifactFinalization?.isComplete == true)
        // The capture stop observed only after the deadline now establishes the extent.
        XCTAssertEqual(session.durationSeconds, 15)
        XCTAssertEqual(late.durationSeconds, 75)
        XCTAssertEqual(late.updatedAt, later)
        // Round-trips through meeting.json with the audit field intact.
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(MeetingMetadata.self, from: encoder.encode(late))
        XCTAssertEqual(restored.sessions[0].artifactFinalization?.deadlineOutcome, "timed_out")
        XCTAssertEqual(restored.sessions[0].nonArtifactFinalizationStatus, "completed")
    }

    func testLateClosureNeverHidesAnotherReasonForDegraded() throws {
        for stopped in [stoppedWithTimeout(incomplete: true), stoppedWithTimeout(dropped: 3)] {
            let late = try XCTUnwrap(stopped.reconcilingLateArtifactClosure(.completed(status())))
            XCTAssertEqual(late.status, .degraded)
            XCTAssertEqual(late.sessions[0].finalizationStatus, "degraded")
            // The truthful artifact outcome is still recorded.
            XCTAssertEqual(late.sessions[0].artifactFinalization?.outcome, "completed")
        }
        // Source problems found on disk at reconcile time also keep it degraded.
        let late = try XCTUnwrap(stoppedWithTimeout().reconcilingLateArtifactClosure(.completed(status()),
                                                                                      sourceProblems: ["missing pcm"]))
        XCTAssertEqual(late.status, .degraded)
    }

    func testLateFailureOrUnclosedOwnerStaysDegraded() throws {
        let failed = try XCTUnwrap(stoppedWithTimeout().reconcilingLateArtifactClosure(
            .completed(status(finished: 0, error: "Recording output failed"))))
        XCTAssertEqual(failed.status, .degraded)
        XCTAssertEqual(failed.sessions[0].artifactFinalization?.error, "Recording output failed")
        XCTAssertNil(stoppedWithTimeout().reconcilingLateArtifactClosure(.completed(status(closed: false))))
        XCTAssertNil(stoppedWithTimeout().reconcilingLateArtifactClosure(.timedOut(status())))
    }

    func testOnlyATimedOutSessionForThisSourceIsReconciled() {
        // Already completed at Stop: nothing to change.
        let onTime = recording().finalized(segments: [], sourceManifest: manifest(),
            artifactResult: .completed(status()), incomplete: false)
        XCTAssertEqual(onTime.status, .completed)
        XCTAssertNil(onTime.reconcilingLateArtifactClosure(.completed(status())))
        // A closure from another source never touches this session.
        let other = SessionArtifactStatus(sourceSessionID: UUID().uuidString, pendingVideos: 0, finishedVideos: 1,
            committedScreenshots: 0, error: nil, mediaEndSeconds: nil, captureEndSeconds: 1, closed: true)
        XCTAssertNil(stoppedWithTimeout().reconcilingLateArtifactClosure(.completed(other)))
    }

    func testSessionsSavedBeforeTheNonArtifactVerdictStayDegraded() throws {
        var legacy = stoppedWithTimeout()
        legacy.sessions[0].nonArtifactFinalizationStatus = nil
        let late = try XCTUnwrap(legacy.reconcilingLateArtifactClosure(.completed(status())))
        XCTAssertEqual(late.status, .degraded)
        XCTAssertEqual(late.sessions[0].artifactFinalization?.outcome, "completed")
    }

    func testResumedMeetingIsPatchedBySourceAndKeepsRecordingStatus() throws {
        var resumed = stoppedWithTimeout()
        resumed.preservePreviousSessionOutcome()
        resumed.status = .recording
        var second = MeetingSessionMetadata(sessionID: 2, startedAt: Date(), audioFolder: "audio-session-2", streams: [:])
        second.sourceSessionID = UUID().uuidString
        resumed.sessions.append(second)
        let late = try XCTUnwrap(resumed.reconcilingLateArtifactClosure(.completed(status())))
        XCTAssertEqual(late.status, .recording)
        XCTAssertEqual(late.sessions[0].finalizationStatus, "completed")
        XCTAssertEqual(late.sessions[1], second)
    }

    func testDelegateRetainsNativeOwnersOnlyUntilTheTerminalCallback() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        let delegate = RecordingDelegate(url: url)
        let configuration = SCRecordingOutputConfiguration(); configuration.outputURL = url
        weak var weakOwner: NSObject?
        var output: SCRecordingOutput? = SCRecordingOutput(configuration: configuration, delegate: delegate)
        do {
            let owner = NSObject(); weakOwner = owner
            delegate.retainUntilTerminal([output!, owner])
        }
        XCTAssertNotNil(weakOwner, "a stream released by the capture engine must outlive finalisation")
        XCTAssertEqual(delegate.retainedNativeOwnerCount, 2)
        delegate.recordingOutputDidFinishRecording(output!)
        XCTAssertEqual(delegate.retainedNativeOwnerCount, 0)
        // Released off the SDK callback stack, on a later turn.
        let deadline = Date().addingTimeInterval(2)
        while weakOwner != nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNil(weakOwner)
        // Owners offered after the terminal callback are not retained.
        delegate.retainUntilTerminal([NSObject()])
        XCTAssertEqual(delegate.retainedNativeOwnerCount, 0)
        output = nil
    }

    /// End to end with the real store: Stop's wait expires while the SDK is
    /// still finalising; the late SDK callback closes the original owner,
    /// and its observed closure turns the saved meeting completed.
    func testRealStoreLateCallbackReconcilesTheStopTimeSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = try SessionArtifactStore(meetingDirectory: root, sourceSessionID: source,
            timeline: CaptureTimeline(epochMicroseconds: 1_000_000), timelineOffsetUs: 60_000_000)
        let url = try XCTUnwrap(store.nextVideoURL())
        try Data([1, 2, 3]).write(to: url)
        let delegate = RecordingDelegate(url: url)
        let configuration = SCRecordingOutputConfiguration(); configuration.outputURL = url
        let output = SCRecordingOutput(configuration: configuration, delegate: delegate)
        store.retainRecording(delegate)
        delegate.recordingOutputDidStartRecording(output)
        store.markCaptureStopped(atHostUs: CaptureTimeline.hostNowMicroseconds())
        store.requestFinish()   // at Stop
        let atDeadline = await store.finish(timeoutSeconds: 0.02)   // after the backend drain
        guard case .timedOut = atDeadline else { return XCTFail("the SDK has not finished yet") }
        let saved = recording().finalized(segments: [], sourceManifest: manifest(),
                                          artifactResult: atDeadline, incomplete: false)
        XCTAssertEqual(saved.status, .degraded)

        let closed = expectation(description: "late closure")
        nonisolated(unsafe) var observed: SessionArtifactFinishResult?
        store.observeClosed { observed = .completed(store.status()); closed.fulfill() }
        delegate.recordingOutputDidFinishRecording(output)
        await fulfillment(of: [closed], timeout: 5)
        let late = try XCTUnwrap(saved.reconcilingLateArtifactClosure(try XCTUnwrap(observed)))
        XCTAssertEqual(late.status, .completed)
        XCTAssertEqual(late.sessions[0].artifactFinalization?.finishedVideos, 1)
        XCTAssertEqual(late.sessions[0].artifactFinalization?.deadlineOutcome, "timed_out")
    }

    // MARK: - App wiring on a real folder

    nonisolated private final class Box<T>: @unchecked Sendable {
        let lock = NSLock(); var value: T?
        func set(_ v: T) { lock.withLock { value = v } }
        func get() -> T? { lock.withLock { value } }
    }

    private struct Meeting {
        let root: URL
        let store: SessionArtifactStore
        let delegate: RecordingDelegate
        let output: SCRecordingOutput
    }

    /// A meeting folder whose stop-time save recorded a timed-out video, with
    /// the original store and SDK owner still alive.
    private func timedOutMeeting(registry: ShutdownWorkRegistry) async throws -> Meeting {
        let root = URL(fileURLWithPath: "/private/tmp/muesli-late-closure-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let recorder = try LocalAudioRecorder(directory: root.appendingPathComponent("audio"), sessionID: source)
        _ = recorder.record(source: .mic, ptsUs: 0, payload: Data(repeating: 0, count: 32_000))
        let manifest = try await XCTUnwrapAsync(await recorder.finish(timeoutSeconds: 3))
        let store = try SessionArtifactStore(meetingDirectory: root, sourceSessionID: source,
            timeline: CaptureTimeline(epochMicroseconds: 1_000_000), timelineOffsetUs: 0, shutdown: registry)
        let url = try XCTUnwrap(store.nextVideoURL())
        try Data([1, 2, 3]).write(to: url)
        let delegate = RecordingDelegate(url: url)
        let configuration = SCRecordingOutputConfiguration(); configuration.outputURL = url
        let output = SCRecordingOutput(configuration: configuration, delegate: delegate)
        store.retainRecording(delegate)
        delegate.recordingOutputDidStartRecording(output)
        store.markCaptureStopped(atHostUs: CaptureTimeline.hostNowMicroseconds())
        store.requestFinish()
        let atDeadline = await store.finish(timeoutSeconds: 0.02)
        guard case .timedOut = atDeadline else { throw XCTSkip("the SDK owner must still be pending") }
        let saved = recording().finalized(segments: [], sourceManifest: manifest,
                                          artifactResult: atDeadline, incomplete: false)
        XCTAssertEqual(saved.status, .degraded)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(saved).write(to: root.appendingPathComponent("meeting.json"))
        return Meeting(root: root, store: store, delegate: delegate, output: output)
    }

    private func savedMetadata(_ root: URL) throws -> MeetingMetadata {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MeetingMetadata.self, from: Data(contentsOf: root.appendingPathComponent("meeting.json")))
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    func testScheduledLateClosureIsSavedToDiskAndHoldsQuitUntilSaved() async throws {
        let registry = ShutdownWorkRegistry()
        let meeting = try await timedOutMeeting(registry: registry)
        let persistence = TranscriptPersistenceStore(shutdown: registry)
        registry.beginQuit()
        let outcome = Box<LateArtifactReconciliation.Outcome>()
        let saved = expectation(description: "late save")
        LateArtifactReconciliation.schedule(meeting.store, folder: meeting.root, access: nil,
                                            persistence: persistence, shutdown: registry) { result in
            // The persistence owner's token is still held while it reports.
            XCTAssertFalse(registry.sealIfFinished())
            outcome.set(result); saved.fulfill()
        }
        XCTAssertTrue(registry.snapshot().pending.contains("Recording a late video completion"))
        XCTAssertFalse(registry.sealIfFinished(), "Quit must wait for the pending video and its late save")
        meeting.delegate.recordingOutputDidFinishRecording(meeting.output)
        await fulfillment(of: [saved], timeout: 5)
        guard case .success(let metadata)? = outcome.get() else { return XCTFail("late save failed: \(String(describing: outcome.get()))") }
        XCTAssertEqual(metadata?.status, .completed)
        let disk = try savedMetadata(meeting.root)
        XCTAssertEqual(disk.status, .completed)
        XCTAssertEqual(disk.sessions[0].artifactFinalization?.deadlineOutcome, "timed_out")
        XCTAssertEqual(disk.sessions[0].artifactFinalization?.finishedVideos, 1)
        let ledger = try String(contentsOf: meeting.store.directory.appendingPathComponent("assets.jsonl"), encoding: .utf8)
        XCTAssertTrue(ledger.split(separator: "\n").last?.contains("\"finished\"") == true)
        let deadline = Date().addingTimeInterval(2)
        while !registry.sealIfFinished() && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(registry.snapshot().pending.isEmpty, "\(registry.snapshot().pending)")
    }

    func testLateSaveRetriesWhileTheFolderQueueIsBusy() async throws {
        let registry = ShutdownWorkRegistry()
        let meeting = try await timedOutMeeting(registry: registry)
        let persistence = TranscriptPersistenceStore(shutdown: registry)
        // An edit owns the folder and a terminal intent fills its one pending slot.
        let firstEntered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        _ = try persistence.start(in: meeting.root) { _ in firstEntered.signal(); release.wait() }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)
        _ = try persistence.startAfterCurrent(in: meeting.root) { _ in }
        let outcome = Box<LateArtifactReconciliation.Outcome>()
        let saved = expectation(description: "late save")
        LateArtifactReconciliation.schedule(meeting.store, folder: meeting.root, access: nil, persistence: persistence,
                                            shutdown: registry, retryInterval: .milliseconds(20)) { result in
            outcome.set(result); saved.fulfill()
        }
        meeting.delegate.recordingOutputDidFinishRecording(meeting.output)
        try await Task.sleep(for: .milliseconds(150))   // several busy admissions
        XCTAssertNil(outcome.get())
        release.signal()
        await fulfillment(of: [saved], timeout: 5)
        guard case .success(let metadata)? = outcome.get() else { return XCTFail("late save failed: \(String(describing: outcome.get()))") }
        XCTAssertEqual(metadata?.status, .completed)
        XCTAssertEqual(try savedMetadata(meeting.root).status, .completed)
    }
}
