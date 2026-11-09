import Foundation

/// Normalises entry paths and guarantees that extraction can never escape the
/// destination directory. Zip-slip is the single most common archive attack, so
/// every engine funnels names through here before touching the file system.
public enum PathSanitizer {

    /// Returns a safe, relative path using `/` separators, or `nil` when the
    /// entry should be rejected outright (absolute paths, drive letters, `..`).
    public static func sanitize(_ rawPath: String) -> String? {
        var path = rawPath
            .replacingOccurrences(of: "\\", with: "/")
            .replacingOccurrences(of: "\0", with: "")

        while path.hasPrefix("/") { path.removeFirst() }
        if path.count > 1, path[path.index(path.startIndex, offsetBy: 1)] == ":" {
            return nil // "C:/..." — Windows absolute path
        }

        var components: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                return nil
            default:
                // Strip characters that are illegal in HFS+/APFS file names.
                let cleaned = component
                    .replacingOccurrences(of: ":", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty { continue }
                components.append(cleaned)
            }
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    /// Ensures `child` really sits inside `parent` after resolving symlinks.
    ///
    /// Both sides are normalised to the same alias form: on iOS the data
    /// container lives under `/var`, which is a symlink to `/private/var`.
    /// `resolvingSymlinksInPath()` strips that `/private` prefix for paths that
    /// exist but keeps it for paths that do not exist yet, so comparing a
    /// resolved directory with an unresolved child used to reject every entry
    /// inside a subdirectory on a real device.
    public static func isContained(_ child: URL, in parent: URL) -> Bool {
        let parentPath = canonicalPath(parent)
        let childPath = canonicalPath(child)
        return childPath == parentPath
            || childPath.hasPrefix(parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
    }

    private static func canonicalPath(_ url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        // `/private/var/x` and `/var/x` are the same place; keep one spelling.
        if resolved.hasPrefix("/private/"),
           resolved.count > "/private".count,
           resolved[resolved.index(resolved.startIndex, offsetBy: "/private".count)] == "/" {
            return String(resolved.dropFirst("/private".count))
        }
        return resolved
    }
}
