import SwiftTerm
import SwiftUI
import UIKit

/// SwiftTerm's terminal view, connected to a `TerminalSession`.
struct TerminalPane: UIViewRepresentable {
    let session: TerminalSession

    func makeUIView(context: Context) -> TerminalView {
        // A steady cursor: a blinking one keeps an animation running all the time.
        let options = TerminalOptions(cursorStyle: .steadyBlock, scrollback: 5000)
        let view = ReadableTerminalView(frame: .zero, font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular), options: options)
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = .systemBackground
        view.nativeForegroundColor = .label
        session.attach(view)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {}

    static func dismantleUIView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.session.detach(view)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let session: TerminalSession

        init(session: TerminalSession) {
            self.session = session
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { session.send(data) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { session.resize(cols: newCols, rows: newRows) }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) { UIApplication.shared.open(url) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func bell(source: TerminalView) {}
        func clipboardRead(source: TerminalView) -> Data? { UIPasteboard.general.string.map { Data($0.utf8) } }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// A terminal view whose accessibility value is the text on screen (for VoiceOver and UI tests).
final class ReadableTerminalView: TerminalView {
    override var accessibilityValue: String? {
        get {
            let terminal = getTerminal()
            return (0..<terminal.rows)
                .compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {}
    }
}

/// The terminal with a bar showing the folder and a Restart button once the shell has exited.
struct TerminalScreen: View {
    let session: TerminalSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(.secondary)
                Text(session.directory)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                LinuxPortsButton(container: session.container)
                switch session.state {
                case .exited, .failed:
                    Button("Restart", systemImage: "arrow.clockwise") { session.restart() }
                        .font(.caption)
                case .starting:
                    ProgressView().controlSize(.small)
                case .running:
                    EmptyView()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
            TerminalPane(session: session)
                .accessibilityLabel("Terminal")
        }
    }
}
