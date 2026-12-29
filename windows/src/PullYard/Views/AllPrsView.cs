using System.ComponentModel;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Api;
using PullYard.Core.Auth;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class AllPrsHub
{
    private static readonly AllPrsModel Stored = new(new AllPrsStore(Settings.Shared));
    private static AllPrsModel? previewModel;
    private static IAllPrsSource? previewSource;
    private static string? previewPath;

    public static AllPrsModel Model => previewModel ?? Stored;

    public static IAllPrsSource? Source => previewSource ?? (AppViewModel.Shared.Api is { } api ? new GitHubAllPrsSource(api) : null);

    public static string Host => AppViewModel.Shared.Api?.Host ?? GitProviders.GitHubHost;

    public static string Login => AppViewModel.Shared.User?.Login ?? AppViewModel.Shared.GitAccount?.Login ?? AppViewModel.Shared.Account ?? "";

    public static string Account => $"{Login}@{Host}";

    public static string Avatar(string owner) => $"https://{Host}/{owner}.png?size=40";

    public static void BeginPreview(IAllPrsSource source, IEnumerable<string> projects)
    {
        EndPreview();
        previewPath = Path.Combine(Path.GetTempPath(), $"pullyard-tour-prs-{Guid.NewGuid():N}.json");
        previewSource = source;
        previewModel = new AllPrsModel(new AllPrsStore(new Settings(previewPath)));
        previewModel.UseAccount(Account);
        foreach (var repo in projects) previewModel.Add(repo);
    }

    public static void EndPreview()
    {
        previewModel = null;
        previewSource = null;
        if (previewPath is null) return;
        File.Delete(previewPath);
        previewPath = null;
    }
}

public sealed class AllPrsView : Grid
{
    public static AllPrsView? Last { get; private set; }

