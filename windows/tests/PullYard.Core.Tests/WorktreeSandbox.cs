using PullYard.Core.Git;

namespace PullYard.Core.Tests;

public abstract class WorktreeSandbox : IDisposable
{
    protected readonly string Root = Path.Combine(Path.GetTempPath(), "wts-" + Guid.NewGuid().ToString("N"));
    protected string Origin => Path.Combine(Root, "o", "r");
    protected string Clone => Path.Combine(Root, "work", "r");

    protected static async Task<string> Git(string dir, params string[] args)
    {
        var r = await GitRunner.Shared.Run(dir, new[] { "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always" }.Concat(args).ToArray());
        return r.Ok ? r.Out.TrimEnd('\r', '\n') : throw new InvalidOperationException($"git {string.Join(' ', args)}: {r.Reason}");
    }

    protected static async Task Commit(string dir, string file, string text, string message)
    {
        File.WriteAllText(Path.Combine(dir, file), text);
        await Git(dir, "add", "-f", "--", file);
        await Git(dir, "commit", "--quiet", "-m", message);
    }

    protected async Task Setup()
    {
        Directory.CreateDirectory(Origin);
        Directory.CreateDirectory(Path.Combine(Root, "work"));
        await Git(Origin, "init", "--quiet", "-b", "main");
        Directory.CreateDirectory(Path.Combine(Origin, "sub"));
        File.WriteAllText(Path.Combine(Origin, "sub", "s.txt"), "s");
        File.WriteAllText(Path.Combine(Origin, ".gitignore"), ".env\nnode_modules/\ndata/\n");
        await Git(Origin, "add", ".");
        await Commit(Origin, "a.txt", "a", "base");
        await Git(Origin, "checkout", "--quiet", "-b", "feature");
        await Commit(Origin, "b.txt", "b", "pr");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        await Git(Origin, "checkout", "--quiet", "main");
        await Git(Root, "clone", "--quiet", Origin, Clone);
    }

    protected static async Task<bool> HasBranch(string dir, string branch) => await SessionWorktrees.RefSha(dir, "refs/heads/" + branch, GitRunner.Shared) is not null;

    public void Dispose()
    {
        try
        {
            foreach (var f in Directory.EnumerateFiles(Root, "*", SearchOption.AllDirectories)) File.SetAttributes(f, FileAttributes.Normal);
            Directory.Delete(Root, true);
        }
        catch
        {
        }
    }
}
