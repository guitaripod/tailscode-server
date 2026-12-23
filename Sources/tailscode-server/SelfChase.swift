import Foundation

/// A background wait that can only ever find itself.
///
/// Every command an agent runs is handed to a shell as `bash -c '<command>'`, so the command's own
/// text sits in that shell's arguments. A wait written as `while pgrep -f 'build --release'; do
/// sleep 10; done` therefore always finds one process matching its pattern — the shell running
/// it — and keeps waiting after the build it meant has long finished. Such a shell spends a sliver
/// of CPU on every pass, so the silence the stall check looks for never comes; left alone it holds
/// the chat's background work open until the harness's own limit ends it.
///
/// The judgement is made against the machine, never against the wording alone: the pattern is
/// handed to the system's own `pgrep -f`, and the wait is called a chase only when every process
/// that matches lives inside the command's own process tree and that tree holds nothing but
/// shells, `sleep` and `pgrep` — a wait still idling between polls, with nothing else at work.
enum SelfChase {
    /// How long a chase must still be a chase before it is ended: two readings a reaper pass apart,
    /// so a pattern that only matched itself for the instant the real process was restarting is
    /// never taken for one that cannot be satisfied.
    static let confirm: TimeInterval = 45

    /// The programs a waiting loop is made of while it waits.
    static let waitingPrograms: Set<String> = [
        "bash", "sh", "zsh", "dash", "ksh", "fish", "sleep", "pgrep",
    ]

    /// The pattern of a wait in `command` that only finds its own shell, or nil when there is none
    /// or the machine cannot say. `tree` is read after the patterns are matched, so a poll that
    /// forked while the match ran is counted as the loop's own.
    static func chasedPattern(in command: String, tree: () -> Set<Int32>) -> String? {
        guard let patterns = patterns(in: command), !patterns.isEmpty else { return nil }
        var matches: [(pattern: String, pids: [Int32])] = []
        for pattern in patterns {
            guard let pids = ProcessProbe.fullMatches(pattern) else { return nil }
            matches.append((pattern, pids))
        }
        let own = tree()
        let living = own.filter(ProcessProbe.isAlive)
        guard !living.isEmpty,
            living.allSatisfy({ waitingPrograms.contains(ProcessProbe.programName($0) ?? "") })
        else { return nil }
        for match in matches {
            let alive = match.pids.filter(ProcessProbe.isAlive)
            guard !alive.isEmpty, alive.allSatisfy(own.contains) else { return nil }
        }
        return matches.first?.pattern
    }

    /// The patterns `command` hands to `pgrep -f`, in order. Nil when one of them is built while
    /// the command runs (a variable, a substitution), because what it will match cannot be known
    /// from the text and a wait that may be sound is never judged.
    static func patterns(in command: String) -> [String]? {
        guard command.contains("pgrep") else { return [] }
        let words = ShellWords.split(command)
        var found: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            guard !word.isBreak, (word.text as NSString).lastPathComponent == "pgrep" else {
                index += 1
                continue
            }
            let call = readCall(words, from: index + 1)
            if call.full, let pattern = call.pattern {
                guard !pattern.dynamic else { return nil }
                found.append(pattern.text)
            }
            index = call.end
        }
        return found
    }

    /// The pattern with its first letter in brackets, which matches the same programs and no
    /// longer matches its own text — the example a model is shown when its wait is ended.
    static func bracketed(_ pattern: String) -> String {
        var previous: Character?
        for index in pattern.indices {
            let character = pattern[index]
            if character.isLetter || character.isNumber, previous != "\\" {
                var result = pattern
                result.replaceSubrange(index...index, with: "[\(character)]")
                return result
            }
            if character == "[" { return pattern }
            previous = character
        }
        return pattern
    }

    private static let shortOptionsTakingValue: Set<Character> = [
        "d", "g", "G", "P", "s", "t", "u", "U", "F", "r", "M", "N",
    ]

    private static let longOptionsTakingValue: Set<String> = [
        "delimiter", "pgroup", "group", "parent", "session", "terminal", "euid", "uid", "pidfile",
        "runstates", "ns", "nslist", "signal", "env", "cgroup",
    ]

    /// One `pgrep` call's options and pattern, read from the word after the program's name up to
    /// the end of its command.
    private static func readCall(_ words: [ShellWord], from start: Int)
        -> (full: Bool, pattern: ShellWord?, end: Int)
    {
        var full = false
        var optionsEnded = false
        var index = start
        while index < words.count, !words[index].isBreak {
            let text = words[index].text
            if optionsEnded || !text.hasPrefix("-") || text == "-" {
                return (full, words[index], index + 1)
            }
            if text == "--" {
                optionsEnded = true
            } else if text.hasPrefix("--") {
                let name = String(text.dropFirst(2).prefix { $0 != "=" })
                if name == "full" { full = true }
                if longOptionsTakingValue.contains(name), !text.contains("=") { index += 1 }
            } else {
                let letters = Array(text.dropFirst())
                for (position, letter) in letters.enumerated() {
                    if letter == "f" { full = true }
                    if shortOptionsTakingValue.contains(letter) {
                        if position == letters.count - 1 { index += 1 }
                        break
                    }
                }
            }
            index += 1
        }
        return (full, nil, index)
    }
}

