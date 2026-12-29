using System.Security.Cryptography;
using System.Text;

namespace PullYard.Core.Git;

public enum WorktreeBlock { NotRemovable, OpenSession, InUse, Locked, Submodules, NestedRepository, TooManyCommits }

public sealed class WorktreeCheckException(string what, string error) : Exception($"{what}: {error}")
{
    public string What { get; } = what;
    public string Error { get; } = error;
}

internal sealed record WorktreeMark(string Path, string Text);

public sealed class WorktreeUse
{
    public Func<string, Task<bool>> SessionOpen { get; init; } = _ => Task.FromResult(false);
    public Func<string, bool> IsProject { get; init; } = _ => false;
    public Func<string, Task> Release { get; init; } = _ => Task.CompletedTask;
    internal Func<string, string, bool> Move { get; init; } = WorktreeRemoval.Move;
    internal Func<string, uint> ReparseTag { get; init; } = WorktreePaths.ReparseTag;
    internal int ScanLimit { get; init; } = WorktreeSafety.ScanLimit;
}

public sealed record WorktreeReport
{
    public required string Main { get; init; }
    public required string CommonDir { get; init; }
    public required string Path { get; init; }
    public string Name => System.IO.Path.GetFileName(Path);
    public WorktreeBlock? Block { get; init; }
    public string BlockDetail { get; init; } = "";
    public IReadOnlyList<string> Changed { get; init; } = Array.Empty<string>();
    public string? Operation { get; init; }
    public IReadOnlyList<string> Ignored { get; init; } = Array.Empty<string>();
    public bool BuildFiles { get; init; }
    public string? Branch { get; init; }
    public string Head { get; init; } = "";
    public int OwnCommits { get; init; }
    public int Stashes { get; init; }
    public int? PullRequest { get; init; }
    public bool BranchIsOurs { get; init; }
    public string Fingerprint { get; init; } = "";
    public bool FingerprintComplete { get; init; } = true;
    public IReadOnlyList<string> LostCommits { get; init; } = Array.Empty<string>();
    public IReadOnlyList<string> LostTips { get; init; } = Array.Empty<string>();
    internal IReadOnlyList<WorktreeMark> Marks { get; init; } = Array.Empty<WorktreeMark>();

    public bool HasChanges => Changed.Count > 0 || Operation is not null;
    public bool DeletesBranch => Branch is not null && BranchIsOurs && OwnCommits == 0 && Stashes == 0;
    public string? SavedBranch => Branch is null && OwnCommits > 0 ? $"pullyard/saved-{Name}-{Head[..Math.Min(7, Head.Length)]}" : null;
    public IReadOnlyList<string> SavedLostBranches => LostTips.Select(LostBranch).ToList();

    internal static string LostBranch(string sha) => $"pullyard/saved-{sha[..Math.Min(7, sha.Length)]}";
}

public static class WorktreeSafety
{
    public const int FingerprintLimit = 2000;
    public const int ScanLimit = 1_000_000;
    public const int LostLimit = 20;
    private const int ShaBatch = 200;
    private static readonly TimeSpan ScanTime = TimeSpan.FromSeconds(60);

    private static readonly HashSet<string> BuildFolders = new(StringComparer.OrdinalIgnoreCase)
    {
        "node_modules", "target", "bin", "obj", "build", "dist", ".venv", ".gradle", "__pycache__", ".dart_tool", ".next"
    };

    private static readonly (string Marker, string Name)[] Operations =
    {
        ("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"), ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")
    };

    private static readonly string[] IncompleteMarkers = { "error:", "fatal:", "could not open", "cannot open", "unable to", "permission denied" };

    internal static async Task<string> Ask(GitRunner git, string dir, string what, CancellationToken ct, params string[] args)
    {
        var r = await git.Run(dir, args, null, ct).ConfigureAwait(false);
        if (!r.Ok) throw new WorktreeCheckException(what, r.Reason);
        if (IncompleteMarkers.Any(m => r.Err.Contains(m, StringComparison.OrdinalIgnoreCase))) throw new WorktreeCheckException(what, r.Err.Trim());
        return r.Out;
    }

    internal static async Task<int> Count(GitRunner git, string dir, string what, CancellationToken ct, params string[] args)
    {
        var text = (await Ask(git, dir, what, ct, args).ConfigureAwait(false)).Trim();
        return int.TryParse(text, out var n) && n >= 0 ? n : throw new WorktreeCheckException(what, $"unexpected answer {text}");
    }

