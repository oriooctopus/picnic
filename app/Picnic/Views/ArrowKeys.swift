import SwiftUI
import UIKit

/// Arrow-key commands shared by the two swipeable screens (the deck card and
/// Compare). The demo is used in a desktop browser through a hosted simulator,
/// where pressing an arrow is far more natural than dragging with a mouse.
enum ArrowKeys {
    static func commands(_ inputs: [String], action: Selector) -> [UIKeyCommand] {
        inputs.map { input in
            let command = UIKeyCommand(input: input, modifierFlags: [], action: action)
            // Load-bearing: since iOS 15 the system keeps arrow keys for scrolling
            // and focus movement, and the command never fires without this.
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }
}

/// Invisible view that turns arrow keys into closures, for SwiftUI screens with
/// no UIKit view of their own to take the keyboard. UIKit only offers key
/// commands to the first responder chain, hence the becomeFirstResponder.
struct ArrowKeyCatcher: UIViewRepresentable {
    /// Keyed by `UIKeyCommand.inputLeftArrow` and friends.
    let actions: [String: () -> Void]

    func makeUIView(context: Context) -> CatcherView { CatcherView() }
    func updateUIView(_ view: CatcherView, context: Context) { view.actions = actions }

    final class CatcherView: UIView {
        var actions: [String: () -> Void] = [:]

        override var canBecomeFirstResponder: Bool { true }
        override var keyCommands: [UIKeyCommand]? {
            ArrowKeys.commands(Array(actions.keys), action: #selector(handleArrow))
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }

        @objc private func handleArrow(_ command: UIKeyCommand) {
            if let input = command.input { actions[input]?() }
        }
    }
}
