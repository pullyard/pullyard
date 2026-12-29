using System.Net;
using System.Text.RegularExpressions;
using PullYard.Core.Util;

namespace PullYard.Core.Update;

public enum WhatsNewKind { New, Improved, Fixed, Security, Note }

public sealed record WhatsNewItem(string? Headline, string Text);

public sealed record WhatsNewGroup(WhatsNewKind Kind, string Title, IReadOnlyList<WhatsNewItem> Items);

public sealed record WhatsNewRelease(string Version, string? Date, string Title, string Lede, IReadOnlyList<WhatsNewGroup> Groups)
{
    public int Count => Groups.Sum(g => g.Items.Count);
}

public static class WhatsNewPage
{
    public const string Url = "https://pullyard.app/changelog.html";
    public const string Platform = "windows";
    public const int MaxBytes = 2 * 1024 * 1024;
    public static readonly TimeSpan Timeout = TimeSpan.FromSeconds(15);

    private static readonly TimeSpan MatchLimit = TimeSpan.FromSeconds(2);

    public static string LinkTo(string version) => $"{Url}#v{version}";

    private static Regex Rx(string pattern) => new(pattern, RegexOptions.Singleline | RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, MatchLimit);

    private static readonly Regex ArticleRx = Rx(@"<article\s+class=""release""\s+id=""v([^""]+)""\s*>((?:(?!<article\b).)*?)</article>");
    private static readonly Regex HeadingRx = Rx(@"<h2[^>]*>(.*?)</h2>");
    private static readonly Regex LedeRx = Rx(@"<p\s+class=""lede""[^>]*>(.*?)</p>");
    private static readonly Regex TimeRx = Rx(@"<time[^>]*>(.*?)</time>");
    private static readonly Regex GroupRx = Rx(@"<div\s+class=""group(?:\s+([^""]*))?""[^>]*>\s*<h3[^>]*>(.*?)</h3>(.*?)</div>");
    private static readonly Regex ItemRx = Rx(@"<li\b([^>]*)>(.*?)</li>");
    private static readonly Regex OsRx = Rx(@"\bdata-os=""([^""]*)""");
    private static readonly Regex HeadlineRx = Rx(@"\A\s*<b>(.*?)</b>(.*)\z");
    private static readonly Regex BadgeRx = Rx(@"<span\s+class=""os""[^>]*>.*?</span>");
    private static readonly Regex TagRx = Rx(@"<[^>]+>");
    private static readonly Regex BreakRx = Rx(@"<br\s*/?>");
    private static readonly Regex SpaceRx = Rx(@"\s+");

    public static IReadOnlyList<string> Versions(string html) => Guard(() => ArticleRx.Matches(html).Select(m => m.Groups[1].Value).ToList()) ?? new List<string>();

    public static WhatsNewRelease? Exact(string html, string version, string platform = Platform) => Guard(() =>
    {
        var article = ArticleRx.Matches(html).FirstOrDefault(m => m.Groups[1].Value == version);
        return article is null ? null : Read(article, platform);
    });

    public static WhatsNewRelease? Latest(string html, string version, string platform = Platform) => Guard(() =>
        ArticleRx.Matches(html).Where(m => Releases.Compare(m.Groups[1].Value, version) <= 0)
            .OrderByDescending(m => m.Groups[1].Value, Comparer<string>.Create(Releases.Compare))
            .Select(m => Read(m, platform)).FirstOrDefault(r => r is not null));

    private static T? Guard<T>(Func<T?> read) where T : class
    {
        try
        {
            return read();
        }
        catch (RegexMatchTimeoutException e)
        {
            ErrorLog.Write(e, "changelog could not be read");
            return null;
        }
    }

    private static WhatsNewRelease? Read(Match article, string platform)
    {
        var version = article.Groups[1].Value;
        var body = article.Groups[2].Value;
        string? First(Regex rx) => rx.Match(body) is { Success: true } m && Plain(m.Groups[1].Value) is { Length: > 0 } text ? text : null;
        var groups = new List<WhatsNewGroup>();
        foreach (Match group in GroupRx.Matches(body))
        {
            var items = ItemRx.Matches(group.Groups[3].Value).Where(li => IsFor(li.Groups[1].Value, platform)).Select(li => Item(li.Groups[2].Value)).Where(i => i.Text.Length > 0).ToList();
            if (items.Count > 0) groups.Add(new WhatsNewGroup(Kind(group.Groups[1].Value), Plain(group.Groups[2].Value), items));
        }
        return groups.Count == 0 ? null : new WhatsNewRelease(version, First(TimeRx), First(HeadingRx) ?? $"{AppInfo.DisplayName} {version}", First(LedeRx) ?? "", groups);
    }

