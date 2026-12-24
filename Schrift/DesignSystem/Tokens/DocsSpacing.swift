import CoreGraphics
import UIKit

enum DocsSpacing {
    // Design scale (4px base unit)
    static let space4xs: CGFloat = 2
    static let space3xs: CGFloat = 4
    static let space2xs: CGFloat = 6
    static let spaceXS: CGFloat = 8
    static let spaceSM: CGFloat = 12
    static let spaceBase: CGFloat = 16
    static let spaceMD: CGFloat = 24
    static let spaceLG: CGFloat = 32
    static let spaceXL: CGFloat = 40
    static let space2XL: CGFloat = 48
    static let space3XL: CGFloat = 56
    static let space4XL: CGFloat = 64
    static let space5XL: CGFloat = 72

    // iOS layout constants. The bar heights that used to live here went with the
    // chrome that needed them: the app draws no bars of its own now, and the
    // system's own metrics are not ours to hardcode — `tabBarHeight = 49` was
    // the opaque pre-iOS-26 bar, nothing like the floating capsule shipped today.
    static let rowMinHeight: CGFloat = 44
    static let gutter: CGFloat = 16
    static let gutterGrouped: CGFloat = 20

    /// Height of the app's own controls (buttons, icon buttons, text and search fields): the Mac
    /// regular size there, the touch floor elsewhere. Rows keep `rowMinHeight` on every platform.
    static let controlHeight = controlHeight(mac: DocsPlatform.isMac)
    static func controlHeight(mac: Bool) -> CGFloat { mac ? 32 : rowMinHeight }

    /// Widest a settings column (Profile, Account, Attachments, Connect) grows, gutters included: a
    /// wide window or iPad detail column centres it (`chromeColumn`) rather than pushing each
    /// row's value ~1000pt from its label.
    static let settingsColumnMaxWidth: CGFloat = 640

    /// The Mac's reading column: an open document's text is at most this wide, centred in the
    /// detail, and its title and subpages line up with it.
    static let readingColumnWidth: CGFloat = 720

    /// What the editor adds each side of its usual `spaceBase` text inset to centre the reading
    /// column in a `width`-wide view. Zero off the Mac and wherever the column does not fit.
    static func readingColumnMargin(width: CGFloat, mac: Bool = DocsPlatform.isMac) -> CGFloat {
        guard mac else { return 0 }
        return max(0, (width - readingColumnWidth) / 2 - spaceBase)
    }
}

enum DocsPlatform {
    #if targetEnvironment(macCatalyst)
        static let isMac = true
    #else
        static let isMac = false
    #endif

    /// A keyboard is usual here and Return has nothing to uncover: the Mac and the iPad.
    @MainActor static var returnActs: Bool { isMac || UIDevice.current.userInterfaceIdiom == .pad }
}
