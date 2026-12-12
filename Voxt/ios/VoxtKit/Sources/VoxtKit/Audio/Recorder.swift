@preconcurrency import AVFoundation
import Foundation

/// Records the microphone for a session.
public protocol AudioRecorder: AnyObject, Sendable {
    /// Starts recording; onLevel gets the input's level (0...1) about
    /// twenty times a second, on any thread. onInterrupted runs when the
    /// system interrupts audio or changes the route mid-recording.
    /// Opening the audio session can block for long (Bluetooth inputs), so it is async.
    func start(onLevel: @escaping @Sendable (Float) -> Void, onInterrupted: @escaping @Sendable () -> Void) async throws
    /// The samples recorded so far from index on, for the take on disk.
    func samples(from index: Int) -> [Float]
    /// Stops and returns what was recorded; the audio closes after.
    func stop() -> Recording
    /// Stops and drops what was recorded.
    func cancel()
}

public extension AudioRecorder {
    func start(onLevel: @escaping @Sendable (Float) -> Void) async throws {
        try await start(onLevel: onLevel, onInterrupted: {})
    }
}

/// Keeps the microphone open between recordings. iOS lets an app in the
/// background go on with audio it holds, not open it, so the keyboard's
/// session holds the microphone while the user types in another app.
public protocol MicrophoneHolder: AnyObject, Sendable {
    /// Opens the microphone without recording (start then records at
    /// once). After an interruption (a call, Siri) or a route change it
    /// opens again by itself; onLost runs when it cannot.
    func hold(onLost: @escaping @Sendable () -> Void) async throws
    /// Closes the microphone, after the recording when one runs.
    func release()
}

public enum RecorderError: Error, Equatable {
    case microphoneDenied
    case busy
    case noInput
    case converter
}

/// Audio-session abstraction so MicRecorder's full session lifecycle and error
/// paths (including OSStatus 560557684, interruptions, and media-services reset)
/// execute and are tested identically on macOS and iOS.
protocol AudioSessionDriver: AnyObject {
    var recordPermissionGranted: Bool { get }
    func configure(mixWithOthers: Bool) throws
    func setActive(_ active: Bool) throws
    func observe(
        onInterruption: @escaping @Sendable (_ began: Bool, _ shouldResume: Bool) -> Void,
        onMediaReset: @escaping @Sendable () -> Void
    ) -> [NSObjectProtocol]
    func removeObservers(_ observers: [NSObjectProtocol])
}

/// Engine driver for active microphone capture. `stopAndReset()` / `rebuild()`
/// never access `inputNode` unless a tap was actually installed, so idle
/// keep-alive sessions never open hardware mic capture (no orange privacy dot).
protocol AudioEngineDriver: AnyObject {
    var isRunning: Bool { get }
    func startTap(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    func stopAndReset()
    func rebuild()
    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) -> NSObjectProtocol
    func removeObserver(_ observer: NSObjectProtocol)
}

/// Lightweight silent-output keep-alive driver used while a held keyboard
/// dictation session is idle: keeps the background audio assertion alive under
/// `.mixWithOthers` without registering Now Playing metadata (no Lock Screen /
/// Notification Center media card) and without opening `inputNode` (no orange
/// microphone indicator dot while idle).
protocol AudioKeepAliveDriver: AnyObject {
    var isActive: Bool { get }
    func start() throws
    func stop()
}

/// Converts incoming microphone buffers of any hardware format (8/16/24/44.1/48 kHz,
/// mono or multi-channel) into 16 kHz mono Float32 samples, recreating the converter
/// safely whenever the hardware format changes across routes.
final class SampleConverter {
    private let targetFormat: AVAudioFormat
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var outputBuffer: AVAudioPCMBuffer?

    init?() {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Recording.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            return nil
        }
        self.targetFormat = target
    }

    func reset() {
        converter?.reset()
    }

    /// Converts `buffer` into `Recording.sampleRate` mono Float32 samples and invokes `body`
    /// with the converted buffer slice. Returns `false` if the buffer was empty or could not be converted.
    @discardableResult
    func convert(_ buffer: AVAudioPCMBuffer, body: (UnsafeBufferPointer<Float>) -> Void) -> Bool {
        let frames = buffer.frameLength
        let format = buffer.format
        guard frames > 0, format.sampleRate > 0, format.channelCount > 0 else {
            return false
        }
        if inputFormat != format || converter == nil {
            guard let next = AVAudioConverter(from: format, to: targetFormat) else {
                return false
            }
            inputFormat = format
            converter = next
        }
        guard let converter else { return false }
        let ratio = targetFormat.sampleRate / format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(frames) * ratio)) + 16
        if outputBuffer.map({ $0.frameCapacity < capacity }) ?? true {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
        }
        guard let out = outputBuffer else { return false }
        out.frameLength = 0
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else {
            return false
        }
        body(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        return true
    }
}

