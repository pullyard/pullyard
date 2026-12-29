using PullYard.Core.Git;
using PullYard.Core.Util;

namespace PullYard.Core.Claude;

public static class SessionTitler
{
    public const string SystemPrompt = "You name chat sessions. Reply with only a title for the user's request: 2 to 5 words, always in English (translate the request if it is in another language), sentence case, no quotes, no trailing punctuation.";

    private static readonly char[] Trimmed = " \t\r\"'`«»“”*#.".ToCharArray();

    private static string Capital(string s) => s.Length == 0 ? s : char.ToUpperInvariant(s[0]) + s[1..];

    public static string? Clean(string text)
    {
        var line = text.Trim().Split('\n')[0].Trim(Trimmed);
        if (line.StartsWith("title:", StringComparison.OrdinalIgnoreCase)) line = line["title:".Length..].Trim(Trimmed);
        return line.Length is 0 or > 60 ? null : Capital(line);
    }

    public static string Fallback(string text)
    {
        var s = string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Take(6));
        if (s.Length > 48) s = s[..(char.IsHighSurrogate(s[47]) ? 47 : 48)];
        while (s.Length > 0 && (char.IsPunctuation(s[^1]) || char.IsWhiteSpace(s[^1]))) s = s[..^1];
        return s.Length == 0 ? "New session" : Capital(s);
    }

    internal static IReadOnlyList<string> Arguments() =>
        new[] { "-p", "--model", "haiku", "--output-format", "text", "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--setting-sources", "user", "--disable-slash-commands", "--system-prompt", SystemPrompt };

    public static async Task<string> Title(string message, string? configDir, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(message) || ClaudeLauncher.Command is not { UsesCmdShell: false } command) return Fallback(message);
        if (AgentEndpoints.Endpoint(configDir) is { Endpoint.Kind: AgentEndpointKind.Custom }) return Fallback(message);
        return await Ask(command, message, ClaudeLauncher.ProcessEnvironment(configDir), ct).ConfigureAwait(false) ?? Fallback(message);
    }

    internal static async Task<string?> Ask(ClaudeCommand command, string message, Dictionary<string, string?> environment, CancellationToken ct = default)
    {
        string folder;
        try
        {
            folder = ClaudeLauncher.HelperFolder();
        }
        catch (GitException)
        {
            return null;
        }
        var r = await Proc.Run(command.File, command.PrefixArgs.Concat(Arguments()), folder, environment, message.Length > 2000 ? message[..2000] : message, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
        return r.Ok ? Clean(r.Out) : null;
    }
}
