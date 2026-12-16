import Darwin
import Foundation

/// Direct checks of the replacement primitive, run against both implementations (TreeReplacement
/// in Swift and installer/replace-tree.c) and across them: one commits and is killed, the other recovers.
enum TreeReplacementSmoke {
    enum Impl: String, CaseIterable { case swift, c }

    struct Failure: Error, CustomStringConvertible { let description: String }

    nonisolated(unsafe) static var helper = ""
    nonisolated(unsafe) static var hook = ""

    /// Child mode: `--tree-commit T TARGET KEEP|-`, killed by the hook at a checkpoint.
    static func childCommit(_ args: [String]) throws {
        let outcome = try TreeReplacement.commit(URL(fileURLWithPath: args[0]), target: args[1],
                                                 keep: args[2] == "-" ? nil : args[2])
        print(outcome == .committed ? "committed" : "abandoned")
    }

    static func run(root: URL, hook: String, helper: String) throws {
        self.hook = hook
        self.helper = helper
        let base = root.appending(path: "tree")
        try crashMatrix(base)
        try links(base)
        try occupiedNames(base)
        try staleJournals(base)
    }

    // MARK: - Crash at every step

    private static func crashMatrix(_ base: URL) throws {
        var cases = 0
        for committer in Impl.allCases {
            for recoverer in Impl.allCases {
                for noSwap in [false, true] {
                    for keep in [nil, "prev"] as [String?] {
                        var steps = [("before", "T/journal"), ("after", "T/journal"), ("before", "t"), ("after", "t")]
                        if noSwap { steps += [("before", "T/old"), ("after", "T/old")] }
                        if keep != nil { steps += [("before", "prev"), ("after", "prev")] }
                        if keep != nil, noSwap { steps += [("before", "T/older"), ("after", "T/older")] }
                        for (point, step) in steps {
                            let dir = base.appending(path: "crash-\(cases)")
                            let txn = try fixture(dir, impl: committer, old: true, keep: keep != nil)
                            let checkpoint = step.hasPrefix("T/")
                                ? txn.appending(path: String(step.dropFirst(2))) : dir.appending(path: step)
                            let status = try commit(committer, txn, "t", keep, crash: (point, checkpoint), noSwap: noSwap)
                            try require(status != 0, "\(committer) commit was killed at \(point) \(step)")
                            try require(recover(recoverer, txn), "\(recoverer) recovers after \(point) \(step)")
                            let staged = !(point == "before" && step == "T/journal")
                            let label = "\(committer)->\(recoverer) noSwap=\(noSwap) keep=\(keep ?? "-") \(point) \(step)"
                            try require(content(dir, "t") == (staged ? "new" : "old"), "target after \(label)")
                            if keep != nil { try require(content(dir, "prev") == (staged ? "old" : "prev"), "keep after \(label)") }
                            try require(!exists(txn), "transaction removed after \(label)")
                            cases += 1
                        }
                    }
                }
            }
            // A first install has no old tree.
            for point in ["before", "after"] {
                let dir = base.appending(path: "crash-\(cases)")
                let txn = try fixture(dir, impl: committer, old: false, keep: false)
                _ = try commit(committer, txn, "t", nil, crash: (point, dir.appending(path: "t")), noSwap: false)
                try require(recover(committer == .swift ? .c : .swift, txn), "first install recovers")
                try require(content(dir, "t") == "new", "first install after \(point) publish")
                cases += 1
            }
        }
        print("PASS replacement primitive recovers a crash at every step (\(cases) cases, Swift and C, both ways)")
    }

    // MARK: - Links

