import AppKit
import AVFoundation
import Observation
import ScreenCaptureKit

@MainActor
@Observable
final class ProjectRecorder: NSObject {
    enum Phase {
        case idle, selecting, starting, recording, saving

        var buttonTitle: String {
            switch self {
            case .idle: "录屏"
            case .selecting: "选择录制范围"
            case .starting: "正在开始…"
            case .recording: "停止录屏"
            case .saving: "正在保存…"
            }
        }
    }

    private struct Recording {
        let project: PitProject
        let stream: SCStream
        let output: SCRecordingOutput
        let url: URL
    }

    private let library: ProjectLibrary
    private var pendingProject: PitProject?
    private var recording: Recording?
    private var finishTimeout: Task<Void, Never>?
    private(set) var phase: Phase = .idle

    init(library: ProjectLibrary) {
        self.library = library
        super.init()
    }

    func chooseSource(in project: PitProject) {
        guard phase == .idle else { return }
        pendingProject = project
        phase = .selecting

        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        guard phase == .recording, let recording else { return }
        awaitFinish(of: recording.output)
        Task {
            do {
                try await recording.stream.stopCapture()
            } catch {
                let reason = error as NSError
                if reason.domain == SCStreamErrorDomain && reason.code == SCStreamError.Code.userStopped.rawValue {
                    return
                }
                failRecording(outputID: ObjectIdentifier(recording.output), message: error.localizedDescription)
            }
        }
    }

    private func endSelection() {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        pendingProject = nil
    }

    private func start(filter: SCContentFilter) async {
        guard phase == .selecting, let project = pendingProject else { return }
        endSelection()
        phase = .starting

        var outputID: ObjectIdentifier?
        do {
            let folder = library.store.directories.root
                .appending(path: "Recordings", directoryHint: .isDirectory)
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let timestamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)
                .time(includingFractionalSeconds: false).timeSeparator(.omitted))
            let url = folder.appending(path: "录屏 \(timestamp).mp4")

            let settings = SCStreamConfiguration()
            let size = filter.contentRect.size
            let scale = CGFloat(filter.pointPixelScale)
            let downscale = min(1, 2560 / max(1, max(size.width, size.height) * scale))
            settings.width = max(2, Int(size.width * scale * downscale) / 2 * 2)
            settings.height = max(2, Int(size.height * scale * downscale) / 2 * 2)
            settings.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            settings.capturesAudio = true
            settings.excludesCurrentProcessAudio = true

            let stream = SCStream(filter: filter, configuration: settings, delegate: self)
            let configuration = SCRecordingOutputConfiguration()
            configuration.outputURL = url
            let output = SCRecordingOutput(configuration: configuration, delegate: self)
            outputID = ObjectIdentifier(output)
            recording = Recording(project: project, stream: stream, output: output, url: url)
            try stream.addRecordingOutput(output)
            try await stream.startCapture()
        } catch {
            if let outputID {
                failRecording(outputID: outputID, message: error.localizedDescription)
            } else if phase == .starting {
                SCContentSharingPicker.shared.isActive = false
                phase = .idle
                library.showNotice("无法开始录屏 · \(error.localizedDescription)")
            }
        }
    }

    private func awaitFinish(of output: SCRecordingOutput) {
        phase = .saving
        let outputID = ObjectIdentifier(output)
        finishTimeout?.cancel()
        finishTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.failRecording(outputID: outputID, message: "等待视频写入超时")
        }
    }

    private func clearRecording() {
        finishTimeout?.cancel()
        finishTimeout = nil
        recording = nil
        SCContentSharingPicker.shared.isActive = false
    }

    private func failRecording(outputID: ObjectIdentifier, message: String) {
        guard let recording, ObjectIdentifier(recording.output) == outputID else { return }
        clearRecording()
        phase = .idle
        Task { try? await recording.stream.stopCapture() }
        let folder = recording.url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: recording.url.path) {
            library.showNotice("录屏未能完成，文件保留在 Recordings · \(message)")
        } else {
            try? FileManager.default.removeItem(at: folder)
            library.showNotice("录屏失败 · \(message)")
        }
    }

    private func saveRecording(outputID: ObjectIdentifier) async {
        guard let recording, ObjectIdentifier(recording.output) == outputID else { return }
        phase = .saving
        clearRecording()
        if await library.saveRecording(recording.url, into: recording.project) {
            try? FileManager.default.removeItem(at: recording.url.deletingLastPathComponent())
        } else {
            library.showNotice("未能将录屏写入项目，原文件保留在 Recordings 文件夹")
        }
        phase = .idle
    }
}

extension ProjectRecorder: SCContentSharingPickerObserver, SCRecordingOutputDelegate, SCStreamDelegate {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            guard phase == .selecting else { return }
            endSelection()
            SCContentSharingPicker.shared.isActive = false
            phase = .idle
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        // Consume the picker's selected filter on the main actor without modifying it.
        nonisolated(unsafe) let selectedFilter = filter
        Task { @MainActor in await start(filter: selectedFilter) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            guard phase == .selecting else { return }
            endSelection()
            SCContentSharingPicker.shared.isActive = false
            phase = .idle
            library.showNotice("无法打开录屏选取器 · \(message)")
        }
    }

    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        let id = ObjectIdentifier(recordingOutput)
        Task { @MainActor in
            guard phase == .starting, let recording, ObjectIdentifier(recording.output) == id else { return }
            phase = .recording
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        let id = ObjectIdentifier(recordingOutput)
        Task { @MainActor in await saveRecording(outputID: id) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        let id = ObjectIdentifier(recordingOutput)
        let message = error.localizedDescription
        Task { @MainActor in failRecording(outputID: id, message: message) }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let id = ObjectIdentifier(stream)
        let message = error.localizedDescription
        let reason = error as NSError
        let userStopped = reason.domain == SCStreamErrorDomain && reason.code == SCStreamError.Code.userStopped.rawValue
        Task { @MainActor in
            guard let recording, ObjectIdentifier(recording.stream) == id else { return }
            if userStopped {
                awaitFinish(of: recording.output)
            } else {
                failRecording(outputID: ObjectIdentifier(recording.output), message: message)
            }
        }
    }
}
