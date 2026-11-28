import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokTerminalQueryState

struct GrokTerminalQueryState {
    var answeredCursorPosition = false
    var answeredXtermVersion = false
    var answeredPrimaryAttributes = false
    var answeredSecondaryAttributes = false
}