    private static func links(_ base: URL) throws {
        let fm = FileManager.default
        for impl in Impl.allCases {
            let dir = base.appending(path: "links-\(impl)")
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir.appending(path: "elsewhere"), withIntermediateDirectories: true)
            let txn = TreeReplacement.transaction(for: dir.appending(path: "t"))

            try fm.createSymbolicLink(at: txn, withDestinationURL: dir.appending(path: "elsewhere"))
            try require(!begin(impl, txn), "\(impl) refuses a link at T")
            try require(!recover(impl, txn), "\(impl) recover refuses a link at T")
            try require(isLink(txn), "link at T is left alone")
            try fm.removeItem(at: txn)

            for (name, label) in [("t", "the target"), ("prev", "keep")] {
                let txn = try fixture(dir.appending(path: name), impl: impl, old: name != "t", keep: false)
                let parent = txn.deletingLastPathComponent()
                try fm.createSymbolicLink(at: parent.appending(path: name), withDestinationURL: dir.appending(path: "elsewhere"))
                try require(try commit(impl, txn, "t", "prev") != 0, "\(impl) refuses a link at \(label)")
                try require(isLink(parent.appending(path: name)), "link at \(label) is left alone")
                try require(!exists(txn.appending(path: "journal")), "no journal after refusing a link at \(label)")
            }

            let staged = try fixture(dir.appending(path: "new"), impl: impl, old: true, keep: false)
            try fm.removeItem(at: staged.appending(path: "new"))
            try fm.createSymbolicLink(at: staged.appending(path: "new"), withDestinationURL: dir.appending(path: "elsewhere"))
            try require(try commit(impl, staged, "t", nil) != 0, "\(impl) refuses a link at T/new")
            try require(try content(staged.deletingLastPathComponent(), "t") == "old", "target kept after refusing T/new")

            let journaled = try fixture(dir.appending(path: "journal"), impl: impl, old: true, keep: false)
            let real = dir.appending(path: "journal-\(impl).txt")
            try Data("bridgeplay-replace 1\ntarget t\nkeep -\nnew 1\nold 0\n".utf8).write(to: real)
            try fm.createSymbolicLink(at: journaled.appending(path: "journal"), withDestinationURL: real)
            try require(!recover(impl, journaled), "\(impl) refuses a link at T/journal")
            try require(try content(journaled.deletingLastPathComponent(), "t") == "old", "target kept after a linked journal")
        }
        print("PASS replacement primitive refuses a link at T, the target, keep, T/new and the journal")
    }

    // MARK: - Occupied names

    private static func occupiedNames(_ base: URL) throws {
        let fm = FileManager.default
        for impl in Impl.allCases {
            let dir = base.appending(path: "occupied-\(impl)")
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let txn = TreeReplacement.transaction(for: dir.appending(path: "t"))

            try Data("file".utf8).write(to: txn)
            try require(!begin(impl, txn), "\(impl) refuses a file at T")
            try require(try Data(contentsOf: txn) == Data("file".utf8), "file at T is left alone")
            try fm.removeItem(at: txn)

            try fm.createDirectory(at: txn.appending(path: "new/half"), withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: txn.path)
            try require(begin(impl, txn), "\(impl) begin drops unfinished staging")
            try require(try fm.contentsOfDirectory(atPath: txn.path).isEmpty, "stale staging is gone")
            try fm.removeItem(at: txn)

            try fm.createDirectory(at: txn, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            try require(!recover(impl, txn), "\(impl) refuses a T open to other users")
            try fm.removeItem(at: txn)

            let stale = try fixture(dir.appending(path: "tmp"), impl: impl, old: true, keep: false)
            try Data("half".utf8).write(to: stale.appending(path: "journal.tmp"))
            try require(try commit(impl, stale, "t", nil) == 0, "\(impl) commit over a stale journal.tmp")
            try require(try content(stale.deletingLastPathComponent(), "t") == "new", "commit over a stale journal.tmp")

            // A folder that cannot be removed keeps T under a name nothing reads again.
            let stuck = try fixture(dir.appending(path: "stuck"), impl: impl, old: true, keep: false)
            try fm.createDirectory(at: stuck.appending(path: "locked/inner"), withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.appending(path: "locked").path)
            try require(try commit(impl, stuck, "t", nil) == 0, "\(impl) commit with an unremovable leftover")
            let parent = stuck.deletingLastPathComponent()
            try require(try content(parent, "t") == "new", "unremovable leftover does not block the commit")
            try require(!exists(stuck), "T is gone after keeping the leftover aside")
            let kept = try fm.contentsOfDirectory(atPath: parent.path).filter { $0.hasPrefix("\(stuck.lastPathComponent).kept-") }
            try require(kept.count == 1, "leftover kept aside once")
            try run("/bin/chmod", ["-R", "u+w", parent.appending(path: kept[0]).path])
        }
        print("PASS replacement primitive handles a file at T, stale staging, a stale journal.tmp and an unremovable leftover")
    }

    // MARK: - Stale journals

    private static func staleJournals(_ base: URL) throws {
        let fm = FileManager.default
        for impl in Impl.allCases {
            let other: Impl = impl == .swift ? .c : .swift
            // Something else replaced the target after the journal was written.
            var dir = base.appending(path: "superseded-\(impl)")
            var txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("before", dir.appending(path: "t")), noSwap: false)
            try fm.removeItem(at: dir.appending(path: "t"))
            try fm.createDirectory(at: dir.appending(path: "t"), withIntermediateDirectories: false)
            try Data("imported".utf8).write(to: dir.appending(path: "t/v"))
            try require(recover(other, txn), "\(other) drops a superseded transaction")
            try require(try content(dir, "t") == "imported", "superseded target is left alone")
            try require(!exists(txn), "superseded transaction removed")

            // The staged tree vanished.
            dir = base.appending(path: "vanished-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("before", dir.appending(path: "t")), noSwap: false)
            try fm.removeItem(at: txn.appending(path: "new"))
            try require(recover(other, txn), "\(other) drops a journal whose tree vanished")
            try require(try content(dir, "t") == "old", "old target stays")

            // Between the fallback's renames, with the staged tree gone: the old tree goes back.
            dir = base.appending(path: "rollback-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("after", txn.appending(path: "old")), noSwap: true)
            try fm.removeItem(at: txn.appending(path: "new"))
            try require(recover(other, txn), "\(other) rolls back between the fallback's renames")
            try require(try content(dir, "t") == "old", "old tree restored")

            // The target was removed on purpose after the journal: nothing comes back.
            dir = base.appending(path: "removed-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("before", dir.appending(path: "t")), noSwap: false)
            try fm.removeItem(at: dir.appending(path: "t"))
            try require(recover(other, txn), "\(other) drops a journal whose target was removed")
            try require(!exists(dir.appending(path: "t")), "a removed target is not brought back")
            try require(!exists(txn), "transaction removed after a removed target")

            dir = base.appending(path: "deleted-after-publish-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("after", dir.appending(path: "t")), noSwap: true)
            try require(exists(txn.appending(path: "old")), "fallback left the old tree")
            let record = try String(contentsOf: txn.appending(path: "journal"), encoding: .utf8)
            try require(record.hasPrefix("bridgeplay-replace 2\n"), "legacy readers must refuse the fallback journal")
            try fm.removeItem(at: dir.appending(path: "t"))
            try require(recover(other, txn), "recover after deletion")
            try require(!exists(dir.appending(path: "t")), "published then removed target stays absent")

            dir = base.appending(path: "legacy-steam-\(impl)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let steam = dir.appending(path: "Steam.app")
            try fm.createDirectory(at: steam, withIntermediateDirectories: false)
            txn = TreeReplacement.transaction(for: steam)
            try require(begin(impl, txn), "begin legacy Steam fixture")
            let staged = txn.appending(path: "new")
            try fm.createDirectory(at: staged, withIntermediateDirectories: false)
            func inode(_ url: URL) throws -> UInt64 {
                let attrs = try fm.attributesOfItem(atPath: url.path)
                return (attrs[.systemFileNumber] as! NSNumber).uint64Value
            }
            let original = try inode(steam)
            let legacy = "bridgeplay-replace 1\ntarget Steam.app\nkeep -\nnew \(try inode(staged))\nold \(original)\n"
            try Data(legacy.utf8).write(to: txn.appending(path: "journal"))
            try require(recover(impl, txn), "recover legacy Steam journal")
            try require(try inode(steam) == original && !exists(txn), "leave existing Steam in place")

            dir = base.appending(path: "fifo-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            try require(mkfifo(txn.appending(path: "journal").path, 0o600) == 0, "make FIFO")
            try require(!recover(other, txn), "refuse FIFO journal")

            // A journal for another target, or with data after the record, is refused.
            for (label, journal) in [("another target", "bridgeplay-replace 1\ntarget other\nkeep -\nnew 1\nold 0\n"),
                                     ("NUL suffix", "bridgeplay-replace 1\ntarget t\nkeep -\nnew 1\nold 0\n\0extra"),
                                     ("appended data", "bridgeplay-replace 1\ntarget t\nkeep -\nnew 1\nold 0\nextra\n")] {
                dir = base.appending(path: "foreign-\(impl)")
                txn = try fixture(dir, impl: impl, old: true, keep: false)
                try Data(journal.utf8).write(to: txn.appending(path: "journal"))
                try require(!recover(other, txn), "\(other) refuses a journal with \(label)")
                try require(exists(txn.appending(path: "journal")), "journal with \(label) is kept")
                try require(!exists(dir.appending(path: "other")), "nothing published for \(label)")
            }
            dir = base.appending(path: "misnamed-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            try require(try commit(impl, txn, "other", nil) != 0, "\(impl) refuses to commit T for another target")

            // A link put at T/new after the journal is refused, and the journal is kept.
            dir = base.appending(path: "linked-new-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            _ = try commit(impl, txn, "t", nil, crash: ("before", dir.appending(path: "t")), noSwap: false)
            try fm.removeItem(at: txn.appending(path: "new"))
            try fm.createSymbolicLink(at: txn.appending(path: "new"), withDestinationURL: dir.appending(path: "t"))
            try require(!recover(other, txn), "\(other) refuses a link at T/new after the journal")
            try require(exists(txn.appending(path: "journal")), "journal kept after refusing T/new")

            // A damaged journal is refused and kept for a person to look at.
            dir = base.appending(path: "malformed-\(impl)")
            txn = try fixture(dir, impl: impl, old: true, keep: false)
            try Data("bridgeplay-replace 1\ntarget ../t\n".utf8).write(to: txn.appending(path: "journal"))
            try require(!recover(other, txn), "\(other) refuses a malformed journal")
            try require(exists(txn.appending(path: "journal")), "malformed journal is kept")
            try require(try content(dir, "t") == "old", "target untouched by a malformed journal")
        }
        print("PASS replacement primitive drops superseded, vanished and removed targets, rolls back, and refuses foreign, appended, linked or damaged journals")
    }

    // MARK: - Helpers

    /// DIR/t holds "old" (when OLD), DIR/prev holds "prev" (when KEEP), and T/new holds "new".
    private static func fixture(_ dir: URL, impl: Impl, old: Bool, keep: Bool) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) { try run("/bin/chmod", ["-R", "u+w", dir.path]); try fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, value, wanted) in [("t", "old", old), ("prev", "prev", keep)] where wanted {
            try fm.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: false)
            try Data(value.utf8).write(to: dir.appending(path: "\(name)/v"))
        }
        let txn = TreeReplacement.transaction(for: dir.appending(path: "t"))
        try require(begin(impl, txn), "\(impl) begin")
        try fm.createDirectory(at: txn.appending(path: "new"), withIntermediateDirectories: false)
        try Data("new".utf8).write(to: txn.appending(path: "new/v"))
        return txn
    }

    private static func begin(_ impl: Impl, _ txn: URL) -> Bool {
        switch impl {
        case .swift: return (try? TreeReplacement.begin(txn)) != nil
        case .c: return (try? spawn(helper, ["begin", txn.path]).status) == 0
        }
    }

    private static func recover(_ impl: Impl, _ txn: URL) -> Bool {
        switch impl {
        case .swift: return (try? TreeReplacement.recover(txn)) != nil
        case .c: return (try? spawn(helper, ["recover", txn.path]).status) == 0
        }
    }

    private static func commit(_ impl: Impl, _ txn: URL, _ target: String, _ keep: String?,
                               crash: (String, URL)? = nil, noSwap: Bool = false) throws -> Int32 {
        var env = ["DYLD_INSERT_LIBRARIES": hook]
        if let crash { env["BRIDGEPLAY_TEST_SWAP_POINT"] = crash.0; env["BRIDGEPLAY_TEST_SWAP_TARGET"] = crash.1.path }
        if noSwap { env["BRIDGEPLAY_TEST_NO_SWAP"] = "1" }
        switch impl {
        case .swift:
            return try spawn(CommandLine.arguments[0], ["--tree-commit", txn.path, target, keep ?? "-"], env: env).status
        case .c:
            return try spawn(helper, ["commit", txn.path, target, keep ?? "-"], env: env).status
        }
    }

    private static func spawn(_ path: String, _ args: [String], env: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        var environment = ProcessInfo.processInfo.environment
        for key in ["DYLD_INSERT_LIBRARIES", "BRIDGEPLAY_TEST_SWAP_POINT", "BRIDGEPLAY_TEST_SWAP_TARGET", "BRIDGEPLAY_TEST_NO_SWAP"] {
            environment[key] = nil
        }
        process.environment = environment.merging(env) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func run(_ path: String, _ args: [String]) throws {
        guard try spawn(path, args).status == 0 else { throw Failure(description: "\(path) failed") }
    }

    private static func content(_ dir: URL, _ name: String) throws -> String? {
        try? String(contentsOf: dir.appending(path: "\(name)/v"), encoding: .utf8)
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: "Assertion failed: \(message)") }
    }
}
