import SwiftUI
import UIKit

/// 会话底部的远程键盘条：修饰键 + 常用特殊键。
struct RemoteKeyBar: View {
    @Binding var modifiers: RemoteModifiers
    let commandTitle: String
    let isConnected: Bool
    let onKey: (RemoteSpecialKey) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                modifierChip("Ctrl", .control)
                modifierChip("Alt", .option)
                modifierChip("Shift", .shift)
                modifierChip(commandTitle, .command)
                Rectangle()
                    .fill(Color.md3OutlineVariant)
                    .frame(width: 1, height: 22)
                    .padding(.horizontal, 2)
                    .accessibilityHidden(true)
                ForEach(RemoteSpecialKey.allCases) { key in
                    Button {
                        onKey(key)
                    } label: {
                        Text(key.title)
                            .font(MDType.label)
                            .foregroundStyle(Color.md3OnSurface)
                            .padding(.horizontal, 9)
                            .frame(minWidth: 34, minHeight: 32)
                            .background(RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)
                                .fill(Color.md3ContainerHigh))
                    }
                    .buttonStyle(MDStateLayerStyle(
                        stateLayer: Color.md3Primary,
                        shape: RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)))
                    .accessibilityLabel("发送 \(key.title)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
        .disabled(!isConnected)
        .opacity(isConnected ? 1 : 0.4)
    }

    private func modifierChip(_ title: String, _ bit: RemoteModifiers) -> some View {
        MDChip(title: title, selected: modifiers.contains(bit)) {
            if modifiers.contains(bit) {
                modifiers.remove(bit)
            } else {
                modifiers.insert(bit)
            }
        }
    }
}

/// 透明的输入捕获框：弹出系统键盘后把输入转发给远程主机，不在本机累积文字。
struct RemoteKeyboardField: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onSpecialKey: (RemoteSpecialKey) -> Void
    let onBackspace: () -> Void
    let onReturn: () -> Void

    func makeUIView(context: Context) -> RemoteKeyboardFieldControl {
        let field = RemoteKeyboardFieldControl()
        field.configure()
        return field
    }

    func updateUIView(_ uiView: RemoteKeyboardFieldControl, context: Context) {
        uiView.onText = onText
        uiView.onSpecialKey = onSpecialKey
        uiView.onBackspace = onBackspace
        uiView.onReturn = onReturn
        let binding = $isActive
        uiView.onEndEditing = {
            if binding.wrappedValue {
                binding.wrappedValue = false
            }
        }

        if isActive {
            if !uiView.isFirstResponder {
                DispatchQueue.main.async { [weak uiView] in
                    guard let uiView, uiView.window != nil, !uiView.isFirstResponder else { return }
                    _ = uiView.becomeFirstResponder()
                }
            }
        } else if uiView.isFirstResponder {
            _ = uiView.resignFirstResponder()
        }
    }
}

final class RemoteKeyboardFieldControl: UITextField, UITextFieldDelegate {
    var onText: ((String) -> Void)?
    var onSpecialKey: ((RemoteSpecialKey) -> Void)?
    var onBackspace: (() -> Void)?
    var onReturn: (() -> Void)?
    var onEndEditing: (() -> Void)?

    func configure() {
        delegate = self
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        returnKeyType = .default
        textColor = .clear
        tintColor = .clear
        backgroundColor = .clear
        text = ""
        isAccessibilityElement = false
    }

    override func insertText(_ text: String) {
        if text == "\n" || text == "\r" {
            onReturn?()
        } else if !text.isEmpty {
            onText?(text)
        }
        self.text = ""
    }

    override func deleteBackward() {
        onBackspace?()
        self.text = ""
    }

    override func paste(_ sender: Any?) {
        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
            onText?(pasted)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:))
    }

    override var keyCommands: [UIKeyCommand]? {
        let inputs: [String] = [
            UIKeyCommand.inputUpArrow,
            UIKeyCommand.inputDownArrow,
            UIKeyCommand.inputLeftArrow,
            UIKeyCommand.inputRightArrow,
            UIKeyCommand.inputEscape,
            UIKeyCommand.inputPageUp,
            UIKeyCommand.inputPageDown,
            UIKeyCommand.inputHome,
            UIKeyCommand.inputEnd,
            "\t",
        ]
        return inputs.map { input in
            UIKeyCommand(input: input, modifierFlags: [], action: #selector(handleKeyCommand(_:)))
        }
    }

    @objc private func handleKeyCommand(_ command: UIKeyCommand) {
        guard let input = command.input else { return }
        switch input {
        case UIKeyCommand.inputUpArrow:
            onSpecialKey?(.up)
        case UIKeyCommand.inputDownArrow:
            onSpecialKey?(.down)
        case UIKeyCommand.inputLeftArrow:
            onSpecialKey?(.left)
        case UIKeyCommand.inputRightArrow:
            onSpecialKey?(.right)
        case UIKeyCommand.inputEscape:
            onSpecialKey?(.escape)
        case UIKeyCommand.inputPageUp:
            onSpecialKey?(.pageUp)
        case UIKeyCommand.inputPageDown:
            onSpecialKey?(.pageDown)
        case UIKeyCommand.inputHome:
            onSpecialKey?(.home)
        case UIKeyCommand.inputEnd:
            onSpecialKey?(.end)
        case "\t":
            onSpecialKey?(.tab)
        default:
            break
        }
    }

    @objc func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onReturn?()
        return false
    }

    @objc func textFieldDidEndEditing(_ textField: UITextField) {
        onEndEditing?()
    }
}