    public static List<string> ParseStatus(string raw)
    {
        var files = new List<string>();
        var parts = raw.Split('\0');
        for (var i = 0; i < parts.Length; i++)
        {
            var entry = parts[i];
            if (entry.Length == 0) continue;
            if (entry.Length < 4 || entry[2] != ' ') throw new FormatException("unexpected status line");
            if (entry[0] is 'R' or 'C' || entry[1] is 'R' or 'C') i++;
            if (!entry.StartsWith("!!")) files.Add(entry[3..]);
        }
        return files;
    }

    public static List<string> ParseIgnored(string raw) =>
        raw.Split('\0').Where(e => e.StartsWith("!! ")).Select(e => e[3..]).ToList();

    public static List<string> ParseHidden(string raw, Func<string, bool> exists)
    {
        var files = new List<string>();
        foreach (var entry in raw.Split('\0'))
        {
            if (entry.Length == 0) continue;
            if (entry.Length < 3 || entry[1] != ' ') throw new FormatException("unexpected file line");
            if (char.IsLower(entry[0]) || (entry[0] == 'S' && exists(entry[2..]))) files.Add(entry[2..]);
        }
        return files.Distinct().ToList();
    }

    public static bool IsBuildFolder(string ignored) =>
        ignored.EndsWith('/') && BuildFolders.Contains(ignored.TrimEnd('/').Split('/')[^1]);

    public static int StashesOn(string branch, string list)
    {
        var names = new[] { branch, branch[(branch.LastIndexOf('/') + 1)..] };
        return list.Replace("\r", "").Split('\n').Count(line =>
        {
            var tab = line.IndexOf('\t');
            if (tab < 0) return false;
            var subject = line[(tab + 1)..];
            return names.Any(n => subject.StartsWith($"WIP on {n}:", StringComparison.Ordinal) || subject.StartsWith($"On {n}:", StringComparison.Ordinal));
        });
    }

    public static async Task<string?> Operation(string path, GitRunner git, CancellationToken ct = default)
    {
        foreach (var (marker, name) in Operations)
        {
            var answer = (await Ask(git, path, "for an unfinished operation", ct, "rev-parse", "--git-path", marker).ConfigureAwait(false)).TrimEnd('\r', '\n');
            if (answer.Length == 0) throw new WorktreeCheckException("for an unfinished operation", "empty answer");
            if (WorktreePaths.Exists(Path.IsPathRooted(answer) ? answer : Path.Combine(path, answer))) return name;
        }
        return null;
    }

    public static async Task<List<string>> Hidden(string path, GitRunner git, CancellationToken ct = default) =>
        ParseHidden(await Ask(git, path, "hidden changes", ct, "ls-files", "-v", "-z").ConfigureAwait(false), f => WorktreePaths.Exists(Path.Combine(path, f)));

    public static int? PullRequestNumber(string main, string path)
    {
        var name = Path.GetFileName(path);
        if (!name.StartsWith("pr-", StringComparison.Ordinal) || !int.TryParse(name[3..], out var n) || n <= 0 || name != $"pr-{n}") return null;
        return WorktreePaths.Same(path, PRWorktrees.NewPath(main, n)) || WorktreePaths.Same(path, PRWorktrees.LegacyPath(main, n)) ? n : null;
    }

    public static async Task<bool> IsRemovable(string path, IReadOnlyList<WorktreeEntry> list, WorktreeUse use, GitRunner git, CancellationToken ct = default)
    {
        if (list.Count == 0 || !WorktreePaths.Exists(path) || WorktreePaths.IsLink(path)) return false;
        var main = list[0].Path;
        var entry = WorktreeList.Find(list, path);
        if (entry is null || entry.Main || entry.Bare || use.IsProject(path)) return false;
        var pointer = Path.Combine(path, ".git");
        if (!File.Exists(pointer) || WorktreePaths.IsLink(pointer)) return false;
        var parent = Path.GetDirectoryName(WorktreePaths.Real(path)) ?? "";
        var home = Path.Combine(WorktreePaths.Real(main), ".claude", "worktrees");
        if (!string.Equals(parent, home, OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase) && PullRequestNumber(main, path) is null) return false;
        const string what = "the worktree";
        var top = (await Ask(git, path, what, ct, "rev-parse", "--show-toplevel").ConfigureAwait(false)).TrimEnd('\r', '\n');
        if (top.Length == 0 || !WorktreePaths.Same(top, path)) return false;
        try
        {
            return !WorktreePaths.Same(await SessionWorktrees.GitDir(path, "--git-dir", git, ct).ConfigureAwait(false), await SessionWorktrees.CommonDir(path, git, ct).ConfigureAwait(false));
        }
        catch (GitException e)
        {
            throw new WorktreeCheckException(what, e.Message);
        }
    }

