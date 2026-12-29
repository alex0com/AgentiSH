import AgentLinux
import Foundation
import Observation
import SwiftTerm
import UIKit

/// A project's terminal: root's login shell in the project's Linux, started in the project folder.
/// While Linux sets up or boots, the terminal shows its output. The shell and its scrollback live as
/// long as the app, so leaving and reopening the pane keeps everything.
@MainActor
@Observable
final class TerminalSession {
    enum State: Equatable {
        case starting
        case running
        case exited(Int32)
        case failed(String)
    }

    private(set) var state: State = .starting
    /// The folder the shell starts in (a path in the project's Linux).
    let directory: String
    let container: LinuxContainer

    @ObservationIgnored private var pty: ContainerTerminal?
    @ObservationIgnored private weak var view: TerminalView?
    /// Output kept for when the pane is created again.
    @ObservationIgnored private var scrollback = Data()
    @ObservationIgnored private var size = (cols: 80, rows: 24)
    private static let scrollbackLimit = 512 << 10

    init(container: LinuxContainer, directory: String) {
        self.container = container
        self.directory = directory
    }

    /// Hangs up the shell (when the project is removed).
    func close() {
        pty?.close()
        pty = nil
    }

    /// Connects a terminal view: replays the output so far, and starts the shell the first time.
    func attach(_ view: TerminalView) {
        self.view = view
        if !scrollback.isEmpty { view.feed(byteArray: ArraySlice(scrollback)) }
        if pty == nil { start() }
    }

    func detach(_ view: TerminalView) {
        if self.view === view { self.view = nil }
    }

    func send(_ bytes: ArraySlice<UInt8>) {
        pty?.write(Data(bytes))
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        size = (cols, rows)
        pty?.resize(cols: cols, rows: rows)
    }

    /// Ends the shell (if it still runs) and starts a new one.
    func restart() {
        pty?.close()
        pty = nil
        scrollback = Data()
        view?.getTerminal().resetToInitialState()
        view?.setNeedsDisplay()
        start()
    }

    private func start() {
        let session = ContainerTerminal(container: container)
        pty = session
        state = .starting
        session.onOutput = { [weak self] data in
            // Output arrives on background tasks; the main queue keeps it in order.
            DispatchQueue.main.async { self?.received(data) }
        }
        session.onExit = { [weak self] code in
            DispatchQueue.main.async {
                guard let self, self.pty === session else { return }
                self.state = .exited(code)
                self.received(Data("\r\n[shell exited with status \(code)]\r\n".utf8))
            }
        }
        let size = self.size
        let directory = self.directory
        let console = followConsole(until: session)
        Task {
            do {
                try await session.start(directory: directory, cols: size.cols, rows: size.rows)
                console.cancel()
                if pty === session { state = .running }
            } catch {
                console.cancel()
                state = .failed(error.localizedDescription)
                received(Data("\r\nCouldn't start the shell: \(error.localizedDescription)\r\n".utf8))
            }
        }
    }

    /// Shows Linux's setup and boot output while the shell waits for it.
    private func followConsole(until session: ContainerTerminal) -> Task<Void, Never> {
        guard !container.isRunning else { return Task {} }
        received(Data("Starting \(container.displayName)…\r\n".utf8))
        let console = container.console
        var shown = console.appendedCount
        return Task { [weak self] in
            while !Task.isCancelled {
                let chunk = console.output(after: shown)
                if !chunk.isEmpty {
                    shown = console.appendedCount
                    guard let self, self.pty === session else { return }
                    self.received(chunk)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func received(_ data: Data) {
        scrollback.append(data)
        if scrollback.count > Self.scrollbackLimit {
            scrollback.removeFirst(scrollback.count - Self.scrollbackLimit / 2)
        }
        view?.feed(byteArray: ArraySlice(data))
    }
}
