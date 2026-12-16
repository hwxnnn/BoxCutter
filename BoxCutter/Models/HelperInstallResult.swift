/// Only an attempt that was never dispatched can safely use a different installer.
enum HelperInstallResult: Sendable {
    case notDispatched(String)
    case succeeded(String)
    case failed(String)
    case outcomeUnknown(String)
}
