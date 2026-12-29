using System.Text;

namespace PullYard.Core.Claude;

public enum AgentLinkProblem { None, FolderNotLocal, FolderMissing, PromptTooLong }

public sealed record AgentLink(string Folder, string Prompt, string? Name, AgentLinkProblem Problem)
{
    public const int MaxPrompt = 8000;
    private const int MaxName = 80;

    public static AgentLink Parse(string url) => Parse(url, OnLocalDrive, Directory.Exists);

    internal static AgentLink Parse(string url, Func<string, bool> onLocalDrive, Func<string, bool> exists)
    {
        var query = System.Web.HttpUtility.ParseQueryString(Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri.Query : "");
        var folder = query["folder"] ?? "";
        var prompt = query["prompt"] ?? "";
        var problem = prompt.Length > MaxPrompt ? AgentLinkProblem.PromptTooLong
            : !HasDriveRoot(folder) || !onLocalDrive(folder) ? AgentLinkProblem.FolderNotLocal
            : !exists(folder) ? AgentLinkProblem.FolderMissing
            : AgentLinkProblem.None;
        return new AgentLink(Shown(folder).ReplaceLineEndings(" "), Shown(prompt).Trim(), ShortName(query["name"]), problem);
    }

    public static bool IsAppLink(string argument) =>
        argument.StartsWith(AppInfo.UrlScheme + ":", StringComparison.OrdinalIgnoreCase) || argument.StartsWith(AppInfo.LegacyUrlScheme + ":", StringComparison.OrdinalIgnoreCase);

    public static string[] BeforeLink(IEnumerable<string> args) => args.TakeWhile(a => !IsAppLink(a)).ToArray();

    internal static bool HasDriveRoot(string folder) =>
        folder.Length >= 3 && char.IsAsciiLetter(folder[0]) && folder[1] == ':' && (folder[2] is '\\' or '/') && Shown(folder) == folder && !folder.Contains('\n');

    private static bool OnLocalDrive(string folder)
    {
        try
        {
            return new DriveInfo(folder[..1]).DriveType is DriveType.Fixed or DriveType.Removable or DriveType.Ram or DriveType.CDRom;
        }
        catch (Exception)
        {
            return false;
        }
    }

    private static string? ShortName(string? name)
    {
        var line = Shown(name ?? "").ReplaceLineEndings(" ").TrimStart('-', ' ').Trim();
        if (line.Length > MaxName) line = line[..MaxName].TrimEnd();
        return line.Length == 0 ? null : line;
    }

    private static string Shown(string text)
    {
        var kept = new StringBuilder(text.Length);
        foreach (var rune in Util.LineBreaks.Normalize(text).EnumerateRunes())
        {
            var hidden = rune.Value is not ('\n' or '\t') && Rune.IsControl(rune)
                || rune.Value is 0x00AD or 0x061C or 0x200B or 0x200E or 0x200F or 0xFEFF
                    or (>= 0x202A and <= 0x202E) or (>= 0x2060 and <= 0x206F) or (>= 0xE0000 and <= 0xE0FFF);
            if (!hidden) kept.Append(rune.ToString());
        }
        return kept.ToString();
    }
}
