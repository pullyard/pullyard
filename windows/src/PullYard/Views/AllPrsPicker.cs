using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Api;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public sealed class RepoPick : IRowContent
{
    public AllPrsRepo Repo { get; }

    public RepoPick(AllPrsRepo repo) => Repo = repo;

    public string? SpokenName => Repo.Open is > 0 and { } n ? L.F("AllPrs_ChipHint", "{0} · {1} open", Repo.Name, n) : Repo.Name;

    public UIElement BuildRow()
    {
        var full = Ui.Text(Repo.Name, 11.5, "muted", maxLines: 1);
        Ui.Tip(full, Repo.Name);
        var words = Ui.V(1, Ui.Text(AllPrs.ShortName(Repo.Name), 13, "text", maxLines: 1), full);
        var grid = Ui.Columns((Ui.Avatar(AllPrsHub.Avatar(RepoRef.Parse(Repo.Name)?.Owner ?? ""), 22), Ui.Auto), (words, Ui.Star), (Repo.Open > 0 ? Ui.Caption(Repo.Open.ToString()) : null, Ui.Auto));
        grid.ColumnSpacing = 10;
        grid.Padding = new Thickness(0, 5, 0, 5);
        return grid;
    }
}

public sealed class AuthorPick : IRowContent
{
    public string? Login { get; }

    private readonly PrAuthor? author;
    private readonly bool selected;

    public AuthorPick(string? login, PrAuthor? author, bool selected)
    {
        Login = login;
        this.author = author;
        this.selected = selected;
    }

    public string? SpokenName
    {
        get
        {
            var name = Login ?? L.T("AllPrs_AnyoneRow", "Anyone");
            if (author is { IsMe: true }) name += ", " + L.T("AllPrs_You", "you");
            return selected ? name + ", " + L.T("A11y_Selected", "Selected") : name;
        }
    }

    public static FrameworkElement Face(string login, string? url, double size) =>
        Ui.Avatar(url ?? (login.EndsWith("[bot]", StringComparison.Ordinal) ? null : AllPrsHub.Avatar(login)), size);

    public UIElement BuildRow()
    {
        var face = Login is { } login ? Face(login, author?.AvatarUrl, 20) : Ui.Glyph("\uE716", 13);
        face.Width = 20;
        var name = Ui.H(6, Ui.Text(Login ?? L.T("AllPrs_AnyoneRow", "Anyone"), 13, "text", selected ? FontWeights.SemiBold : FontWeights.Normal));
        if (author is { IsMe: true }) name.Children.Add(Ui.Chip(L.T("AllPrs_You", "you"), "accent"));
        var grid = Ui.Columns((face, Ui.Auto), (name, Ui.Star), (selected ? Ui.Glyph("\uE73E", 12, "accent") : null, Ui.Auto));
        grid.ColumnSpacing = 10;
        grid.Padding = new Thickness(0, 6, 0, 6);
        return grid;
    }
}

public sealed class AllPrsPicker : StackPanel
{
    private readonly AllPrsModel model;
    private readonly ComboBox owners = new() { MinWidth = 180 };
    private readonly TextBlock title = Ui.Text("", 13, "text", FontWeights.SemiBold);
    private readonly TextBox field = new() { PlaceholderText = L.T("AllPrs_Filter", "Filter, or owner/repo to add any") };
    private readonly StackPanel notes = Ui.V(6);
    private readonly ListView list = ListSupport.Create("GenericRowTemplate", ListViewSelectionMode.Multiple);
    private readonly ContentControl overlay = new() { HorizontalContentAlignment = HorizontalAlignment.Center, IsTabStop = false, Margin = new Thickness(12), VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center };
    private readonly List<string> seenExtras = new();
    private string? owner;
    private string ownerNames = "";
    private string? shown;
    private string? addError;
    private bool adding;
    private bool syncing;

