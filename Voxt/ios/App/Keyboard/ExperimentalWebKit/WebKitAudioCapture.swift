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
    private var webView: WKWebView?
    private var pageLoaded = false
    private var pendingStart = false
    private var capturing = false
    private var startupWatchdog: Task<Void, Never>?
    private var stopWatchdog: Task<Void, Never>?
    private var onLevel: (@MainActor (Float) -> Void)?
    private var onChunk: (@MainActor (Data) -> Void)?
    private var onFailure: (@MainActor (String) -> Void)?
    private var onAudio: (@MainActor (Result<CapturedAudio, Error>) -> Void)?
    /// Native Swift mirror of every 250 ms PCM16 chunk already received from WebKit so
    /// keyboard dismiss / WebKit suspension never loses captured audio.
    private var accumulatedPCM = Data()

    var currentCapturedPCM: Data { accumulatedPCM }

    private static let handlerName = "voxtAudio"

    init(hostView: UIView?) {
        self.hostView = hostView
        super.init()
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onChunk: (@MainActor (Data) -> Void)? = nil,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard let hostView else { return false }
        self.onLevel = onLevel
        self.onChunk = onChunk
        self.onFailure = onFailure
        self.onAudio = nil
        accumulatedPCM.removeAll(keepingCapacity: true)
        capturing = false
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
        pendingStart = false
        self.onAudio = onAudio
        guard let webView, pageLoaded else {
            finishAudio(.failure(CaptureError.emptyAudio))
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
        stopWatchdog?.cancel()
        stopWatchdog = nil
        pendingStart = false
        capturing = false
        onLevel = nil
        onChunk = nil
        onFailure = nil
        onAudio = nil
        accumulatedPCM.removeAll(keepingCapacity: false)
        webView?.evaluateJavaScript("if (window.__voxtCancel) { window.__voxtCancel(); } 0;", completionHandler: nil)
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
            if webView.superview == nil {
                hostView.addSubview(webView)
            }
            return
        }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(target: self), name: Self.handlerName)
        config.userContentController = controller

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        hostView.addSubview(wv)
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

    private func failCapture(_ reason: String) {
        startupWatchdog?.cancel()
        startupWatchdog = nil
        stopWatchdog?.cancel()
        stopWatchdog = nil
        pendingStart = false
        capturing = false
        let failure = onFailure
        let audioCB = onAudio
        onLevel = nil
        onChunk = nil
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
        stopWatchdog?.cancel()
        stopWatchdog = nil
        capturing = false
        let cb = onAudio
        onAudio = nil
        onLevel = nil
        onChunk = nil
        onFailure = nil
        cb?(result)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }
        switch type {
        case "started":
            capturing = true
            startupWatchdog?.cancel()
            startupWatchdog = nil
        case "level":
            if let raw = dict["value"] as? Double {
                onLevel?(Float(max(0, min(1, raw))))
            }
        case "chunk":
            if capturing,
               let b64 = dict["pcmBase64"] as? String,
               !b64.isEmpty,
               let pcm = Data(base64Encoded: b64),
               !pcm.isEmpty {
                accumulatedPCM.append(pcm)
                onChunk?(pcm)
            }
        case "audio":
            let b64 = (dict["pcmBase64"] as? String) ?? ""
            let trailingB64 = (dict["trailingPcmBase64"] as? String) ?? ""
            let duration = (dict["duration"] as? Double) ?? 0
            guard duration >= 0.3, let pcm = Data(base64Encoded: b64), pcm.count >= 9600 else {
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
      const CHUNK_SAMPLES = 4000; // 250 ms @ 16 kHz for live streaming
      let stream = null;
      let ctx = null;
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

      function cleanup() {
        try { if (processor) { processor.disconnect(); processor.onaudioprocess = null; } } catch (_) {}
        try { if (source) source.disconnect(); } catch (_) {}
        try { if (stream) stream.getTracks().forEach(t => t.stop()); } catch (_) {}
        try { if (ctx && ctx.state !== 'closed') ctx.close(); } catch (_) {}
        processor = null; source = null; stream = null; ctx = null;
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
        cleanup();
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
          stream = await navigator.mediaDevices.getUserMedia({
            audio: {
              channelCount: 1,
              echoCancellation: false,
              noiseSuppression: false,
              autoGainControl: true
            },
            video: false
          });
          const AC = window.AudioContext || window.webkitAudioContext;
          ctx = new AC();
          if (ctx.state === 'suspended') { await ctx.resume(); }
          source = ctx.createMediaStreamSource(stream);
          processor = ctx.createScriptProcessor(2048, 1, 1);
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
          post({ type: 'started' });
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
        cleanup();
        const b64 = count > 0 ? int16ToBase64(captured, count) : '';
        const trailingB64 = trailingCount > 0 ? int16ToBase64(trailing, trailingCount) : '';
        post({ type: 'audio', pcmBase64: b64, trailingPcmBase64: trailingB64, duration: count / TARGET_RATE });
      };

      window.__voxtCancel = function() {
        chunks = [];
        totalSamples = 0;
        pendingStream = [];
        pendingSamples = 0;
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
            if self.pendingStart {
                self.triggerJSStart()
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.failCapture(error.localizedDescription)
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
