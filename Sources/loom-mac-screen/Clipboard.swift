import AppKit
import Foundation

/// The Mac's clipboard, both ways, text only: what is copied here goes to the
/// viewers, and what a viewer sends becomes the Mac's, ready for its paste
/// key. The pasteboard has no notification, only a count that changes, so it
/// is looked at a few times a second while someone is watching.
final class Clipboard {
    private let queue = DispatchQueue(label: "clipboard")
    private var timer: DispatchSourceTimer?
    private var seen = 0
    private let onCopy: (String) -> Void
    /// More than this is not something to send down a screen's line.
    private let most = 512 << 10

    init(onCopy: @escaping (String) -> Void) {
        self.onCopy = onCopy
    }

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            // What is there already was copied before anyone watched.
            self.seen = NSPasteboard.general.changeCount
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.3, repeating: 0.3)
            t.setEventHandler { self.look() }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
        }
    }

    /// A viewer's text, onto the Mac's clipboard; not echoed back. Done
    /// before it returns: the paste key comes right behind.
    func set(_ text: String) {
        queue.sync {
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(text, forType: .string)
            self.seen = board.changeCount
        }
    }

    private func look() {
        let board = NSPasteboard.general
        guard board.changeCount != seen else { return }
        seen = board.changeCount
        guard let text = board.string(forType: .string), !text.isEmpty, text.utf8.count <= most else { return }
        onCopy(text)
    }
}
