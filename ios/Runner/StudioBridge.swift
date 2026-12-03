@preconcurrency import AVFoundation
import Flutter
import HaishinKit
import ReplayKit
import RTMPHaishinKit
import UIKit
import UniformTypeIdentifiers

@MainActor
final class StudioBridge: NSObject, FlutterStreamHandler, UIDocumentPickerDelegate {
    private struct Capture {
        let source: String
        let size: CGSize
        let portrait: Bool
        let bitrate: Int

        init(_ args: [String: Any]) throws {
            guard let source = args["source"] as? String,
                  let width = args["width"] as? Int,
                  let height = args["height"] as? Int,
                  let portrait = args["portrait"] as? Bool,
                  let bitrate = args["bitrate"] as? Int else {
                throw StudioError.invalidArguments
            }
            self.source = source
            self.size = CGSize(width: portrait ? height : width, height: portrait ? width : height)
            self.portrait = portrait
            self.bitrate = bitrate
        }
    }

    private enum StudioError: Error {
        case invalidArguments, unavailable, permissionDenied
    }

    private var sink: FlutterEventSink?
    private var pickerResult: FlutterResult?
    private var mixer: MediaMixer?
    private var settings: Capture?
    private var currentSource: String?
    private var overlay: TextScreenObject?
    private var replayKitStarted = false
    private var urlSource: UrlVideoSource?
    private var closing = false
    private var recorder: StreamRecorder?
    private var recordingURL: URL?
    private var recordingErrorTask: Task<Void, Never>?
    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var publishing: Task<Void, Never>?
    private var connectionStatus: Task<Void, Never>?
    private var streamStatus: Task<Void, Never>?

