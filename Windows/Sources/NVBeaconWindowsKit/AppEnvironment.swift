import Foundation
import WinSDK

/// Which build of NVBeacon is running and where it keeps its files.
public enum AppEnvironment {
    /// The package family name when NVBeacon runs from its MSIX package (the
    /// Microsoft Store build); nil for the installer and zip builds.
    public static let packageFamilyName: String? = currentPackageFamilyName()

    public static var isPackaged: Bool { packageFamilyName != nil }

    /// Settings, watches and servers.txt: %APPDATA%\NVBeacon. The Store build uses its
    /// package's LocalState folder instead, so it never shares files with a copy
    /// installed from GitHub, the path is real outside the package (Notepad opens the
    /// settings file), and uninstalling removes it.
    public static var roamingFolder: URL {
        if let packageFolder { return packageFolder }
        let appData = ProcessInfo.processInfo.environment["APPDATA"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Roaming").path
        return URL(fileURLWithPath: appData).appendingPathComponent("NVBeacon")
    }

    /// GPU history, the WebView2 data and diag.log: %LOCALAPPDATA%\NVBeacon, or the
    /// package's LocalState folder in the Store build.
    public static var localFolder: URL {
        if let packageFolder { return packageFolder }
        return URL(fileURLWithPath: localAppData).appendingPathComponent("NVBeacon")
    }

    private static var localAppData: String {
        ProcessInfo.processInfo.environment["LOCALAPPDATA"] ?? NSTemporaryDirectory()
    }

    private static var packageFolder: URL? {
        packageFamilyName.map {
            URL(fileURLWithPath: localAppData).appendingPathComponent("Packages")
                .appendingPathComponent($0).appendingPathComponent("LocalState")
        }
    }

    /// GetCurrentPackageFamilyName (Windows 8 and later), looked up at run time
    /// because the Swift WinSDK module does not include appmodel.h.
    private static func currentPackageFamilyName() -> String? {
        typealias Function = @convention(c) (UnsafeMutablePointer<UINT32>, UnsafeMutablePointer<WCHAR>?) -> LONG
        let module = "kernel32.dll".withCString(encodedAs: UTF16.self) { GetModuleHandleW($0) }
        guard let module, let address = GetProcAddress(module, "GetCurrentPackageFamilyName") else { return nil }
        let function = unsafeBitCast(address, to: Function.self)
        var length: UINT32 = 0
        // An unpackaged process gets APPMODEL_ERROR_NO_PACKAGE (15700).
        guard function(&length, nil) == ERROR_INSUFFICIENT_BUFFER, length > 0 else { return nil }
        var buffer = [WCHAR](repeating: 0, count: Int(length))
        guard function(&length, &buffer) == ERROR_SUCCESS else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
    }
}
