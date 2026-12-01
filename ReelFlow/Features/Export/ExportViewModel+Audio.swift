import AppKit
import AVFoundation
import CoreGraphics
import Foundation

@MainActor
extension ExportViewModel {
    func chooseShutterSoundTrack() {
        guard !isBusy else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyShutterSoundTrack(url: url, sourceDescription: String(localized: "已选择快门声"))
    }

    func chooseAudioTrack() {
        guard !isBusy else { return }
        stopAudioPreview()

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyAudioTrack(url: url, sourceDescription: String(localized: "已选择音频"))
    }

    @discardableResult
    func importDroppedAudioTrack(_ urls: [URL]) -> Bool {
        guard !isBusy else { return false }

        let scopes = urls.map(ProjectSecurityScope.init)
        defer { withExtendedLifetime(scopes) {} }
        for url in urls {
            if AudioTrackValidation.validate(url: url) == nil {
                applyAudioTrack(url: url, sourceDescription: String(localized: "已拖入音频"))
                return true
            }
        }

        let message = urls.first.flatMap { AudioTrackValidation.validate(url: $0) } ?? String(localized: "未检测到可用音频文件")
        audioStatusMessage = message
        config.audioEnabled = false
        config.audioFilePath = ""
        refreshSelectedAudioDuration(force: true)
        workflow.setIdleMessage(String(localized: "音频导入失败: \(message)"))
        return false
    }

    func clearAudioTrack() {
        guard !isBusy else { return }
        stopAudioPreview()
        let previous = selectedAudioFilename
        projectMusic = nil
        config.audioEnabled = false
        config.audioFilePath = ""
        config.audioVolume = 1
        audioStatusMessage = nil
        refreshSelectedAudioDuration(force: true)
        if let previous {
            workflow.setIdleMessage(String(localized: "已清除音频: \(previous)"))
        } else {
            workflow.setIdleMessage(String(localized: "已清除音频"))
        }
    }

    func clearShutterSoundTrack() {
        guard !isBusy else { return }
        stopShutterSoundPreview()
        let previous = selectedShutterSoundFilename
        projectShutterSound = nil
        config.shutterSoundEnabled = false
        config.shutterSoundCustomFilePath = ""
        config.shutterSoundVolume = 1
        config.shutterSoundDelay = 0
        shutterSoundStatusMessage = nil
        if let previous {
            workflow.setIdleMessage(String(localized: "已清除快门声: \(previous)"))
        } else {
            workflow.setIdleMessage(String(localized: "已清除快门声"))
        }
    }

    func applyAudioTrack(url: URL, sourceDescription: String) {
        stopAudioPreview()
        let media = ProjectMedia(importing: url)
        if let message = AudioTrackValidation.validate(url: url) {
            audioStatusMessage = message
            config.audioEnabled = false
            config.audioFilePath = ""
            workflow.setIdleMessage(String(localized: "音频导入失败: \(message)"))
            return
        }

        let relinking = missingProjectMusic
        projectMusic = media
        if !relinking {
            config.audioEnabled = true
        }
        config.audioFilePath = media.url.path
        if !relinking && config.audioVolume <= 0 {
            config.audioVolume = 1
        }
        audioStatusMessage = String(localized: "音频已就绪：\(url.lastPathComponent)。导出时将附加单轨背景音频。")
        refreshSelectedAudioDuration(force: true)
        workflow.setIdleMessage(String(localized: "\(sourceDescription): \(url.lastPathComponent)"))
    }

