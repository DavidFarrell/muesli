import Foundation

/// Stop's artifact deadline never retires the original owner. When a
/// timed-out owner later really closes, this saves that observed closure to
/// meeting.json, so a video that merely outlasted the deadline does not leave
/// the meeting degraded. Call only after the stop-time save is admitted, so
/// this save is always ordered behind the snapshot it replaces.
nonisolated enum LateArtifactReconciliation {
    typealias Outcome = Result<MeetingMetadata?, TranscriptPersistenceStore.Failure>

    static func schedule(_ store: SessionArtifactStore, folder: URL, access: MeetingFileAccess?,
                         persistence: TranscriptPersistenceStore = .shared,
                         shutdown: ShutdownWorkRegistry = .shared,
                         retryInterval: Duration = .seconds(1), attempts: Int = 120,
                         onSaved: @escaping @Sendable (Outcome) -> Void) {
        precondition(attempts > 0)
        // The store releases its own Quit token just before it reports
        // closure. This bridge spans that gap until the save is admitted.
        guard let bridge = try? shutdown.begin("Recording a late video completion") else { return }
        store.observeClosed {
            let result = SessionArtifactFinishResult.completed(store.status())
            Task.detached {
                defer { bridge.finish() }
                // The folder queue keeps one pending intent; an edit can hold
                // it briefly. Retry admission rather than drop the closure.
                for attempt in 1...attempts {
                    do {
                        _ = try persistence.startAfterCurrent(in: folder, onCompletion: onSaved) { context in
                            defer { withExtendedLifetime(access) {} }
                            return try save(result, context: context)
                        }
                        return
                    } catch TranscriptPersistenceStore.Failure.busy where attempt < attempts {
                        try? await Task.sleep(for: retryInterval)
                    } catch let failure as TranscriptPersistenceStore.Failure {
                        onSaved(.failure(failure)); return
                    } catch {
                        onSaved(.failure(.operationFailed(error.localizedDescription))); return
                    }
                }
            }
        }
    }

    private static func save(_ result: SessionArtifactFinishResult,
                             context: TranscriptPersistenceStore.Context) throws -> MeetingMetadata? {
        let prior = try context.readMetadata()
        let problems = OrphanedMeetingRecovery.finalizationSourceProblems(folderURL: context.folder, metadata: prior)
        guard let metadata = prior.reconcilingLateArtifactClosure(result, sourceProblems: problems) else { return nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try context.commit(files: ["meeting.json": encoder.encode(metadata)])
        return metadata
    }
}
