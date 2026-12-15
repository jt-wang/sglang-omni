import Foundation
import UIKit
import WebKit

/// Isolated, lazily-instantiated hidden `WKWebView` bridge that captures 16 kHz
/// mono PCM16 audio via `navigator.mediaDevices.getUserMedia` inside the keyboard
/// extension.
///
/// Completely decoupled from `VoxtKit` / `MicRecorder` / `DictationHost`.
/// Deleting this `ExperimentalWebKit/` folder removes the entire feature cleanly.
@MainActor
final class WebKitAudioCapture: NSObject {
    enum CaptureError: LocalizedError {
        case unavailable(String)
        case timedOut
        case emptyAudio

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason): return reason
            case .timedOut: return "WebKit microphone capture timed out."
            case .emptyAudio: return "No speech was heard."
            }
        }
    }

    struct CapturedAudio {
        let fullPCM: Data
        let trailingPCM: Data
    }

    private weak var hostView: UIView?
    private let onDiagnostic: (@MainActor (String, String) -> Void)?
    private var webView: WKWebView?
    private var pageLoaded = false
    private var pendingStart = false
    private var capturing = false
    private var receivedAudioFrames = false
    private var hasAutoRetriedStart = false
    private var startupWatchdog: Task<Void, Never>?
    private var audioFrameWatchdog: Task<Void, Never>?
    private var stopWatchdog: Task<Void, Never>?
    private var onLevel: (@MainActor (Float) -> Void)?
    private var onChunk: (@MainActor (Data) -> Void)?
    private var onInputDevice: (@MainActor (String?) -> Void)?
    private var onStarted: (@MainActor () -> Void)?
    private var onFailure: (@MainActor (String) -> Void)?
    private var onAudio: (@MainActor (Result<CapturedAudio, Error>) -> Void)?
    /// Native Swift mirror of every 250 ms PCM16 chunk already received from WebKit so
    /// keyboard dismiss / WebKit suspension never loses captured audio.
    private var accumulatedPCM = Data()

    private var startRequestedAt: ContinuousClock.Instant?
    private var firstFrameDelayMs: Int = -1

    var currentCapturedPCM: Data { accumulatedPCM }
    var lastStartDelayMs: Int { firstFrameDelayMs }

    private static let handlerName = "voxtAudio"

    init(hostView: UIView?, onDiagnostic: (@MainActor (String, String) -> Void)? = nil) {
        self.hostView = hostView
        self.onDiagnostic = onDiagnostic
        super.init()
    }

    /// Pre-warms the hidden `WKWebView` and HTML page after the keyboard is on screen
    /// with a valid window and layout bounds (never during `viewDidLoad`, and without
    /// touching the microphone or showing the orange indicator) so tapping Start skips
    /// WebKit's ~1–2.5 s cold-start.
    func prewarm() {
        guard let hostView, hostView.window != nil, hostView.bounds.width > 0 else { return }
        ensureWebView(in: hostView)
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onChunk: (@MainActor (Data) -> Void)? = nil,
        onInputDevice: (@MainActor (String?) -> Void)? = nil,
        onStarted: (@MainActor () -> Void)? = nil,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard let hostView, hostView.window != nil, hostView.bounds.width > 0 else {
            onDiagnostic?("stage", "start_rejected_no_window")
            return false
        }
        self.onLevel = onLevel
        self.onChunk = onChunk
        self.onInputDevice = onInputDevice
        self.onStarted = onStarted
        self.onFailure = onFailure
        self.onAudio = nil
        accumulatedPCM.removeAll(keepingCapacity: true)
        capturing = false
        receivedAudioFrames = false
        hasAutoRetriedStart = false
        startRequestedAt = ContinuousClock.now
        firstFrameDelayMs = -1
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = nil
        stopWatchdog?.cancel()
        stopWatchdog = nil

        ensureWebView(in: hostView)
        pendingStart = true
        if pageLoaded {
            triggerJSStart()
        }
        startStartupWatchdog()
        return true
    }

    func stop(onAudio: @escaping @MainActor (Result<CapturedAudio, Error>) -> Void) {
        startupWatchdog?.cancel()
        startupWatchdog = nil
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = nil
        pendingStart = false
        self.onAudio = onAudio
        guard let webView, pageLoaded else {
            if accumulatedPCM.count >= 9600 {
                finishAudio(.success(CapturedAudio(fullPCM: accumulatedPCM, trailingPCM: Data())))
            } else {
                finishAudio(.failure(CaptureError.emptyAudio))
            }
            return
        }
        webView.evaluateJavaScript("if (window.__voxtStop) { window.__voxtStop(); } 0;", completionHandler: nil)
        stopWatchdog?.cancel()
        stopWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            if self.accumulatedPCM.count >= 9600 {
                self.finishAudio(.success(CapturedAudio(fullPCM: self.accumulatedPCM, trailingPCM: Data())))
            } else {
                self.finishAudio(.failure(CaptureError.timedOut))
            }
        }
    }

    func cancel() {
        startupWatchdog?.cancel()
        startupWatchdog = nil
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = nil
        stopWatchdog?.cancel()
        stopWatchdog = nil
        pendingStart = false
        capturing = false
        receivedAudioFrames = false
        onLevel = nil
        onChunk = nil
        onInputDevice = nil
        onStarted = nil
        onFailure = nil
        onAudio = nil
        accumulatedPCM.removeAll(keepingCapacity: false)
        webView?.evaluateJavaScript("if (window.__voxtCancel) { window.__voxtCancel(); } 0;", completionHandler: nil)
    }

    /// Closes any idle reused `AudioContext` when the keyboard leaves the screen (`viewWillDisappear`)
    /// so iOS backgrounding never leaves a stale `'interrupted'` AudioContext alive across sessions.
    func closeAudioContext() {
        guard !capturing, !pendingStart else { return }
        webView?.evaluateJavaScript("if (window.__voxtCloseContext) { window.__voxtCloseContext(); } 0;", completionHandler: nil)
    }

    /// Completely destroys the hidden `WKWebView` so zero extra RAM is held
    /// when the developer option is turned off.
    func teardown() {
        cancel()
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        webView = nil
        pageLoaded = false
    }

    private func ensureWebView(in hostView: UIView) {
        if let webView {
            if webView.superview !== hostView {
                hostView.insertSubview(webView, at: 0)
            }
            return
        }
        onDiagnostic?("stage", "create_webview")
        let config = WKWebViewConfiguration()
        // Ephemeral data store avoids persistent cache/ServiceWorker SQLite writes
        // inside the memory-constrained keyboard extension container.
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(target: self), name: Self.handlerName)
        config.userContentController = controller

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.isUserInteractionEnabled = false
        wv.isAccessibilityElement = false
        wv.accessibilityElementsHidden = true
        wv.navigationDelegate = self
        wv.uiDelegate = self
        // Always place BEHIND SwiftUI's hosting view so WebKit can never intercept touches.
        hostView.insertSubview(wv, at: 0)
        webView = wv
        pageLoaded = false
        // Load with an HTTPS localhost baseURL so window.isSecureContext === true
        // and navigator.mediaDevices.getUserMedia is available without network I/O.
        wv.loadHTMLString(Self.captureHTML, baseURL: URL(string: "https://localhost/")!)
    }

    private func triggerJSStart() {
        pendingStart = false
        // Return a primitive (0) rather than the async function's Promise object;
        // WKWebView.evaluateJavaScript throws WKErrorJavaScriptResultTypeIsUnsupported
        // if an expression evaluates to a Promise.
        webView?.evaluateJavaScript("if (window.__voxtStart) { window.__voxtStart(); } 0;") { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.failCapture(error.localizedDescription)
                }
            }
        }
    }

    private func startStartupWatchdog() {
        startupWatchdog?.cancel()
        startupWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, !Task.isCancelled, !self.capturing else { return }
            self.failCapture("WebKit microphone did not start in time.")
        }
    }

    /// Guards against iOS WebKit silently attaching a dead/interrupted `AudioContext`
    /// where `getUserMedia` resolves (`started`) yet `onaudioprocess` delivers 0 frames.
    /// Auto-heals once by recreating the WebView/AudioContext before failing fast (~1.5s)
    /// so the user NEVER speaks 20 seconds into a dead microphone.
    private func startAudioFrameWatchdog() {
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, !Task.isCancelled, self.capturing, !self.receivedAudioFrames, self.accumulatedPCM.isEmpty else {
                return
            }
            if !self.hasAutoRetriedStart, let hostView = self.hostView {
                self.hasAutoRetriedStart = true
                self.capturing = false
                self.onDiagnostic?("stage", "watchdog_retry_no_frames")
                // Destroy and recreate the WebView cleanly in case WebContent audio thread wedged.
                if let wv = self.webView {
                    wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
                    wv.navigationDelegate = nil
                    wv.uiDelegate = nil
                    wv.removeFromSuperview()
                }
                self.webView = nil
                self.pageLoaded = false
                self.ensureWebView(in: hostView)
                self.pendingStart = true
                self.startStartupWatchdog()
            } else {
                self.failCapture("Microphone stream delivered no audio frames.")
            }
        }
    }

    private func failCapture(_ reason: String) {
        startupWatchdog?.cancel()
        startupWatchdog = nil
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = nil
        stopWatchdog?.cancel()
        stopWatchdog = nil
        pendingStart = false
        capturing = false
        receivedAudioFrames = false
        let failure = onFailure
        let audioCB = onAudio
        onLevel = nil
        onChunk = nil
        onInputDevice = nil
        onStarted = nil
        onFailure = nil
        onAudio = nil
        accumulatedPCM.removeAll(keepingCapacity: false)
        webView?.evaluateJavaScript("if (window.__voxtCancel) { window.__voxtCancel(); } 0;", completionHandler: nil)
        if let audioCB {
            audioCB(.failure(CaptureError.unavailable(reason)))
        } else {
            failure?(reason)
        }
    }

    private func finishAudio(_ result: Result<CapturedAudio, Error>) {
        audioFrameWatchdog?.cancel()
        audioFrameWatchdog = nil
        stopWatchdog?.cancel()
        stopWatchdog = nil
        capturing = false
        receivedAudioFrames = false
        let cb = onAudio
        onAudio = nil
        onLevel = nil
        onChunk = nil
        onInputDevice = nil
        onStarted = nil
        onFailure = nil
        cb?(result)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }
        switch type {
        case "started":
            capturing = true
            if firstFrameDelayMs < 0, let started = startRequestedAt {
                let d = started.duration(to: ContinuousClock.now)
                firstFrameDelayMs = Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
            }
            let micLabel = (dict["micLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ec = (dict["ec"] as? Bool).map(String.init) ?? "?"
            let ns = (dict["ns"] as? Bool).map(String.init) ?? "?"
            let rate = (dict["rate"] as? Int) ?? Int((dict["rate"] as? Double) ?? 0)
            let ctxReused = (dict["ctxReused"] as? Bool) ?? false
            onInputDevice?(micLabel.isEmpty ? nil : micLabel)
            onStarted?()
            onDiagnostic?("stage", "started_ms=\(firstFrameDelayMs) rate=\(rate) ctxReused=\(ctxReused) mic=\(micLabel.isEmpty ? "unknown" : micLabel) ec=\(ec) ns=\(ns)")
            startupWatchdog?.cancel()
            startupWatchdog = nil
            startAudioFrameWatchdog()
        case "level":
            receivedAudioFrames = true
            audioFrameWatchdog?.cancel()
            audioFrameWatchdog = nil
            if let raw = dict["value"] as? Double {
                onLevel?(Float(max(0, min(1, raw))))
            }
        case "chunk":
            if capturing,
               let b64 = dict["pcmBase64"] as? String,
               !b64.isEmpty,
               let pcm = Data(base64Encoded: b64),
               !pcm.isEmpty {
                receivedAudioFrames = true
                audioFrameWatchdog?.cancel()
                audioFrameWatchdog = nil
                accumulatedPCM.append(pcm)
                onChunk?(pcm)
            }
        case "audio":
            let b64 = (dict["pcmBase64"] as? String) ?? ""
            let trailingB64 = (dict["trailingPcmBase64"] as? String) ?? ""
            let duration = (dict["duration"] as? Double) ?? 0
            let decoded = b64.isEmpty ? nil : Data(base64Encoded: b64)
            let finalPCM: Data?
            if duration >= 0.3, let decoded, decoded.count >= 9600 {
                finalPCM = decoded
            } else if accumulatedPCM.count >= 9600 {
                // Safety net: recover mirrored PCM if JS stop payload was truncated/empty.
                finalPCM = accumulatedPCM
            } else {
                finalPCM = nil
            }
            guard let pcm = finalPCM else {
                finishAudio(.failure(CaptureError.emptyAudio))
                return
            }
            let trailing = trailingB64.isEmpty ? Data() : (Data(base64Encoded: trailingB64) ?? Data())
            finishAudio(.success(CapturedAudio(fullPCM: pcm, trailingPCM: trailing)))
        case "error":
            let reason = (dict["message"] as? String) ?? "WebKit capture failed"
            failCapture(reason)
        default:
            break
        }
    }

    private static let captureHTML = """
    <!doctype html>
    <html>
    <head><meta charset="utf-8"></head>
    <body>
    <script>
    (function() {
      const TARGET_RATE = 16000;
      const CHUNK_SAMPLES = 1280; // 80 ms @ 16 kHz for ultra-low-latency streaming (down from 250 ms)
      let stream = null;
      let ctx = null;
      let ctxInterrupted = false;
      let source = null;
      let processor = null;
      let chunks = [];
      let totalSamples = 0;
      let pendingStream = [];
      let pendingSamples = 0;
      let lastLevelAt = 0;

      function post(msg) {
        try { window.webkit.messageHandlers.voxtAudio.postMessage(msg); } catch (_) {}
      }

      function cleanupStreamOnly() {
        try { if (processor) { processor.disconnect(); processor.onaudioprocess = null; } } catch (_) {}
        try { if (source) source.disconnect(); } catch (_) {}
        try { if (stream) stream.getTracks().forEach(t => t.stop()); } catch (_) {}
        processor = null; source = null; stream = null;
      }

      function cleanup() {
        cleanupStreamOnly();
        try { if (ctx && ctx.state !== 'closed') ctx.close(); } catch (_) {}
        ctx = null;
        ctxInterrupted = false;
      }

      function makeFreshAudioContext() {
        try { if (ctx && ctx.state !== 'closed') ctx.close(); } catch (_) {}
        const AC = window.AudioContext || window.webkitAudioContext;
        ctx = new AC();
        ctxInterrupted = false;
        ctx.onstatechange = function() {
          if (ctx && (ctx.state === 'interrupted' || ctx.state === 'closed')) {
            ctxInterrupted = true;
          }
        };
        return ctx;
      }

      function downsample(input, inRate) {
        if (inRate === TARGET_RATE) {
          const out = new Int16Array(input.length);
          for (let i = 0; i < input.length; i++) {
            const s = Math.max(-1, Math.min(1, input[i]));
            out[i] = Math.round(s * 32767);
          }
          return out;
        }
        const ratio = inRate / TARGET_RATE;
        const outLen = Math.floor(input.length / ratio);
        const out = new Int16Array(outLen);
        let offset = 0;
        for (let i = 0; i < outLen; i++) {
          const next = Math.min(input.length, Math.round((i + 1) * ratio));
          let sum = 0, count = 0;
          for (let j = offset; j < next; j++) { sum += input[j]; count++; }
          const s = count > 0 ? Math.max(-1, Math.min(1, sum / count)) : 0;
          out[i] = Math.round(s * 32767);
          offset = next;
        }
        return out;
      }

      function int16ToBase64(chunks, total) {
        const bytes = new Uint8Array(total * 2);
        let pos = 0;
        for (const c of chunks) {
          const view = new Uint8Array(c.buffer, c.byteOffset, c.byteLength);
          bytes.set(view, pos);
          pos += view.byteLength;
        }
        let binary = '';
        const step = 0x8000;
        for (let i = 0; i < bytes.length; i += step) {
          binary += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
        }
        return btoa(binary);
      }

      window.__voxtStart = async function() {
        // Reuse an already-running AudioContext within the same foreground keyboard session
        // (~50 ms consecutive startup), while strictly discarding any non-running or
        // iOS-'interrupted' context and closing idle contexts on viewWillDisappear.
        cleanupStreamOnly();
        chunks = [];
        totalSamples = 0;
        pendingStream = [];
        pendingSamples = 0;
        lastLevelAt = 0;
        if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
          post({ type: 'error', message: 'getUserMedia unavailable in this WebKit context' });
          return;
        }
        try {
          const canReuseCtx = Boolean(ctx && ctx.state === 'running' && !ctxInterrupted);
          let resumePromise = Promise.resolve();
          if (!canReuseCtx) {
            makeFreshAudioContext();
            if (ctx.state !== 'running') {
              resumePromise = ctx.resume().catch(() => {});
            }
          }
          // Keep echoCancellation/noiseSuppression/autoGainControl FALSE in WKWebView:
          // enabling echoCancellation on iOS WebKit triggers a 2.0 s digital-zero mute,
          // a 1.8 kHz low-pass cutoff that destroys speech consonants, and ~1.5 s Bluetooth HFP lag.
          stream = await navigator.mediaDevices.getUserMedia({
            audio: {
              channelCount: 1,
              echoCancellation: false,
              noiseSuppression: false,
              autoGainControl: false
            },
            video: false
          });
          await resumePromise;
          if (!ctx || ctx.state !== 'running' || ctxInterrupted) {
            makeFreshAudioContext();
            if (ctx.state !== 'running') {
              await ctx.resume().catch(() => {});
            }
          }
          const track = stream.getAudioTracks && stream.getAudioTracks()[0];
          const micLabel = (track && track.label) ? String(track.label) : '';
          const trackSettings = (track && track.getSettings) ? (track.getSettings() || {}) : {};
          source = ctx.createMediaStreamSource(stream);
          processor = ctx.createScriptProcessor(1024, 1, 1);
          const inRate = ctx.sampleRate || 48000;
          processor.onaudioprocess = function(ev) {
            const data = ev.inputBuffer.getChannelData(0);
            const pcm = downsample(data, inRate);
            if (pcm.length > 0) {
              chunks.push(pcm);
              totalSamples += pcm.length;
              pendingStream.push(pcm);
              pendingSamples += pcm.length;
              if (pendingSamples >= CHUNK_SAMPLES) {
                const chunkB64 = int16ToBase64(pendingStream, pendingSamples);
                pendingStream = [];
                pendingSamples = 0;
                post({ type: 'chunk', pcmBase64: chunkB64 });
              }
            }
            const now = performance.now();
            if (now - lastLevelAt >= 65) {
              lastLevelAt = now;
              let sumSq = 0;
              for (let i = 0; i < data.length; i++) sumSq += data[i] * data[i];
              const rms = Math.sqrt(sumSq / Math.max(1, data.length));
              const db = 20 * Math.log10(Math.max(rms, 1e-6));
              const norm = Math.max(0, Math.min(1, (db + 50) / 50));
              post({ type: 'level', value: norm });
            }
          };
          source.connect(processor);
          processor.connect(ctx.destination);
          post({
            type: 'started',
            micLabel: micLabel,
            ec: trackSettings.echoCancellation,
            ns: trackSettings.noiseSuppression,
            rate: inRate,
            ctxReused: canReuseCtx
          });
        } catch (err) {
          cleanup();
          post({ type: 'error', message: (err && err.message) ? err.message : String(err) });
        }
      };

      window.__voxtStop = function() {
        const captured = chunks;
        const count = totalSamples;
        const trailing = pendingStream;
        const trailingCount = pendingSamples;
        chunks = [];
        totalSamples = 0;
        pendingStream = [];
        pendingSamples = 0;
        cleanupStreamOnly();
        const b64 = count > 0 ? int16ToBase64(captured, count) : '';
        const trailingB64 = trailingCount > 0 ? int16ToBase64(trailing, trailingCount) : '';
        post({ type: 'audio', pcmBase64: b64, trailingPcmBase64: trailingB64, duration: count / TARGET_RATE });
      };

      window.__voxtCancel = function() {
        chunks = [];
        totalSamples = 0;
        pendingStream = [];
        pendingSamples = 0;
        cleanupStreamOnly();
      };

      window.__voxtCloseContext = function() {
        cleanup();
      };
    })();
    </script>
    </body>
    </html>
    """
}

extension WebKitAudioCapture: WKNavigationDelegate, WKUIDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.pageLoaded = true
            self.onDiagnostic?("stage", "page_loaded pendingStart=\(self.pendingStart)")
            if self.pendingStart {
                self.triggerJSStart()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.onDiagnostic?("stage", "did_fail \(error.localizedDescription)")
            self.failCapture(error.localizedDescription)
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.pageLoaded = false
            self.onDiagnostic?("stage", "webcontent_terminated capturing=\(self.capturing)")
            if self.capturing || self.pendingStart {
                self.failCapture("WebKit audio process terminated.")
            } else {
                // Never auto-reload an idle WKWebView after Jetsam/termination:
                // unbounded respawn loops under keyboard memory pressure freeze the extension.
                self.teardown()
            }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }
}

/// Breaks the strong retain cycle between `WKUserContentController` and `WebKitAudioCapture`.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WebKitAudioCapture?

    init(target: WebKitAudioCapture) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor [weak target] in
            target?.handleScriptMessage(message)
        }
    }
}
