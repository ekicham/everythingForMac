import Foundation

/// Shared formatting utilities for EverythingMac UI and `es` CLI
public enum EverythingFormatters {
    public static func formatByteCount(_ bytes: Int64) -> String {
        if bytes < 0 { return "" }
        if bytes < 1024 {
            return "\(bytes) B"
        }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 {
            return String(format: kb < 10 ? "%.2f KB" : "%.1f KB", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024.0 {
            return String(format: mb < 10 ? "%.2f MB" : "%.1f MB", mb)
        }
        let gb = mb / 1024.0
        if gb < 1024.0 {
            return String(format: "%.2f GB", gb)
        }
        let tb = gb / 1024.0
        return String(format: "%.2f TB", tb)
    }

    private static let dateLock = NSLock()
    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    private static let countFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        return nf
    }()

    public static func formatTimestamp(_ epochSeconds: Int64) -> String {
        if epochSeconds <= 0 { return "-" }
        let date = Date(timeIntervalSince1970: TimeInterval(epochSeconds))
        dateLock.lock()
        defer { dateLock.unlock() }
        return dateFormatter.string(from: date)
    }

    public static func formatCount(_ count: Int) -> String {
        dateLock.lock()
        defer { dateLock.unlock() }
        return countFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }
}