    public AllPrsPicker(AllPrsModel model)
    {
        this.model = model;
        Width = 360;
        Spacing = 8;
        var ownerLabel = L.T("AllPrs_Owner", "Owner");
        Ui.Named(owners, ownerLabel);
        Ui.Named(field, field.PlaceholderText);
        Children.Add(Ui.H(8, Ui.Caption(ownerLabel), owners));
        Children.Add(title);
        Children.Add(field);
        Children.Add(notes);
        list.Height = 300;
        list.IsItemClickEnabled = false;
        Ui.Named(list, L.T("AllPrs_Projects", "Projects"));
        var area = new Grid();
        area.Children.Add(list);
        area.Children.Add(overlay);
        Children.Add(area);
        owners.SelectionChanged += (_, _) =>
        {
            if (syncing) return;
            owner = owners.SelectedIndex <= 0 ? null : owners.SelectedItem as string;
            if (owner is not null && AllPrsHub.Source is { } source) model.LoadOwner(source, owner).Forget();
            Render();
        };
        field.TextChanged += (_, _) =>
        {
            addError = null;
            Render();
        };
        field.KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Enter || field.Text.Trim().Length == 0) return;
            e.Handled = true;
            if (Candidate is not null || !Rows().Any()) Add().Forget();
        };
        list.SelectionChanged += OnPick;
        model.Changed += Render;
        Render();
    }

    public void FocusField() => field.Focus(FocusState.Programmatic);

    public void Detach() => model.Changed -= Render;

    private RepoRef? Typed => AllPrs.ParseRepo(this.field.Text, AllPrsHub.Host);

    private RepoRef? Candidate => Typed is { } repo && !All().Any(r => AllPrs.Same(r.Name, repo.Full)) ? repo : null;

    private List<AllPrsRepo> All()
    {
        var rows = model.Rows(owner);
        if (owner is not null) return rows;
        foreach (var project in model.Projects)
            if (!seenExtras.Contains(project)) seenExtras.Add(project);
        return seenExtras.Where(p => !rows.Any(r => AllPrs.Same(r.Name, p))).Select(p => new AllPrsRepo(p, model.Open(p))).Concat(rows).ToList();
    }

    private IEnumerable<AllPrsRepo> Rows()
    {
        var text = field.Text.Trim();
        return text.Length == 0 ? All() : All().Where(r => r.Name.Contains(text, StringComparison.OrdinalIgnoreCase) || AllPrs.Same(r.Name, Typed?.Full));
    }

    private void Render()
    {
        RenderOwners();
        title.Text = owner is null ? L.T("AllPrs_Projects", "Projects") : L.F("AllPrs_ProjectsOf", "Projects · {0}", owner);
        var rows = Rows().ToList();
        syncing = true;
        var key = $"{owner}\n{string.Join("\n", rows.Select(r => $"{r.Name} {r.Open}"))}";
        if (key != shown)
        {
            shown = key;
            list.ItemsSource = rows.Select(r => new RepoPick(r)).ToList();
        }
        foreach (var pick in ((List<RepoPick>)list.ItemsSource))
        {
            var chosen = model.IsChosen(pick.Repo.Name);
            var marked = list.SelectedItems.Contains(pick);
            if (chosen && !marked) list.SelectedItems.Add(pick);
            else if (!chosen && marked) list.SelectedItems.Remove(pick);
        }
        syncing = false;
        RenderNotes(rows.Count);
    }

    private void RenderOwners()
    {
        var me = AllPrsHub.Login is { Length: > 0 } login ? new RepoOwner(login) : null;
        var names = AllPrs.Owners(me, model.Organizations, model.Repos.Select(r => r.NameWithOwner)).Select(o => o.Login).ToList();
        if (owner is not null && !names.Contains(owner, StringComparer.OrdinalIgnoreCase)) names.Add(owner);
        var key = string.Join("\n", names);
        if (key == ownerNames && owners.Items.Count > 0) return;
        ownerNames = key;
        syncing = true;
        owners.Items.Clear();
        owners.Items.Add(L.T("AllPrs_AllOwners", "All owners"));
        foreach (var name in names) owners.Items.Add(name);
        owners.SelectedIndex = owner is null ? 0 : names.FindIndex(n => AllPrs.Same(n, owner)) + 1;
        syncing = false;
    }

    private void RenderNotes(int rows)
    {
        notes.Children.Clear();
        var loading = owner is null ? model.LoadingRepos && model.Repos.Count == 0 : model.IsLoadingOwner(owner);
        var problem = owner is null ? model.ReposError : OwnerProblem(owner);
        if (problem is not null)
        {
            notes.Children.Add(Ui.Columns((Ui.Glyph("\uE7BA", 12, "amber"), Ui.Auto), (Ui.Text(problem, 12, "muted", wrap: true), Ui.Star)));
        }
        if (Candidate is { } repo)
        {
            var words = Ui.V(1,
                Ui.Text(L.F("AllPrs_Add", "Add {0}", repo.Full), 13, "text", FontWeights.SemiBold, maxLines: 1),
                Ui.Text(L.T("AllPrs_AddHint", "Any repository you can see, from any organization"), 12, "muted", wrap: true));
            var row = Ui.Columns((adding ? Ui.Spinner(14) : Ui.Glyph("\uE710", 13, "accent"), Ui.Auto), (words, Ui.Star));
            row.ColumnSpacing = 10;
            var button = new Button { Content = row, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, IsEnabled = !adding };
            Ui.Named(button, L.F("AllPrs_Add", "Add {0}", repo.Full));
            button.Click += (_, _) => Add().Forget();
            notes.Children.Add(button);
        }
        if (addError is not null)
        {
            var error = Ui.Text(addError, 12, "red", wrap: true);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(error, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive);
            notes.Children.Add(error);
        }
        notes.Visibility = notes.Children.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        overlay.Content = rows > 0 ? null : loading ? Ui.Spinner(20) : problem is null && Candidate is null ? Ui.Caption(L.T("AllPrs_Nothing", "Nothing matches")) : null;
    }

    private string? OwnerProblem(string login)
    {
        if (model.OwnerError(login) is { } error)
            return L.F("AllPrs_OwnerFailed", "{0}: {1}. The organization may need to grant PullYard access in GitHub (Settings → Applications).", login, error.TrimEnd('.'));
        return model.IsOwnerEmpty(login)
            ? L.F("AllPrs_OwnerEmpty", "No repositories visible. If {0} restricts third-party apps, grant PullYard access in GitHub (Settings → Applications).", login)
            : null;
    }

    private void OnPick(object sender, SelectionChangedEventArgs e)
    {
        if (syncing) return;
        foreach (var pick in e.AddedItems.OfType<RepoPick>()) model.Add(pick.Repo.Name);
        foreach (var pick in e.RemovedItems.OfType<RepoPick>()) model.Remove(pick.Repo.Name);
    }

    private async Task Add()
    {
        if (adding) return;
        var repo = Typed;
        adding = true;
        addError = null;
        Render();
        var (result, error) = await model.AddByName(AllPrsHub.Source, repo);
        adding = false;
        addError = result switch
        {
            AddRepoResult.BadName => L.T("AllPrs_BadName", "Type it as owner/repo"),
            AddRepoResult.NotSignedIn => L.T("AllPrs_NotSignedIn", "Not signed in"),
            AddRepoResult.NotFound => L.F("AllPrs_NotFound", "{0} not found, or this account has no access", repo?.Full),
            AddRepoResult.Failed => $"{repo?.Full}: {error}",
            _ => null
        };
        if (result == AddRepoResult.Added) field.Text = "";
        Render();
    }
}

