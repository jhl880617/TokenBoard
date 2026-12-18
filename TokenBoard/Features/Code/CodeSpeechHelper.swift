import AVFoundation
import Foundation
import Observation
import Speech

/// 原生语音听写（iOS SFSpeechRecognizer + AVAudioEngine），支持中英文实时转写并追加到输入框草稿。
@Observable
@MainActor
final class CodeSpeechDictation {
    private(set) var isRecording = false
    private(set) var isPreparing = false
    var errorMessage: String?

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var baseDraft: String = ""
    @ObservationIgnored private var onUpdate: ((String) -> Void)?

    func toggle(currentDraft: String, onUpdate: @escaping (String) -> Void) {
        if isRecording || isPreparing {
            stop()
            return
        }
        errorMessage = nil
        baseDraft = currentDraft
        self.onUpdate = onUpdate
        isPreparing = true
        Task { [weak self] in
            await self?.startFlow()
        }
    }

    func stop() {
        let wasActive = isPreparing || isRecording || audioEngine != nil || recognitionRequest != nil || recognitionTask != nil
        guard wasActive else { return }
        isPreparing = false
        isRecording = false
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        Task.detached(priority: .utility) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func startFlow() async {
        let speechStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard !Task.isCancelled else {
            isPreparing = false
            return
        }
        guard speechStatus == .authorized else {
            isPreparing = false
            errorMessage = "请在系统设置中允许 TokenBoard 使用语音识别。"
            return
        }

        let micAllowed = await AVAudioApplication.requestRecordPermission()
        guard !Task.isCancelled else {
            isPreparing = false
            return
        }
        guard micAllowed else {
            isPreparing = false
            errorMessage = "请在系统设置中允许 TokenBoard 使用麦克风。"
            return
        }

        // 优先使用中文识别器，若不可用则回退到系统当前语言。
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
            ?? SFSpeechRecognizer(locale: Locale.current)
        guard let recognizer, recognizer.isAvailable else {
            isPreparing = false
            errorMessage = "当前设备语音识别服务暂不可用。"
            return
        }

        // 如果正在朗读，先停止朗读避免音频会话冲突。
        CodeSpeechSpeaker.shared.stop()

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true

            let inputNode = engine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
                request.append(buffer)
            }

            engine.prepare()
            try engine.start()

            audioEngine = engine
            recognitionRequest = request
            isPreparing = false
            isRecording = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let result {
                        let spoken = result.bestTranscription.formattedString
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !spoken.isEmpty {
                            let combined = Self.merge(base: self.baseDraft, spoken: spoken)
                            self.onUpdate?(combined)
                        }
                        if result.isFinal {
                            self.stop()
                        }
                    }
                    if let error {
                        // 主动 stop 会触发取消错误，忽略它。
                        if self.isRecording {
                            self.errorMessage = error.localizedDescription
                            self.stop()
                        }
                    }
                }
            }
        } catch {
            stop()
            errorMessage = "启动语音输入失败：\(error.localizedDescription)"
        }
    }

    private static func merge(base: String, spoken: String) -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else { return spoken }
        if base.hasSuffix(" ") || base.hasSuffix("\n") {
            return base + spoken
        }
        return base + " " + spoken
    }
}

/// 原生文本朗读（AVSpeechSynthesizer），用于朗读智能体回复。
@Observable
@MainActor
final class CodeSpeechSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = CodeSpeechSpeaker()

    private(set) var speakingItemID: String?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    func isSpeaking(_ itemID: String) -> Bool {
        speakingItemID == itemID
    }

    func toggle(itemID: String, text: String) {
        if speakingItemID == itemID {
            stop()
            return
        }
        speak(itemID: itemID, text: text)
    }

    func speak(itemID: String, text: String) {
        stop()
        let cleaned = Self.plainTextForSpeech(text)
        guard !cleaned.isEmpty else { return }

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true, options: [])

        let utterance = AVSpeechUtterance(string: cleaned)
        let hasCJK = cleaned.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
        utterance.voice = AVSpeechSynthesisVoice(language: hasCJK ? "zh-CN" : "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speakingItemID = itemID
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        speakingItemID = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.speakingItemID = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.synthesizer.isSpeaking {
                self.speakingItemID = nil
            }
        }
    }

    /// 去除 Markdown 标记与大段代码块，让朗读更自然。
    private static func plainTextForSpeech(_ raw: String) -> String {
        var text = raw
        // 将多行代码块替换为简短提示。
        text = text.replacingOccurrences(
            of: "```[\\s\\S]*?```",
            with: "（代码块）",
            options: .regularExpression
        )
        // Markdown 链接 [label](url) -> label
        text = text.replacingOccurrences(
            of: "\\[([^\\]]+)\\]\\([^\\)]+\\)",
            with: "$1",
            options: .regularExpression
        )
        // 去掉常见行内符号。
        for token in ["`", "**", "__", "### ", "## ", "# ", "> "] {
            text = text.replacingOccurrences(of: token, with: "")
        }
        return text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "。")
    }
}