    func register(_ registrar: FlutterPluginRegistrar) {
        let messenger = registrar.messenger()
        FlutterMethodChannel(name: "obs_flutter/studio", binaryMessenger: messenger)
            .setMethodCallHandler { [weak self] call, result in
                Task { @MainActor in
                    guard let self else {
                        result(FlutterMethodNotImplemented)
                        return
                    }
                    await self.handle(call, result: result)
                }
            }
        FlutterEventChannel(name: "obs_flutter/events", binaryMessenger: messenger)
            .setStreamHandler(self)
        registrar.register(StudioPreviewFactory(studio: self), withId: "obs_flutter/preview")
        NotificationCenter.default.addObserver(
            self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }

    private func emit(_ type: String, _ payload: [String: Any] = [:]) {
        var event = payload
        event["type"] = type
        sink?(event)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let args = call.arguments as? [String: Any] ?? [:]
        do {
            switch call.method {
            case "load":
                let url = try settingsURL()
                let json = FileManager.default.fileExists(atPath: url.path)
                    ? try String(contentsOf: url, encoding: .utf8) : nil
                result(json)
            case "save":
                guard let json = call.arguments as? String else { throw StudioError.invalidArguments }
                try Data(json.utf8).write(to: settingsURL(), options: .atomic)
                result(nil)
            case "activate":
                try await activate(args)
                result(nil)
            case "deactivate":
                await closeCapture()
                result(nil)
            case "scene":
                if let source = args["source"] as? String {
                    try await changeScene(source: source, text: args["overlay"] as? String ?? "")
                }
                result(nil)
            case "mute":
                if let mixer {
                    var audio = await mixer.audioMixerSettings
                    audio.isMuted = call.arguments as? Bool ?? false
                    await mixer.setAudioMixerSettings(audio)
                }
                result(nil)
            case "gain":
                if let mixer {
                    let gain = Float(call.arguments as? Double ?? 1)
                    var audio = await mixer.audioMixerSettings
                    var microphone = audio.tracks[0] ?? .default
                    microphone.volume = min(1, max(0, gain))
                    audio.tracks[0] = microphone
                    await mixer.setAudioMixerSettings(audio)
                }
                result(nil)
            case "startStream":
                guard let server = args["server"] as? String, let key = args["key"] as? String else {
                    throw StudioError.invalidArguments
                }
                try startStream(server: server, key: key)
                result(nil)
            case "stopStream":
                await stopStream()
                result(nil)
            case "startRecord":
                try await startRecord()
                result(nil)
            case "stopRecord":
                await stopRecord()
                result(nil)
            case "recordings":
                result(try listRecordings())
            case "share":
                guard let name = call.arguments as? String else { throw StudioError.invalidArguments }
                try share(name)
                result(nil)
            case "pickPlugin":
                try pickPlugin(result)
            default:
                result(FlutterMethodNotImplemented)
            }
        } catch StudioError.permissionDenied {
            result(FlutterError(code: "permission", message: "カメラ、マイク、画面共有の権限を確認してください。", details: nil))
        } catch {
            result(FlutterError(code: "studio", message: "操作を開始できませんでした。端末の状態と権限を確認してください。", details: nil))
        }
    }

    private func activate(_ args: [String: Any]) async throws {
        guard mixer == nil, !closing else { throw StudioError.unavailable }
        #if targetEnvironment(simulator)
        throw StudioError.unavailable
        #else
        let settings = try Capture(args)
        let isScreen = settings.source == "screen"
        let isCamera = settings.source == "front" || settings.source == "back"
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw StudioError.permissionDenied
        }
        if isCamera, !(await AVCaptureDevice.requestAccess(for: .video)) {
            throw StudioError.permissionDenied
        }
        guard UIApplication.shared.applicationState != .background else { throw StudioError.unavailable }

        let mixer = MediaMixer(captureSessionMode: isScreen ? .manual : .single, multiTrackAudioMixingEnabled: true)
        self.mixer = mixer
        self.settings = settings
        currentSource = settings.source
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
            try audioSession.setActive(true)
            await mixer.setAudioMixerSettings(AudioMixerSettings(
                sampleRate: 48000, channels: 1, isMuted: args["muted"] as? Bool ?? false,
                tracks: [0: AudioMixerTrackSettings(volume: Float(args["gain"] as? Double ?? 1))]
            ))
            await mixer.setVideoMixerSettings(VideoMixerSettings(mode: .offscreen))
            overlay = try await Self.prepareScreen(mixer, size: settings.size, text: args["overlay"] as? String ?? "")
            if isCamera {
                await mixer.setSessionPreset(settings.size.width > 1280 || settings.size.height > 1280 ? .hd1920x1080 : .hd1280x720)
                await mixer.setVideoOrientation(settings.portrait ? .portrait : .landscapeRight)
                try await attachCamera(mixer, source: settings.source)
            }
            if !isScreen {
                guard let microphone = AVCaptureDevice.default(for: .audio) else { throw StudioError.unavailable }
                try await mixer.attachAudio(microphone)
            }
            try await mixer.setFrameRate(30)
            await mixer.startRunning()
            if isScreen {
                try await startScreen(mixer)
            } else if settings.source == "media" {
                guard let text = args["url"] as? String, let url = URL(string: text),
                      ["http", "https"].contains(url.scheme ?? ""), url.host != nil,
                      url.user == nil else { throw StudioError.invalidArguments }
                urlSource = UrlVideoSource(url: url, mixer: mixer) { [weak self] in
                    Task { @MainActor in
                        guard let self, self.mixer === mixer else { return }
                        await self.closeCapture(message: "動画 URL の映像を再生できませんでした。")
                    }
                }
            }
            guard self.mixer === mixer else { throw StudioError.unavailable }
        } catch {
            if self.mixer === mixer { await closeCapture() }
            throw error
        }
        #endif
    }

    @ScreenActor
    private static func prepareScreen(_ mixer: MediaMixer, size: CGSize, text: String) throws -> TextScreenObject {
        let screen = mixer.screen
        screen.isGPURendererEnabled = true
        screen.size = size
        let overlay = TextScreenObject()
        overlay.size = CGSize(width: size.width * 0.92, height: size.height * 0.17)
        overlay.layoutMargin = UIEdgeInsets(top: 0, left: size.width * 0.04, bottom: size.height * 0.06, right: 0)
        overlay.verticalAlignment = .bottom
        overlay.attributes = [
            .font: UIFont.boldSystemFont(ofSize: size.height * 0.037),
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -3,
        ]
        overlay.string = text
        try screen.addChild(overlay)
        return overlay
    }

    @ScreenActor
    private static func updateOverlay(_ overlay: TextScreenObject, text: String) {
        overlay.string = text
    }

    private func attachCamera(_ mixer: MediaMixer, source: String) async throws {
        let position: AVCaptureDevice.Position = source == "front" ? .front : .back
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw StudioError.unavailable
        }
        try await mixer.attachVideo(camera)
    }

    private func changeScene(source: String, text: String) async throws {
        guard let mixer, let overlay, let currentSource, !closing else {
            throw StudioError.unavailable
        }
        if currentSource != source {
            guard source != "screen", currentSource != "screen" else { throw StudioError.invalidArguments }
            try await attachCamera(mixer, source: source)
            self.currentSource = source
        }
        await Self.updateOverlay(overlay, text: text)
    }

    private func startScreen(_ mixer: MediaMixer) async throws {
        let replay = RPScreenRecorder.shared()
        guard replay.isAvailable else { throw StudioError.unavailable }
        replay.isMicrophoneEnabled = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            replay.startCapture(handler: { [weak self] buffer, type, error in
                if error != nil {
                    Task { @MainActor [weak self] in
                        guard let self, self.mixer === mixer else { return }
                        await self.closeCapture(message: "画面キャプチャが終了しました。")
                    }
                } else if type == .video || type == .audioMic, CMSampleBufferDataIsReady(buffer) {
                    Task { await mixer.append(buffer) }
                }
            }, completionHandler: { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
        replayKitStarted = true
        if self.mixer !== mixer || UIApplication.shared.applicationState == .background {
            await stopReplayKit()
            throw StudioError.unavailable
        }
    }

    private func stopReplayKit() async {
        guard replayKitStarted else { return }
        replayKitStarted = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RPScreenRecorder.shared().stopCapture { _ in continuation.resume() }
        }
    }

    @objc private func backgrounded() {
        Task { @MainActor in
            guard mixer != nil else { return }
            await closeCapture(message: "アプリを離れたためキャプチャを停止しました。")
        }
    }

    private func closeCapture(message: String? = nil) async {
        guard let mixer, !closing else { return }
        closing = true
        await stopStream()
        await stopRecord()
        await stopReplayKit()
        urlSource?.close()
        urlSource = nil
        await mixer.stopRunning()
        self.mixer = nil
        settings = nil
        currentSource = nil
        overlay = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        closing = false
        if let message { emit("captureStopped", ["message": message]) }
    }

    fileprivate func attachPreview(_ preview: MTHKView) -> MediaMixer? {
        guard let mixer, !closing, currentSource != "screen" else { return nil }
        Task { await mixer.addOutput(preview) }
        return mixer
    }

    private func startStream(server: String, key: String) throws {
        guard let mixer, let settings, stream == nil, !closing else { throw StudioError.unavailable }
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        self.connection = connection
        self.stream = stream

        publishing = Task { @MainActor in
            do {
                var video = await stream.videoSettings
                video.videoSize = settings.size
                video.bitRate = settings.bitrate
                video.expectedFrameRate = 30
                video.maxKeyFrameIntervalDuration = 2
                video.allowFrameReordering = false
                try await stream.setVideoSettings(video)
                try Task.checkCancellation()
                await mixer.addOutput(stream)
                try Task.checkCancellation()
                let statuses = await connection.status
                connectionStatus = Task { @MainActor [weak self] in
                    for await status in statuses {
                        guard let self, self.stream === stream else { return }
                        if status.level == "error" || status.code == RTMPConnection.Code.connectClosed.rawValue {
                            await self.stopStream(message: "配信サーバーとの接続が終了しました。")
                            return
                        }
                    }
                }
                let streamStatuses = await stream.status
                streamStatus = Task { @MainActor [weak self] in
                    for await status in streamStatuses {
                        guard let self, self.stream === stream else { return }
                        if status.level == "error" || status.code == RTMPStream.Code.unpublishSuccess.rawValue {
                            await self.stopStream(message: "配信サーバーが配信を停止しました。")
                            return
                        }
                    }
                }
                _ = try await connection.connect(server)
                try Task.checkCancellation()
                _ = try await stream.publish(key)
                try Task.checkCancellation()
                guard self.stream === stream else { return }
                emit("stream", ["state": "live"])
            } catch {
                if self.stream === stream {
                    publishing = nil
                    await stopStream(message: "配信サーバーとの接続に失敗しました。接続先とキーを確認してください。")
                } else {
                    await mixer.removeOutput(stream)
                    _ = try? await stream.close()
                    try? await connection.close()
                }
            }
        }
    }

    private func stopStream(message: String? = nil) async {
        guard let stream else { return }
        let connection = self.connection
        self.stream = nil
        self.connection = nil
        publishing?.cancel()
        publishing = nil
        connectionStatus?.cancel()
        streamStatus?.cancel()
        connectionStatus = nil
        streamStatus = nil
        if let mixer { await mixer.removeOutput(stream) }
        try? await connection?.close()
        var event: [String: Any] = ["state": "idle"]
        event["message"] = message
        emit("stream", event)
    }

    private func startRecord() async throws {
        guard let mixer, recorder == nil, !closing else { throw StudioError.unavailable }
        let root = FileManager.default.temporaryDirectory
        let filename = "OBS-\(Int64(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8)).mp4"
        let url = root.appendingPathComponent(filename)
        let recorder = StreamRecorder()
        try await recorder.startRecording(url)
        self.recorder = recorder
        recordingURL = url
        let errors = await recorder.error
        recordingErrorTask = Task { @MainActor [weak self] in
            for await _ in errors {
                guard let self, self.recorder === recorder else { return }
                await self.stopRecord(message: "録画ファイルへの書き込みに失敗しました。")
                return
            }
        }
        await mixer.addOutput(recorder)
        emit("recording", ["active": true])
    }

    private func stopRecord(message: String? = nil) async {
        guard let recorder, let url = recordingURL else { return }
        let monitor = recordingErrorTask
        self.recorder = nil
        recordingURL = nil
        recordingErrorTask = nil
        if let mixer { await mixer.removeOutput(recorder) }
        var description = message ?? "保存できる映像がありませんでした。"
        do {
            let finished = try await recorder.stopRecording()
            if message == nil {
                let size = try finished.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0 else { throw StudioError.unavailable }
                try FileManager.default.moveItem(at: finished, to: recordingsDirectory().appendingPathComponent(finished.lastPathComponent))
                description = "録画を保存しました。"
            }
        } catch {}
        monitor?.cancel()
        try? FileManager.default.removeItem(at: url)
        emit("recording", ["active": false, "message": description])
    }

    private func settingsURL() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Studio.json")
    }

    private func recordingsDirectory() throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = documents.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func listRecordings() throws -> [[String: Any]] {
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: recordingsDirectory(), includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )
        return files.filter { $0.pathExtension == "mp4" }.sorted {
            $0.lastPathComponent > $1.lastPathComponent
        }.map {
            let size = (try? $0.resourceValues(forKeys: keys).fileSize) ?? 0
            return ["name": $0.lastPathComponent, "bytes": size]
        }
    }

    private func presenter() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var controller = windows.compactMap(\.keyWindow).first?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }

    private func share(_ name: String) throws {
        let url = try recordingsDirectory().appendingPathComponent(name)
        guard url.lastPathComponent == name, url.pathExtension == "mp4",
              FileManager.default.fileExists(atPath: url.path), let presenter = presenter() else {
            throw StudioError.invalidArguments
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = presenter.view
        activity.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1
        )
        presenter.present(activity, animated: true)
    }

    private func pickPlugin(_ result: @escaping FlutterResult) throws {
        guard pickerResult == nil, let presenter = presenter() else { throw StudioError.unavailable }
        pickerResult = result
        let types: [UTType] = [UTType(filenameExtension: "obsplugin") ?? .data, .json, .data]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickerResult?(nil)
        pickerResult = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let result = pickerResult
        pickerResult = nil
        guard let url = urls.first else {
            result?(nil)
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 65537) ?? Data()
            guard data.count <= 65536 else { throw StudioError.invalidArguments }
            result?(FlutterStandardTypedData(bytes: data))
        } catch {
            result?(FlutterError(code: "plugin", message: "プラグインファイルを読み込めません（最大64 KB）。", details: nil))
        }
    }
}

