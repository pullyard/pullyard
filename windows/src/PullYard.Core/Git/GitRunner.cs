using System.Diagnostics;
using System.Text;

namespace PullYard.Core.Git;

public enum GitOutcome { Ok, Exit, Timeout, NotStarted }

public sealed record GitResult(GitOutcome Outcome, string Out, string Err, int Code)
{
    public bool Ok => Outcome == GitOutcome.Ok;

    public string Reason => Outcome switch
    {
        GitOutcome.Ok => "",
        GitOutcome.Timeout => "timed out",
        GitOutcome.NotStarted => Err.Trim().Length > 0 ? Err.Trim() : "git could not be started",
        _ => Err.Trim().Length > 0 ? Err.Trim() : $"exit {Code}"
    };

    public const string Missing = "Git was not found";

    public static GitResult Success(string output, string err = "") => new(GitOutcome.Ok, output, err, 0);
    public static GitResult Exited(int code, string err, string output = "") => new(GitOutcome.Exit, output, err, code);
    public static GitResult TimedOut { get; } = new(GitOutcome.Timeout, "", "", -1);
    public static GitResult NotStarted(string reason) => new(GitOutcome.NotStarted, "", reason, -1);
}

public sealed class GitRunner
{
    public static GitRunner Shared { get; } = new();

    internal Func<string, IReadOnlyList<string>, GitResult?>? Hook { get; set; }
    public string? Program { get; init; }
    internal string? HooksPath { get; init; }

    public GitRunner WithoutHooks() => HooksPath is not null ? this : new GitRunner { Hook = Hook, Program = Program, HooksPath = EmptyFolder(Path.Combine(AppInfo.DataDirectory, "no-hooks")) };

    internal static string EmptyFolder(string path)
    {
        try
        {
            Directory.CreateDirectory(path);
            if (!WorktreePaths.IsLink(path) && !Directory.EnumerateFileSystemEntries(path).Any()) return path;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new GitException(e.Message);
        }
        throw new GitException($"{path} must be an empty folder.");
    }

    private static readonly HashSet<string> Writes = new() { "add", "branch", "checkout", "clone", "commit", "fetch", "init", "merge", "push", "rebase", "reset", "stash", "update-ref", "worktree" };

    public static TimeSpan DefaultTimeout(IReadOnlyList<string> args)
    {
        var i = CommandIndex(args);
        var command = i < args.Count ? args[i] : "";
        return TimeSpan.FromSeconds(command switch
        {
            "rev-parse" => 10,
            "status" or "fetch" => 60,
            "checkout" => 120,
            "worktree" when i + 1 < args.Count && args[i + 1] is "add" or "remove" => 120,
            _ => 30
        });
    }

    public static string Command(IReadOnlyList<string> args)
    {
        var i = CommandIndex(args);
        return i < args.Count ? args[i] : "";
    }

    private static int CommandIndex(IReadOnlyList<string> args)
    {
        var i = 0;
        while (i + 1 < args.Count && args[i] == "-c") i += 2;
        return i;
    }

    public Task<GitResult> Run(string dir, params string[] args) => Run(dir, args, null);

    public async Task<GitResult> Run(string dir, IReadOnlyList<string> args, TimeSpan? timeout, CancellationToken ct = default)
    {
        if (Hook?.Invoke(dir, args) is { } canned) return canned;
        var psi = new ProcessStartInfo(Program ?? GitCli.Binary)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var a in new[] { "-C", dir, "-c", "core.quotepath=off", "-c", "core.fsmonitor=false", "-c", "submodule.recurse=false" }) psi.ArgumentList.Add(a);
        if (OperatingSystem.IsWindows())
        {
            psi.ArgumentList.Add("-c");
            psi.ArgumentList.Add("core.longpaths=true");
        }
        if (HooksPath is not null)
        {
            psi.ArgumentList.Add("-c");
            psi.ArgumentList.Add("core.hooksPath=" + HooksPath);
        }
        psi.ArgumentList.Add("--no-pager");
        foreach (var a in args) psi.ArgumentList.Add(a);
        foreach (var key in psi.Environment.Keys.Where(k => k.StartsWith("GIT_", StringComparison.OrdinalIgnoreCase)).ToList()) psi.Environment.Remove(key);
        psi.Environment["GIT_TERMINAL_PROMPT"] = "0";
        psi.Environment["GIT_PAGER"] = "cat";
        psi.Environment["LC_ALL"] = "C";
        if (!Writes.Contains(Command(args))) psi.Environment["GIT_OPTIONAL_LOCKS"] = "0";

        using var p = new Process { StartInfo = psi };
        try
        {
            if (!p.Start()) return GitResult.NotStarted("git could not be started");
        }
        catch (System.ComponentModel.Win32Exception e) when (e.NativeErrorCode is 2 or 3)
        {
            return GitResult.NotStarted(GitResult.Missing);
        }
        catch (Exception e)
        {
            return GitResult.NotStarted(e.Message);
        }
        try
        {
            p.StandardInput.Close();
        }
        catch (IOException)
        {
        }
        var output = p.StandardOutput.ReadToEndAsync();
        var error = p.StandardError.ReadToEndAsync();
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(timeout ?? DefaultTimeout(args));
        try
        {
            await Task.WhenAll(output, error, p.WaitForExitAsync(cts.Token)).WaitAsync(cts.Token).ConfigureAwait(false);
        }
        catch (Exception e)
        {
            try
            {
                p.Kill(true);
            }
            catch (Exception)
            {
            }
            await Task.WhenAny(Task.WhenAll(Quiet(output), Quiet(error), Quiet(p.WaitForExitAsync(CancellationToken.None))), Task.Delay(TimeSpan.FromSeconds(3), CancellationToken.None)).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            return e is OperationCanceledException ? GitResult.TimedOut : GitResult.NotStarted(e.Message);
        }
        return p.ExitCode == 0 ? GitResult.Success(output.Result, error.Result) : GitResult.Exited(p.ExitCode, error.Result, output.Result);
    }

    private static async Task Quiet(Task t)
    {
        try
        {
            await t.ConfigureAwait(false);
        }
        catch (Exception)
        {
        }
    }
}
