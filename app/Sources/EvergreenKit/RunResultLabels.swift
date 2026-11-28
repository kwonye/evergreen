import Foundation

/// Human-readable History labels. Full paths and identifiers stay available separately as diagnostics.
public enum RunResultLabels {
    fileprivate static func name(for result: RunResult) -> String {
        let name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty && name != result.bundleID { return name }
        return fileName(for: result) ?? "Unnamed app"
    }

    public static func distinguishers(for results: [RunResult]) -> [RunResult.ID: String] {
        var labels: [RunResult.ID: String] = [:]
        let groups = Dictionary(grouping: results) { name(for: $0).localizedLowercase }
        for group in groups.values where group.count > 1 {
            let folders = group.map(folderName)
            let files = group.map(fileName)
            let folderCounts = counts(for: folders)
            let fileCounts = counts(for: files)
            for (index, result) in group.enumerated() {
                if let folder = folders[index], folderCounts[folder.localizedLowercase] == 1 {
                    labels[result.id] = "In \(folder)"
                } else if let file = files[index], file.localizedLowercase != name(for: result).localizedLowercase,
                          fileCounts[file.localizedLowercase] == 1 {
                    labels[result.id] = "Installed as \(file)"
                } else {
                    labels[result.id] = "Result \(index + 1)"
                }
            }
        }
        return labels
    }

    private static func counts(for names: [String?]) -> [String: Int] {
        names.compactMap { $0?.localizedLowercase }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    private static func folderName(for result: RunResult) -> String? {
        guard result.path.hasPrefix("/") else { return nil }
        let folder = URL(fileURLWithPath: result.path).deletingLastPathComponent().lastPathComponent
        return folder.isEmpty || folder == "/" ? nil : folder
    }

    private static func fileName(for result: RunResult) -> String? {
        guard result.path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: result.path)
        let file = url.pathExtension.lowercased() == "app" ? url.deletingPathExtension() : url
        let name = file.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }
}

extension RunResult {
    public var historyDisplayName: String { RunResultLabels.name(for: self) }
}