private final class SystemAudioSessionDriver: AudioSessionDriver {
    var recordPermissionGranted: Bool {
        #if os(iOS)
        AVAudioApplication.shared.recordPermission == .granted
        #else
        true
        #endif
    }

    func configure(mixWithOthers: Bool) throws {
        #if os(iOS)
        // A held background session MUST keep .mixWithOthers and a single stable Bluetooth
        // configuration so starting dictation from the keyboard in the background never drops
        // .mixWithOthers or calls setActive(true) as an interrupting session (which iOS rejects
        // with OSStatus 560557684 / AVAudioSessionErrorCodeCannotInterruptOthers).
        var options: AVAudioSession.CategoryOptions = [mixWithOthers ? .mixWithOthers : .duckOthers, .defaultToSpeaker]
        #if compiler(>=6.2)
        options.insert(.allowBluetoothHFP)
        if #available(iOS 26.0, *) {
            options.insert(.bluetoothHighQualityRecording)
        }
        #else
        options.insert(.allowBluetooth)
        #endif
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: options)
        try AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
        #endif
    }

    func setActive(_ active: Bool) throws {
        #if os(iOS)
        if active {
            try AVAudioSession.sharedInstance().setActive(true)
        } else {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func observe(
        onInterruption: @escaping @Sendable (_ began: Bool, _ shouldResume: Bool) -> Void,
        onMediaReset: @escaping @Sendable () -> Void
    ) -> [NSObjectProtocol] {
        #if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let interruption = center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            onInterruption(type == .began, shouldResume)
        }
        let reset = center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
            onMediaReset()
        }
        return [interruption, reset]
        #else
        return []
        #endif
    }

    func removeObservers(_ observers: [NSObjectProtocol]) {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

private final class SystemAudioEngineDriver: AudioEngineDriver {
    private var engine = AVAudioEngine()
    private var tapInstalled = false

    var isRunning: Bool {
        engine.isRunning
    }

    func startTap(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        stopAndReset()
        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        let outFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
            throw RecorderError.noInput
        }
        // Pass format: nil so AVAudioEngine binds the tap to the live hardware format instead
        // of raising an uncatchable ObjC NSException if the route format transitions mid-call.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            onBuffer(buffer)
        }
        tapInstalled = true
        do {
            engine.prepare()
            try engine.start()
        } catch {
            stopAndReset()
            throw error
        }
    }

    func stopAndReset() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        engine.reset()
    }

    func rebuild() {
        stopAndReset()
        engine = AVAudioEngine()
        tapInstalled = false
    }

    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            handler()
        }
    }

    func removeObserver(_ observer: NSObjectProtocol) {
        NotificationCenter.default.removeObserver(observer)
    }
}

