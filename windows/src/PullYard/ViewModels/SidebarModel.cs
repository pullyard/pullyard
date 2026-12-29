using PullYard.Core.Auth;
using PullYard.Core.Shell;
using PullYard.Services;

namespace PullYard.ViewModels;

public sealed record SidebarRow(Section Section, string Title, string Glyph)
{
    public string Id { get; } = Section.SidebarId();
}

public sealed record SidebarGroup(string Key, string Title, IReadOnlyList<SidebarRow> Rows)
{
    public IReadOnlyList<string> Ids { get; } = Rows.Select(r => r.Id).ToList();

    public IReadOnlyList<SidebarRow> Arranged(SidebarLayout layout) => Pick(layout.Rows(Key, Ids));

    public IReadOnlyList<SidebarRow> Visible(SidebarLayout layout) => Pick(layout.VisibleRows(Key, Ids));

    private IReadOnlyList<SidebarRow> Pick(IReadOnlyList<string> ids) => ids.Select(id => Rows.First(r => r.Id == id)).ToList();
}

public static class SidebarModel
{
    public static string SidebarId(this Section s) => s.Kind switch
    {
        SectionKind.Overview => SidebarIds.Overview,
        SectionKind.Notifications => SidebarIds.Notifications,
        SectionKind.Claude => SidebarIds.Claude,
        SectionKind.Jira => SidebarIds.Jira,
        SectionKind.Prs => SidebarIds.Pulls(s.Pr.ToString()),
        SectionKind.MyPrsByRepo => SidebarIds.PullsByProject,
        SectionKind.AllPrs => SidebarIds.AllPulls,
        SectionKind.Stacks => SidebarIds.Stacks,
        SectionKind.Issues => SidebarIds.Issues(s.Issue.ToString()),
        SectionKind.Repos => SidebarIds.Repos,
        SectionKind.Projects => SidebarIds.Projects,
        _ => s.Key
    };

    public static IReadOnlyList<SidebarGroup> Groups(AppViewModel app)
    {
        var forge = app.Forge is not null;
        var caps = app.ForgeCaps;
        var provider = app.Provider;
        var groups = new List<SidebarGroup>();

        var top = new List<SidebarRow> { new(Section.Overview, L.T("Section_Overview", "Overview"), "\uE80F") };
        if (!forge || caps.HasInbox) top.Add(new SidebarRow(Section.Notifications, forge ? caps.Inbox.Title() : L.T("Section_Notifications", "Notifications"), "\uEA8F"));
        top.Add(new SidebarRow(Section.Claude, L.T("Section_Claude", "Agents"), "\uE945"));
        if (Views.JiraService.Connections.IsConfigured) top.Add(new SidebarRow(Section.Jira, L.T("Section_JiraBoard", "Jira board"), "\uF246"));
        groups.Add(new SidebarGroup(SidebarIds.TopSection, L.T("Sidebar_General", "General"), top));

        var filters = forge ? caps.PullFilters.Select(f => f.Filter()) : Enum.GetValues<PRFilter>();
        var pulls = filters.Select(f => new SidebarRow(Section.Prs(f), f.Title(), f.Glyph())).ToList();
        if (!forge || caps.PullFilters.Contains(ForgeFilter.Mine)) pulls.Add(new SidebarRow(Section.MyPrsByRepo, forge ? provider.ByProjectTitle() : L.T("Section_MyPrsByProject", "My PRs by project"), "\uE8B7"));
        if (!forge) pulls.Add(new SidebarRow(Section.AllPrs, L.T("Section_AllPrs", "All PRs"), "\uE8FD"));
        if (!forge) pulls.Add(new SidebarRow(Section.Stacks, L.T("Section_Stacks", "Stacks"), "\uE81E"));
        groups.Add(new SidebarGroup(SidebarIds.PullsSection, forge ? provider.RequestsTitle() : L.T("Nav_PullRequests", "Pull requests"), pulls));

        var issueFilters = forge ? caps.IssueFilters.Select(f => f.Filter()) : Enum.GetValues<IssueFilter>();
        groups.Add(new SidebarGroup(SidebarIds.IssuesSection, L.T("Nav_Issues", "Issues"), issueFilters.Select(f => new SidebarRow(Section.Issues(f), f.Title(), f.Glyph())).ToList()));

        var code = new List<SidebarRow>();
        if (!forge || caps.Repositories) code.Add(new SidebarRow(Section.Repos, forge ? provider.RepositoriesTitle() : L.T("Section_Repositories", "Repositories"), "\uE8F1"));
        if (!forge) code.Add(new SidebarRow(Section.Projects, L.T("Section_Projects", "Projects"), "\uE8A9"));
        groups.Add(new SidebarGroup(SidebarIds.CodeSection, L.T("Nav_Code", "Code"), code));

        return groups.Where(g => g.Rows.Count > 0).ToList();
    }

    public static IReadOnlyList<SidebarGroup> Arranged(IReadOnlyList<SidebarGroup> groups, SidebarLayout layout)
    {
        var keys = layout.Sections(Keys(groups));
        return groups.Where(g => g.Key == SidebarIds.TopSection).Concat(keys.Select(k => groups.First(g => g.Key == k))).ToList();
    }

    public static IReadOnlyList<string> Keys(IReadOnlyList<SidebarGroup> groups) => groups.Where(g => g.Key != SidebarIds.TopSection).Select(g => g.Key).ToList();
}
