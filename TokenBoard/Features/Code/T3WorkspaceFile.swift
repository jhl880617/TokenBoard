import Foundation

struct T3WorkspacePath: Equatable, Sendable {
    let root: String
    let relativePath: String

    var absolutePath: String {
        relativePath.isEmpty ? root : (root as NSString).appendingPathComponent(relativePath)
    }

    static func resolve(_ path: String, roots: [String]) -> Self? {
        // Path selection must not fall back to "/" or an unrelated cwd. The T3
        // server still decides whether the caller may read the selected asset.
        func cleaned(_ value: String) -> String? {
            guard value.hasPrefix("/"), !value.hasPrefix("//"), !value.utf8.contains(0),
                  !value.split(separator: "/").contains("..") else { return nil }
            return "/" + value.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        }
        guard let target = cleaned(path) else { return nil }
        let root = roots.compactMap(cleaned).filter { $0 != "/" }
            .filter { target == $0 || target.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        guard let root else { return nil }
        let relative = target == root ? "" : String(target.dropFirst(root.count + 1))
        return Self(root: root, relativePath: relative)
    }
}

enum T3WorkspaceFile: Sendable {
    case directory(MacFileListing)
    case bytes(path: String, data: Data, mime: String, etag: String?)
    case text(path: String, text: String, byteLength: Int)
}
