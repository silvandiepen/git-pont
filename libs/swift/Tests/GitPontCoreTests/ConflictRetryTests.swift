import Foundation
import Testing
@testable import GitPontCore

@Suite("Branch conflict retry")
struct ConflictRetryTests {
    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("git-pont-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @discardableResult
    private func git(_ arguments: [String], at directory: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "GitConflictRetryTests", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: stderr.isEmpty ? stdout : stderr])
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String, to path: String, in directory: URL) throws {
        let file = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private var conflict: GitPontError {
        .conflict(GitConflict(reference: GitFileReference(
            repository: GitRepositoryReference(instance: .github, namespace: "local", name: "board", defaultBranch: "main"),
            path: "events", ref: "main"
        ), providerMessage: "non-fast-forward"))
    }

    @Test func twoWritersReplayOntoABareRepositoryExactlyOnce() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("board.git", isDirectory: true)
        let seed = root.appendingPathComponent("seed", isDirectory: true)
        let first = root.appendingPathComponent("writer-one", isDirectory: true)
        let second = root.appendingPathComponent("writer-two", isDirectory: true)
        try git(["init", "--bare", bare.path])
        try git(["init", "-b", "main", seed.path])
        try git(["config", "user.name", "Writer"], at: seed)
        try git(["config", "user.email", "writer@example.test"], at: seed)
        try write("seed\n", to: "README.md", in: seed)
        try git(["add", "README.md"], at: seed)
        try git(["commit", "-m", "seed"], at: seed)
        try git(["remote", "add", "origin", bare.path], at: seed)
        try git(["push", "origin", "main"], at: seed)
        try git(["--git-dir", bare.path, "symbolic-ref", "HEAD", "refs/heads/main"])
        try git(["clone", bare.path, first.path])
        try git(["clone", bare.path, second.path])

        for (workspace, path, body) in [(first, "events/one.txt", "one\n"), (second, "events/two.txt", "two\n")] {
            try git(["config", "user.name", "Writer"], at: workspace)
            try git(["config", "user.email", "writer@example.test"], at: workspace)
            try write(body, to: path, in: workspace)
            try git(["add", path], at: workspace)
            try git(["commit", "-m", "write \(path)"], at: workspace)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for workspace in [first, second] {
                group.addTask {
                    _ = try await GitConflictRetry.run(exhaustedMessage: "The board kept changing. Try again.") { attempt in
                        if attempt > 0 {
                            try self.git(["fetch", "origin"], at: workspace)
                            try self.git(["rebase", "origin/main"], at: workspace)
                        }
                        do {
                            try self.git(["push", "origin", "HEAD:main"], at: workspace)
                        } catch {
                            throw self.conflict
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        let checkout = root.appendingPathComponent("verify", isDirectory: true)
        try git(["clone", bare.path, checkout.path])
        #expect(try String(contentsOf: checkout.appendingPathComponent("events/one.txt"), encoding: .utf8) == "one\n")
        #expect(try String(contentsOf: checkout.appendingPathComponent("events/two.txt"), encoding: .utf8) == "two\n")
        #expect(try git(["rev-list", "--count", "main"], at: checkout) == "3")
    }

    @Test func repeatedConflictsEndWithAClearErrorAtTheLimit() async throws {
        let attempts = Counter()
        let conflict = self.conflict
        do {
            _ = try await GitConflictRetry.run(maximumAttempts: 3, exhaustedMessage: "The board kept changing. Try again.") { _ in
                await attempts.increment()
                throw conflict
            }
            Issue.record("Expected retry exhaustion")
        } catch GitPontError.providerUnavailable(let message) {
            #expect(message == "The board kept changing. Try again.")
        }
        #expect(await attempts.value == 3)
    }
}