    func applyShutterSoundTrack(url: URL, sourceDescription: String) {
        stopShutterSoundPreview()
        let media = ProjectMedia(importing: url)
        if let message = AudioTrackValidation.validate(url: url) {
            shutterSoundStatusMessage = message
            config.shutterSoundEnabled = false
            config.shutterSoundCustomFilePath = ""
            workflow.setIdleMessage(String(localized: "快门声音导入失败: \(message)"))
            return
        }

        let relinking = missingProjectShutterSound
        projectShutterSound = media
        if !relinking {
            config.shutterSoundEnabled = true
        }
        config.shutterSoundSource = .custom
        config.shutterSoundCustomFilePath = media.url.path
        if !relinking && config.shutterSoundVolume <= 0 {
            config.shutterSoundVolume = 1
        }
        shutterSoundStatusMessage = String(localized: "快门声音已就绪：\(url.lastPathComponent)。导出时会在每张新照片开始时触发。")
        workflow.setIdleMessage(String(localized: "\(sourceDescription): \(url.lastPathComponent)"))
    }

    @discardableResult
    func startShutterSoundPreview() -> Bool {
        pauseTimelinePlayback()
        guard config.shutterSoundEnabled else {
            shutterSoundStatusMessage = String(localized: "请先启用快门声。")
            return false
        }

        guard let shutterTrack = config.resolvedShutterSoundTrack else {
            shutterSoundStatusMessage = config.shutterSoundSource == .preset
                ? String(localized: "当前型号快门声资源不可用。")
                : String(localized: "请先选择快门声音效文件。")
            return false
        }

        if let message = missingProjectShutterSound
            ? String(localized: "自定义快门声缺失，请重新选择")
            : AudioTrackValidation.validate(url: shutterTrack.sourceURL) {
            shutterSoundStatusMessage = message
            return false
        }

        do {
            stopShutterSoundPreview()
            let player = try AVAudioPlayer(contentsOf: shutterTrack.sourceURL)
            player.delegate = self
            player.volume = Float(config.shutterSoundVolume)
            player.numberOfLoops = 0
            player.prepareToPlay()
            guard player.play() else {
                shutterSoundStatusMessage = String(localized: "快门声试听播放失败。")
                return false
            }
            shutterSoundPreviewPlayer = player
            isShutterSoundPreviewPlaying = true
            workflow.setIdleMessage(String(localized: "快门声试听中"))
            return true
        } catch {
            shutterSoundStatusMessage = String(localized: "快门声试听失败：\(error.localizedDescription)")
            return false
        }
    }

    func stopShutterSoundPreview() {
        guard let player = shutterSoundPreviewPlayer else {
            isShutterSoundPreviewPlaying = false
            return
        }
        player.stop()
        shutterSoundPreviewPlayer = nil
        isShutterSoundPreviewPlaying = false
    }

    @discardableResult
    func startAudioPreview() -> Bool {
        pauseTimelinePlayback()
        guard config.audioEnabled else {
            audioStatusMessage = String(localized: "请先启用背景音频。")
            return false
        }

        let path = config.audioFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            audioStatusMessage = String(localized: "请先选择音频文件。")
            return false
        }

        let url = URL(fileURLWithPath: path)
        if let message = missingProjectMusic
            ? String(localized: "背景音频缺失，请重新选择")
            : AudioTrackValidation.validate(url: url) {
            audioStatusMessage = message
            return false
        }