    public static async Task<List<WorktreeEntry>> Removable(string folder, WorktreeUse use, GitRunner? runner = null, CancellationToken ct = default)
    {
        var git = runner ?? GitRunner.Shared;
        var list = await WorktreeList.Load(folder, git, ct).ConfigureAwait(false);
        var result = new List<WorktreeEntry>();
        foreach (var entry in list.Skip(1))
        {
            try
            {
                if (await IsRemovable(entry.Path, list, use, git, ct).ConfigureAwait(false)) result.Add(entry);
            }
            catch (Exception e) when (e is WorktreeCheckException or IOException or UnauthorizedAccessException)
            {
            }
        }
        return result;
    }

    public static async Task<WorktreeReport> Inspect(string worktree, WorktreeUse use, GitRunner? runner = null, CancellationToken ct = default)
    {
        try
        {
            return await Examine(WorktreePaths.Clean(worktree), use, (runner ?? GitRunner.Shared).WithoutHooks(), ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or GitException or ArgumentException or System.Security.SecurityException)
        {
            throw new WorktreeCheckException("the worktree", e.Message);
        }
    }

    private static async Task<WorktreeReport> Examine(string path, WorktreeUse use, GitRunner git, CancellationToken ct)
    {
        if (!WorktreePaths.Exists(path)) throw new WorktreeCheckException("the worktree", $"{path} does not exist");
        var list = WorktreeList.Parse(await Ask(git, path, "the worktree", ct, "worktree", "list", "--porcelain").ConfigureAwait(false));
        if (list.Count == 0) throw new WorktreeCheckException("the worktree", "no worktrees listed");
        list = list.Select(e => e with { Path = WorktreePaths.Clean(e.Path) }).ToList();
        var report = new WorktreeReport { Main = list[0].Path, CommonDir = await SessionWorktrees.CommonDir(path, git, ct).ConfigureAwait(false), Path = path };
        if (!await IsRemovable(path, list, use, git, ct).ConfigureAwait(false)) return report with { Block = WorktreeBlock.NotRemovable };
        if (await use.SessionOpen(path).ConfigureAwait(false)) return report with { Block = WorktreeBlock.OpenSession };
        if (WorktreeList.Find(list, path)?.Locked is { } reason) return report with { Block = WorktreeBlock.Locked, BlockDetail = reason };

        if (list.FirstOrDefault(e => !WorktreePaths.Same(e.Path, path) && WorktreePaths.Inside(path, e.Path)) is { } inner)
            return report with { Block = WorktreeBlock.NestedRepository, BlockDetail = inner.Path };

        var number = PullRequestNumber(report.Main, path);
        if (number is not null || WorktreeList.Find(list, path)?.Branch?.StartsWith("pullyard/pr-", StringComparison.Ordinal) == true)
            await Filters(path, report.Main, git, ct).ConfigureAwait(false);

        const string files = "for changed files";
        var status = await Ask(git, path, files, ct, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none").ConfigureAwait(false);
        var withIgnored = await Ask(git, path, "for ignored files", ct, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none", "--ignored=matching").ConfigureAwait(false);
        var tags = await Ask(git, path, "hidden changes", ct, "ls-files", "-v", "-z").ConfigureAwait(false);
        var changed = ParseStatus(status);
        ParseStatus(withIgnored);
        changed.AddRange(ParseHidden(tags, f => WorktreePaths.Exists(Path.Combine(path, f))).Where(f => !changed.Contains(f)).ToList());
        var ignored = ParseIgnored(withIgnored);
        var operation = await Operation(path, git, ct).ConfigureAwait(false);

        foreach (var line in (await Ask(git, path, "for submodules", ct, "ls-files", "-s", "-z").ConfigureAwait(false)).Split('\0'))
        {
            if (!line.StartsWith("160000 ")) continue;
            var tab = line.IndexOf('\t');
            var folder = Path.Combine(path, line[(tab + 1)..]);
            if (tab < 0 || (Directory.Exists(folder) && Directory.EnumerateFileSystemEntries(folder).Any())) return report with { Block = WorktreeBlock.Submodules };
        }
        var modules = Path.Combine(await SessionWorktrees.GitDir(path, "--git-dir", git, ct).ConfigureAwait(false), "modules");
        if (WorktreePaths.Exists(modules) && Directory.EnumerateFileSystemEntries(modules).Any()) return report with { Block = WorktreeBlock.Submodules };
        if (NestedRepository(path, use.ScanLimit, ct) is { } nested) return report with { Block = WorktreeBlock.NestedRepository, BlockDetail = nested };

        var symbolic = await git.Run(path, new[] { "symbolic-ref", "-q", "HEAD" }, null, ct).ConfigureAwait(false);
        string? branch = null;
        if (symbolic.Ok)
        {
            var name = symbolic.Out.TrimEnd('\r', '\n');
            if (!name.StartsWith("refs/heads/") || name.Length <= "refs/heads/".Length) throw new WorktreeCheckException("the branch", $"unexpected answer {name}");
            branch = name["refs/heads/".Length..];
        }
        else if (symbolic is not { Outcome: GitOutcome.Exit, Code: 1 })
        {
            throw new WorktreeCheckException("the branch", symbolic.Reason);
        }
        var head = (await Ask(git, path, "the branch", ct, "rev-parse", "--verify", "HEAD^{commit}").ConfigureAwait(false)).Trim();
        if (head.Length < 40 || !head.All(Uri.IsHexDigit)) throw new WorktreeCheckException("the branch", $"unexpected answer {head}");
        var own = await Own(git, path, branch, number, ct).ConfigureAwait(false);
        var stashes = branch is null ? 0 : StashesOn(branch, await Ask(git, path, "stashes", ct, "stash", "list", "--format=%gd%x09%gs").ConfigureAwait(false));

        var (lost, tips) = await Lost(git, path, number, ct).ConfigureAwait(false);
        if (tips.Count > LostLimit) return report with { Block = WorktreeBlock.TooManyCommits, BlockDetail = tips.Count.ToString(System.Globalization.CultureInfo.InvariantCulture) };

        var (marks, complete) = Marks(path, status, withIgnored, new[] { tags, head }, changed.Concat(ignored.Where(i => !IsBuildFolder(i))));
        return report with
        {
            Changed = changed,
            Operation = operation,
            Ignored = ignored.Where(i => !IsBuildFolder(i)).ToList(),
            BuildFiles = ignored.Any(IsBuildFolder),
            Branch = branch,
            Head = head,
            OwnCommits = own,
            Stashes = stashes,
            PullRequest = number,
            BranchIsOurs = branch is not null && (branch.StartsWith("claude/", StringComparison.Ordinal) || (number is { } n && branch == PRWorktrees.Branch(n))),
            Fingerprint = Print(marks),
            FingerprintComplete = complete,
            LostCommits = lost,
            LostTips = tips,
            Marks = marks
        };
    }

    private static async Task Filters(string path, string main, GitRunner git, CancellationToken ct)
    {
        try
        {
            await GitFilters.Check(path, new[] { main, path }, git, ct).ConfigureAwait(false);
        }
        catch (GitException e)
        {
            throw new WorktreeCheckException("the git filters", e.Message);
        }
    }

    internal static async Task<int> Own(GitRunner git, string dir, string? branch, int? number, CancellationToken ct)
    {
        const string what = "for commits that exist only here";
        var args = new List<string> { "rev-list", "--count", branch is null ? "HEAD" : "refs/heads/" + branch, "--not" };
        if (branch is not null) args.Add("--exclude=" + branch);
        args.Add("--branches");
        args.Add("--remotes");
        try
        {
            if (number is { } n && await SessionWorktrees.RefSha(dir, PRWorktrees.PullRef(n), git, ct).ConfigureAwait(false) is not null) args.Add(PRWorktrees.PullRef(n));
        }
        catch (GitException e)
        {
            throw new WorktreeCheckException(what, e.Message);
        }
        return await Count(git, dir, what, ct, args.ToArray()).ConfigureAwait(false);
    }

    private static async Task<(List<string> Commits, List<string> Tips)> Lost(GitRunner git, string dir, int? number, CancellationToken ct)
    {
        const string what = "for commits that are only in the history of this worktree";
        var tips = Shas(await Ask(git, dir, what, ct, "rev-list", "--walk-reflogs", "HEAD").ConfigureAwait(false), what);
        var known = new List<string> { "--not", "HEAD", "--branches", "--remotes", "--tags" };
        try
        {
            if (number is { } n && await SessionWorktrees.RefSha(dir, PRWorktrees.PullRef(n), git, ct).ConfigureAwait(false) is not null) known.Add(PRWorktrees.PullRef(n));
        }
        catch (GitException e)
        {
            throw new WorktreeCheckException(what, e.Message);
        }
        var lost = new HashSet<string>();
        var parents = new HashSet<string>();
        foreach (var batch in tips.Distinct().Chunk(ShaBatch))
        {
            var answer = await Ask(git, dir, what, ct, new[] { "rev-list", "--parents" }.Concat(batch).Concat(known).ToArray()).ConfigureAwait(false);
            foreach (var line in answer.Replace("\r", "").Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                var commits = Shas(line.Replace(' ', '\n'), what);
                if (commits.Count == 0) throw new WorktreeCheckException(what, "unexpected answer");
                lost.Add(commits[0]);
                parents.UnionWith(commits.Skip(1));
            }
        }
        return (lost.Order(StringComparer.Ordinal).ToList(), tips.Distinct().Where(t => lost.Contains(t) && !parents.Contains(t)).ToList());
    }

    private static List<string> Shas(string raw, string what)
    {
        var list = raw.Replace("\r", "").Split('\n', StringSplitOptions.RemoveEmptyEntries).ToList();
        return list.Find(l => l.Length < 40 || !l.All(Uri.IsHexDigit)) is { } odd ? throw new WorktreeCheckException(what, $"unexpected answer {odd}") : list;
    }

    private static readonly string[] RepositoryParts = { "HEAD", "objects", "refs" };

    private static bool IsRepositoryPart(string name) => RepositoryParts.Contains(name, OperatingSystem.IsLinux() ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase);

    internal static string? NestedRepository(string root, int limit, CancellationToken ct = default)
    {
        const string what = "for other repositories inside";
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var folders = new Stack<string>();
        folders.Push(root);
        var count = 0;
        try
        {
            while (folders.Count > 0)
            {
                ct.ThrowIfCancellationRequested();
                if (clock.Elapsed > ScanTime) throw new WorktreeCheckException(what, "the folder is too large");
                var folder = folders.Pop();
                var parts = 0;
                foreach (var child in new DirectoryInfo(folder).EnumerateFileSystemInfos())
                {
                    if (++count > limit) throw new WorktreeCheckException(what, "the folder has too many files");
                    if (child.Name.Equals(".git", StringComparison.OrdinalIgnoreCase))
                    {
                        if (folder == root) continue;
                        return folder;
                    }
                    if (IsRepositoryPart(child.Name) && ++parts == RepositoryParts.Length) return folder;
                    if ((child.Attributes & FileAttributes.Directory) == 0) continue;
                    if ((child.Attributes & FileAttributes.ReparsePoint) != 0 && child.LinkTarget is not null) continue;
                    folders.Push(child.FullName);
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            throw new WorktreeCheckException(what, e.Message);
        }
        return null;
    }

    internal static string Print(IEnumerable<WorktreeMark> marks)
    {
        var sb = new StringBuilder();
        foreach (var m in marks) sb.Append(m.Path.Length).Append(':').Append(m.Path).Append(m.Text.Length).Append(':').Append(m.Text);
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(sb.ToString())));
    }

    internal static IEnumerable<WorktreeMark> Without(IEnumerable<WorktreeMark> marks, IReadOnlyList<string> links) =>
        marks.Where(m => !links.Any(l => Holds(l, m.Path) || Holds(m.Path, l)));

    private static bool Holds(string folder, string path) =>
        folder.Length > 0 && (path.Equals(folder, StringComparison.OrdinalIgnoreCase) || path.StartsWith(folder + "/", StringComparison.OrdinalIgnoreCase));

    private static (List<WorktreeMark> Marks, bool Complete) Marks(string root, string status, string withIgnored, IEnumerable<string> raw, IEnumerable<string> files)
    {
        var marks = raw.Select(r => new WorktreeMark("", r)).ToList();
        foreach (var entry in status.Split('\0').Concat(withIgnored.Split('\0')))
            marks.Add(new WorktreeMark((entry.Length > 3 && entry[2] == ' ' ? entry[3..] : entry).TrimEnd('/'), entry));
        var count = 0;
        var complete = true;
        void Add(FileSystemInfo info, string name)
        {
            if (++count > FingerprintLimit)
            {
                complete = false;
                return;
            }
            var size = info is FileInfo { Exists: true } f ? $"{f.Length}\t" : "";
            marks.Add(new WorktreeMark(name, size + (info.Exists ? info.LastWriteTimeUtc.Ticks.ToString() : "missing")));
            if (info is not DirectoryInfo { Exists: true, LinkTarget: null } d) return;
            foreach (var child in d.EnumerateFileSystemInfos().OrderBy(c => c.Name, StringComparer.Ordinal))
            {
                if (!complete) return;
                Add(child, name + "/" + child.Name);
            }
        }
        foreach (var name in files)
        {
            if (!complete) break;
            var full = Path.Combine(root, name.TrimEnd('/'));
            Add(Directory.Exists(full) ? new DirectoryInfo(full) : new FileInfo(full), name.TrimEnd('/'));
        }
        return (marks, complete);
    }
}