    private static bool IsFor(string attributes, string platform)
    {
        if (OsRx.Match(attributes) is not { Success: true } os) return true;
        var names = os.Groups[1].Value.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        return names.Contains(platform, StringComparer.OrdinalIgnoreCase) || names.Contains("all", StringComparer.OrdinalIgnoreCase);
    }

    private static WhatsNewKind Kind(string classes) => classes.Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() switch
    {
        "g-new" => WhatsNewKind.New,
        "g-improved" => WhatsNewKind.Improved,
        "g-fixed" => WhatsNewKind.Fixed,
        "g-security" => WhatsNewKind.Security,
        _ => WhatsNewKind.Note
    };

    public static WhatsNewItem Item(string html)
    {
        html = BadgeRx.Replace(html, "");
        if (HeadlineRx.Match(html) is { Success: true } split)
        {
            var head = Plain(split.Groups[1].Value);
            var rest = Plain(split.Groups[2].Value);
            if (head.Length > 0 && rest.Length > 0 && ".:!?".Contains(head[^1])) return new WhatsNewItem(head[^1] == '.' ? head[..^1] : head, rest);
        }
        return new WhatsNewItem(null, Plain(html));
    }

    public static string Plain(string html) => SpaceRx.Replace(WebUtility.HtmlDecode(TagRx.Replace(BreakRx.Replace(html, " "), "")), " ").Trim();
}

public sealed record WhatsNewLoad(WhatsNewRelease? Release, bool Loaded);

public sealed class WhatsNewLoader
{
    private readonly Func<string?> bundled;
    private readonly HttpClient http;

    public WhatsNewLoader(string bundledPath) : this(() => File.Exists(bundledPath) ? File.ReadAllText(bundledPath) : null, new HttpClientHandler())
    {
    }

    public WhatsNewLoader(Func<string?> bundled, HttpMessageHandler handler)
    {
        this.bundled = bundled;
        http = new HttpClient(handler) { Timeout = WhatsNewPage.Timeout, MaxResponseContentBufferSize = WhatsNewPage.MaxBytes };
    }

    public async Task<WhatsNewLoad> Exact(string version)
    {
        if (Bundled() is { } local && WhatsNewPage.Versions(local).Contains(version)) return new(WhatsNewPage.Exact(local, version), true);
        return await Remote().ConfigureAwait(false) is { } html ? new(WhatsNewPage.Exact(html, version), true) : new(null, false);
    }

    public async Task<WhatsNewLoad> Latest(string version)
    {
        if (Bundled() is { } local && WhatsNewPage.Latest(local, version) is { } release) return new(release, true);
        return await Remote().ConfigureAwait(false) is { } html ? new(WhatsNewPage.Latest(html, version), true) : new(null, false);
    }

    private string? Bundled()
    {
        try
        {
            return bundled();
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "bundled changelog could not be read");
            return null;
        }
    }

    private async Task<string?> Remote()
    {
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, WhatsNewPage.Url);
            request.Headers.UserAgent.ParseAdd(AppInfo.UserAgent);
            request.Headers.CacheControl = new System.Net.Http.Headers.CacheControlHeaderValue { NoCache = true, NoStore = true };
            using var response = await http.SendAsync(request).ConfigureAwait(false);
            if (response.StatusCode != HttpStatusCode.OK) return null;
            var html = await response.Content.ReadAsStringAsync().ConfigureAwait(false);
            return WhatsNewPage.Versions(html).Count > 0 ? html : null;
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "changelog download failed");
            return null;
        }
    }
}

public enum WhatsNewStep { Nothing, Store, Load }

public sealed class WhatsNewGate
{
    private readonly Settings settings;
    private readonly string current;
    private readonly bool development;

    public WhatsNewGate(Settings settings, string current, bool development)
    {
        this.settings = settings;
        this.current = current;
        this.development = development;
    }

    public static WhatsNewStep Decide(string current, string? stored, bool development, bool hadSettings)
    {
        if (development) return WhatsNewStep.Nothing;
        if (string.IsNullOrWhiteSpace(stored)) return hadSettings ? WhatsNewStep.Load : WhatsNewStep.Store;
        return Releases.Compare(stored, current) < 0 ? WhatsNewStep.Load : WhatsNewStep.Store;
    }

    public async Task<WhatsNewRelease?> Check(Func<string, Task<WhatsNewLoad>> load)
    {
        var step = Decide(current, settings.GetString(Keys.WhatsNewVersion), development, settings.Existed);
        if (step == WhatsNewStep.Store) Store();
        if (step != WhatsNewStep.Load) return null;
        var result = await load(current);
        if (result is { Loaded: true, Release: null }) Store();
        return result.Release;
    }

    public void Store()
    {
        if (settings.GetString(Keys.WhatsNewVersion) != current) settings.Set(Keys.WhatsNewVersion, current);
    }
}
