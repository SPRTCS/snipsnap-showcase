// SnipSnap: recordings that survive a crash, a full disk or a damaged project file
//
// What it is: three small mechanisms that together make long recordings safe.
// 1. Every track is written as a fragmented QuickTime file, so everything up to the last
//    fragment (at most 5 s) stays playable if the app dies or the power goes.
// 2. A marker file lists the files of the recording in progress. If the app finds the marker
//    when it opens the project, it rebuilds those files into a "Recovered recording" take.
// 3. If project.json itself is unreadable, the newest readable snapshot from versions/ is
//    opened instead, and the damaged file is kept next to it for inspection.
//
// Why it is interesting: none of this needs a database or a journal. It leans on properties of
// the container format and on atomic file writes, and it is cheap enough to be always on.
// Microphone audio goes into a .mov with uncompressed PCM instead of WAV: the QuickTime file keeps
// timestamps (a dropout does not shift the rest) and stays readable after a crash.
//
// Excerpt, trimmed for reading. Comments translated from German.

import Foundation
import AVFoundation

// MARK: 1. Fragmented writing (MediaWriter)

final class MediaWriter: @unchecked Sendable {
    enum Kind { case video(width: Int, height: Int, fps: Int, encoder: VideoEncoder), audioPCM, audioWav, audioAAC }
    static let fragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

    init(url: URL, kind: Kind) throws {
        self.url = url; self.kind = kind
        switch kind {
        case .video(let w, let h, _, let enc):
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            // … codec and bitrate settings
            writer.movieFragmentInterval = Self.fragmentInterval
        case .audioPCM:
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            writer.movieFragmentInterval = Self.fragmentInterval
            // 48 kHz, 16-bit linear PCM, mono
        // …
        }
    }
}

// MARK: 2. The in-progress marker (ProjectBundle)

extension ProjectBundle {
    /// Written when a recording starts and removed when its take is saved. A marker left behind
    /// means the app quit or crashed mid-recording; its files can be recovered as a take.
    public struct RecordingMarker: Codable, Sendable, Equatable {
        public struct File: Codable, Sendable, Equatable {
            public var mediaId: UUID
            public var fileName: String
            public var sourceId: UUID
            public var sourceName: String
            public var kind: String
            public var syncAdjustmentMs: Double
            public var mirrored: Bool
            public var rotation: Int
            public var deviceId: String?
        }
        public var sceneId: UUID
        public var startedAt: Date
        public var files: [File]
    }

    public func writeRecordingMarker(_ marker: RecordingMarker) throws {
        try Self.encoder().encode(marker).write(to: recordingMarkerURL, options: .atomic)
    }

    /// Loads `project.json`; if it is damaged, falls back to the newest readable version snapshot.
    public func loadWithFallback() throws -> (project: Project, recoveredFrom: URL?) {
        do { return (try load(), nil) }
        catch let newer as NewerFormatError { throw newer }   // never "repair" a file from a newer app version
        catch let primary {
            for version in versions() {
                if let project = try? loadVersion(version.url) { return (project, version.url) }
            }
            throw primary
        }
    }
}

// MARK: 3. Recovery on open (ProjectDocument)

extension ProjectDocument {
    func recoverInterruptedRecording() async -> Int {
        guard recordingSession.state == .idle, let marker = bundle.readRecordingMarker() else { return 0 }
        let known = Set(project.medias.map(\.fileName))
        let files = marker.files.filter { !known.contains($0.fileName) }
        let sceneId = project.scenes.contains { $0.id == marker.sceneId } ? marker.sceneId
                    : project.scenes.first(where: { $0.titleBackground == nil })?.id
        guard !files.isEmpty, let sceneId else { bundle.removeRecordingMarker(); return 0 }
        // Probes each file; a writer that failed mid-way still leaves a readable fragmented file.
        let built = await RecordingSession.buildTake(bundle: bundle, project: project, sceneId: sceneId,
                                                     startedAt: marker.startedAt, endedAt: Date(), files: files,
                                                     name: uiText("Wiederhergestellte Aufnahme"), mirrorSetting: true)
        guard !built.medias.isEmpty else {
            bundle.removeRecordingMarker()
            AppState.shared.errorMessage = uiText("Eine unterbrochene Aufnahme wurde gefunden, ließ sich aber nicht wiederherstellen. …")
            return 0
        }
        commit(uiText("Aufnahme wiederherstellen")) { p in           // undoable like any other edit
            p.medias.append(contentsOf: built.medias); p.takes.append(built.take); p.clips.append(contentsOf: built.clips)
            _ = p.addTake(built.take.id, at: p.sceneOffset(sceneId) + p.sceneDuration(sceneId))
        }
        saveNow()
        if case .saved = saveState { bundle.removeRecordingMarker() } // only drop the marker once the take is on disk
        return built.medias.count
    }
}
