import AVFoundation
import Combine
import Speech

enum SpeechFollowState: Equatable {
    case idle
    case requestingPermission
    case listening
    case waiting
    case restarting
    case unavailable(String)

    var title: String {
        switch self {
        case .idle: return "AI 跟随已就绪"
        case .requestingPermission: return "正在准备端上识别"
        case .listening: return "正在跟随你的声音"
        case .waiting: return "没有听清，正在等待"
        case .restarting: return "正在恢复语音跟随"
        case .unavailable: return "AI 跟随暂不可用"
        }
    }
}

@MainActor
final class SpeechEngine: ObservableObject {
    @Published private(set) var state: SpeechFollowState = .idle
    @Published private(set) var latestTranscript = ""
    @Published private(set) var audioLevel = 0.0

    var isActive: Bool { shouldContinueListening }

    private var language: SpeechLanguage = .mandarin
    private var recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: SpeechLanguage.mandarin.rawValue))
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var hasAudioTap = false
    private var onTranscript: ((String) -> Void)?
    private var shouldContinueListening = false
    private var authorizationGranted = false
    private var restartAttempts = 0
    private var restartWorkItem: DispatchWorkItem?
    private var restartScheduled = false
    private var sessionGeneration = 0
    private var lastRecognitionError: String?

    func setLanguage(_ language: SpeechLanguage) {
        guard language != self.language else { return }
        stop()
        self.language = language
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))
        if case .unavailable = state { state = .idle }
    }

    func requestAuthorization() async -> Bool {
        if authorizationGranted, recognizer?.supportsOnDeviceRecognition == true { return true }

        state = .requestingPermission
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard status == .authorized else {
            state = .unavailable("请在系统设置中允许语音识别。")
            authorizationGranted = false
            return false
        }
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            state = .unavailable("当前设备不支持\(language.title)端上识别，可改用匀速滚动。")
            authorizationGranted = false
            return false
        }
        authorizationGranted = true
        state = .idle
        return true
    }

    func start(onTranscript: @escaping (String) -> Void) {
        guard authorizationGranted else {
            state = .unavailable("尚未获得语音识别权限。")
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            state = .unavailable("语音识别当前不可用，可改用匀速滚动。")
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            state = .unavailable("当前设备不支持\(language.title)端上识别。")
            return
        }

        stop()
        self.onTranscript = onTranscript
        shouldContinueListening = true
        restartAttempts = 0
        latestTranscript = ""
        lastRecognitionError = nil
        startRecognitionSession()
    }

    func stop() {
        shouldContinueListening = false
        restartWorkItem?.cancel()
        restartWorkItem = nil
        restartScheduled = false
        cleanupCurrentSession()
        onTranscript = nil
        audioLevel = 0
        if case .unavailable = state { return }
        state = .idle
    }

    private func startRecognitionSession() {
        guard shouldContinueListening, let recognizer else { return }
        restartScheduled = false
        cleanupCurrentSession()
        guard recognizer.isAvailable else {
            scheduleRestart(reason: "recognizer_unavailable")
            return
        }
        sessionGeneration += 1
        let generation = sessionGeneration

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.taskHint = .dictation
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            state = .unavailable("没有检测到有效的麦克风输入。")
            shouldContinueListening = false
            return
        }

        inputNode.installTap(
            onBus: 0,
            bufferSize: 1_024,
            format: format,
            block: Self.makeTapBlock(request: request) { [weak self] level in
                Task { @MainActor in
                    guard let self else { return }
                    self.audioLevel = self.audioLevel * 0.72 + level * 0.28
                }
            }
        )
        hasAudioTap = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            Task { @MainActor in
                self?.handleRecognition(
                    transcript: transcript,
                    isFinal: isFinal,
                    error: error,
                    generation: generation
                )
            }
        }

        do {
            try AVAudioSession.sharedInstance().setActive(true)
            audioEngine.prepare()
            try audioEngine.start()
            state = .listening
            DiagnosticsLogger.shared.log("speech_session_started")
        } catch {
            DiagnosticsLogger.shared.log("speech_engine_start_failed", metadata: ["reason": error.localizedDescription])
            scheduleRestart(reason: "audio_engine_start_failed")
        }
    }

    private func handleRecognition(
        transcript: String?,
        isFinal: Bool,
        error: Error?,
        generation: Int
    ) {
        // 旧会话被取消后仍可能回调，忽略它们，避免触发多余的重启。
        guard generation == sessionGeneration, shouldContinueListening else { return }

        if let transcript {
            latestTranscript = transcript
            state = transcript.isEmpty ? .waiting : .listening
            restartAttempts = 0
            lastRecognitionError = nil
            onTranscript?(transcript)
            DiagnosticsLogger.shared.log(
                "speech_partial_result",
                metadata: ["character_count": "\(transcript.count)"]
            )
            if isFinal {
                scheduleRestart(reason: "final_result")
            }
        }
        if let error {
            let description = error.localizedDescription
            lastRecognitionError = description
            DiagnosticsLogger.shared.log("speech_task_ended", metadata: ["reason": description])
            let nsError = error as NSError
            let isNoSpeech = (nsError.domain == "SFSpeechErrorDomain" || nsError.domain == "kSFSpeechErrorDomain") && nsError.code == 203
            scheduleRestart(reason: isNoSpeech ? "no_speech_detected" : "task_error", countsAsFailure: !isNoSpeech)
        }
    }

    private func scheduleRestart(reason: String, countsAsFailure: Bool = true) {
        guard shouldContinueListening, !restartScheduled else { return }
        restartScheduled = true
        if countsAsFailure { restartAttempts += 1 }
        cleanupCurrentSession()

        guard restartAttempts <= 12 else {
            let detail = lastRecognitionError ?? "未知原因"
            state = .unavailable("语音跟随连续恢复失败（\(detail)），可改用匀速滚动或手动翻页。")
            shouldContinueListening = false
            DiagnosticsLogger.shared.log("speech_restart_exhausted", metadata: ["reason": detail])
            return
        }

        state = .restarting
        let delay = max(0.8, min(2.5, 0.45 * Double(max(1, restartAttempts))))
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.shouldContinueListening else { return }
                self.startRecognitionSession()
            }
        }
        restartWorkItem = workItem
        DiagnosticsLogger.shared.log(
            "speech_restart_scheduled",
            metadata: ["attempt": "\(restartAttempts)", "reason": reason]
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cleanupCurrentSession() {
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        if audioEngine.isRunning { audioEngine.stop() }
        if hasAudioTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasAudioTap = false
        }
    }

    /// 音频回调运行在实时音频线程上，因此在非隔离的静态方法中创建，避免继承主线程隔离。
    private nonisolated static func makeTapBlock(
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Double) -> Void
    ) -> AVAudioNodeTapBlock {
        { [weak request] buffer, _ in
            request?.append(buffer)
            if let level = normalizedLevel(of: buffer) { onLevel(level) }
        }
    }

    private nonisolated static func normalizedLevel(of buffer: AVAudioPCMBuffer) -> Double? {
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }

        var sum: Float = 0
        for index in stride(from: 0, to: frameCount, by: 4) {
            let sample = channel[index]
            sum += sample * sample
        }
        let sampledCount = max(1, frameCount / 4)
        let rms = sqrt(sum / Float(sampledCount))
        let decibels = 20 * log10(Double(max(rms, 0.000_01)))
        return max(0, min(1, (decibels + 50) / 50))
    }
}