/// A word of a shell command as the shell would hand it to a program, or one of the characters
/// that end a command (`;`, `&`, `|`, a bracket, a redirection, a new line).
struct ShellWord: Sendable, Equatable {
    var text: String
    /// Whether the shell fills part of the word in while the command runs.
    var dynamic = false
    var isBreak = false
}

enum ShellWords {
    /// A word as a shell has to be given it to read it back whole.
    static func quoted(_ word: String) -> String {
        guard word.contains(where: { " \"'$`\\;&|<>()*?".contains($0) }) else { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The words of `command`, with quotes and escapes taken off the way the shell takes them off.
    static func split(_ command: String) -> [ShellWord] {
        var words: [ShellWord] = []
        var current = ShellWord(text: "")
        var started = false
        var quote: Character?
        let characters = Array(command)
        var index = 0

        func finish() {
            if started { words.append(current) }
            current = ShellWord(text: "")
            started = false
        }

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            switch quote {
            case "'":
                if character == "'" { quote = nil } else { current.text.append(character) }
            case "\"":
                if character == "\"" {
                    quote = nil
                } else if character == "\\", let next, "$`\"\\\n".contains(next) {
                    current.text.append(next)
                    index += 1
                } else {
                    if character == "$" || character == "`" { current.dynamic = true }
                    current.text.append(character)
                }
            default:
                if character == "'" || character == "\"" {
                    quote = character
                    started = true
                } else if character == "\\", let next {
                    current.text.append(next)
                    started = true
                    index += 1
                } else if character == " " || character == "\t" {
                    finish()
                } else if ";&|()<>\n".contains(character) {
                    finish()
                    words.append(ShellWord(text: String(character), isBreak: true))
                } else {
                    if character == "$" || character == "`" { current.dynamic = true }
                    current.text.append(character)
                    started = true
                }
            }
            index += 1
        }
        finish()
        return words
    }
}

extension ProcessProbe {
    /// Whether a process is still there.
    static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && kill(pid, 0) == 0
    }

    /// The name of the program a process is running, without its folder.
    static func programName(_ pid: Int32) -> String? {
        #if canImport(Darwin)
            guard let line = run("/bin/ps", ["-o", "comm=", "-p", String(pid)]) else { return nil }
            let name = (line.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .lastPathComponent
            let bare = name.hasPrefix("-") ? String(name.dropFirst()) : name
            return bare.isEmpty ? nil : bare
        #else
            let name = readProcText("/proc/\(pid)/comm")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name?.isEmpty == false ? name : nil
        #endif
    }

    /// Every process whose full command line the system's `pgrep -f` matches with `pattern`, read
    /// with the very matcher the waiting command uses. Nil when pgrep is missing or refuses the
    /// pattern, so nothing is judged on a reading that was never taken.
    static func fullMatches(_ pattern: String) -> [Int32]? {
        guard let pgrep = ["/usr/bin/pgrep", "/bin/pgrep"].first(where: FileManager.default.isExecutableFile)
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pgrep)
        process.arguments = ["-f", "--", pattern]
        process.standardError = FileHandle.nullDevice
        guard let pipe = try? Spawning.serialized({ () throws -> Pipe in
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }) else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus <= 1 else { return nil }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    #if canImport(Darwin)
        private static func run(_ program: String, _ arguments: [String]) -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            guard let pipe = try? Spawning.serialized({ () throws -> Pipe in
                let pipe = Pipe()
                process.standardOutput = pipe
                try process.runAllowingBusyExecutable()
                return pipe
            }) else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
    #endif
}
