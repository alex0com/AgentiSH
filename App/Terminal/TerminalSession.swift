import Foundation
import ISHKit
import Observation
import SwiftTerm
import UIKit

/// A project's terminal: a login shell in iSH, started in the project folder. The shell and its
/// scrollback live as long as the app, so leaving and reopening the pane keeps everything.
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
    /// The folder the shell starts in (a path inside iSH).
    let directory: String

    @ObservationIgnored private var pty: ISHPtySession?
    @ObservationIgnored private weak var view: TerminalView?
    /// Output kept for when the pane is created again.
    @ObservationIgnored private var scrollback = Data()
    @ObservationIgnored private var size = (cols: 80, rows: 24)
    private static let scrollbackLimit = 512 << 10

    init(directory: String) {
        self.directory = directory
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
        let session = ISHPtySession()
        pty = session
        state = .starting
        session.onOutput = { [weak self] data in
            // Output arrives on kernel threads; the main queue keeps it in order.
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
        Task {
            do {
                try await session.start(directory: directory, cols: size.cols, rows: size.rows)
                if pty === session { state = .running }
            } catch {
                state = .failed(error.localizedDescription)
                received(Data("\r\nCouldn't start the shell: \(error.localizedDescription)\r\n".utf8))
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
