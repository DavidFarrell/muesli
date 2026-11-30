import Foundation

// MARK: - Meeting Metadata

nonisolated enum MeetingStatus: String, Codable, Sendable {
    case recording
    case completed
    case degraded
    case interrupted
}

nonisolated struct MeetingStreamInfo: Codable, Hashable, Sendable {
    let sampleRate: Int?
    let channels: Int?

    enum CodingKeys: String, CodingKey {
        case sampleRate = "sample_rate"
        case channels
    }
}

nonisolated struct MeetingSessionMetadata: Codable, Hashable, Sendable {
    let sessionID: Int
    let startedAt: Date
    var endedAt: Date?
    let audioFolder: String
    var streams: [String: MeetingStreamInfo]
    var timelineOffsetSeconds: Double? = nil
    var durationSeconds: Double? = nil
    var artifactsFolder: String? = nil
    var artifactFinalization: MeetingArtifactFinalization? = nil
    var finalizationStatus: String? = nil
    /// The stop-time verdict on everything except screenshots/video. Only
    /// when this is "completed" can a late artifact closure clear degraded.
    var nonArtifactFinalizationStatus: String? = nil
    var buildIdentity: BuildIdentity? = nil
    var sourceSessionID: String? = nil
    var observedRuntimeIdentity: ObservedRuntimeIdentity? = nil

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case audioFolder = "audio_folder"
        case streams
        case timelineOffsetSeconds = "timeline_offset_seconds"
        case durationSeconds = "duration_seconds"
        case artifactsFolder = "artifacts_folder"
        case artifactFinalization = "artifact_finalization"
        case finalizationStatus = "finalization_status"
        case nonArtifactFinalizationStatus = "non_artifact_finalization_status"
        case buildIdentity = "build_identity"
        case sourceSessionID = "source_session_id"
        case observedRuntimeIdentity = "observed_runtime_identity"
    }
}

/// The artifact owner's closure as last observed. A stop-time deadline can
/// expire while the SDK is still finalising a long video; the original owner
/// stays alive, and when it actually closes that observed closure replaces
/// the deadline snapshot. `deadlineOutcome` keeps the stop-time outcome
/// ("timed_out") as an audit record whenever closure was observed late.
nonisolated struct MeetingArtifactFinalization: Codable, Hashable, Sendable {
    var outcome: String
    var deadlineOutcome: String? = nil
    let sourceSessionID: String
    let pendingVideos: Int
    let finishedVideos: Int
    let committedScreenshots: Int
    let error: String?
    let mediaEndSeconds: Double?
    let captureEndSeconds: Double?
    let closed: Bool
    var isComplete: Bool {
        outcome == "completed" && closed && pendingVideos == 0 && error == nil
            && captureEndSeconds.map { $0.isFinite && $0 >= 0 } == true
    }

    init(_ result: SessionArtifactFinishResult) {
        switch result {
        case .completed: outcome = "completed"
        case .timedOut: outcome = "timed_out"
        case .cancelled: outcome = "cancelled"
        }
        let status = result.status
        sourceSessionID = status.sourceSessionID
        pendingVideos = status.pendingVideos
        finishedVideos = status.finishedVideos
        committedScreenshots = status.committedScreenshots
        error = status.error
        mediaEndSeconds = status.mediaEndSeconds
        captureEndSeconds = status.captureEndSeconds
        closed = status.closed
    }

    enum CodingKeys: String, CodingKey {
        case outcome, error, closed
        case deadlineOutcome = "deadline_outcome"
        case sourceSessionID = "source_session_id"
        case pendingVideos = "pending_videos"
        case finishedVideos = "finished_videos"
        case committedScreenshots = "committed_screenshots"
        case mediaEndSeconds = "media_end_seconds"
        case captureEndSeconds = "capture_end_seconds"
    }
}

