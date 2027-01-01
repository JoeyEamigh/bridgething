#if canImport(Speech)

    import AVFoundation
    import BridgethingCompanionCore
    import Foundation
    import Speech

    public final class SpeechTranscriberBackend: SpeechRecognizer, @unchecked Sendable {
        private let locale: Locale

        public init(locale: Locale = Locale(identifier: "en-US")) {
            self.locale = locale
        }

        public func prepare(sink: PrepareSink) {
            let locale = locale
            Task {
                do {
                    try await Self.engine(locale: locale).prepare()
                    sink.onReady()
                } catch {
                    sink.onFailed(reason: String(describing: error))
                }
            }
        }

        public func transcribe(pcm: [Float], sampleRateHz: UInt32, sink: TranscriptionSink) {
            let locale = locale
            Task {
                let url: URL
                do {
                    url = try Self.writeWav(pcm: pcm, sampleRateHz: sampleRateHz)
                } catch {
                    sink.fail(reason: "could not stage audio: \(String(describing: error))")
                    return
                }
                defer { try? FileManager.default.removeItem(at: url) }
                do {
                    let result = try await Self.engine(locale: locale).transcribe(fileAt: url)
                    sink.complete(transcription: result)
                } catch {
                    sink.fail(reason: String(describing: error))
                }
            }
        }

        private static func engine(locale: Locale) async throws -> any SpeechEngine {
            if #available(iOS 26.0, macOS 26.0, *) {
                return try await AnalyzerEngine.select(locale: locale)
            }
            return RecognizerEngine(locale: locale)
        }

        static func writeWav(pcm: [Float], sampleRateHz: UInt32) throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("bridgething-voice-\(UUID().uuidString).wav")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(sampleRateHz),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            guard
                let format = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRateHz),
                    channels: 1, interleaved: false
                ),
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(pcm.count, 1)))
            else {
                throw TranscribeStageError.bufferAllocation
            }
            buffer.frameLength = AVAudioFrameCount(pcm.count)
            if let channel = buffer.floatChannelData?[0] {
                pcm.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        channel.update(from: base, count: pcm.count)
                    }
                }
            }
            try file.write(from: buffer)
            return url
        }

        enum TranscribeStageError: Error {
            case bufferAllocation
        }
    }

    protocol SpeechEngine: Sendable {
        func prepare() async throws
        func transcribe(fileAt url: URL) async throws -> Transcription
    }

    enum SpeechEngineError: Error, CustomStringConvertible {
        case localeUnsupported(Locale)
        case onDeviceUnsupported(Locale)
        case notAuthorized
        case noSpeechDetected

        var description: String {
            switch self {
            case let .localeUnsupported(locale):
                return "speech recognition does not support locale \(locale.identifier)"
            case let .onDeviceUnsupported(locale):
                return "on-device speech recognition is not available for \(locale.identifier)"
            case .notAuthorized:
                return "speech recognition permission was not granted"
            case .noSpeechDetected:
                return "no speech found in the audio"
            }
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    enum AnalyzerEngine: SpeechEngine {
        case speech(SpeechTranscriber)
        case dictation(DictationTranscriber)

        struct Segment {
            let text: AttributedString
            let alternatives: [AttributedString]
        }

        static func select(locale: Locale) async throws -> AnalyzerEngine {
            if SpeechTranscriber.isAvailable,
               let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            {
                return speech(locale: supported)
            }
            if let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                return dictation(locale: supported)
            }
            throw SpeechEngineError.localeUnsupported(locale)
        }

        static func speech(locale: Locale) -> AnalyzerEngine {
            .speech(SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.alternativeTranscriptions],
                attributeOptions: [.transcriptionConfidence]
            ))
        }

        static func dictation(locale: Locale) -> AnalyzerEngine {
            .dictation(DictationTranscriber(
                locale: locale,
                contentHints: [.shortForm, .farField],
                transcriptionOptions: [],
                reportingOptions: [.alternativeTranscriptions],
                attributeOptions: [.transcriptionConfidence]
            ))
        }

        private var module: any SpeechModule {
            switch self {
            case let .speech(transcriber): transcriber
            case let .dictation(transcriber): transcriber
            }
        }

        func prepare() async throws {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
        }

        func transcribe(fileAt url: URL) async throws -> Transcription {
            let file = try AVAudioFile(forReading: url)
            let analyzer = SpeechAnalyzer(modules: [module])
            let collector = Task { try await collectSegments() }

            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            let segments = try await collector.value

            guard !segments.isEmpty else { throw SpeechEngineError.noSpeechDetected }
            return Self.merge(segments)
        }

        private func collectSegments() async throws -> [Segment] {
            var segments: [Segment] = []
            switch self {
            case let .speech(transcriber):
                for try await result in transcriber.results {
                    segments.append(Segment(text: result.text, alternatives: result.alternatives))
                }
            case let .dictation(transcriber):
                for try await result in transcriber.results {
                    segments.append(Segment(text: result.text, alternatives: result.alternatives))
                }
            }
            return segments
        }

        private static func merge(_ segments: [Segment]) -> Transcription {
            var text = ""
            var alternatives: [String] = []
            var confidences: [Double] = []

            for segment in segments {
                text += String(segment.text.characters)
                for run in segment.text.runs {
                    if let value = run.transcriptionConfidence {
                        confidences.append(value)
                    }
                }
                if let best = segment.alternatives.first {
                    alternatives.append(String(best.characters))
                }
            }

            let merged = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return Transcription(
                text: merged,
                alternatives: alternatives.filter { !$0.isEmpty && $0 != merged },
                segments: [],
                confidence: confidences.isEmpty ? nil : Float(confidences.reduce(0, +) / Double(confidences.count))
            )
        }
    }

    struct RecognizerEngine: SpeechEngine {
        let locale: Locale

        func prepare() async throws {
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard status == .authorized else { throw SpeechEngineError.notAuthorized }
            _ = try recognizer()
        }

        func transcribe(fileAt url: URL) async throws -> Transcription {
            let recognizer = try recognizer()
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false

            return try await withCheckedThrowingContinuation { continuation in
                let answer = FirstAnswer(continuation)
                recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        answer.settle(.failure(error))
                    } else if let result, result.isFinal {
                        answer.settle(Self.transcription(result))
                    }
                }
            }
        }

        private func recognizer() throws -> SFSpeechRecognizer {
            guard let recognizer = SFSpeechRecognizer(locale: locale) else {
                throw SpeechEngineError.localeUnsupported(locale)
            }
            guard recognizer.supportsOnDeviceRecognition else {
                throw SpeechEngineError.onDeviceUnsupported(locale)
            }
            recognizer.queue = OperationQueue()
            return recognizer
        }

        private static func transcription(_ result: SFSpeechRecognitionResult) -> Result<Transcription, any Error> {
            let best = result.bestTranscription
            guard !best.formattedString.isEmpty else { return .failure(SpeechEngineError.noSpeechDetected) }
            let confidences = best.segments.map(\.confidence)
            return .success(Transcription(
                text: best.formattedString,
                alternatives: result.transcriptions.map(\.formattedString).filter { $0 != best.formattedString },
                segments: [],
                confidence: confidences.isEmpty ? nil : confidences.reduce(0, +) / Float(confidences.count)
            ))
        }
    }

    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Transcription, any Error>?

        init(_ continuation: CheckedContinuation<Transcription, any Error>) {
            self.continuation = continuation
        }

        func settle(_ result: Result<Transcription, any Error>) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: result)
        }
    }

#endif
