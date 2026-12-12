import Foundation

nonisolated enum SshConfigParser {
    static func hostAliases(
        fromConfigAt path: String = "~/.ssh/config",
        fileManager: FileManager = .default
    ) -> [String] {
        let expanded = (path as NSString).expandingTildeInPath
        let baseDir = (expanded as NSString).deletingLastPathComponent
        var visited = Set<String>()
        return loadFile(at: expanded, baseDirectory: baseDir, depth: 0, maxDepth: 4, visited: &visited, fileManager: fileManager)
    }

    static func parseHosts(
        contents: String,
        baseDirectory: String,
        maxIncludeDepth: Int = 4,
        visited: inout Set<String>,
        fileManager: FileManager = .default
    ) -> [String] {
        parseLines(
            contents: contents,
            baseDirectory: baseDirectory,
            depth: 0,
            maxDepth: maxIncludeDepth,
            visited: &visited,
            fileManager: fileManager
        )
    }

    private static func loadFile(
        at path: String,
        baseDirectory: String,
        depth: Int,
        maxDepth: Int,
        visited: inout Set<String>,
        fileManager: FileManager
    ) -> [String] {
        guard depth <= maxDepth else { return [] }
        let standardized = (path as NSString).standardizingPath
        guard visited.insert(standardized).inserted else { return [] }
        guard let contents = try? String(contentsOfFile: standardized, encoding: .utf8) else {
            return []
        }
        return parseLines(
            contents: contents,
            baseDirectory: baseDirectory,
            depth: depth,
            maxDepth: maxDepth,
            visited: &visited,
            fileManager: fileManager
        )
    }

    private static func parseLines(
        contents: String,
        baseDirectory: String,
        depth: Int,
        maxDepth: Int,
        visited: inout Set<String>,
        fileManager: FileManager
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func addHost(_ candidate: String) {
            let trimmed = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("!"),
                  !trimmed.contains("*"),
                  !trimmed.contains("?"),
                  seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }

        for rawLine in contents.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = splitDirective(line)
            guard tokens.count >= 2 else { continue }
            let keyword = tokens[0].lowercased()
            if keyword == "host" {
                for pattern in tokens.dropFirst() {
                    addHost(pattern)
                }
            } else if keyword == "include", depth < maxDepth {
                for rawPattern in tokens.dropFirst() {
                    for matchedPath in expandIncludePattern(rawPattern, baseDirectory: baseDirectory, fileManager: fileManager) {
                        for host in loadFile(
                            at: matchedPath,
                            baseDirectory: baseDirectory,
                            depth: depth + 1,
                            maxDepth: maxDepth,
                            visited: &visited,
                            fileManager: fileManager
                        ) {
                            addHost(host)
                        }
                    }
                }
            }
        }
        return result
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        for index in line.indices {
            let ch = line[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#", !inQuotes {
                return String(line[..<index])
            }
        }
        return line
    }

    private static func splitDirective(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var sawFirst = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes && (ch == " " || ch == "\t" || (!sawFirst && ch == "=")) {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                    sawFirst = true
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func expandIncludePattern(
        _ pattern: String,
        baseDirectory: String,
        fileManager: FileManager
    ) -> [String] {
        let expanded: String
        if pattern.hasPrefix("~") {
            expanded = (pattern as NSString).expandingTildeInPath
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = (baseDirectory as NSString).appendingPathComponent(pattern)
        }
        guard expanded.contains("*") || expanded.contains("?") else {
            return fileManager.fileExists(atPath: expanded) ? [expanded] : []
        }
        let dir = (expanded as NSString).deletingLastPathComponent
        let filePattern = (expanded as NSString).lastPathComponent
        guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { return [] }
        return entries
            .sorted()
            .filter { wildcardMatch($0, pattern: filePattern) }
            .map { (dir as NSString).appendingPathComponent($0) }
    }

    private static func wildcardMatch(_ text: String, pattern: String) -> Bool {
        let t = Array(text)
        let p = Array(pattern)
        var ti = 0
        var pi = 0
        var starIndex = -1
        var matchIndex = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if starIndex != -1 {
                pi = starIndex + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