        do {
            stopAudioPreview()
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.volume = Float(config.audioVolume)
            player.numberOfLoops = config.audioLoopEnabled ? -1 : 0
            player.prepareToPlay()
            let maxStart = max(0, player.duration - 0.01)
            player.currentTime = min(max(0, previewSecond), maxStart)
            guard player.play() else {
                audioStatusMessage = String(localized: "音频预览播放失败。")
                return false
            }
            previewAudioPlayer = player
            isAudioPreviewPlaying = true
            workflow.setIdleMessage(String(localized: "音频预览播放中"))
            return true
        } catch {
            audioStatusMessage = String(localized: "音频预览失败：\(error.localizedDescription)")
            return false
        }
    }

    func toggleAudioPreview() {
        if isAudioPreviewPlaying {
            pauseAudioPreview()
        } else {
            _ = startAudioPreview()
        }
    }

    func pauseAudioPreview() {
        guard let player = previewAudioPlayer else { return }
        player.pause()
        seekTimeline(to: player.currentTime, syncAudio: false)
        isAudioPreviewPlaying = false
        workflow.setIdleMessage(String(localized: "音频预览已暂停"))
    }

    func stopAudioPreview() {
        guard let player = previewAudioPlayer else {
            isAudioPreviewPlaying = false
            return
        }
        player.stop()
        previewAudioPlayer = nil
        isAudioPreviewPlaying = false
    }

    func syncAudioPreviewPosition() {
        guard let player = previewAudioPlayer, isAudioPreviewPlaying else { return }
        let maxStart = max(0, player.duration - 0.01)
        player.currentTime = min(max(0, previewSecond), maxStart)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if player === previewAudioPlayer {
            previewAudioPlayer = nil
            isAudioPreviewPlaying = false
            return
        }
        if player === shutterSoundPreviewPlayer {
            shutterSoundPreviewPlayer = nil
            isShutterSoundPreviewPlaying = false
        }
    }

    var audioDurationLookupKey: String {
        let path = config.audioFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(config.audioEnabled ? 1 : 0)|\(path)"
    }

    func refreshSelectedAudioDuration(force: Bool = false) {
        let lookupKey = audioDurationLookupKey
        if !force, lookupKey == lastAudioDurationLookupKey {
            return
        }
        lastAudioDurationLookupKey = lookupKey

        audioDurationTask?.cancel()
        audioWaveformTask?.cancel()
        selectedAudioDuration = nil
        audioWaveformSamples = []

        guard config.audioEnabled, !missingProjectMusic else { return }
        let path = config.audioFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)

        audioDurationTask = Task { [weak self] in
            let duration = await Self.loadAudioDuration(from: url)
            guard let self, !Task.isCancelled else { return }
            guard self.audioDurationLookupKey == lookupKey else { return }
            self.selectedAudioDuration = duration
        }

        audioWaveformTask = Task { [weak self] in
            let samples = await Self.loadAudioWaveformSamples(from: url)
            guard let self, !Task.isCancelled else { return }
            guard self.audioDurationLookupKey == lookupKey else { return }
            self.audioWaveformSamples = samples
        }
    }

    static func loadAudioDuration(from url: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = duration.seconds
            guard seconds.isFinite, seconds > 0 else { return nil }
            return seconds
        } catch {
            return nil
        }
    }

    static func loadAudioWaveformSamples(from url: URL, sampleCount: Int = 96) async -> [CGFloat] {
        await Task.detached(priority: .utility) {
            guard sampleCount > 0 else { return [] }

            do {
                let audioFile = try AVAudioFile(forReading: url)
                guard let format = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: audioFile.processingFormat.sampleRate,
                    channels: audioFile.processingFormat.channelCount,
                    interleaved: false
                ) else {
                    return []
                }

                let frameCount = AVAudioFrameCount(audioFile.length)
                guard frameCount > 0,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                    return []
                }

                try audioFile.read(into: buffer)
                guard let channelData = buffer.floatChannelData else { return [] }

                let frames = Int(buffer.frameLength)
                let channels = Int(format.channelCount)
                guard frames > 0, channels > 0 else { return [] }

                let bucketSize = max(frames / sampleCount, 1)
                var samples: [CGFloat] = []
                samples.reserveCapacity(sampleCount)

                for bucket in 0..<sampleCount {
                    let start = bucket * bucketSize
                    if start >= frames {
                        samples.append(0.08)
                        continue
                    }
                    let end = min(frames, start + bucketSize)
                    var peak: Float = 0

                    for frame in start..<end {
                        var mixedSample: Float = 0
                        for channel in 0..<channels {
                            mixedSample += abs(channelData[channel][frame])
                        }
                        peak = max(peak, mixedSample / Float(channels))
                    }

                    let clamped = min(max(CGFloat(peak), 0), 1)
                    samples.append(max(clamped, 0.08))
                }

                return samples
            } catch {
                return []
            }
        }.value
    }
}
