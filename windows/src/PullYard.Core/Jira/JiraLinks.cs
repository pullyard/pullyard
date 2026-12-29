using System.Text.RegularExpressions;

namespace PullYard.Core.Jira;

public sealed record JiraLinkTarget(string Site, string Key);

public static partial class JiraLinks
{
    private const string CloudSuffix = ".atlassian.net";

    [GeneratedRegex(@"^[A-Z][A-Z0-9_]+-[0-9]+\z")]
    private static partial Regex KeyPattern();

    internal static bool IsKey(string key) => KeyPattern().IsMatch(key);

    public static JiraLinkTarget? Target(string? url, IReadOnlyList<JiraConnection> connections)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var link)) return null;
        if (link.Scheme != Uri.UriSchemeHttp && link.Scheme != Uri.UriSchemeHttps) return null;
        if (Site(link, connections) is not { } site) return null;
        var parts = Uri.UnescapeDataString(link.AbsolutePath[site.Path.Length..]).Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0 || parts[0] == "wiki") return null;
        var candidates = new List<string?> { Selected(link.Query) };
        if (parts[0] == "browse") candidates.Add(parts.ElementAtOrDefault(1));
        var issues = Array.LastIndexOf(parts, "issues");
        if (issues >= 0) candidates.Add(parts.ElementAtOrDefault(issues + 1));
        var key = candidates.Select(c => c?.ToUpperInvariant()).FirstOrDefault(c => c is not null && IsKey(c));
        return key is null ? null : new JiraLinkTarget(site.Address, key);
    }

    private static (string Address, string Path)? Site(Uri link, IReadOnlyList<JiraConnection> connections)
    {
        (string Address, string Path)? best = null;
        foreach (var c in connections)
        {
            if (c.BaseUrl is not { } url || Port(url) != Port(link) || !url.Host.Equals(link.Host, StringComparison.OrdinalIgnoreCase)) continue;
            var path = url.AbsolutePath.TrimEnd('/');
            if (!link.AbsolutePath.StartsWith(path + "/", StringComparison.Ordinal)) continue;
            if (best is null || path.Length > best.Value.Path.Length) best = (JiraAuth.BaseString(url), path);
        }
        if (best is not null) return best;
        var cloud = link.IsDefaultPort && link.Host.Length > CloudSuffix.Length && link.Host.EndsWith(CloudSuffix, StringComparison.OrdinalIgnoreCase);
        return cloud ? ($"https://{link.Host.ToLowerInvariant()}", "") : null;
    }

    private static int Port(Uri url) => url.IsDefaultPort ? -1 : url.Port;

    private static string? Selected(string query)
    {
        const string name = "selectedIssue=";
        var pair = query.TrimStart('?').Split('&').FirstOrDefault(p => p.StartsWith(name, StringComparison.Ordinal));
        return pair is null ? null : Uri.UnescapeDataString(pair[name.Length..]);
    }

    public static JiraIssue Placeholder(JiraLinkTarget target) =>
        new(target.Key, "", "", "", null, null, null, null, null, "", $"{target.Site}/browse/{target.Key}", null);

    public static JiraIssue? ParentOf(JiraIssue issue)
    {
        if (issue.Parent is not null) return issue.Parent;
        if (string.IsNullOrEmpty(issue.ParentKey)) return null;
        return Placeholder(new JiraLinkTarget(issue.SiteBase, issue.ParentKey)) with { Summary = issue.ParentSummary ?? "", ConnectionId = issue.ConnectionId };
    }

    public static List<JiraConnection> Candidates(JiraIssue issue, string? preferred, IReadOnlyList<JiraConnection> all)
    {
        var site = issue.SiteBase;
        return all
            .Where(c => c.BaseUrl is { } url && JiraAuth.BaseString(url) == site)
            .OrderBy(c => c.Id == issue.ConnectionId ? 0 : c.Id == preferred ? 1 : 2)
            .ToList();
    }
}
