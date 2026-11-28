import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseTerminalQueryState

struct MuseTerminalQueryState {
    var answeredCursorPosition = false
    var answeredPrimaryAttributes = false
    var answeredSecondaryAttributes = false
    var answeredXtermVersion = false
    var answeredKittyKeyboard = false
    var answeredBackgroundColor = false
}


// MARK: - respondToMuseTerminalQueries

/// The TUI blocks its first paint until these capability queries are answered.

#if os(macOS)


func respondToMuseTerminalQueries(
    in rawText: String,
    masterFD: Int32,
    state: inout MuseTerminalQueryState
) {
    if !state.answeredCursorPosition, rawText.contains("\u{001B}[6n") {
        writeMusePTYString("\u{001B}[45;130R", to: masterFD)
        state.answeredCursorPosition = true
    }
    if !state.answeredXtermVersion,
       rawText.contains("\u{001B}[>q") || rawText.contains("\u{001B}[>0q") {
        writeMusePTYString("\u{001B}P>|LimitCounter 1.0\u{001B}\\", to: masterFD)
        state.answeredXtermVersion = true
    }
    if !state.answeredSecondaryAttributes, rawText.contains("\u{001B}[>c") {
        writeMusePTYString("\u{001B}[>41;351;0c", to: masterFD)
        state.answeredSecondaryAttributes = true
    }
    if !state.answeredPrimaryAttributes, rawText.contains("\u{001B}[c") {
        writeMusePTYString("\u{001B}[?62;1;2;6;9;15;22c", to: masterFD)
        state.answeredPrimaryAttributes = true
    }
    if !state.answeredKittyKeyboard, rawText.contains("\u{001B}[?u") {
        writeMusePTYString("\u{001B}[?0u", to: masterFD)
        state.answeredKittyKeyboard = true
    }
    if !state.answeredBackgroundColor, rawText.contains("\u{001B}]11;?") {
        writeMusePTYString("\u{001B}]11;rgb:1e1e/1e1e/1e1e\u{001B}\\", to: masterFD)
        state.answeredBackgroundColor = true
    }
}

#endif


// MARK: - writeMusePTYString

func writeMusePTYString(_ string: String, to fd: Int32) {
    let bytes = Array(string.utf8)
    bytes.withUnsafeBufferPointer { pointer in
        guard let baseAddress = pointer.baseAddress else { return }
        _ = write(fd, baseAddress, pointer.count)
    }
}

