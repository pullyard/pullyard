using System.Collections.Concurrent;
using System.Globalization;
using System.Text;

namespace PullYard.Core.Git;

public sealed record SessionWorktree(string Path, string WorkFolder, string Branch, string Name, string? Warning = null);

public static class WorktreeNames
{
    private const string Cyrillic = "абвгдеёжзийклмнопрстуфхцчшщъыьэюя";
    private const string CyrillicLatin = "abvgdeezzijklmnoprstufhccss-y-eua";
    public const int PathLimit = 180;

    public static string Slug(string text, int max = 40)
    {
        var sb = new StringBuilder();
        foreach (var c in text.Normalize(NormalizationForm.FormC).ToLowerInvariant())
        {
            var i = Cyrillic.IndexOf(c);
            if (i >= 0)
            {
                if (CyrillicLatin[i] != '-') sb.Append(CyrillicLatin[i]);
                continue;
            }
            switch (c)
            {
                case 'ß': sb.Append("ss"); continue;
                case 'æ': sb.Append("ae"); continue;
                case 'ø': sb.Append('o'); continue;
                case 'ł': sb.Append('l'); continue;
                case 'đ': sb.Append('d'); continue;
            }
            if (char.IsSurrogate(c))
            {
                sb.Append('-');
                continue;
            }
            foreach (var d in c.ToString().Normalize(NormalizationForm.FormD))
            {
                if (d is >= 'a' and <= 'z' or >= '0' and <= '9') sb.Append(d);
                else if (CharUnicodeInfo.GetUnicodeCategory(d) != UnicodeCategory.NonSpacingMark) sb.Append('-');
            }
        }
        var slug = string.Join('-', sb.ToString().Split('-', StringSplitOptions.RemoveEmptyEntries).Take(5));
        if (slug.Length > max) slug = slug[..max];
        slug = slug.Trim('-');
        return slug.Length > 0 ? slug : "session"[..Math.Min(max, 7)];
    }

    public static string Make(string title, string hex, string folder, int limit)
    {
        var room = limit - folder.Length - 2 - hex.Length;
        return $"{Slug(title, Math.Clamp(room, 1, 40))}-{hex}";
    }

    public static string Hex() => Guid.NewGuid().ToString("N")[..6];
}

public static class SessionWorktrees
{
    public const string ExcludeLine = "/.claude/worktrees/";
    private static readonly ConcurrentDictionary<string, SemaphoreSlim> Locks = new(StringComparer.OrdinalIgnoreCase);

    public static async Task<IDisposable> Lock(string commonDir, CancellationToken ct = default)
    {
        var gate = Locks.GetOrAdd(WorktreePaths.Real(commonDir), _ => new SemaphoreSlim(1, 1));
        await gate.WaitAsync(ct).ConfigureAwait(false);
        return new Releaser(gate);
    }

