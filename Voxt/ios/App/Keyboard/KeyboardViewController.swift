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

    override func loadView() {
        inputView = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lastFullAccess = hasFullAccess
        let input = ProxyInput(controller: self)
        let channel = hasFullAccess ? DictationChannel.shared() : nil
        let model = KeyboardModel(channel: channel, input: input, openApp: { [weak self] in self?.openApp($0) })
        self.model = model

        let host = UIHostingController(rootView: makeRootView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)

        let height = view.heightAnchor.constraint(equalToConstant: 274)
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
        refreshHostView()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        model?.disappear()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        model?.fieldChanged()
        refreshHostView()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        model?.fieldChanged()
    }

    private func refreshHostView() {
        if hasFullAccess != lastFullAccess, let oldModel = model {
            lastFullAccess = hasFullAccess
            oldModel.disappear()
            let input = ProxyInput(controller: self)
            let channel = hasFullAccess ? DictationChannel.shared() : nil
            model = KeyboardModel(channel: channel, input: input, openApp: { [weak self] in self?.openApp($0) })
        }
        guard let model else { return }
        hostingController?.rootView = makeRootView(model: model)
    }

    private func makeRootView(model: KeyboardModel) -> KeyboardView {
        let returnKey = resolvedReturnKey()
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
    private weak var controller: UIInputViewController?

    init(controller: UIInputViewController) {
        self.controller = controller
    }

    private var proxy: UITextDocumentProxy? { controller?.textDocumentProxy }

    var documentIdentifier: UUID? { proxy?.documentIdentifier }
    var documentContextBeforeInput: String? { proxy?.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy?.documentContextAfterInput }
    var selectedText: String? { proxy?.selectedText }

    func insertText(_ text: String) {
        proxy?.insertText(text)
    }

    func deleteBackward() {
        proxy?.deleteBackward()
    }
}
