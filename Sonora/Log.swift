import Foundation

/// Debug-only logging. Compiled out of release builds, and never used for tokens, codes or other credentials.
@inline(__always)
func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print(message())
    #endif
}
