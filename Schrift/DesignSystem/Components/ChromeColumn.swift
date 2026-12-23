import SwiftUI

extension View {
    /// A chrome screen's content column: no wider than `DocsSpacing.settingsColumnMaxWidth`, and
    /// centred by the `.frame(maxWidth: .infinity)` the screen puts outside it. On a wide window
    /// or an iPad detail column, Profile, Account, Attachments and Connect would otherwise push a
    /// row's value a thousand points away from its label.
    func chromeColumn() -> some View {
        frame(maxWidth: DocsSpacing.settingsColumnMaxWidth)
    }
}