nonisolated struct MeetingMetadata: Codable, Sendable {
    var version: Int
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var durationSeconds: Double
    var lastTimestamp: Double
    var status: MeetingStatus
    var sessions: [MeetingSessionMetadata]
    var segmentCount: Int
    var speakerNames: [String: String]
    var buildIdentity: BuildIdentity? = nil
    var lastReprocessIdentity: ObservedRuntimeIdentity? = nil

    /// Preserve the observed previous outcome before Resume changes the meeting
    /// status to recording. Missing historical session evidence stays unknown.
    mutating func preservePreviousSessionOutcome() {
        guard let last = sessions.indices.last, sessions[last].finalizationStatus == nil else { return }
        sessions[last].finalizationStatus = status == .recording ? "unknown" : status.rawValue
    }

    /// Pure metadata preparation for a folder-owned off-UI persistence operation.
    func finalized(segments finalizedSegments: [TranscriptSegment],
                   sourceManifest: LocalAudioRecorder.Manifest?,
                   artifactResult: SessionArtifactFinishResult?,
                   incomplete: Bool, sourceProblems: [String] = [], now: Date = Date()) -> MeetingMetadata {
        var metadata = self
        let artifacts = artifactResult.map(MeetingArtifactFinalization.init)
        let artifactsRequired = metadata.sessions.last?.artifactsFolder != nil
        let artifactsIncomplete = artifactsRequired && artifacts?.isComplete != true
        let lastTimestamp = max(
            metadata.lastTimestamp,
            finalizedSegments.map { $0.t1 ?? $0.t0 }.max() ?? 0
        )
        let segmentCount = max(metadata.segmentCount, finalizedSegments.count)
        let savedDuration = sourceManifest.map { manifest in
            Double(manifest.timeline_offset_us) / 1_000_000
            + Double(manifest.streams.values.map { $0.committed_bytes }.max() ?? 0) / 32_000
        } ?? metadata.durationSeconds
        // A verified source offset already includes earlier sessions. Do
        // not carry old wall-clock durations or ASR timing into media time.
        let durationSeconds = max(savedDuration, artifacts?.mediaEndSeconds ?? 0,
                                  artifacts?.captureEndSeconds ?? 0)

        metadata.updatedAt = now
        metadata.durationSeconds = durationSeconds
        metadata.lastTimestamp = lastTimestamp
        metadata.segmentCount = segmentCount
        let nonArtifactComplete = !incomplete
            && sourceManifest?.completed == true && sourceManifest?.problem_count == 0
            && sourceManifest?.streams.values.allSatisfy { $0.dropped_frames == 0 } == true
        let currentComplete = nonArtifactComplete && !artifactsIncomplete
        if let lastIndex = metadata.sessions.indices.last {
            var lastSession = metadata.sessions[lastIndex]
            lastSession.artifactFinalization = artifacts
            lastSession.finalizationStatus = currentComplete ? "completed" : "degraded"
            lastSession.nonArtifactFinalizationStatus = nonArtifactComplete ? "completed" : "degraded"
            if lastSession.endedAt == nil {
                lastSession.endedAt = now
            }
            if let sourceManifest {
                lastSession.timelineOffsetSeconds = Double(sourceManifest.timeline_offset_us) / 1_000_000
                lastSession.durationSeconds = Double(sourceManifest.streams.values.map { $0.committed_bytes }.max() ?? 0) / 32_000
            }
            Self.extend(&lastSession, to: artifacts)
            metadata.sessions[lastIndex] = lastSession
        }
        metadata.status = metadata.closedStatus(sourceProblems: sourceProblems)
        return metadata
    }

    /// Applies an artifact owner's closure that was observed after its
    /// stop-time deadline expired. Returns nil when there is nothing to
    /// reconcile: no session for that source, or its saved outcome was not a
    /// timeout. The session is found by source identity, never by position,
    /// because Resume may have appended later sessions in the meantime.
    func reconcilingLateArtifactClosure(_ result: SessionArtifactFinishResult,
                                        sourceProblems: [String] = [], now: Date = Date()) -> MeetingMetadata? {
        guard case .completed(let status) = result, status.closed else { return nil }
        let sourceID = status.sourceSessionID
        guard let index = sessions.firstIndex(where: {
            $0.sourceSessionID == sourceID && $0.artifactsFolder != nil
                && $0.artifactFinalization?.sourceSessionID == sourceID
                && $0.artifactFinalization?.outcome == "timed_out"
        }) else { return nil }
        var metadata = self
        var session = metadata.sessions[index]
        var artifacts = MeetingArtifactFinalization(result)
        artifacts.deadlineOutcome = session.artifactFinalization?.outcome
        session.artifactFinalization = artifacts
        // Sessions saved before the non-artifact verdict existed stay degraded:
        // their other reasons for degradation are unknown.
        session.finalizationStatus = session.nonArtifactFinalizationStatus == "completed" && artifacts.isComplete
            ? "completed" : "degraded"
        Self.extend(&session, to: artifacts)
        metadata.sessions[index] = session
        metadata.durationSeconds = max(metadata.durationSeconds, artifacts.mediaEndSeconds ?? 0,
                                       artifacts.captureEndSeconds ?? 0)
        metadata.updatedAt = now
        // A resumed meeting's own stop computes its status over every session.
        if metadata.status == .completed || metadata.status == .degraded {
            metadata.status = metadata.closedStatus(sourceProblems: sourceProblems)
        }
        return metadata
    }

    private func closedStatus(sourceProblems: [String]) -> MeetingStatus {
        let allSessionsComplete = !sessions.isEmpty && sessions.allSatisfy {
            $0.finalizationStatus == "completed"
                && ($0.artifactsFolder == nil || $0.artifactFinalization?.isComplete == true)
        }
        return allSessionsComplete && sourceProblems.isEmpty ? .completed : .degraded
    }

    /// Committed screenshots and observed capture stop extend a session's
    /// media extent beyond its committed PCM.
    private static func extend(_ session: inout MeetingSessionMetadata, to artifacts: MeetingArtifactFinalization?) {
        guard let offset = session.timelineOffsetSeconds else { return }
        if let mediaEnd = artifacts?.mediaEndSeconds {
            session.durationSeconds = max(session.durationSeconds ?? 0, mediaEnd - offset)
        }
        if let captureEnd = artifacts?.captureEndSeconds {
            session.durationSeconds = max(session.durationSeconds ?? 0, captureEnd - offset)
        }
    }

    enum CodingKeys: String, CodingKey {
        case version
        case title
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case durationSeconds = "duration_seconds"
        case lastTimestamp = "last_timestamp"
        case status
        case sessions
        case segmentCount = "segment_count"
        case speakerNames = "speaker_names"
        case buildIdentity = "build_identity"
        case lastReprocessIdentity = "last_reprocess_identity"
    }
}

nonisolated struct MeetingHistoryItem: Identifiable, Sendable {
    let id: String
    let folderURL: URL
    let title: String
    let createdAt: Date
    let durationSeconds: Double
    let segmentCount: Int
    let status: MeetingStatus
}

/// UI publication has its own generation: waiter deadlines never overrule an
/// observed terminal result, and old callbacks cannot replace newer saves.
nonisolated struct MeetingSavePublicationGate {
    private struct State { let id: UUID; var terminal = false }
    private var states: [URL: State] = [:]
    mutating func begin(folder: URL) -> UUID {
        let id = UUID()
        states[folder] = State(id: id)
        return id
    }
    func isPending(folder: URL, id: UUID) -> Bool {
        states[folder].map { $0.id == id && !$0.terminal } == true
    }
    mutating func markTerminal(folder: URL, id: UUID) -> Bool {
        guard states[folder]?.id == id else { return false }
        states[folder]?.terminal = true
        return true
    }
}