@MainActor
private final class UrlVideoSource: NSObject {
    private let mixer: MediaMixer
    private let player: AVPlayer
    private let item: AVPlayerItem
    private let video: AVPlayerItemVideoOutput
    private var ticker: CADisplayLink?
    private var status: NSKeyValueObservation?

    init(url: URL, mixer: MediaMixer, onFailure: @escaping @MainActor () -> Void) {
        self.mixer = mixer
        item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        video = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        super.init()
        item.add(video)
        player.isMuted = true
        status = item.observe(\.status, options: [.new]) { item, _ in
            if item.status == .failed { Task { @MainActor in onFailure() } }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(restart(_:)), name: .AVPlayerItemDidPlayToEndTime, object: item
        )
        let displayLink = CADisplayLink(target: self, selector: #selector(frame))
        displayLink.preferredFramesPerSecond = 30
        displayLink.add(to: .main, forMode: .common)
        ticker = displayLink
        player.play()
    }

    @objc private func restart(_ notification: Notification) {
        player.seek(to: .zero)
        player.play()
    }

    @objc private func frame() {
        let time = video.itemTime(forHostTime: CACurrentMediaTime())
        guard video.hasNewPixelBuffer(forItemTime: time),
              let pixelBuffer = video.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
        ) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return }
        Task { await mixer.append(sample) }
    }

    func close() {
        ticker?.invalidate()
        ticker = nil
        status?.invalidate()
        status = nil
        NotificationCenter.default.removeObserver(self)
        player.pause()
        item.remove(video)
        player.replaceCurrentItem(with: nil)
    }
}

@MainActor
private final class StudioPreviewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var studio: StudioBridge?

    init(studio: StudioBridge) {
        self.studio = studio
    }

    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        StudioPreview(frame: frame, studio: studio)
    }
}

@MainActor
private final class StudioPreview: NSObject, FlutterPlatformView {
    private let preview: MTHKView
    private let mixer: MediaMixer?

    init(frame: CGRect, studio: StudioBridge?) {
        let preview = MTHKView(frame: frame)
        self.preview = preview
        self.mixer = studio?.attachPreview(preview)
        super.init()
    }

    deinit {
        let mixer = mixer
        let preview = preview
        Task { await mixer?.removeOutput(preview) }
    }

    func view() -> UIView { preview }
}
