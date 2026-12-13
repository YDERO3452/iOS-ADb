import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// SwiftUI 的 .fileImporter 在同一个视图挂过多个 present 之后会失灵，
/// 这里直接用 UIDocumentPickerViewController，一次只占一个 sheet。
struct DocumentPicker: UIViewControllerRepresentable {
    var allowsMultiple: Bool = false
    var asCopy: Bool = true
    var contentTypes: [UTType] = [.item]
    var onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes,
                                                    asCopy: asCopy)
        picker.allowsMultipleSelection = allowsMultiple
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
    }
}
