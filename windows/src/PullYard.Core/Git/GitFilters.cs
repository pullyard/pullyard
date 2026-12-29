using System.Text;
using System.Text.RegularExpressions;

namespace PullYard.Core.Git;

public static partial class GitFilters
{
    private const string Pattern = @"^filter\..*\.(clean|smudge|process)$";

    private static readonly HashSet<string> Interpreters = new(StringComparer.OrdinalIgnoreCase)
    {
        "sh", "bash", "dash", "zsh", "ksh", "fish", "busybox", "cmd", "powershell", "pwsh", "wscript", "cscript",
        "python", "pythonw", "py", "perl", "ruby", "node", "nodejs", "deno", "bun", "php", "lua", "tclsh", "osascript", "java", "dotnet", "go", "cargo", "swift",
        "npx", "npm", "pnpm", "yarn", "uv", "uvx", "poetry", "pipenv", "bundle", "make", "just",
        "env", "exec", "eval", "source", "command", "builtin", "xargs", "nice", "nohup", "time", "timeout", "sudo", "start", "winpty"
    };

    private static readonly HashSet<string> Known = new(StringComparer.OrdinalIgnoreCase) { "git-lfs", "git-crypt" };
    private static readonly HashSet<string> KnownGit = new(StringComparer.Ordinal) { "lfs", "crypt", "stripspace" };

    [GeneratedRegex(@"^[A-Za-z0-9][A-Za-z0-9_+.-]*$")]
    private static partial Regex BareName();

    [GeneratedRegex(@"^pr-[1-9][0-9]*$")]
    private static partial Regex PullRequestFolder();

    public static async Task Check(string dir, IReadOnlyList<string> roots, GitRunner git, CancellationToken ct = default)
    {
        var r = await git.Run(dir, new[] { "config", "-z", "--get-regexp", Pattern }, null, ct).ConfigureAwait(false);
        if (r is { Outcome: GitOutcome.Exit, Code: 1 }) return;
        if (!r.Ok) throw new GitException($"The git filters of this repository could not be checked: {r.Reason}");
        foreach (var entry in r.Out.Split('\0', StringSplitOptions.RemoveEmptyEntries))
        {
            var end = entry.IndexOf('\n');
            var (name, command) = end < 0 ? (entry, null) : (entry[..end], entry[(end + 1)..]);
            if (command is null || !IsSafe(command, roots))
                throw new GitException($"The git filter {name} runs “{command}”, which a pull request could change. Remove this filter from the git config or work on the pull request without a worktree.");
        }
    }

    public static async Task CheckPullRequest(string folder, GitRunner git, CancellationToken ct = default)
    {
        if (WorktreePaths.Locate(folder) is { } place && PullRequestFolder().IsMatch(place.Name))
            await Check(folder, new[] { place.Root, place.Path }, git, ct).ConfigureAwait(false);
    }

    internal static bool IsSafe(string command, IReadOnlyList<string> roots)
    {
        if (command.Trim().Length == 0) return true;
        if (Words(command) is not { Count: > 0 } words) return false;
        var program = words[0];
        if (Absolute(program) is { } full)
        {
            if (IsInside(full, roots)) return false;
            program = program[(program.LastIndexOfAny(new[] { '/', '\\' }) + 1)..];
        }
        if (!BareName().IsMatch(program)) return false;
        if (program.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) program = program[..^4];
        if (Interpreters.Contains(program) || Interpreters.Contains(program.TrimEnd("0123456789.-".ToCharArray()))) return false;
        var args = words.Skip(1).ToList();
        var known = Known.Contains(program);
        if (program.Equals("git", StringComparison.OrdinalIgnoreCase))
        {
            if (args.Count == 0 || !KnownGit.Contains(args[0])) return false;
            known = true;
        }
        return args.All(a => IsSafeArgument(a, known, roots));
    }

    private static bool IsSafeArgument(string word, bool known, IReadOnlyList<string> roots)
    {
        if (word is "%f" or "-" or "--" or "") return true;
        if (word.Contains('%')) return false;
        var value = word;
        if (word[0] == '-')
        {
            var equals = word.IndexOf('=');
            if (equals < 0) return word.IndexOfAny(new[] { '/', '\\', '.' }) < 0;
            value = word[(equals + 1)..];
        }
        if (Absolute(value) is { } full) return !IsInside(full, roots);
        if (value.IndexOfAny(new[] { '/', '\\', '.' }) >= 0) return false;
        return known || value.Length == 0 || !roots.Any(r => WorktreePaths.Exists(Path.Combine(r, value)));
    }

    private static string? Absolute(string word)
    {
        var drive = word.Length > 2 && char.IsAsciiLetter(word[0]) && word[1] == ':' && word[2] is '/' or '\\';
        if (!drive && !word.StartsWith('/')) return null;
        if (OperatingSystem.IsWindows() && word.Length > 2 && word[0] == '/' && char.IsAsciiLetter(word[1]) && word[2] == '/') return $"{word[1]}:{word[2..]}";
        return word;
    }

    private static bool IsInside(string path, IReadOnlyList<string> roots) => roots.Any(r => WorktreePaths.Inside(r, path) || WorktreePaths.Inside(WorktreePaths.Real(r), WorktreePaths.Real(path)));

    private static List<string>? Words(string command)
    {
        var words = new List<string>();
        var word = new StringBuilder();
        var open = false;
        var quote = '\0';
        for (var i = 0; i < command.Length; i++)
        {
            var c = command[i];
            if (quote == '\'')
            {
                if (c == '\'') quote = '\0';
                else word.Append(c);
            }
            else if (quote == '"')
            {
                if (c == '"') quote = '\0';
                else if (c is '$' or '`') return null;
                else if (c == '\\' && i + 1 < command.Length && command[i + 1] is '"' or '\\' or '$' or '`') word.Append(command[++i]);
                else word.Append(c);
            }
            else if (c is ' ' or '\t')
            {
                if (open) words.Add(word.ToString());
                word.Clear();
                open = false;
            }
            else if (";|&<>()$`*?[]{}#!\r\n".Contains(c))
            {
                return null;
            }
            else
            {
                if (c is '\'' or '"')
                {
                    quote = c;
                }
                else if (c == '\\')
                {
                    if (++i == command.Length) return null;
                    word.Append(command[i]);
                }
                else if (c == '~' && !open)
                {
                    if (i + 1 >= command.Length || command[i + 1] != '/') return null;
                    word.Append(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile).Replace('\\', '/'));
                }
                else
                {
                    word.Append(c);
                }
                open = true;
            }
        }
        if (quote != '\0') return null;
        if (open) words.Add(word.ToString());
        return words;
    }
}