public sealed class AllPrsAuthors : StackPanel
{
    private readonly AllPrsModel model;
    private readonly Action close;
    private readonly TextBox field = new() { PlaceholderText = L.T("AllPrs_FilterAuthors", "Filter authors") };
    private readonly ListView list = ListSupport.Create("GenericRowTemplate", ListViewSelectionMode.None);
    private readonly ContentControl overlay = new() { IsTabStop = false, Margin = new Thickness(12), VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center };
    private string? shown;

    public AllPrsAuthors(AllPrsModel model, Action close)
    {
        this.model = model;
        this.close = close;
        Width = 300;
        Spacing = 8;
        var heading = L.T("AllPrs_AuthorHeading", "FILTER BY AUTHOR");
        Children.Add(Ui.Text(heading, 11, "muted", FontWeights.SemiBold));
        Ui.Named(field, field.PlaceholderText);
        Ui.Named(list, heading);
        Children.Add(field);
        list.Height = 300;
        var area = new Grid();
        area.Children.Add(list);
        area.Children.Add(overlay);
        Children.Add(area);
        field.TextChanged += (_, _) => Render();
        field.KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Enter || field.Text.Trim().Length == 0 || Picks().FirstOrDefault() is not { } first) return;
            e.Handled = true;
            Pick(first);
        };
        list.ItemClick += (_, e) =>
        {
            if (e.ClickedItem is AuthorPick pick) Pick(pick);
        };
        model.Changed += Render;
        Render();
    }

    public void FocusField() => field.Focus(FocusState.Programmatic);

    public void Detach() => model.Changed -= Render;

    private void Pick(AuthorPick pick)
    {
        close();
        model.SetAuthor(pick.Login);
    }

    private List<AuthorPick> Picks()
    {
        var text = field.Text.Trim();
        var known = model.Authors.ToList();
        if (model.Author is { } current && !known.Any(a => AllPrs.Same(a.Login, current))) known.Add(new PrAuthor(current));
        var picks = new List<AuthorPick>();
        if (text.Length == 0) picks.Add(new AuthorPick(null, null, model.Author is null));
        picks.AddRange(known.Where(a => a.Login.Contains(text, StringComparison.OrdinalIgnoreCase)).Select(a => new AuthorPick(a.Login, a, AllPrs.Same(a.Login, model.Author))));
        if (AllPrs.IsAuthor(text) && !known.Any(a => AllPrs.Same(a.Login, text))) picks.Add(new AuthorPick(text, null, false));
        return picks;
    }

    private void Render()
    {
        var picks = Picks();
        var key = string.Join("\n", picks.Select(p => p.SpokenName));
        if (key != shown)
        {
            shown = key;
            list.ItemsSource = picks;
        }
        overlay.Content = model.LoadingAuthors && model.Authors.Count == 0 ? Ui.Spinner(20) : picks.Count == 0 ? Ui.Caption(L.T("AllPrs_Nothing", "Nothing matches")) : null;
        overlay.Margin = new Thickness(12, picks.Count > 0 ? 60 : 12, 12, 12);
    }
}
