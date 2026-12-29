using System.Text.Json.Nodes;
using PullYard.Core.Util;

namespace PullYard.Core.Claude;

public static class SendNow
{
    public const string Note = "[The user sent this while you were working. It is high priority: read it now and apply it from your very next step. Keep going with the task unless it tells you to stop or change course.]";
    public static readonly TimeSpan SettleDelay = TimeSpan.FromSeconds(1.5);
    public static readonly TimeSpan NewTurnDelay = TimeSpan.FromSeconds(20);
    private const int CutNoteLength = 40;

    public static string Wrap(string text) => text.Length == 0 ? Note : Note + "\n\n" + text;

    public static string Strip(string text)
    {
        var start = text.TrimStart();
        if (start.StartsWith(Note, StringComparison.Ordinal)) return start[Note.Length..].TrimStart('\r', '\n');
        var cut = start.TrimEnd('…', '.', ' ', '\r', '\n');
        return cut.Length >= CutNoteLength && Note.StartsWith(cut, StringComparison.Ordinal) ? "" : text;
    }

    public static bool IsCommand(string text) => text.TrimStart().StartsWith('/');

    public static JsonObject? Attached(JsonObject line)
    {
        if (line.Str("type") != "attachment" || line.Bool("isSidechain") == true || line.Obj("attachment") is not { } a) return null;
        if (a.Str("type") != "queued_command" || a.Str("commandMode") != "prompt" || a.Bool("isMeta") == true) return null;
        if (a.Obj("origin") is { } origin && origin.Str("kind") != "human") return null;
        if (a["prompt"] is not { } prompt) return null;
        return new JsonObject { ["type"] = "user", ["uuid"] = line.Str("uuid"), ["message"] = new JsonObject { ["role"] = "user", ["content"] = prompt.DeepClone() } };
    }
}
