namespace PullYard.Core.Claude;

public static class ResumeMode
{
    public const string Ask = "default";
    private static readonly string[] StrictToLoose = { "plan", "dontAsk", Ask, "acceptEdits", "auto", "bypassPermissions" };

    public static string? Known(string? raw)
    {
        var mode = raw == "manual" ? Ask : raw;
        return StrictToLoose.Contains(mode) ? mode : null;
    }

    public static string Stricter(string own, string other)
    {
        var a = Array.IndexOf(StrictToLoose, own);
        var b = Array.IndexOf(StrictToLoose, other);
        return a >= 0 && (b < 0 || a < b) ? own : other;
    }

    public static string For(string? own, string preset, bool sendsText) =>
        own is not null ? Stricter(own, preset) : sendsText ? Stricter(Ask, preset) : preset;
}
