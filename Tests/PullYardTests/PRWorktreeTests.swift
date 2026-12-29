import XCTest
@testable import PullYard

final class PRWorktreeTests: XCTestCase {
    private var root: URL!
    private var origin: String { root.appendingPathComponent("o/r").path }
    private var clone: String { root.appendingPathComponent("work/r").path }
    private let repo = RepoRef(owner: "o", name: "r")

    private func git(_ args: [String], in dir: String) throws -> String {
        try PRWorktrees.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args, in: dir)
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root.appendingPathComponent("work").path, withIntermediateDirectories: true)
        try git(["init", "--quiet", "-b", "main"], in: origin)
        try "a".write(toFile: origin + "/a.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: origin)
        try git(["commit", "--quiet", "-m", "base"], in: origin)
        try git(["checkout", "--quiet", "-b", "feature"], in: origin)
        try "b".write(toFile: origin + "/b.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: origin)
        try git(["commit", "--quiet", "-m", "pr"], in: origin)
        try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        try git(["checkout", "--quiet", "main"], in: origin)
        try git(["clone", "--quiet", origin, clone], in: root.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreatesWorktreeAtPRHeadWithoutTouchingClone() throws {
        let wt = try PRWorktrees.prepare(clone: clone, repo: repo, number: 7)
        XCTAssertEqual(wt.path, root.appendingPathComponent("work/r/.claude/worktrees/pr-7").standardizedFileURL.path)
        XCTAssertEqual(wt.remote, "origin")
        XCTAssertFalse(wt.reused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt.path + "/b.txt"))
        XCTAssertEqual(wt.headOid, try git(["rev-parse", "feature"], in: origin))
        XCTAssertEqual(try git(["branch", "--show-current"], in: wt.path), "pullyard/pr-7")
        XCTAssertEqual(try git(["branch", "--show-current"], in: clone), "main")
        XCTAssertFalse(FileManager.default.fileExists(atPath: clone + "/b.txt"))
        XCTAssertEqual(PRWorktrees.existing(clone: clone, number: 7), wt.path)
        XCTAssertEqual(try git(["status", "--porcelain"], in: clone), "")
        XCTAssertEqual(ProjectRoot.of(wt.path), URL(fileURLWithPath: clone).standardizedFileURL.path)
    }

    func testReuseUpdatesCleanWorktreeAndKeepsDirtyOne() throws {
        _ = try PRWorktrees.prepare(clone: clone, repo: repo, number: 7)
        try git(["checkout", "--quiet", "feature"], in: origin)
        try "c".write(toFile: origin + "/c.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: origin)
        try git(["commit", "--quiet", "-m", "more"], in: origin)
        try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        let updated = try PRWorktrees.prepare(clone: clone, repo: repo, number: 7)
        XCTAssertTrue(updated.reused)
        XCTAssertFalse(updated.dirty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.path + "/c.txt"))

        try "local".write(toFile: updated.path + "/b.txt", atomically: true, encoding: .utf8)
        let dirty = try PRWorktrees.prepare(clone: clone, repo: repo, number: 7)
        XCTAssertTrue(dirty.dirty)
        XCTAssertEqual(try String(contentsOfFile: dirty.path + "/b.txt", encoding: .utf8), "local")
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))

        try git(["checkout", "--quiet", "--", "b.txt"], in: dirty.path)
        try PRWorktrees.remove(clone: clone, number: 7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirty.path))
        XCTAssertNil(PRWorktrees.existing(clone: clone, number: 7))
        XCTAssertFalse(try git(["branch", "--list"], in: clone).contains("pullyard/pr-7"))
    }

    func testMissingPullRefFails() {
        XCTAssertThrowsError(try PRWorktrees.prepare(clone: clone, repo: repo, number: 99))
    }

    func testRemoteMatching() {
        let remotes = "fork\tgit@github.com:me/r.git (fetch)\nupstream\thttps://github.com/O/R.git (fetch)\n"
        XCTAssertEqual(PRWorktrees.remote(for: repo, remotes: remotes), "upstream")
        XCTAssertNil(PRWorktrees.remote(for: RepoRef(owner: "x", name: "y"), remotes: remotes))
    }

    private func pullRequest(head: String = "feature", base: String = "main", from source: String? = "o/r") throws -> PullRequestDetail {
        let json: [String: Any] = [
            "id": "PR_1", "number": 7, "title": "T", "url": "u", "state": "OPEN", "isDraft": false, "merged": false, "mergeable": "MERGEABLE",
            "body": "", "bodyHTML": "", "createdAt": "2026-01-01T00:00:00Z", "headRefName": head, "baseRefName": base, "headRefOid": "abc",
            "headRepository": source.map { ["nameWithOwner": $0] as Any } ?? NSNull(), "additions": 1, "deletions": 1, "changedFiles": 1, "viewerCanUpdate": true, "viewerDidAuthor": false,
            "labels": ["nodes": []], "assignees": ["nodes": []], "reviewRequests": ["nodes": []], "latestOpinionatedReviews": ["nodes": []],
            "lastCommit": ["nodes": []], "allCommits": ["nodes": []], "timelineItems": ["nodes": []], "reviewThreads": ["nodes": []]
        ]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PullRequestDetail.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testPromptAdaptation() throws {
        let pr = try pullRequest()
        let wt = PRWorktree(path: "/tmp/r-worktrees/pr-7", branch: "pullyard/pr-7", remote: "upstream", headOid: "abcdef1234567890", reused: false, dirty: false)
        let prompt = FixPrompt.build(pr: pr, repo: repo, threads: [], general: [], options: FixOptions(commit: true, push: true, replyAndResolve: false))
        let adapted = PRWorktrees.adapt(prompt, worktree: wt, pr: pr, repo: repo)
        XCTAssertFalse(adapted.contains(FixPrompt.checkoutStep(7)))
        XCTAssertTrue(adapted.contains("isolated git worktree at /tmp/r-worktrees/pr-7"))
        XCTAssertTrue(adapted.contains("`git push upstream HEAD:feature`"))
        let other = PRWorktrees.adapt("Custom prompt", worktree: wt, pr: pr, repo: RepoRef(owner: "up", name: "r"))
        XCTAssertTrue(other.hasPrefix("You are working in an isolated git worktree"))
        let fork = PRWorktrees.adapt(prompt, worktree: wt, pr: pr, repo: RepoRef(owner: "up", name: "r"))
        XCTAssertTrue(fork.contains("ask me before pushing: this pull request's branch lives in the fork o/r"))
        let conflicts = PRWorktrees.adapt(ConflictPrompt.build(pr: pr, repo: repo, files: ["a"], push: true), worktree: wt, pr: pr, repo: repo)
        XCTAssertFalse(conflicts.contains(FixPrompt.checkoutStep(7)))
        XCTAssertTrue(conflicts.contains("isolated git worktree"))
    }

    private func write(_ text: String, _ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func commit(_ file: String, in dir: String) throws -> String {
        try write(UUID().uuidString, dir + "/" + file)
        _ = try git(["add", "-f", file], in: dir)
        _ = try git(["commit", "--quiet", "-m", file], in: dir)
        return try git(["rev-parse", "HEAD"], in: dir)
    }

    @discardableResult
    private func updatePullRequest(_ file: String = "more.txt") throws -> String {
        _ = try git(["checkout", "--quiet", "feature"], in: origin)
        let head = try commit(file, in: origin)
        _ = try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        _ = try git(["checkout", "--quiet", "main"], in: origin)
        return head
    }

    private func prepare() throws -> PRWorktree { try PRWorktrees.prepare(clone: clone, repo: repo, number: 7) }

    func testReopeningKeepsUnpushedCommits() throws {
        let path = try prepare().path
        let mine = try commit("mine.txt", in: path)
        try updatePullRequest()
        let kept = try prepare()
        XCTAssertEqual(kept.headOid, mine)
        XCTAssertEqual(kept.ownCommits, 1)
        XCTAssertFalse(kept.dirty)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: path), mine)
        XCTAssertTrue(PRWorktrees.adapt("x", worktree: kept, pr: try pullRequest(), repo: repo).contains("1 local commit that is not on the pull request"))
    }

    func testReopeningKeepsCommitsOfTheBranchWhenAnotherOneIsCheckedOut() throws {
        let path = try prepare().path
        let mine = try commit("mine.txt", in: path)
        _ = try git(["checkout", "--quiet", "--detach", "HEAD~1"], in: path)
        try updatePullRequest()
        XCTAssertEqual(try prepare().ownCommits, 1)
        XCTAssertEqual(try git(["rev-parse", "pullyard/pr-7"], in: clone), mine)
    }

    func testReopeningKeepsHiddenEditsAndUnfinishedMerges() throws {
        let path = try prepare().path, before = try git(["rev-parse", "HEAD"], in: path)
        _ = try git(["update-index", "--assume-unchanged", "b.txt"], in: path)
        try write("hidden", path + "/b.txt")
        try updatePullRequest()
        XCTAssertTrue(try prepare().dirty)
        XCTAssertEqual(try String(contentsOfFile: path + "/b.txt", encoding: .utf8), "hidden")
        _ = try git(["update-index", "--no-assume-unchanged", "b.txt"], in: path)
        _ = try git(["checkout", "--quiet", "--", "b.txt"], in: path)
        try write(before, try git(["rev-parse", "--absolute-git-dir"], in: path) + "/MERGE_HEAD")
        XCTAssertTrue(try prepare().dirty)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: path), before)
    }

    func testReopeningKeepsEverythingWhenGitCannotTell() throws {
        let path = try prepare().path, before = try git(["rev-parse", "HEAD"], in: path)
        try updatePullRequest()
        try write("broken", try git(["rev-parse", "--absolute-git-dir"], in: path) + "/index")
        let kept = try prepare()
        XCTAssertTrue(kept.dirty)
        XCTAssertEqual(kept.headOid, before)
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/b.txt"))
    }

    func testReopeningNeverTouchesTheMainCheckout() throws {
        let path = try prepare().path
        try FileManager.default.removeItem(atPath: path + "/.git")
        try updatePullRequest()
        XCTAssertThrowsError(try prepare())
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertEqual(try git(["branch", "--show-current"], in: clone), "main")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/b.txt"))
    }

    func testReopeningDoesNotOverwriteIgnoredFiles() throws {
        let path = try prepare().path
        try write("secret\n", try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) + "/info/exclude")
        try write("mine", path + "/secret")
        try updatePullRequest("secret")
        XCTAssertThrowsError(try prepare())
        XCTAssertEqual(try String(contentsOfFile: path + "/secret", encoding: .utf8), "mine")
    }

    func testCommitsOfADeletedWorktreeFolderAreSaved() throws {
        let path = try prepare().path
        let mine = try commit("mine.txt", in: path)
        _ = try git(["checkout", "--quiet", "--detach"], in: path)
        let detached = try commit("detached.txt", in: path)
        try FileManager.default.removeItem(atPath: path)
        let fresh = try prepare()
        XCTAssertFalse(fresh.reused)
        XCTAssertEqual(try git(["rev-parse", "pullyard/pr-7-saved-\(mine.prefix(7))"], in: clone), mine)
        XCTAssertEqual(try git(["rev-parse", "pullyard/pr-7-saved-\(detached.prefix(7))"], in: clone), detached)
    }

    func testAFolderOrLinkInTheWayIsRefused() throws {
        let path = PRWorktrees.path(clone: clone, number: 7)
        try write("mine", path + "/notes.txt")
        XCTAssertThrowsError(try prepare())
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/notes.txt"))
        let elsewhere = root.appendingPathComponent("elsewhere").path
        try FileManager.default.moveItem(atPath: path, toPath: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
        XCTAssertThrowsError(try prepare())
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere + "/notes.txt"))
    }

    func testRemovingKeepsTheBranchWithOwnCommits() throws {
        let path = try prepare().path
        let mine = try commit("mine.txt", in: path)
        try PRWorktrees.remove(clone: clone, number: 7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(try git(["rev-parse", "pullyard/pr-7"], in: clone), mine)
    }

    func testRemovingSavesCommitsOnNoBranch() throws {
        let path = try prepare().path
        _ = try git(["checkout", "--quiet", "--detach"], in: path)
        let mine = try commit("mine.txt", in: path)
        _ = try git(["checkout", "--quiet", "pullyard/pr-7"], in: path)
        try PRWorktrees.remove(clone: clone, number: 7)
        XCTAssertEqual(try git(["rev-parse", "pullyard/saved-\(mine.prefix(7))"], in: clone), mine)
    }

    func testRemovingRefusesNestedRepositoriesAndWorktrees() throws {
        let path = try prepare().path
        try write("build/\nnested/\n.claude/\n", try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) + "/info/exclude")
        for inside in ["build/deep/clone", "nested"] {
            try FileManager.default.createDirectory(atPath: path + "/" + inside, withIntermediateDirectories: true)
            _ = try git(["init", "--quiet"], in: path + "/" + inside)
            XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7, losing: ["nested/"])) {
                XCTAssertTrue($0.localizedDescription.hasPrefix("Another repository or worktree is inside"), $0.localizedDescription)
            }
            try FileManager.default.removeItem(atPath: path + "/" + inside)
        }
        _ = try git(["worktree", "add", "--quiet", "-b", "inner", path + "/.claude/worktrees/inner"], in: path)
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7, losing: [".claude/"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/.claude/worktrees/inner/a.txt"))
    }

    func testRemovingNamesIgnoredFilesFirst() throws {
        let path = try prepare().path
        try write(".env\nbuild/\n", try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) + "/info/exclude")
        try write("x", path + "/build/a.o")
        try write("key", path + "/.env")
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7)) { XCTAssertEqual($0 as? WorktreeIgnoredFiles, .init(files: [".env"])) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/.env"))
        try PRWorktrees.remove(clone: clone, number: 7, losing: [".env"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testUntrackedFilesBlockRemovalEvenWhenGitIsToldToHideThem() throws {
        let path = try prepare().path
        _ = try git(["config", "status.showUntrackedFiles", "no"], in: clone)
        try write("mine", path + "/new.txt")
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/new.txt"))
    }

    func testAnUntouchedPackageCheckoutDoesNotBlock() throws {
        let path = try prepare().path, package = path + "/.build/checkouts/dep"
        try write(".build/\n", try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) + "/info/exclude")
        _ = try git(["clone", "--quiet", origin, package], in: root.path)
        XCTAssertNil(try WorktreeSafety.inspect(path).blocked)
        try commit("fix.txt", in: package)
        XCTAssertNotNil(try WorktreeSafety.inspect(path).blocked)
    }

    func testHooksOfThePullRequestDoNotRun() throws {
        let ran = root.appendingPathComponent("ran").path
        _ = try git(["checkout", "--quiet", "feature"], in: origin)
        for hook in ["post-checkout", "reference-transaction", "post-index-change"] {
            try write("#!/bin/sh\ntouch '\(ran)'\n", origin + "/.hooks/" + hook)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origin + "/.hooks/" + hook)
        }
        _ = try git(["add", "."], in: origin)
        _ = try git(["commit", "--quiet", "-m", "hooks"], in: origin)
        _ = try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        _ = try git(["checkout", "--quiet", "main"], in: origin)
        _ = try git(["config", "core.hooksPath", ".hooks"], in: clone)
        let path = try prepare().path
        try updatePullRequest()
        XCTAssertTrue(FileManager.default.fileExists(atPath: try prepare().path + "/more.txt"))
        _ = try prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
        XCTAssertTrue(Git.run(["checkout", "-q", "--detach"], in: path).ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ran), "the hook works when nobody turns it off")
    }

    func testADeletedForkIsNeverAPushTarget() throws {
        let pr = try pullRequest(from: nil), options = FixOptions(commit: true, push: true, replyAndResolve: false)
        let wt = PRWorktree(path: "/tmp/w", branch: "pullyard/pr-7", remote: "origin", headOid: "abc", reused: false, dirty: false)
        let found = FoundFixPrompt(text: "Do it", author: "a", date: nil, url: nil)
        let prompts = [
            FixPrompt.build(pr: pr, repo: repo, threads: [], general: [], options: options),
            ConflictPrompt.build(pr: pr, repo: repo, files: [], push: true),
            CIFixPrompt.build(pr: pr, repo: repo, failures: [], options: options, nonce: "n"),
            FixPromptExtractor.wrap(found, pr: pr, options: options),
            "Fix it and push (`git push`)."
        ]
        for prompt in prompts {
            let adapted = PRWorktrees.adapt(prompt, worktree: wt, pr: pr, repo: repo)
            XCTAssertFalse(adapted.contains("git push"), adapted)
            XCTAssertTrue(adapted.contains("not available"), adapted)
        }
        XCTAssertFalse(prompts.dropLast().contains { $0.contains("git push") })
    }

    func testBranchNamesOfAPullRequestAreNotCommands() throws {
        let bad = "x`touch${IFS}/tmp/p`;$(id)|'a"
        let pr = try pullRequest(head: bad, base: bad), options = FixOptions(commit: true, push: true, replyAndResolve: false)
        let wt = PRWorktree(path: "/tmp/w", branch: "pullyard/pr-7", remote: "origin", headOid: "abc", reused: false, dirty: false)
        for prompt in [FixPrompt.build(pr: pr, repo: repo, threads: [], general: [], options: options), ConflictPrompt.build(pr: pr, repo: repo, files: [], push: true),
                       CIFixPrompt.build(pr: pr, repo: repo, failures: [], options: options, nonce: "n")] {
            let adapted = PRWorktrees.adapt(prompt, worktree: wt, pr: pr, repo: repo)
            XCTAssertFalse(adapted.contains("$(") || adapted.contains("`touch") || adapted.contains("HEAD:"), adapted)
        }
        XCTAssertTrue(GitRefName.isPlain("feat/KEY-1_a.b"))
        XCTAssertFalse(GitRefName.isPlain("-d") || GitRefName.isPlain("") || GitRefName.isPlain("a\nb"))
        XCTAssertEqual(GitRefName.checkoutCommand("feat/a"), "git fetch origin feat/a && git checkout feat/a")
        XCTAssertEqual(GitRefName.checkoutCommand("a;'b"), "git fetch origin 'refs/heads/a;'\\''b' && git checkout --detach FETCH_HEAD")
    }

    func testALongErrorDoesNotHangAndATimeoutIsAFailure() throws {
        let noisy = try PRWorktrees.run("/bin/sh", ["-c", "head -c 400000 /dev/zero >&2; echo ok"], in: root.path, timeout: 20)
        XCTAssertEqual(noisy.out, "ok\n")
        XCTAssertEqual(noisy.err.utf8.count, 400_000)
        XCTAssertNotEqual(try PRWorktrees.run("/bin/sleep", ["20"], in: root.path, timeout: 0.3).status, 0)
    }

    func testAFilterThePullRequestCanChangeStopsEverything() throws {
        let ran = root.appendingPathComponent("filtered").path
        _ = try git(["checkout", "--quiet", "feature"], in: origin)
        try write("*.txt filter=evil\n", origin + "/.gitattributes")
        try write("touch '\(ran)'; cat\n", origin + "/tools/clean.sh")
        _ = try git(["add", "."], in: origin)
        _ = try git(["commit", "--quiet", "-m", "filter"], in: origin)
        _ = try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        _ = try git(["checkout", "--quiet", "main"], in: origin)
        let path = try prepare().path
        for key in ["clean", "smudge"] { _ = try git(["config", "filter.evil." + key, "sh tools/clean.sh"], in: clone) }
        try write("mine", path + "/b.txt")
        XCTAssertThrowsError(try prepare()) { XCTAssertTrue($0.localizedDescription.contains("evil"), $0.localizedDescription) }
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertNotNil(PipelineCleanup.look(at: path).kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
        XCTAssertEqual(try String(contentsOfFile: path + "/b.txt", encoding: .utf8), "mine")
        _ = try git(["config", "filter.evil.clean", "cat"], in: clone)
        _ = try git(["config", "filter.evil.smudge", "cat"], in: clone)
        XCTAssertTrue(try prepare().dirty)
        try write("[filter \"evil\"\n", clone + "/.git/config")
        XCTAssertThrowsError(try GitFilterCheck.run(in: clone, roots: [clone]))
    }

    func testWhichFilterCommandsAreSafe() {
        let roots = [clone]
        for command in ["", "git-lfs clean -- %f", "git-lfs filter-process", "\"git-crypt\" smudge", "cat", "/opt/homebrew/bin/git-lfs smudge -- %f", "/usr/bin/python3 /usr/local/lib/strip.py"] {
            XCTAssertTrue(GitFilterCheck.isSafe(command, roots: roots), command)
        }
        for command in ["./clean", "tools/clean %f", "sh clean", "python3 -m strip", "python clean.py", "cat; ./x", "$(x)", "`x`", clone + "/tools/x", "tool --config=./x", "tool \(clone)/x",
                        "tool ../x", "FOO=1 tool", "env ./x", "tool 'unclosed", "/tmp/../\(clone)/x"] {
            XCTAssertFalse(GitFilterCheck.isSafe(command, roots: roots), command)
        }
    }

    func testAnotherRemoteIsUsedOnlyWhenTheCommitIsTheSame() throws {
        let other = RepoRef(owner: "else", name: "where"), head = try git(["rev-parse", "feature"], in: origin)
        XCTAssertThrowsError(try PRWorktrees.prepare(clone: clone, repo: other, number: 7))
        XCTAssertThrowsError(try PRWorktrees.prepare(clone: clone, repo: other, number: 7, expecting: String(repeating: "a", count: 40)))
        XCTAssertNil(PRWorktrees.existing(clone: clone, number: 7))
        let wt = try PRWorktrees.prepare(clone: clone, repo: other, number: 7, expecting: head)
        XCTAssertEqual(wt.headOid, head)
        XCTAssertFalse(wt.pushable)
        let adapted = PRWorktrees.adapt("Push (`git push`).", worktree: wt, pr: try pullRequest(from: "else/where"), repo: other)
        XCTAssertFalse(adapted.contains("git push"), adapted)
        XCTAssertTrue(try prepare().pushable)
        _ = try git(["remote", "set-url", "--push", "origin", "https://example.com/some/fork.git"], in: clone)
        XCTAssertFalse(try prepare().pushable)
        try write("[broken", clone + "/.git/config")
        XCTAssertThrowsError(try prepare())
    }

    func testEveryLostCommitIsSaved() throws {
        let path = try prepare().path
        var tips: [String] = []
        for name in ["one", "two"] {
            _ = try git(["checkout", "--quiet", "--detach", "pullyard/pr-7"], in: path)
            try commit(name + "-a.txt", in: path)
            tips.append(try commit(name + "-b.txt", in: path))
        }
        _ = try git(["checkout", "--quiet", "pullyard/pr-7"], in: path)
        XCTAssertEqual(Set(try WorktreeSafety.inspect(path).strayCommits), Set(tips))
        try PRWorktrees.remove(clone: clone, number: 7)
        for tip in tips { XCTAssertEqual(try git(["rev-parse", "pullyard/saved-\(tip.prefix(7))"], in: clone), tip) }
    }

    func testEveryLostCommitOfADeletedFolderIsSaved() throws {
        let path = try prepare().path
        _ = try git(["checkout", "--quiet", "--detach"], in: path)
        let mine = try commit("mine.txt", in: path)
        _ = try git(["checkout", "--quiet", "pullyard/pr-7"], in: path)
        try FileManager.default.removeItem(atPath: path)
        _ = try prepare()
        XCTAssertEqual(try git(["rev-parse", "pullyard/pr-7-saved-\(mine.prefix(7))"], in: clone), mine)
    }

    func testMoreThanTwentyLostCommitsBlockRemoval() throws {
        let path = try prepare().path, tree = try git(["rev-parse", "HEAD^{tree}"], in: path)
        for i in 0..<21 {
            let loose = try git(["commit-tree", tree, "-p", "HEAD", "-m", "\(i)"], in: path)
            _ = try git(["update-ref", "--no-deref", "HEAD", loose], in: path)
            _ = try git(["symbolic-ref", "HEAD", "refs/heads/pullyard/pr-7"], in: path)
        }
        let state = try WorktreeSafety.inspect(path)
        XCTAssertEqual(state.strayCommits.count, 21)
        XCTAssertTrue(state.blocked?.contains("21") == true, state.blocked ?? "")
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(try git(["branch", "--list"], in: clone).contains("saved"))
    }

    func testABareRepositoryInsideBlocksRemoval() throws {
        let path = try prepare().path
        try write("build/\n.build/\n", try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) + "/info/exclude")
        XCTAssertNil(try WorktreeSafety.inspect(path).blocked)
        _ = try git(["clone", "--quiet", "--mirror", origin, path + "/.build/repositories/dep"], in: root.path)
        XCTAssertNil(try WorktreeSafety.inspect(path).blocked)
        _ = try git(["init", "--quiet", "--bare", path + "/build/store"], in: root.path)
        XCTAssertTrue(try WorktreeSafety.inspect(path).blocked?.contains("build/store") == true)
        XCTAssertThrowsError(try PRWorktrees.remove(clone: clone, number: 7))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/build/store/HEAD"))
    }

    func testReopeningLooksIntoSubmodulesAndDoesNotMoveThem() throws {
        let allow = ["-c", "protocol.file.allow=always"], library = root.appendingPathComponent("library").path
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        _ = try git(["init", "--quiet", "-b", "main"], in: library)
        try commit("lib.txt", in: library)
        _ = try git(["checkout", "--quiet", "feature"], in: origin)
        _ = try git(allow + ["submodule", "--quiet", "add", library, "lib"], in: origin)
        _ = try git(["config", "-f", ".gitmodules", "submodule.lib.ignore", "all"], in: origin)
        _ = try git(["add", "."], in: origin)
        _ = try git(["commit", "--quiet", "-m", "sub"], in: origin)
        _ = try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        let path = try prepare().path
        _ = try git(allow + ["submodule", "--quiet", "update", "--init"], in: path)
        let before = try git(["rev-parse", "HEAD"], in: path + "/lib")
        _ = try git(["config", "submodule.recurse", "true"], in: clone)
        try write("mine", path + "/lib/lib.txt")
        XCTAssertTrue(try prepare().dirty)
        XCTAssertEqual(try String(contentsOfFile: path + "/lib/lib.txt", encoding: .utf8), "mine")
        _ = try git(["checkout", "--quiet", "--", "lib.txt"], in: path + "/lib")

        let next = try commit("lib2.txt", in: origin + "/lib")
        _ = try git(["push", "--quiet", library, "HEAD:refs/heads/next"], in: origin + "/lib")
        _ = try git(["fetch", "--quiet", library, "next"], in: path + "/lib")
        _ = try git(["add", "-f", "lib"], in: origin)
        _ = try git(["commit", "--quiet", "-m", "bump"], in: origin)
        _ = try git(["update-ref", "refs/pull/7/head", "feature"], in: origin)
        let moved = try prepare()
        XCTAssertEqual(moved.headOid, try git(["rev-parse", "feature"], in: origin))
        XCTAssertNotEqual(before, next)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: path + "/lib"), before)
    }
}
