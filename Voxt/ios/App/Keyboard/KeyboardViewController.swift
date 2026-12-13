import SwiftUI
import UIKit
import VoxtBridge
import VoxtKeyboard

/// Custom `UIInputView` enabling native iOS keyboard click sounds (`UIDevice.current.playInputClick()`).
private final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// The Voxt keyboard extension: VoxtKeyboard's view over the other app's
/// text field. Supports native long-press globe switching (`handleInputModeList`),
/// contextual return-key labels, system key clicks, and clean lifecycle teardown.
final class KeyboardViewController: UIInputViewController {
    private var model: KeyboardModel?
    private var hostingController: UIHostingController<KeyboardView>?
    private var lastFullAccess = false
    private var lastReturnKeyTitle: String?
    private var lastReturnKeyProminent = false
    fileprivate private(set) var isKeyboardVisible = false

    override func loadView() {
        inputView = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
        hasDictationKey = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lastFullAccess = hasFullAccess
        let input = ProxyInput(controller: self)
        let channel = hasFullAccess ? DictationChannel.shared() : nil
        let backend = hasFullAccess ? KeyboardDirectPipeline(channel: channel, hostView: view) : nil
        let model = KeyboardModel(
            channel: channel,
            input: input,
            openApp: { [weak self] in self?.openApp($0) },
            inKeyboardBackend: backend
        )
        self.model = model

        let returnKey = resolvedReturnKey()
        lastReturnKeyTitle = returnKey.title
        lastReturnKeyProminent = returnKey.prominent
        let host = UIHostingController(rootView: makeRootView(model: model, returnKey: returnKey))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)

        let keyboardHeight: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 284 : 248
        let height = view.heightAnchor.constraint(equalToConstant: keyboardHeight)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            height,
        ])
        host.didMove(toParent: self)
        hostingController = host
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isKeyboardVisible = true
        hasDictationKey = true
        refreshHostView(force: false)
        // Always re-attach observers and polling on every viewWillAppear:
        // iOS reuses the UIHostingController across keyboard show/hide cycles,
        // so SwiftUI's .onAppear does not fire again after the first presentation.
        model?.appear()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isKeyboardVisible = true
        hasDictationKey = true
        // Re-run appear() once view.window is guaranteed non-nil so any result
        // that arrived before or during viewWillAppear inserts immediately.
        model?.appear()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isKeyboardVisible = false
        model?.disappear()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        guard isKeyboardVisible, viewIfLoaded?.window != nil else { return }
        model?.fieldChanged()
        refreshHostView(force: false)
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        guard isKeyboardVisible, viewIfLoaded?.window != nil else { return }
        model?.fieldChanged()
    }

    private func refreshHostView(force: Bool) {
        var modelReplaced = false
        if hasFullAccess != lastFullAccess, let oldModel = model {
            lastFullAccess = hasFullAccess
            oldModel.disappear()
            let input = ProxyInput(controller: self)
            let channel = hasFullAccess ? DictationChannel.shared() : nil
            let backend = hasFullAccess ? KeyboardDirectPipeline(channel: channel, hostView: view) : nil
            model = KeyboardModel(
                channel: channel,
                input: input,
                openApp: { [weak self] in self?.openApp($0) },
                inKeyboardBackend: backend
            )
            modelReplaced = true
        }
        guard let model else { return }
        let returnKey = resolvedReturnKey()
        guard force || modelReplaced || returnKey.title != lastReturnKeyTitle || returnKey.prominent != lastReturnKeyProminent else {
            return
        }
        lastReturnKeyTitle = returnKey.title
        lastReturnKeyProminent = returnKey.prominent
        hostingController?.rootView = makeRootView(model: model, returnKey: returnKey)
    }

    private func makeRootView(model: KeyboardModel, returnKey: (title: String?, prominent: Bool)) -> KeyboardView {
        return KeyboardView(
            model: model,
            showsNextKeyboard: needsInputModeSwitchKey,
            nextKeyboard: { [weak self] in self?.advanceToNextInputMode() },
            returnKeyTitle: returnKey.title,
            returnKeyProminent: returnKey.prominent,
            makeNextKeyboardButton: { [weak self] in
                let button = UIButton(type: .system)
                if let self {
                    button.addTarget(self, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
                }
                return button
            }
        )
    }

    private func resolvedReturnKey() -> (title: String?, prominent: Bool) {
        let chinese = AppLocalization.isChinese(model?.language ?? "")
        switch textDocumentProxy.returnKeyType {
        case .send:
            return (chinese ? "发送" : "Send", true)
        case .search:
            return (chinese ? "搜索" : "Search", true)
        case .go:
            return (chinese ? "前往" : "Go", true)
        case .done:
            return (chinese ? "完成" : "Done", true)
        case .next:
            return (chinese ? "下一项" : "Next", false)
        default:
            return (nil, false)
        }
    }

    /// Opens the Voxt app from the keyboard extension.
    private func openApp(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}

/// Dynamic proxy adapter that always reads the controller's live `textDocumentProxy`.
@MainActor
private final class ProxyInput: TextInput {
    private weak var controller: KeyboardViewController?

    init(controller: KeyboardViewController) {
        self.controller = controller
    }

    private var proxy: UITextDocumentProxy? {
        guard let controller, controller.isKeyboardVisible, controller.viewIfLoaded?.window != nil else {
            return nil
        }
        return controller.textDocumentProxy
    }

    var isReadyForInput: Bool { proxy != nil }
    var documentIdentifier: UUID? { proxy?.documentIdentifier }
    var documentContextBeforeInput: String? { proxy?.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy?.documentContextAfterInput }
    var selectedText: String? { proxy?.selectedText }

    func insertText(_ text: String) {
        guard let proxy, !text.isEmpty else { return }
        let chunkLimit = 120
        guard text.count > 160 else {
            proxy.insertText(text)
            return
        }
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: chunkLimit, limitedBy: text.endIndex) ?? text.endIndex
            proxy.insertText(String(text[start..<end]))
            start = end
        }
    }

    func deleteBackward() {
        proxy?.deleteBackward()
    }
}
