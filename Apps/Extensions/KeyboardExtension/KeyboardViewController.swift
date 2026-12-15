import ClipNestCore
import SwiftUI
import UIKit

/// Custom Keyboard Extension skeleton.
/// Wire into an App Extension target with App Group `group.com.clipnest.shared`
/// and `RequestsOpenAccess = YES` in the extension Info.plist.
final class KeyboardViewController: UIInputViewController {
    private let store = FileClipStore()
    private var hostingController: UIHostingController<KeyboardRootView>?

    override func viewDidLoad() {
        super.viewDidLoad()

        let rootView = KeyboardRootView(
            store: store,
            onInsertText: { [weak self] text in
                self?.textDocumentProxy.insertText(text)
            },
            onNextKeyboard: { [weak self] in
                self?.advanceToNextInputMode()
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
            }
        )

        let host = UIHostingController(rootView: rootView)
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.heightAnchor.constraint(equalToConstant: 260),
        ])
        host.didMove(toParent: self)
        hostingController = host
    }
}

private struct KeyboardRootView: View {
    let store: FileClipStore
    let onInsertText: (String) -> Void
    let onNextKeyboard: () -> Void
    let onDeleteBackward: () -> Void

    @State private var items: [ClipItem] = []

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button(action: onNextKeyboard) {
                    Image(systemName: "globe")
                }
                Text("剪存键盘")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onDeleteBackward) {
                    Image(systemName: "delete.left")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(items) { item in
                        if let text = item.text {
                            Button {
                                onInsertText(text)
                            } label: {
                                Text(item.displayPreview)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .task {
            items = (try? await store.list(limit: 30, query: nil, pinnedOnly: false)) ?? []
        }
    }
}