    private readonly AppViewModel app = AppViewModel.Shared;
    private readonly AllPrsModel model = AllPrsHub.Model;
    private readonly TextBlock subtitle = Ui.Caption("");
    private readonly StackPanel chips = Ui.H(4);
    private readonly ScrollViewer bar;
    private readonly ContentControl authorRow = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false, Margin = new Thickness(12, 4, 12, 0) };
    private readonly ContentControl host = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly Button projectsButton;
    private Button? authorButton;
    private Flyout? projectsFlyout;
    private Flyout? authorFlyout;
    private string? shown;
    private string? authorsFor;
    private bool offered;
    private bool attached;

    public AllPrsView()
    {
        Last = this;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        projectsButton = Ui.Button("", ShowProjects, tooltip: L.T("AllPrs_ProjectsHint", "Choose which projects show up here"));
        projectsButton.VerticalAlignment = VerticalAlignment.Center;
        var header = Ui.Columns((Ui.V(1, Ui.Text(L.T("AllPrs_Header", "All pull requests"), 15, "text", FontWeights.SemiBold), subtitle), Ui.Star), (projectsButton, Ui.Auto));
        header.Padding = new Thickness(14, 10, 12, 6);
        Children.Add(header);

        bar = new ScrollViewer
        {
            Content = chips,
            HorizontalScrollMode = ScrollMode.Enabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            IsTabStop = false,
            Padding = new Thickness(12, 2, 12, 6)
        };
        chips.KeyDown += OnChipKey;
        SetRow(bar, 1);
        Children.Add(bar);
        SetRow(authorRow, 2);
        Children.Add(authorRow);
        SetRow(host, 3);
        Children.Add(host);

        Loaded += (_, _) =>
        {
            if (attached) return;
            attached = true;
            model.Changed += Render;
            app.PropertyChanged += OnApp;
            app.RefreshRequested += OnRefresh;
            app.LiveTick += OnTick;
            model.UseAccount(AllPrsHub.Account);
            Render();
            Load(false).Forget();
        };
        Unloaded += (_, _) =>
        {
            attached = false;
            model.Changed -= Render;
            app.PropertyChanged -= OnApp;
            app.RefreshRequested -= OnRefresh;
            app.LiveTick -= OnTick;
            HidePanels();
        };
    }

    private void OnApp(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is not (nameof(AppViewModel.Api) or nameof(AppViewModel.User)) || app.Api is null) return;
        model.UseAccount(AllPrsHub.Account);
        Load(false).Forget();
    }

    private void OnRefresh() => Load(true).Forget();

    private void OnTick()
    {
        if (AllPrsHub.Source is { } source && LiveRefresh.IsShown(this)) model.LoadCounts(source).Forget();
    }

    private async Task Load(bool refresh)
    {
        if (AllPrsHub.Source is not { } source) return;
        LoadAuthors(refresh);
        model.LoadCounts(source).Forget();
        await model.LoadCatalog(source, refresh);
        if (offered || !attached || model.Projects.Count > 0 || model.LoadingRepos) return;
        offered = true;
        ShowProjects();
    }

    private void LoadAuthors(bool force)
    {
        if (AllPrsHub.Source is not { } source || model.Repo is not { } repo) return;
        var key = $"{model.Account} {repo}";
        if (!force && key == authorsFor) return;
        authorsFor = key;
        model.LoadAuthors(source, Me).Forget();
    }

    private PrAuthor? Me => AllPrsHub.Login is { Length: > 0 } login ? new PrAuthor(login, app.User?.AvatarUrl) : null;

    private void Render()
    {
        subtitle.Text = model.Projects.Count switch
        {
            0 => L.T("AllPrs_NoneChosen", "No projects chosen"),
            1 => L.T("AllPrs_OneProject", "1 project"),
            var n => L.F("AllPrs_ManyProjects", "{0} projects", n)
        };
        var label = model.Projects.Count == 0 ? L.T("AllPrs_Choose", "Choose projects") : L.T("AllPrs_Projects", "Projects");
        projectsButton.Content = Ui.H(6, Ui.Glyph(model.Projects.Count == 0 ? "\uE710" : "\uE713", 12, "text"), Ui.Text(label, 12.5));
        AutomationProperties.SetName(projectsButton, label);
        RenderChips();
        RenderAuthor();
        RenderList();
        LoadAuthors(false);
    }

    private void RenderChips()
    {
        bar.Visibility = model.Projects.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        var focused = XamlRoot is null ? null : (FocusManager.GetFocusedElement(XamlRoot) as Button)?.Tag as string;
        var refocus = focused is not null && chips.Children.OfType<Button>().Any(b => (string)b.Tag == focused);
        chips.Children.Clear();
        foreach (var repo in model.Projects) chips.Children.Add(Chip(repo));
        if (!refocus) return;
        var target = chips.Children.OfType<Button>().FirstOrDefault(b => (string)b.Tag == focused) ?? chips.Children.OfType<Button>().FirstOrDefault();
        if (target is not null) FocusWhenLoaded(target);
    }

    private static void FocusWhenLoaded(Button button)
    {
        void OnLoaded(object sender, RoutedEventArgs e)
        {
            button.Loaded -= OnLoaded;
            button.Focus(FocusState.Programmatic);
        }
        button.Loaded += OnLoaded;
    }

    private Button Chip(string repo)
    {
        var selected = AllPrs.Same(repo, model.Repo);
        var count = model.Open(repo);
        var name = AllPrs.ChipName(repo, model.Projects);
        var content = Ui.H(6, Ui.Avatar(AllPrsHub.Avatar(RepoRef.Parse(repo)?.Owner ?? ""), 18), Ui.Text(name, 12.5, selected ? "text" : "muted", selected ? FontWeights.SemiBold : FontWeights.Normal));
        if (count > 0) content.Children.Add(Ui.Text(count.Value.ToString(), 11.5, selected ? "text" : "muted", FontWeights.SemiBold));
        var button = new Button
        {
            Content = content,
            Tag = repo,
            Padding = new Thickness(8, 4, 10, 4),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            BorderBrush = selected ? Palette.Brush("lineStrong") : new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            Background = selected ? Palette.Brush("raised") : new SolidColorBrush(Microsoft.UI.Colors.Transparent)
        };
        var tip = count is { } n ? L.F("AllPrs_ChipHint", "{0} · {1} open", repo, n) : repo;
        Ui.Tip(button, tip);
        Ui.Named(button, tip);
        AutomationProperties.SetItemStatus(button, selected ? L.T("A11y_Selected", "Selected") : "");
        button.Click += (_, _) => model.Select(repo);
        button.ContextFlyout = Ui.Menu(
            Ui.MenuItem(L.T("AllPrs_OpenOnGitHub", "Open on GitHub"), () => LinkBrowser.Open($"https://{AllPrsHub.Host}/{repo}/pulls"), "\uE774"),
            Ui.MenuItem(L.T("AllPrs_Remove", "Remove from All PRs"), () => model.Remove(repo), "\uE711"));
        return button;
    }

    private void OnChipKey(object sender, KeyRoutedEventArgs e)
    {
        var step = e.Key switch
        {
            Windows.System.VirtualKey.Left => -1,
            Windows.System.VirtualKey.Right => 1,
            _ => 0
        };
        if (step == 0 || FocusManager.GetFocusedElement(XamlRoot) is not Button current) return;
        var index = chips.Children.IndexOf(current) + step;
        if (index < 0 || index >= chips.Children.Count || chips.Children[index] is not Button next) return;
        e.Handled = true;
        next.Focus(FocusState.Keyboard);
        next.StartBringIntoView();
    }

    private void RenderAuthor()
    {
        if (model.Repo is null)
        {
            authorButton = null;
            authorRow.Content = null;
            authorRow.Visibility = Visibility.Collapsed;
            return;
        }
        var label = model.Author ?? L.T("AllPrs_Anyone", "Author: anyone");
        var mark = model.Author is { } login ? AuthorPick.Face(login, model.Authors.FirstOrDefault(a => AllPrs.Same(a.Login, login))?.AvatarUrl, 16) : Ui.Glyph("\uE716", 12);
        var content = Ui.H(6, mark, Ui.Text(label, 12.5, "text", FontWeights.Medium), Ui.Glyph("\uE70D", 8));
        if (authorButton is null)
        {
            authorButton = new Button { Padding = new Thickness(10, 4, 10, 4) };
            Ui.Tip(authorButton, L.T("AllPrs_AuthorHint", "Filter by author"));
            authorButton.Click += (_, _) => ShowAuthors();
        }
        authorButton.Content = content;
        Ui.Named(authorButton, model.Author is null ? label : L.F("AllPrs_AuthorNamed", "Author: {0}", label));
        if (authorRow.Content is not StackPanel row)
        {
            row = Ui.H(4, authorButton, Ui.IconButton("\uE711", L.T("AllPrs_EveryAuthor", "Show every author"), () =>
            {
                model.SetAuthor(null);
                authorButton?.Focus(FocusState.Programmatic);
            }));
            authorRow.Content = row;
        }
        row.Children[1].Visibility = model.Author is null ? Visibility.Collapsed : Visibility.Visible;
        authorRow.Visibility = Visibility.Visible;
    }

    private void RenderList()
    {
        if (model.Repo is { } repo)
        {
            var key = $"{model.Account} {model.Query}";
            if (key == shown) return;
            shown = key;
            var list = new SearchListView(L.F("AllPrs_ListTitle", "All PRs · {0}", AllPrs.ShortName(repo)), "pr", model.Query, false);
            TextZoom.ApplyWhenLoaded(list);
            host.Content = list;
            return;
        }
        var loading = model.LoadingRepos && !model.ReposLoaded;
        var state = loading ? "loading" : "empty " + model.ReposError;
        if (state == shown) return;
        shown = state;
        host.Content = loading ? Ui.Loading() : Ui.EmptyState(
            L.T("AllPrs_EmptyTitle", "Choose your projects"),
            model.ReposError ?? L.T("AllPrs_EmptyText", "Pick which repositories show up here, then switch between them to see every pull request."),
            actionTitle: L.T("AllPrs_EmptyButton", "Choose projects…"),
            action: ShowProjects);
    }

    public void ShowProjects()
    {
        if (!projectsButton.IsLoaded) return;
        projectsFlyout?.Hide();
        var picker = new AllPrsPicker(model);
        projectsFlyout = new Flyout { Content = picker, Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight };
        projectsFlyout.Opened += (_, _) => picker.FocusField();
        projectsFlyout.Closed += (_, _) => picker.Detach();
        projectsFlyout.ShowAt(projectsButton);
    }

    public void ShowAuthors()
    {
        if (authorButton is not { IsLoaded: true } anchor) return;
        authorFlyout?.Hide();
        var flyout = new Flyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedLeft };
        var panel = new AllPrsAuthors(model, flyout.Hide);
        flyout.Content = panel;
        flyout.Opened += (_, _) => panel.FocusField();
        flyout.Closed += (_, _) => panel.Detach();
        authorFlyout = flyout;
        flyout.ShowAt(anchor);
    }

    public void HidePanels()
    {
        projectsFlyout?.Hide();
        authorFlyout?.Hide();
    }
}