/// Plays an in-memory 1-second silent WAV loop at volume 0.0 to maintain the
/// iOS background audio assertion while the keyboard session is idle, without
/// touching `inputNode` (so iOS hides the orange mic indicator) and without
/// setting `MPNowPlayingInfoCenter` (so no media card appears on Lock Screen).
private final class SystemAudioKeepAliveDriver: AudioKeepAliveDriver {
    private static let silentWAV: Data = {
        let sampleRate: UInt32 = 16_000
        let dataSize: UInt32 = sampleRate * 2 // 1.0 s of 16-bit mono zeros
        var d = Data(capacity: 44 + Int(dataSize))
        func appendLE(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8)
        appendLE(36 + dataSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        appendLE(16)
        appendLE16(1) // PCM
        appendLE16(1) // mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2) // byteRate
        appendLE16(2) // blockAlign
        appendLE16(16) // bitsPerSample
        d.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        d.append(Data(count: Int(dataSize)))
        return d
    }()

    private var player: AVAudioPlayer?
    private(set) var isActive = false

    func start() throws {
        if isActive, let player, player.isPlaying {
            return
        }
        let p = try AVAudioPlayer(data: Self.silentWAV, fileTypeHint: AVFileType.wav.rawValue)
        p.numberOfLoops = -1
        p.volume = 0.0
        p.prepareToPlay()
        guard p.play() else {
            throw RecorderError.noInput
        }
        player = p
        isActive = true
    }

    func stop() {
        player?.stop()
        player = nil
        isActive = false
    }
}

/// The microphone through AVAudioEngine, converted to 16 kHz mono as it
/// comes in. The engine and the audio session are only touched on a
/// serial queue, off the main thread (iOS warns that activating a
/// session there can freeze the UI); the samples are under the lock.
public final class MicRecorder: AudioRecorder, MicrophoneHolder, @unchecked Sendable {
    /// Grace period after a recording starts during which an engine
    /// configuration change (such as a route switch right after start)
    /// re-arms the engine instead of interrupting the recording.
    static let startupRouteChangeGrace: TimeInterval = 1.0
    /// Minimum interval between level meter updates (20 Hz max).
    static let levelInterval: TimeInterval = 0.05

    enum ConfigurationChangeAction: Equatable {
        case rearmRecording
        case interruptRecording
        case rearmHeld
    }

    /// Describes a candidate built-in microphone capsule and its supported polar patterns.
    struct BuiltInMicCandidate: Equatable, Sendable {
        enum Orientation: Int, Equatable, Sendable {
            case bottom = 0
            case front = 1
            case back = 2
            case other = 3
        }

        enum PolarPattern: Int, Equatable, Sendable {
            case cardioid = 0
            case subcardioid = 1
            case omnidirectional = 2
            case other = 3
        }

        var id: Int
        var orientation: Orientation
        var supportedPatterns: [PolarPattern]
    }

    struct BuiltInMicChoice: Equatable, Sendable {
        var id: Int
        var pattern: BuiltInMicCandidate.PolarPattern
    }

    /// Picks the best directional built-in microphone capsule and polar pattern
    /// for automatic close-talk whisper and off-axis noise rejection: prefers
    /// `.bottom` (closest to mouth) then `.front`, and `.cardioid` then `.subcardioid`.
    /// Returns `nil` when no directional polar pattern is supported.
    static func preferredBuiltInMicChoice(from candidates: [BuiltInMicCandidate]) -> BuiltInMicChoice? {
        let directional = candidates.compactMap { candidate -> (BuiltInMicCandidate, BuiltInMicCandidate.PolarPattern)? in
            if candidate.supportedPatterns.contains(.cardioid) {
                return (candidate, .cardioid)
            }
            if candidate.supportedPatterns.contains(.subcardioid) {
                return (candidate, .subcardioid)
            }
            return nil
        }
        guard !directional.isEmpty else { return nil }
        let sorted = directional.sorted { lhs, rhs in
            if lhs.0.orientation.rawValue != rhs.0.orientation.rawValue {
                return lhs.0.orientation.rawValue < rhs.0.orientation.rawValue
            }
            return lhs.1.rawValue < rhs.1.rawValue
        }
        guard let best = sorted.first else { return nil }
        return BuiltInMicChoice(id: best.0.id, pattern: best.1)
    }

    private let session: AudioSessionDriver
    private let engine: AudioEngineDriver
    private let keepAlive: AudioKeepAliveDriver
    private let queue = DispatchQueue(label: "voxt.recorder", qos: .userInitiated)
    private let lock = NSLock()
    private let clock: @Sendable () -> TimeInterval
    private var samples: [Float] = []
    /// Under the lock: recording (the tap keeps samples), when it started,
    /// and the current recording's callbacks.
    private var running = false
    private var recordingStartedAt: TimeInterval?
    private var lastLevelAt: TimeInterval?
    private var onLevel: (@Sendable (Float) -> Void)?
    private var onInterrupted: (@Sendable () -> Void)?
    private var onLost: (@Sendable () -> Void)?
    /// On the queue: held open between recordings (hold()).
    private var held = false
    /// On the queue: whether the audio session is configured with .mixWithOthers.
    private var mixing = false
    /// On the queue: resources acquired in begin() that close() must release.
    private var sessionActive = false
    private var sessionObservers: [NSObjectProtocol] = []
    private var engineObserver: NSObjectProtocol?

