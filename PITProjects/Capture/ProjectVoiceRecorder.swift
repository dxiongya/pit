import AppKit
@preconcurrency import AVFoundation
import Observation
import os
@preconcurrency import Speech

// MARK: - Voice Memo Text Formatter (Clean Chinese/English Punctuation & Paragraph Polishing)

enum VoiceTextFormatter {
    /// Polishes raw speech recognition output into clean, readable prose with smart paragraph breaks.
    static func format(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // 1. Collapse repeated horizontal spaces and normalize newlines
        var text = trimmed
            .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)

        // 2. Remove stray spaces between adjacent CJK characters / CJK punctuation while keeping English word spacing
        let cjkRange = #"[\u4E00-\u9FFF\u3000-\u303F\uFF00-\uFFEF]"#
        text = text.replacingOccurrences(
            of: "(\(cjkRange)) (?=\(cjkRange))",
            with: "$1",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #" ([，。！？、；：）】》])"#,
            with: "$1",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"([（【《]) "#,
            with: "$1",
            options: .regularExpression
        )

        // 3. Auto-paragraph long single-block transcripts (~90+ chars) at natural sentence endings
        if !text.contains("\n") && text.count > 95 {
            text = insertNaturalParagraphs(text)
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts a concise title from the opening clause of a voice transcript.
    static func extractTitle(from formattedText: String, fallbackDate: Date = .now) -> String {
        let firstLine = formattedText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""

        if !firstLine.isEmpty {
            let separators = CharacterSet(charactersIn: "。！？!?；;")
            let clause = firstLine.components(separatedBy: separators).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? firstLine
            let candidate = clause.isEmpty ? firstLine : clause
            if candidate.count <= 26 {
                return candidate
            }
            return String(candidate.prefix(24)) + "…"
        }

        let comps = Calendar.current.dateComponents([.hour, .minute], from: fallbackDate)
        let timeStr = String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        return "语音灵感 \(timeStr)"
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func insertNaturalParagraphs(_ text: String) -> String {
        let endings: Set<Character> = ["。", "！", "？", "!", "?"]
        var result = ""
        var currentParaLength = 0
        for ch in text {
            result.append(ch)
            currentParaLength += 1
            if endings.contains(ch) && currentParaLength >= 85 {
                result.append("\n\n")
                currentParaLength = 0
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Audio-Thread Capture Worker (Zero Main-Thread Audio Contention)

private final class VoiceCaptureWorker: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let engine = AVAudioEngine()
    private var audioFile: AVAudioFile?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var lastLevelReportTime: CFAbsoluteTime = 0
    private var stopped = false

    func start(
        outputURL: URL,
        request: SFSpeechAudioBufferRecognitionRequest?,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "pit.voice", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "未检测到可用的麦克风输入设备"])
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: inputFormat.sampleRate,
            AVNumberOfChannelsKey: Int(inputFormat.channelCount),
            AVEncoderBitRateKey: inputFormat.channelCount > 1 ? 128_000 : 64_000,
        ]
        let file = try AVAudioFile(
            forWriting: outputURL,
            settings: settings,
            commonFormat: inputFormat.commonFormat,
            interleaved: inputFormat.isInterleaved
        )

        lock.withLock {
            self.audioFile = file
            self.recognitionRequest = request
            self.stopped = false
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let active: (file: AVAudioFile?, req: SFSpeechAudioBufferRecognitionRequest?) = self.lock.withLock {
                guard !self.stopped else { return (nil, nil) }
                return (self.audioFile, self.recognitionRequest)
            }
            if let audioFile = active.file {
                try? audioFile.write(from: buffer)
            }
            active.req?.append(buffer)

            let now = CFAbsoluteTimeGetCurrent()
            let shouldReport: Bool = self.lock.withLock {
                if now - self.lastLevelReportTime >= 0.05 {
                    self.lastLevelReportTime = now
                    return true
                }
                return false
            }
            if shouldReport, let channelData = buffer.floatChannelData?[0] {
                let frameLength = Int(buffer.frameLength)
                if frameLength > 0 {
                    var sum: Float = 0
                    for i in stride(from: 0, to: frameLength, by: 2) {
                        let sample = channelData[i]
                        sum += sample * sample
                    }
                    let rms = sqrt(sum / Float(max(1, frameLength / 2)))
                    // Map mic RMS logarithmically into pleasing 0.06...1.0 visual range
                    let db = 20 * log10(max(rms, 0.0001))
                    let normalized = max(0.06, min(1.0, (db + 52) / 46))
                    onLevel(normalized)
                }
            }
        }

        engine.prepare()
        try engine.start()
    }

    func stop() {
        let reqToEnd: SFSpeechAudioBufferRecognitionRequest? = lock.withLock {
            stopped = true
            let req = recognitionRequest
            recognitionRequest = nil
            audioFile = nil // Closes and finalizes the .m4a container atom!
            return req
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        reqToEnd?.endAudio()
    }
}

// MARK: - Live Voice Memo Recorder + Real-Time Speech-to-Text

@MainActor
@Observable
final class ProjectVoiceRecorder {
    enum Phase: Equatable {
        case idle
        case preparing
        case recording
        case finishing
    }

    enum LocaleOption: String, CaseIterable, Identifiable {
        case zhCN = "zh-CN"
        case enUS = "en-US"

        var id: String { rawValue }
        var shortLabel: String { self == .zhCN ? "中" : "EN" }
        var displayName: String { self == .zhCN ? "中文（混合英文）" : "English" }
        var locale: Locale { Locale(identifier: rawValue) }
    }

    private let library: ProjectLibrary

    private(set) var phase: Phase = .idle
    private(set) var liveTranscript: String = ""
    private(set) var elapsed: TimeInterval = 0
    private(set) var levels: [CGFloat] = Array(repeating: 0.12, count: 16)
    private(set) var speechAvailable: Bool = true
    var localeOption: LocaleOption = .zhCN

    @ObservationIgnored private var worker: VoiceCaptureWorker?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var finalTranscriptContinuation: CheckedContinuation<String, Never>?
    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var tempAudioURL: URL?
    @ObservationIgnored private var targetProjectID: String?
    @ObservationIgnored private var targetGroupID: String?
    @ObservationIgnored private var lastRecognizedText: String = ""

    init(library: ProjectLibrary) {
        self.library = library
    }

    var isRecording: Bool { phase == .recording }
    var isActive: Bool { phase != .idle }

    func toggle(intoProjectID projectID: String? = nil, preferredGroupID: String? = nil) {
        if phase == .recording {
            stopAndSave()
        } else if phase == .idle {
            start(intoProjectID: projectID, preferredGroupID: preferredGroupID)
        }
    }

    func start(intoProjectID projectID: String? = nil, preferredGroupID: String? = nil) {
        guard phase == .idle else { return }
        VoiceAudioPlayer.shared.stop()

        let resolvedProjectID: String
        let resolvedGroupID: String?
        if let projectID {
            resolvedProjectID = projectID
            resolvedGroupID = preferredGroupID
        } else if let target = library.ensureCaptureTarget() {
            resolvedProjectID = target.project.id
            resolvedGroupID = target.preferredGroupID
        } else {
            library.showNotice("无法确定语音保存的目标集合")
            return
        }

        targetProjectID = resolvedProjectID
        targetGroupID = resolvedGroupID
        phase = .preparing
        liveTranscript = ""
        lastRecognizedText = ""
        elapsed = 0
        levels = Array(repeating: 0.12, count: 16)

        Task {
            let micGranted = await Self.requestMicrophoneAccess()
            guard micGranted else {
                phase = .idle
                library.showNotice("请在「系统设置 → 隐私与安全性 → 麦克风」中允许 pit 录音")
                return
            }

            let speechStatus = await Self.requestSpeechAuthorization()
            speechAvailable = (speechStatus == .authorized)

            beginCapture()
        }
    }

    func cancel() {
        guard phase != .idle else { return }
        let url = tempAudioURL
        cleanupSession()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
        phase = .idle
        liveTranscript = ""
        elapsed = 0
    }

    func stopAndSave() {
        guard phase == .recording else { return }
        phase = .finishing
        let duration = max(0.5, Date().timeIntervalSince(startedAt ?? .now))
        let savedURL = tempAudioURL
        let destProjectID = targetProjectID
        let destGroupID = targetGroupID
        let activeLocale = localeOption
        let canSpeech = speechAvailable

        elapsedTimer?.invalidate()
        elapsedTimer = nil

        // Stop mic capture & close .m4a file cleanly while letting speech recognizer flush trailing words
        worker?.stop()
        worker = nil

        Task {
            // Give streaming recognizer up to 1.1s to emit final punctuated transcript
            let streamedText = await awaitFinalStreamingTranscript(timeoutSeconds: 1.1)
            recognitionTask?.cancel()
            recognitionTask = nil

            var bestRaw = streamedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if bestRaw.isEmpty {
                bestRaw = lastRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Fallback: if live stream yielded nothing (e.g. very short clip), run file-based recognition on the saved .m4a!
            if bestRaw.isEmpty, canSpeech, let savedURL, FileManager.default.fileExists(atPath: savedURL.path) {
                bestRaw = await Self.transcribeFile(at: savedURL, locale: activeLocale.locale) ?? ""
            }

            let polished = VoiceTextFormatter.format(bestRaw)
            let title = VoiceTextFormatter.extractTitle(from: polished)

            tempAudioURL = nil
            startedAt = nil
            targetProjectID = nil
            targetGroupID = nil
            phase = .idle
            liveTranscript = ""
            elapsed = 0

            guard let savedURL, FileManager.default.fileExists(atPath: savedURL.path),
                  let destProjectID else {
                library.showNotice("未录到有效语音文件")
                return
            }

            library.saveVoiceMemo(
                audioURL: savedURL,
                duration: duration,
                title: title,
                transcript: polished,
                intoProjectID: destProjectID,
                preferredGroupID: destGroupID
            )
            try? FileManager.default.removeItem(at: savedURL)
        }
    }

    /// Re-transcribes an already saved voice memo file on demand (e.g., after switching language or granting Speech permission).
    func retranscribe(item: Item, locale: LocaleOption? = nil) async -> String? {
        guard let url = item.fileURL else { return nil }
        let status = await Self.requestSpeechAuthorization()
        guard status == .authorized else {
            library.showNotice("请在「系统设置 → 隐私与安全性 → 语音识别」中允许 pit 识别语音")
            return nil
        }
        let targetLocale = (locale ?? localeOption).locale
        guard let raw = await Self.transcribeFile(at: url, locale: targetLocale) else { return nil }
        let polished = VoiceTextFormatter.format(raw)
        guard !polished.isEmpty else { return nil }
        let newTitle = VoiceTextFormatter.extractTitle(from: polished, fallbackDate: Date(timeIntervalSince1970: item.createdAt))
        try? library.store.items.updateItem(id: item.id) {
            $0.contentText = polished
            $0.title = newTitle
        }
        library.refresh()
        return polished
    }

    // MARK: - Internal Capture Lifecycle

    private func beginCapture() {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "pit-voice", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let audioURL = tempDir.appending(path: "\(UUID().uuidString).m4a")
        tempAudioURL = audioURL

        var speechRequest: SFSpeechAudioBufferRecognitionRequest?
        if speechAvailable,
           let recognizer = SFSpeechRecognizer(locale: localeOption.locale),
           recognizer.isAvailable {
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.addsPunctuation = true
            speechRequest = req

            recognitionTask = Self.startRecognitionTask(recognizer: recognizer, request: req) { [weak self] text, isFinal, hasError in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let text, !text.isEmpty {
                        self.lastRecognizedText = text
                        if self.phase == .recording {
                            self.liveTranscript = text
                        }
                    }
                    if isFinal || hasError {
                        self.resumeFinalContinuation(with: self.lastRecognizedText)
                    }
                }
            }
        }

        let newWorker = VoiceCaptureWorker()
        do {
            try newWorker.start(outputURL: audioURL, request: speechRequest) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.phase == .recording else { return }
                    self.levels.removeFirst()
                    self.levels.append(CGFloat(level))
                }
            }
            worker = newWorker
            startedAt = Date()
            phase = .recording

            let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let start = self.startedAt, self.phase == .recording else { return }
                    self.elapsed = Date().timeIntervalSince(start)
                }
            }
            timer.tolerance = 0.08
            elapsedTimer = timer
        } catch {
            cleanupSession()
            try? FileManager.default.removeItem(at: audioURL)
            phase = .idle
            library.showNotice("无法启动语音录制 · \(error.localizedDescription)")
        }
    }

    private func cleanupSession() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        worker?.stop()
        worker = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        resumeFinalContinuation(with: lastRecognizedText)
        tempAudioURL = nil
        startedAt = nil
        targetProjectID = nil
        targetGroupID = nil
    }

    private func awaitFinalStreamingTranscript(timeoutSeconds: Double) async -> String {
        guard recognitionTask != nil else { return lastRecognizedText }
        return await withCheckedContinuation { continuation in
            self.finalTranscriptContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self else { return }
                self.resumeFinalContinuation(with: self.lastRecognizedText)
            }
        }
    }

    private func resumeFinalContinuation(with text: String) {
        guard let cont = finalTranscriptContinuation else { return }
        finalTranscriptContinuation = nil
        cont.resume(returning: text)
    }

    // IMPORTANT: Keep all Obj-C completion-handler wrappers `nonisolated static` so closures never inherit @MainActor
    // and trigger Swift 6's runtime main-queue assertion when TCC / Speech invokes them on a background XPC queue!

    private nonisolated static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onUpdate: @escaping @Sendable (String?, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            onUpdate(result?.bestTranscription.formattedString, result?.isFinal ?? false, error != nil)
        }
    }

    private nonisolated static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private nonisolated static func transcribeFile(at url: URL, locale: Locale) async -> String? {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        return await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let task = recognizer.recognitionTask(with: request) { result, error in
                let isDone = (result?.isFinal == true) || (error != nil)
                guard isDone else { return }
                let shouldResume = finished.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: result?.bestTranscription.formattedString)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0) {
                let shouldResume = finished.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    task.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Shared Lightweight Audio Player (Inline Card Play + Lightbox Scrubber!)

@MainActor
@Observable
final class VoiceAudioPlayer {
    static let shared = VoiceAudioPlayer()

    private(set) var activeItemID: String?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var rate: Float = 1.0

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    private init() {}

    func toggle(itemID: String, url: URL) {
        if activeItemID == itemID, let player {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                if duration > 0 && currentTime >= duration - 0.15 {
                    player.seek(to: .zero)
                    currentTime = 0
                }
                player.play()
                player.rate = rate
                isPlaying = true
            }
            return
        }
        play(itemID: itemID, url: url)
    }

    func play(itemID: String, url: URL) {
        stop()
        let playerItem = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: playerItem)
        player = newPlayer
        activeItemID = itemID
        currentTime = 0
        duration = 0
        isPlaying = true

        Task {
            if let cmDur = try? await playerItem.asset.load(.duration),
               cmDur.seconds.isFinite, cmDur.seconds > 0 {
                guard self.activeItemID == itemID else { return }
                self.duration = cmDur.seconds
            }
        }

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let secs = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.activeItemID == itemID, secs.isFinite else { return }
                self.currentTime = max(0, secs)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeItemID == itemID else { return }
                self.isPlaying = false
                self.currentTime = self.duration
            }
        }

        newPlayer.play()
        newPlayer.rate = rate
    }

    func seek(itemID: String, url: URL, to seconds: TimeInterval) {
        if activeItemID != itemID {
            play(itemID: itemID, url: url)
            player?.pause()
            isPlaying = false
        }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = max(0, seconds)
    }

    func cycleRate() {
        let next: Float = if rate < 1.25 { 1.5 } else if rate < 1.75 { 2.0 } else { 1.0 }
        rate = next
        if isPlaying {
            player?.rate = next
        }
    }

    func stop() {
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        activeItemID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }
}
