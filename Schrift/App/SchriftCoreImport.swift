// The UI-free core lives in the SchriftCore package; re-exporting it here lets every
// app file use it without a per-file import (the test hosts compile this file too).
@_exported import SchriftCore

// SwiftUI (iOS 27 SDK) declares its own `Document`, which would make the unqualified name
// ambiguous with SchriftCore's; a module-level alias wins over both imports.
typealias Document = SchriftCore.Document