    private sealed class Releaser(SemaphoreSlim gate) : IDisposable
    {
        private int done;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref done, 1) == 0) gate.Release();
        }
    }

    private static string Line(string s) => s.TrimEnd('\r', '\n');

    public static async Task<string> CommonDir(string dir, GitRunner git, CancellationToken ct = default) => await GitDir(dir, "--git-common-dir", git, ct).ConfigureAwait(false);

    public static async Task<string> GitDir(string dir, string which, GitRunner git, CancellationToken ct = default)
    {
        var r = await git.Run(dir, new[] { "rev-parse", which }, null, ct).ConfigureAwait(false);
        if (!r.Ok) throw new GitException($"git rev-parse failed: {r.Reason}");
        var answer = Line(r.Out);
        if (answer.Length == 0) throw new GitException("git rev-parse failed: empty answer");
        return WorktreePaths.Clean(Path.IsPathRooted(answer) ? answer : Path.Combine(dir, answer));
    }

    public static async Task<bool> CanCreate(string folder, GitRunner? runner = null, CancellationToken ct = default)
    {
        var git = runner ?? GitRunner.Shared;
        if (WorktreePaths.IsWsl(folder) || !Directory.Exists(folder) || WorktreePaths.IsWorktree(folder)) return false;
        var r = await git.Run(folder, new[] { "rev-parse", "--is-inside-work-tree" }, null, ct).ConfigureAwait(false);
        if (r.Outcome == GitOutcome.Exit && r.Err.Contains("not a git repository", StringComparison.OrdinalIgnoreCase)) return false;
        if (r.Outcome == GitOutcome.NotStarted && !HasGitFolder(folder)) return false;
        if (!r.Ok) throw new GitException($"git rev-parse failed: {r.Reason}");
        return Line(r.Out) switch
        {
            "true" => WorktreePaths.Same(await GitDir(folder, "--git-dir", git, ct).ConfigureAwait(false), await CommonDir(folder, git, ct).ConfigureAwait(false)),
            "false" => false,
            var odd => throw new GitException($"git rev-parse failed: unexpected answer {odd}")
        };
    }

    private static bool HasGitFolder(string folder)
    {
        try
        {
            for (var at = WorktreePaths.Clean(folder); at is not null; at = Path.GetDirectoryName(at))
                if (WorktreePaths.Exists(Path.Combine(at, ".git"))) return true;
            return false;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return true;
        }
    }

    public static async Task<bool> Changed(string folder, GitRunner? runner = null, CancellationToken ct = default)
    {
        var git = runner ?? GitRunner.Shared;
        await GitFilters.CheckPullRequest(folder, git, ct).ConfigureAwait(false);
        var r = await git.Run(folder, new[] { "status", "--porcelain" }, null, ct).ConfigureAwait(false);
        return r.Ok ? r.Out.Trim().Length > 0 : throw new GitException($"git status failed: {r.Reason}");
    }

    public static async Task<bool?> HasChanges(string folder, GitRunner? runner = null, CancellationToken ct = default)
    {
        try
        {
            return await Changed(folder, runner, ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    public static void Exclude(string commonDir)
    {
        try
        {
            var info = Path.Combine(commonDir, "info");
            Directory.CreateDirectory(info);
            var file = Path.Combine(info, "exclude");
            var text = File.Exists(file) ? File.ReadAllText(file) : "";
            if (text.Split('\n').Any(l => l.Trim() == ExcludeLine)) return;
            var newline = text.Contains("\r\n") ? "\r\n" : "\n";
            var lead = text.Length > 0 && !text.EndsWith('\n') ? newline : "";
            File.AppendAllText(file, lead + ExcludeLine + newline, new UTF8Encoding(false));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }

    public static async Task<string> OpenedRoot(string folder, string topLevel, GitRunner git, CancellationToken ct = default)
    {
        var top = WorktreePaths.Clean(topLevel);
        var r = await git.Run(folder, new[] { "rev-parse", "--show-prefix" }, null, ct).ConfigureAwait(false);
        if (!r.Ok) return top;
        var root = WorktreePaths.Clean(folder);
        foreach (var _ in Line(r.Out).Split('/', StringSplitOptions.RemoveEmptyEntries)) root = Path.GetDirectoryName(root) ?? root;
        return WorktreePaths.Same(root, top) ? root : top;
    }

    public static async Task<SessionWorktree> Create(string folder, string title, GitRunner? runner = null, CancellationToken ct = default, int? pathLimit = null)
    {
        var git = runner ?? GitRunner.Shared;
        var top = await git.Run(folder, new[] { "rev-parse", "--show-toplevel" }, null, ct).ConfigureAwait(false);
        if (top.Outcome is GitOutcome.Timeout or GitOutcome.NotStarted) throw new GitException($"git rev-parse failed: {top.Reason}");
        if (!top.Ok || Line(top.Out).Length == 0) throw new GitException($"{folder} is not a git repository");
        var common = await CommonDir(folder, git, ct).ConfigureAwait(false);
        var root = await OpenedRoot(folder, Line(top.Out), git, ct).ConfigureAwait(false);
        var home = root;
        if (!WorktreePaths.Same(await GitDir(folder, "--git-dir", git, ct).ConfigureAwait(false), common))
            home = (await WorktreeList.Load(folder, git, ct).ConfigureAwait(false))[0].Path;
        using var gate = await Lock(common, ct).ConfigureAwait(false);
        Exclude(common);
        var head = await git.Run(folder, new[] { "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, null, ct).ConfigureAwait(false);
        if (head.Outcome is GitOutcome.Timeout or GitOutcome.NotStarted) throw new GitException($"git rev-parse failed: {head.Reason}");
        if (!head.Ok) throw new GitException("The repository has no commits yet");
        var parent = Path.Combine(home, ".claude", "worktrees");
        var limit = pathLimit ?? (OperatingSystem.IsWindows() ? WorktreeNames.PathLimit : int.MaxValue);
        string name = "", path = "", branch = "";
        for (var attempt = 0; ; attempt++)
        {
            name = WorktreeNames.Make(title, WorktreeNames.Hex(), parent, limit);
            path = Path.Combine(parent, name);
            branch = "claude/" + name;
            if (!WorktreePaths.Exists(path) && await RefSha(folder, "refs/heads/" + branch, git, ct).ConfigureAwait(false) is null) break;
            if (attempt == 4) throw new GitException("git worktree add failed");
        }
        var add = await git.Run(folder, new[] { "worktree", "add", "--no-track", "-b", branch, path, "HEAD" }, null, ct).ConfigureAwait(false);
        string? warning = null;
        if (await AddedDespite(add, folder, path, branch, Line(head.Out), git).ConfigureAwait(false)) warning = add.Reason;
        else if (!add.Ok)
        {
            var message = add.Outcome == GitOutcome.Exit && add.Err.Trim().Length == 0 ? "git worktree add failed" : add.Outcome == GitOutcome.Exit ? add.Err.Trim() : $"git worktree add failed: {add.Reason}";
            if (await StillRegistered(folder, path, git).ConfigureAwait(false)) message += $"\nThe folder {path} is registered as a worktree and was left in place.";
            throw new GitException(message);
        }
        var work = path;
        var relative = Path.GetRelativePath(root, WorktreePaths.Clean(folder));
        if (relative != "." && !relative.StartsWith("..") && !Path.IsPathRooted(relative) && Directory.Exists(Path.Combine(path, relative))) work = Path.Combine(path, relative);
        return new SessionWorktree(path, work, branch, name, warning);
    }

    internal static async Task<bool> AddedDespite(GitResult add, string folder, string path, string branch, string head, GitRunner git)
    {
        if (add.Outcome != GitOutcome.Exit) return false;
        try
        {
            return WorktreeList.Find(await WorktreeList.Load(folder, git).ConfigureAwait(false), path) is { Locked: null, Prunable: false } entry && entry.Branch == branch && entry.Head == head;
        }
        catch (GitException)
        {
            return false;
        }
    }

    private static async Task<bool> StillRegistered(string folder, string path, GitRunner git)
    {
        try
        {
            return WorktreeList.Find(await WorktreeList.Load(folder, git).ConfigureAwait(false), path) is not null;
        }
        catch (GitException)
        {
            return false;
        }
    }

    public static async Task<string?> RefSha(string dir, string name, GitRunner git, CancellationToken ct = default)
    {
        var r = await git.Run(dir, new[] { "for-each-ref", "--format=%(refname) %(objectname)", name }, null, ct).ConfigureAwait(false);
        if (!r.Ok) throw new GitException($"git for-each-ref failed: {r.Reason}");
        return r.Out.Replace("\r", "").Split('\n').Select(l => l.Split(' ')).FirstOrDefault(p => p.Length == 2 && p[0] == name)?[1];
    }
}
