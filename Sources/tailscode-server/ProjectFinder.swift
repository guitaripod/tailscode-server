import Foundation

/// A project on this machine: the folder a person would name if asked what a file belongs to.
struct Project: Codable, Sendable, Hashable {
    var path: String
    var name: String
    /// The top folder of the repository it stands in, which is `path` unless it is one of several
    /// projects in one repository.
    var repository: String
}

/// Says which project a path belongs to, by looking at the disk and at nothing else.
///
/// A repository is a project. A worktree is the repository it was made from, also once it has been
/// deleted. A repository that builds nothing at its top and keeps projects two folders down
/// (`apps/shop`, `services/mail`) is several projects, and a path in one of them belongs to it.
///
/// One finder serves one look at the transcripts and remembers what it found, so a folder is asked
/// about once however often it was named, and a project made since is seen at the next look.
final class ProjectFinder {
    private let home: String
    private var known: [String: Project?] = [:]

    init(home: String) {
        self.home = (home as NSString).standardizingPath
    }

    static let manifests: Set<String> = [
        "Package.swift", "project.yml", "Cargo.toml", "package.json", "pyproject.toml", "go.mod", "pubspec.yaml",
        "build.gradle", "build.gradle.kts", "settings.gradle", "pom.xml", "CMakeLists.txt", "meson.build", "Gemfile",
        "composer.json", "mix.exs", "deno.json", "setup.py", "Makefile",
    ]

    /// Folders of things a tool fetched or built. What is under one belongs to the folder above it.
    static let fetched: Set<String> = [
        "node_modules", ".build", "target", "DerivedData", "Pods", "vendor", "build", "dist", ".venv", "venv",
        "SourcePackages", "Carthage", ".git",
    ]

    private static let systemRoots = [
        "/usr/", "/etc/", "/opt/", "/tmp/", "/var/", "/proc/", "/sys/", "/dev/", "/run/", "/nix/", "/bin/", "/lib/",
        "/private/", "/System/", "/Library/", "/Applications/",
    ]

    /// The project `path` belongs to, nil for one that belongs to none.
    func project(of path: String) -> Project? {
        let standard = (path as NSString).standardizingPath
        guard standard.hasPrefix("/"), standard != home, isPlausible(standard) else { return nil }
        var kept: [String] = []
        for part in standard.split(separator: "/").map(String.init) {
            if Self.fetched.contains(part) { break }
            kept.append(part)
        }
        return resolve("/" + kept.joined(separator: "/"))
    }

    private func isPlausible(_ path: String) -> Bool {
        if path.hasPrefix(home + "/") {
            let first = path.dropFirst(home.count + 1).prefix { $0 != "/" }
            return !first.hasPrefix(".") || first == ".config"
        }
        return !Self.systemRoots.contains { path.hasPrefix($0) }
    }

    private func resolve(_ path: String) -> Project? {
        if let found = known[path] { return found }
        let found = look(path)
        known[path] = .some(found)
        return found
    }

    private func look(_ path: String) -> Project? {
        guard path != home, path != "/", !path.isEmpty else { return nil }
        guard let facts = WorkScan.facts(path) else {
            if let moved = Self.original(ofGone: path) { return resolve(moved) }
            return resolve((path as NSString).deletingLastPathComponent)
        }
        guard facts.isDirectory else { return resolve((path as NSString).deletingLastPathComponent) }
        guard let repository = repository(above: path) else { return loose(path) }
        let relative = path.hasPrefix(repository.checkout + "/")
            ? path.dropFirst(repository.checkout.count + 1).split(separator: "/").map(String.init) : []
        return member(of: repository, at: relative)
            ?? Project(
                path: repository.root, name: (repository.root as NSString).lastPathComponent,
                repository: repository.root)
    }

    /// The project two folders down a repository that builds nothing at its own top.
    private func member(of repository: Checkout, at parts: [String]) -> Project? {
        guard parts.count >= 2, !Self.hasManifest(repository.checkout) else { return nil }
        let inside = parts[0] + "/" + parts[1]
        guard Self.hasManifest(repository.checkout + "/" + inside) else { return nil }
        return Project(path: repository.root + "/" + inside, name: parts[1], repository: repository.root)
    }

    private struct Checkout {
        /// Where the files stand.
        var checkout: String
        /// The repository's own top folder: another place when `checkout` is a worktree of it.
        var root: String
    }

    private func repository(above path: String) -> Checkout? {
        var folder = path
        while folder != "/", folder != home, !folder.isEmpty {
            let marker = folder + "/.git"
            if let facts = WorkScan.facts(marker) {
                if facts.isDirectory { return Checkout(checkout: folder, root: folder) }
                if let root = Self.root(namedBy: marker) { return Checkout(checkout: folder, root: root) }
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The repository a worktree's `.git` file points back to. A submodule's points into
    /// `.git/modules` and answers nil: it is a part of the repository around it.
    private static func root(namedBy marker: String) -> String? {
        guard let text = try? String(contentsOfFile: marker, encoding: .utf8), text.hasPrefix("gitdir:"),
            let cut = text.range(of: "/.git/worktrees/")
        else { return nil }
        return String(text[text.index(text.startIndex, offsetBy: 7)..<cut.lowerBound])
            .trimmingCharacters(in: .whitespaces)
    }

    /// Where a path in a worktree that has been deleted stands in the repository itself, by the way
    /// people name the folder they keep them in: `shop-wt/fix/src` was `shop/src`.
    private static func original(ofGone path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated().dropLast() {
            for ending in ["-wt", "-worktrees", ".worktrees", "-worktree"] where part.hasSuffix(ending) {
                let repository = "/" + (parts[..<index] + [String(part.dropLast(ending.count))]).joined(separator: "/")
                guard WorkScan.facts(repository + "/.git") != nil else { continue }
                return ([repository] + parts[(index + 2)...]).joined(separator: "/")
            }
        }
        return nil
    }

    /// The topmost folder that builds something, for a project nobody keeps in git.
    private func loose(_ path: String) -> Project? {
        var folder = path
        var found: String?
        while folder != "/", folder != home, !folder.isEmpty {
            if Self.hasManifest(folder) { found = folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return found.map { Project(path: $0, name: ($0 as NSString).lastPathComponent, repository: $0) }
    }

    static func hasManifest(_ folder: String) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
        return names.contains { manifests.contains($0) || $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".sln") }
    }
}

extension ProjectFinder {
    /// The repositories an agent's own settings, skills and notes live in. Every conversation touches
    /// them whatever it is about, so one of them names a conversation only where nothing else does.
    static func backgrounds(home: String) -> Set<String> {
        let finder = ProjectFinder(home: home)
        let files = FileManager.default
        var links: [String] = []
        for folder in [home + "/.claude", home + "/.claude/rules"] {
            links += (try? files.contentsOfDirectory(atPath: folder))?.map { folder + "/" + $0 } ?? []
        }
        let projects = home + "/.claude/projects"
        links += (try? files.contentsOfDirectory(atPath: projects))?.map { projects + "/" + $0 + "/memory" } ?? []
        return Set(links.compactMap { link in
            guard let target = try? files.destinationOfSymbolicLink(atPath: link) else { return nil }
            let whole = target.hasPrefix("/") ? target : (link as NSString).deletingLastPathComponent + "/" + target
            return finder.project(of: whole)?.repository
        })
    }
}