    public convenience init() {
        self.init(
            session: SystemAudioSessionDriver(),
            engine: SystemAudioEngineDriver(),
            keepAlive: SystemAudioKeepAliveDriver(),
            clock: { ProcessInfo.processInfo.systemUptime }
        )
    }

    init(
        session: AudioSessionDriver = SystemAudioSessionDriver(),
        engine: AudioEngineDriver = SystemAudioEngineDriver(),
        keepAlive: AudioKeepAliveDriver = SystemAudioKeepAliveDriver(),
        clock: @escaping @Sendable () -> TimeInterval
    ) {
        self.session = session
        self.engine = engine
        self.keepAlive = keepAlive
        self.clock = clock
    }

    deinit {
        session.removeObservers(sessionObservers)
        if let engineObserver {
            engine.removeObserver(engineObserver)
        }
    }

    /// Asks for the microphone; true when allowed.
    public static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    public func start(onLevel: @escaping @Sendable (Float) -> Void, onInterrupted: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard !self.lock.withLock({ self.running }) else {
                        throw RecorderError.busy
                    }
                    if !self.held {
                        try self.open(mixing: false)
                    } else if !self.engine.isRunning {
                        // A held background session stays mixable (.mixWithOthers) so opening
                        // inputNode from the background never triggers OSStatus 560557684.
                        // Keep silent output alive until startEngine() succeeds so there is
                        // zero background-audio gap.
                        do {
                            try self.rearm(mixing: true)
                            self.keepAlive.stop()
                        } catch {
                            self.failHeld()
                            throw error
                        }
                    }
                    self.record(onLevel: onLevel, onInterrupted: onInterrupted)
                })
            }
        }
    }

    public func hold(onLost: @escaping @Sendable () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    let activelyRecording = self.lock.withLock { self.running }
                    if activelyRecording {
                        // Already recording: stay on the live mic, and switch to silent
                        // keep-alive once stop() finishes.
                    } else if !self.sessionActive || !self.keepAlive.isActive {
                        try self.openIdleHold()
                    } else if !self.mixing {
                        try self.setCategory(mixing: true)
                    }
                    self.held = true
                    self.lock.withLock { self.onLost = onLost }
                })
            }
        }
    }

    public func release() {
        queue.async {
            self.held = false
            self.lock.withLock { self.onLost = nil }
            if !self.lock.withLock({ self.running }) {
                self.close()
            }
        }
    }

    /// Starts keeping samples, with this recording's callbacks.
    func record(onLevel: @escaping @Sendable (Float) -> Void, onInterrupted: @escaping @Sendable () -> Void) {
        let startedAt = clock()
        lock.withLock {
            samples = []
            samples.reserveCapacity(Recording.sampleRate * 60)
            self.onLevel = onLevel
            self.onInterrupted = onInterrupted
            recordingStartedAt = startedAt
            lastLevelAt = nil
            running = true
        }
    }

    /// On the queue: opens a held idle session using silent output keep-alive
    /// WITHOUT touching AVAudioEngine.inputNode (so iOS hides the orange mic dot).
    private func openIdleHold() throws {
        close()
        do {
            guard session.recordPermissionGranted else {
                throw RecorderError.microphoneDenied
            }
            try setCategory(mixing: true)
            try session.setActive(true)
            sessionActive = true
            installObservers()
            try keepAlive.start()
        } catch {
            close()
            throw error
        }
    }

    /// On the queue: hands a held session back from active mic capture to
    /// silent-output keep-alive without any background-audio gap, then rebuilds
    /// AVAudioEngine so CoreAudio releases the hardware mic (orange dot off).
    private func transitionHeldToIdle() {
        do {
            if !sessionActive {
                try setCategory(mixing: true)
                try session.setActive(true)
                sessionActive = true
            }
            try keepAlive.start()
            rebuildEngineObserver()
        } catch {
            failHeld()
        }
    }

    /// On the queue: opens the session and the tap; a failure part way
    /// closes only what was opened.
    private func open(mixing: Bool) throws {
        close()
        do {
            try begin(mixing: mixing)
        } catch {
            close()
            throw error
        }
    }

    private func begin(mixing: Bool) throws {
        guard session.recordPermissionGranted else {
            throw RecorderError.microphoneDenied
        }
        try setCategory(mixing: mixing)
        try session.setActive(true)
        sessionActive = true
        configurePreferredBuiltInMic()
        installObservers()
        try startEngine()
    }

    private func setCategory(mixing: Bool) throws {
        try session.configure(mixWithOthers: mixing)
        self.mixing = mixing
    }

    /// Automatically selects a directional built-in microphone capsule (cardioid /
    /// subcardioid on the bottom or front mic) when using the iPhone's built-in
    /// microphone, rejecting off-axis ambient noise in hardware before DSP.
    private func configurePreferredBuiltInMic() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        guard let currentPort = session.currentRoute.inputs.first, currentPort.portType == .builtInMic,
              let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }),
              let sources = builtIn.dataSources, !sources.isEmpty else {
            return
        }
        let candidates: [BuiltInMicCandidate] = sources.enumerated().map { idx, source in
            let orientation: BuiltInMicCandidate.Orientation = switch source.orientation {
            case .bottom: .bottom
            case .front: .front
            case .back: .back
            default: .other
            }
            let patterns: [BuiltInMicCandidate.PolarPattern] = (source.supportedPolarPatterns ?? []).map { pattern in
                switch pattern {
                case .cardioid: .cardioid
                case .subcardioid: .subcardioid
                case .omnidirectional: .omnidirectional
                default: .other
                }
            }
            return BuiltInMicCandidate(id: idx, orientation: orientation, supportedPatterns: patterns)
        }
        guard let choice = Self.preferredBuiltInMicChoice(from: candidates),
              sources.indices.contains(choice.id) else {
            return
        }
        let chosen = sources[choice.id]
        let avPattern: AVAudioSession.PolarPattern = choice.pattern == .cardioid ? .cardioid : .subcardioid
        try? chosen.setPreferredPolarPattern(avPattern)
        try? builtIn.setPreferredDataSource(chosen)
        #endif
    }

    /// On the queue: installs the hardware tap and starts the engine.
    private func startEngine() throws {
        guard let converter = SampleConverter() else {
            throw RecorderError.converter
        }
        final class TapState: @unchecked Sendable {
            var converting = false
        }
        let tapState = TapState()
        try engine.startTap { [weak self] buffer in
            // A held microphone that does not record converts nothing; a
            // new recording starts the converter afresh.
            guard let self, self.lock.withLock({ self.running }) else {
                tapState.converting = false
                return
            }
            if !tapState.converting {
                tapState.converting = true
                converter.reset()
            }
            converter.convert(buffer) { chunk in
                if let onLevel = self.append(chunk) {
                    onLevel(Self.level(chunk))
                }
            }
        }
    }

    /// On the queue: removes the tap and stops/resets the engine.
    private func stopEngine() {
        engine.stopAndReset()
    }

    /// On the queue: opens the engine again after the system stopped it
    /// (for example after an interruption or route change).
    private func rearm(mixing: Bool) throws {
        stopEngine()
        if self.mixing != mixing || !sessionActive {
            try setCategory(mixing: mixing)
        }
        if !sessionActive {
            try session.setActive(true)
            sessionActive = true
        }
        configurePreferredBuiltInMic()
        try startEngine()
    }

    /// On the queue: closes a held session that can no longer run and notifies onLost.
    private func failHeld() {
        let lost = lock.withLock { onLost }
        close()
        lost?()
    }

    /// On the queue: re-arms a held idle session with silent output (no mic tap), or reports it lost.
    private func rearmHeld() {
        guard held, !lock.withLock({ running }) else { return }
        transitionHeldToIdle()
    }

    static func configurationChangeAction(running: Bool, startedAt: TimeInterval?, now: TimeInterval,
                                          grace: TimeInterval = startupRouteChangeGrace) -> ConfigurationChangeAction {
        // Always attempt to re-arm an active recording across route/configuration changes
        // (Bluetooth handoff, lock screen, system notification) so long voice notes never cut off;
        // handleConfigurationChange falls back to notifyInterrupted() if re-arming throws.
        return running ? .rearmRecording : .rearmHeld
    }

    private func notifyInterrupted() {
        let recording = lock.withLock { running ? onInterrupted : nil }
        recording?()
    }

    /// On the queue: handles AVAudioEngineConfigurationChange.
    /// Within the startup grace window, re-arms the engine and keeps recording.
    /// If re-arming fails or the window has passed, interrupts the recording.
    func handleConfigurationChange(rearmRecording: () throws -> Void, rearmIdle: () -> Void) {
        let action = lock.withLock {
            Self.configurationChangeAction(running: running, startedAt: recordingStartedAt, now: clock())
        }
        switch action {
        case .rearmRecording:
            do {
                try rearmRecording()
            } catch {
                notifyInterrupted()
            }
        case .interruptRecording:
            notifyInterrupted()
        case .rearmHeld:
            rearmIdle()
        }
    }

    private func installObservers() {
        removeObservers()
        sessionObservers = session.observe(
            onInterruption: { [weak self] began, shouldResume in
                guard let self else { return }
                if began {
                    self.notifyInterrupted()
                    self.queue.async {
                        self.sessionActive = false
                    }
                } else {
                    self.queue.async {
                        guard self.held, !self.lock.withLock({ self.running }) else { return }
                        if shouldResume {
                            self.rearmHeld()
                        }
                    }
                }
            },
            onMediaReset: { [weak self] in
                guard let self else { return }
                self.notifyInterrupted()
                self.queue.async {
                    self.sessionActive = false
                    self.rebuildEngineObserver()
                    if self.held && !self.lock.withLock({ self.running }) {
                        self.rearmHeld()
                    }
                }
            }
        )
        installEngineObserver()
    }

    private func installEngineObserver() {
        if let engineObserver {
            engine.removeObserver(engineObserver)
        }
        engineObserver = engine.observeConfigurationChange { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.handleConfigurationChange(
                    rearmRecording: { try self.rearm(mixing: self.held) },
                    rearmIdle: { self.rearmHeld() }
                )
            }
        }
    }

    private func rebuildEngineObserver() {
        if let engineObserver {
            engine.removeObserver(engineObserver)
            self.engineObserver = nil
        }
        engine.rebuild()
        installEngineObserver()
    }

    private func removeObservers() {
        session.removeObservers(sessionObservers)
        sessionObservers = []
        if let engineObserver {
            engine.removeObserver(engineObserver)
            self.engineObserver = nil
        }
    }

    public func samples(from index: Int) -> [Float] {
        lock.withLock { index >= 0 && index < samples.count ? Array(samples[index...]) : [] }
    }

    public func stop() -> Recording {
        let recording = lock.withLock {
            running = false
            recordingStartedAt = nil
            lastLevelAt = nil
            onLevel = nil
            onInterrupted = nil
            defer { samples = [] }
            return Recording(samples: samples)
        }
        queue.async {
            if !self.held {
                self.close()
            } else {
                // Release hardware microphone immediately so the orange privacy indicator
                // disappears while silent keep-alive keeps the background session warm.
                self.transitionHeldToIdle()
            }
        }
        return recording
    }

    public func cancel() {
        _ = stop()
    }

    /// Keeps chunk while recording; returns the level callback at most once
    /// per levelInterval to avoid 47 Hz main-actor redraw churn.
    func append(_ chunk: UnsafeBufferPointer<Float>) -> (@Sendable (Float) -> Void)? {
        let now = clock()
        return lock.withLock {
            guard running else { return nil }
            samples.append(contentsOf: chunk)
            guard let callback = onLevel else { return nil }
            if let last = lastLevelAt, now >= last, now - last < Self.levelInterval {
                return nil
            }
            lastLevelAt = now
            return callback
        }
    }

    /// On the queue: removes observers and tap, stops and resets the engine,
    /// and gives the audio back to other apps.
    private func close() {
        held = false
        mixing = false
        lock.withLock {
            running = false
            recordingStartedAt = nil
            lastLevelAt = nil
            onLevel = nil
            onInterrupted = nil
            onLost = nil
        }
        removeObservers()
        keepAlive.stop()
        stopEngine()
        if sessionActive {
            sessionActive = false
            try? session.setActive(false)
        }
    }

    /// RMS level mapped to 0...1 on a log scale (-50...0 dB).
    static func level(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = sqrt(sum / Float(samples.count))
        let db = 20 * log10(max(rms, 1e-6))
        return min(max((db + 50) / 50, 0), 1)
    }

    static func level(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { level($0) }
    }
}
