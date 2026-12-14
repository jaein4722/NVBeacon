import Foundation
import WinSDK

extension Data {
    /// Writes atomically (temp file, then rename), retrying briefly when Windows
    /// reports a sharing violation, which happens when antivirus or indexing opens
    /// the freshly written temp file at the moment of the rename. Falls back to a
    /// plain write so the data is not lost.
    func writeReliably(to url: URL) throws {
        var lastError: Error?
        for attempt in 0..<4 {
            do {
                try write(to: url, options: .atomic)
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.05 * Double(attempt + 1))
            }
        }
        do {
            try write(to: url)
        } catch {
            throw lastError ?? error
        }
    }
}

/// Copies a file that could not be read next to it as `<name>-unreadable-<local time>.json`,
/// before the app replaces it with defaults. Returns the copy, or nil if copying failed.
func preserveUnreadableCopy(of url: URL, name: String) -> URL? {
    // Local time from Windows: Foundation's time zone resolves to UTC in this toolchain.
    var time = SYSTEMTIME()
    GetLocalTime(&time)
    let stamp = String(format: "%04d%02d%02d-%02d%02d%02d", Int(time.wYear), Int(time.wMonth), Int(time.wDay),
                       Int(time.wHour), Int(time.wMinute), Int(time.wSecond))
    let copy = url.deletingLastPathComponent().appendingPathComponent("\(name)-unreadable-\(stamp).json")
    return (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : nil
}
