using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using PullYard.Controls;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;
using Windows.System;

namespace PullYard.Views;

public sealed class JiraImplementView : Grid
{
    private const string NewId = "new";
    private const string ExistingId = "existing";

    private readonly string marker = JiraImplement.Marker();
    private readonly ClaudeWorkspace workspace = AppViewModel.Shared.Claude;
    private readonly Settings settings = JiraService.Prefs;
    private readonly HyperlinkButton back;
    private readonly TextBlock heading = Ui.Text("", 17, "text", FontWeights.SemiBold, wrap: true);
    private readonly ComboBox projects = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    private readonly Button choose;
    private readonly TextBlock path = Ui.Text("", 12, "muted", wrap: true, select: true);
    private readonly ComboBox accounts = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    private readonly ComboBox sessions = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    private readonly Border modeHost = new() { HorizontalAlignment = HorizontalAlignment.Left };
    private readonly TextBlock modeNote = Ui.Text("", 12, "muted", wrap: true);
    private readonly TextBlock modeWarning = Ui.Text(L.T("JiraImplement_AutoWarning", "The agent acts without asking. Read the work item text first."), 12, "amber", wrap: true);
    private readonly CheckBox worktree = new() { Content = L.T("JiraImplement_Worktree", "Work in a new git worktree") };
    private readonly TextBlock worktreeNote = Ui.Text("", 12, "muted", wrap: true);
    private readonly TextBlock dirtyNote = Ui.Text("", 12, "amber", wrap: true);
    private readonly TextBox prompt;
    private readonly TextBlock count = Ui.Text("", 12, "muted");
    private readonly HyperlinkButton template;
    private readonly TextBlock place = Ui.Text("", 12, "muted", wrap: true);
    private readonly TextBlock error = Ui.Text("", 12, "red", wrap: true, select: true);
    private readonly TextBlock progress = Ui.Text(L.T("JiraImplement_Creating", "Creating worktree…"), 12, "muted");
    private readonly StackPanel progressRow;
    private readonly Button start;
    private readonly StackPanel newOptions;
    private readonly StackPanel accountOptions;
    private readonly StackPanel worktreeOptions;
    private readonly StackPanel existingOptions;
    private readonly ScrollViewer scroll;
    private JiraIssue issue;
    private ClaudeMode mode;
    private string? folder;
    private string filled = "";
    private bool existing;
    private bool checking;
    private bool repository;
    private bool? dirty = false;
    private string? failure;
    private bool filling;
    private int check;

    public Action OnBack { get; set; } = () => { };

    public Action OnStarted { get; set; } = () => { };

    public bool Starting { get; private set; }

    public bool Changed => Written != filled;

    public JiraImplementView(JiraIssue issue)
    {
        this.issue = issue;
        mode = JiraImplement.SavedMode(settings);
        worktree.IsChecked = settings.GetBool(JiraImplement.WorktreeKey, true);

        back = Ui.Link(L.T("JiraImplement_Back", "Back to work item"), () => OnBack(), 13);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        choose = Ui.Button(L.T("JiraImplement_ChooseFolder", "Choose Folder…"), () => Choose().Forget());
        projects.PlaceholderText = L.T("JiraImplement_ChooseProject", "Choose a project to start");
        Ui.Named(projects, L.T("JiraImplement_Project", "Project"));
        Ui.Named(accounts, L.T("JiraImplement_Account", "Claude account"));
        sessions.PlaceholderText = L.T("JiraImplement_PickSession", "Choose a session");
        Ui.Named(sessions, L.T("JiraImplement_ExistingSession", "Existing session"));
        prompt = Dialogs.Editor("", "", 220);
        Ui.Named(prompt, L.T("JiraImplement_Prompt", "Prompt"));
        template = Ui.Link(L.T("JiraImplement_Template", "Template"), Restore);
        Ui.Tip(template, L.T("JiraImplement_TemplateTip", "Put the original text back"));
        progressRow = Ui.H(8, Ui.Spinner(14), progress);
        progressRow.Visibility = Visibility.Collapsed;
        AutomationProperties.SetLiveSetting(progress, AutomationLiveSetting.Polite);
        error.Visibility = Visibility.Collapsed;
        start = Ui.Button(L.T("JiraImplement_Start", "Start session"), () => Start().Forget(), accent: true, tooltip: L.T("JiraImplement_StartTip", "Start session (Ctrl+Enter)"));

        var destination = Dialogs.Segments(new[]
        {
            (NewId, L.T("JiraImplement_NewSession", "New session"), (string?)null),
            (ExistingId, L.T("JiraImplement_ExistingSession", "Existing session"), (string?)null)
        }, NewId, Pick, L.T("JiraImplement_Destination", "Send to"));
        destination.HorizontalAlignment = HorizontalAlignment.Left;

        accountOptions = Option(L.T("JiraImplement_Account", "Claude account"), accounts);
        worktreeOptions = Ui.V(4, worktree, worktreeNote, dirtyNote);
        newOptions = Ui.V(16, accountOptions, Option(L.T("JiraImplement_Mode", "Mode"), modeHost, modeNote, modeWarning), worktreeOptions);
        existingOptions = Option(L.T("JiraImplement_ExistingSession", "Existing session"), sessions, Ui.Text(L.T("JiraImplement_ExistingNote", "The session keeps its folder, account and mode."), 12, "muted", wrap: true));
        var folders = Ui.Columns((projects, Ui.Star), (choose, Ui.Auto));
        folders.ColumnSpacing = 8;
        var promptHead = Ui.Columns((Ui.Text(L.T("JiraImplement_Prompt", "Prompt"), 12, "dim", FontWeights.SemiBold), Ui.Star), (count, Ui.Auto), (template, Ui.Auto));
        promptHead.ColumnSpacing = 12;

        scroll = new ScrollViewer
        {
            Content = Ui.V(16,
                destination,
                Option(L.T("JiraImplement_Project", "Project"), folders, path),
                newOptions,
                existingOptions,
                Ui.V(6, promptHead, prompt, place)),
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(0, 0, 14, 0),
            Margin = new Thickness(0, 0, -14, 0),
            IsTabStop = false
        };
        var head = Ui.V(6, back, heading);
        var foot = Ui.V(10, Ui.Line(), error, new WrapPanel(12, start, progressRow) { VerticalSpacing = 8 });
        RowSpacing = 14;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        SetRow(scroll, 1);
        SetRow(foot, 2);
        Children.Add(head);
        Children.Add(scroll);
        Children.Add(foot);

        ShowModes();
        FillAccounts();
        Restore();
        Heading();
        projects.SelectionChanged += (_, _) =>
        {
            if (!filling && (projects.SelectedItem as ComboBoxItem)?.Tag is string chosen) Use(chosen);
        };
        sessions.SelectionChanged += (_, _) => Sync();
        worktree.Checked += (_, _) => Sync();
        worktree.Unchecked += (_, _) => Sync();
        prompt.TextChanged += (_, _) => Sync();
        PreviewKeyDown += OnKey;
        Loaded += (_, _) =>
        {
            workspace.PropertyChanged -= OnWorkspace;
            workspace.PropertyChanged += OnWorkspace;
            FillProjects();
        };
        Unloaded += (_, _) => workspace.PropertyChanged -= OnWorkspace;
        FillProjects();
        Use(JiraImplement.SavedFolder(settings, issue));
        if (workspace.Projects.Count == 0) workspace.ReloadProjects().Forget();
    }

    private static StackPanel Option(string name, params UIElement?[] children)
    {
        var stack = Ui.V(6, Ui.Text(name, 12, "dim", FontWeights.SemiBold));
        foreach (var child in children)
            if (child is not null) stack.Children.Add(child);
        return stack;
    }

    private string Written => prompt.Text.ReplaceLineEndings("\n");

    private bool Offers => repository || failure is not null;
    private bool InWorktree => !existing && Offers && worktree.IsChecked == true;

    private JiraDestination? Target => (sessions.SelectedItem as ComboBoxItem)?.Tag as JiraDestination;

    public void FocusFirst()
    {
        if (folder is null) projects.Focus(FocusState.Programmatic);
        else prompt.Focus(FocusState.Programmatic);
    }

    public void Update(JiraIssue next)
    {
        if (Starting || next.Url != issue.Url) return;
        issue = next;
        Heading();
        if (Written == filled) Restore();
        else Sync();
    }

    private void Heading() => heading.Text = $"{issue.Key} {issue.Summary}".Trim();

    private void Restore()
    {
        prompt.Text = JiraImplement.Prompt(issue, marker);
        filled = Written;
        Sync();
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter || !Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) return;
        e.Handled = true;
        if (!e.KeyStatus.WasKeyDown) Start().Forget();
    }

    private void OnWorkspace(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(ClaudeWorkspace.Projects)) DispatcherQueue.TryEnqueue(FillProjects);
    }

    private void Pick(string id)
    {
        existing = id == ExistingId;
        FillSessions();
        Sync();
    }

    private void ShowModes()
    {
        modeHost.Child = Dialogs.Segments(new[] { ClaudeMode.Standard, ClaudeMode.AcceptEdits, ClaudeMode.Plan, ClaudeMode.Auto }.Select(m => (m.Raw(), Label(m), (string?)null)).ToList(), mode.Raw(), id =>
        {
            mode = ClaudeEnums.ParseMode(id);
            Sync();
        }, L.T("JiraImplement_Mode", "Mode"));
    }

    private static string Label(ClaudeMode mode) => mode switch
    {
        ClaudeMode.AcceptEdits => L.T("JiraImplement_AcceptEdits", "Accept edits"),
        ClaudeMode.Plan => L.T("JiraImplement_Plan", "Plan"),
        ClaudeMode.Auto => L.T("JiraImplement_Auto", "Auto"),
        _ => L.T("JiraImplement_Ask", "Ask")
    };

    private static string Detail(ClaudeMode mode) => mode switch
    {
        ClaudeMode.AcceptEdits => L.T("JiraImplement_AcceptEditsDetail", "Edits files, asks before commands"),
        ClaudeMode.Plan => L.T("JiraImplement_PlanDetail", "Reads and plans first, then asks"),
        ClaudeMode.Auto => L.T("JiraImplement_AutoDetail", "Works on its own until done"),
        _ => L.T("JiraImplement_AskDetail", "Asks before every edit and command")
    };

    private void FillAccounts()
    {
        var profiles = ClaudeProfiles.Shared;
        accountOptions.Visibility = profiles.HasSeveral ? Visibility.Visible : Visibility.Collapsed;
        if (!profiles.HasSeveral) return;
        var last = settings.GetString(JiraImplement.ProfileKey);
        var chosen = profiles.Visible.FirstOrDefault(p => p.Id == last)?.Id ?? profiles.ActiveId;
        foreach (var profile in profiles.Visible) accounts.Items.Add(new ComboBoxItem { Content = AgentAccount.Describe(profile), Tag = profile.Id });
        accounts.SelectedItem = accounts.Items.OfType<ComboBoxItem>().FirstOrDefault(i => (string)i.Tag == chosen) ?? accounts.Items.FirstOrDefault();
    }

    private void FillProjects()
    {
        filling = true;
        projects.Items.Clear();
        var known = JiraImplement.Projects(workspace.Projects).Select(p => p.Path).ToList();
        if (folder is not null && !known.Contains(folder)) known.Insert(0, folder);
        if (known.Count > 0) projects.Items.Add(new ComboBoxItem { Content = L.T("JiraImplement_Recent", "Recent projects"), IsEnabled = false });
        foreach (var one in known)
        {
            var item = new ComboBoxItem { Content = Folder(one), Tag = one };
            Ui.Tip(item, one);
            projects.Items.Add(item);
        }
        projects.SelectedItem = projects.Items.OfType<ComboBoxItem>().FirstOrDefault(i => i.Tag is string tag && tag == folder);
        filling = false;
        FillSessions();
        Sync();
    }

    private static string Folder(string full) => Path.GetFileName(full.TrimEnd('\\', '/')) is { Length: > 0 } name ? name : full;

    private void FillSessions()
    {
        if (!existing) return;
        var before = Target;
        sessions.Items.Clear();
        foreach (var to in JiraImplement.Destinations(workspace.Tabs, workspace.Projects, folder))
        {
            var note = to.CanReceive ? to.Detail : L.T("JiraImplement_TerminalNote", "Terminal sessions can’t receive prompts from here");
            var item = new ComboBoxItem { Content = Ui.H(8, Ui.Text(to.Title, 13), string.IsNullOrEmpty(note) ? null : Ui.Caption(note)), Tag = to, IsEnabled = to.CanReceive };
            Ui.Named(item, string.IsNullOrEmpty(note) ? to.Title : $"{to.Title}, {note}");
            sessions.Items.Add(item);
        }
        sessions.SelectedItem = before is null ? null : sessions.Items.OfType<ComboBoxItem>().FirstOrDefault(i => i.IsEnabled && i.Tag is JiraDestination to && (before.Tab is { } tab ? ReferenceEquals(to.Tab, tab) : to.Session?.Id == before.Session?.Id));
    }

    private async Task Choose()
    {
        if (Starting || App.MainWindow is not { } window || await WindowInterop.PickFolder(window) is not { } chosen) return;
        Use(chosen);
        FillProjects();
    }

    private void Use(string? next)
    {
        folder = next;
        repository = false;
        dirty = false;
        failure = null;
        FillSessions();
        Look(next).Forget();
    }

    private async Task Look(string? next)
    {
        var turn = ++check;
        checking = next is not null;
        Sync();
        if (next is null) return;
        var can = false;
        bool? changed = false;
        string? problem = null;
        try
        {
            can = await Task.Run(() => SessionWorktrees.CanCreate(next));
            if (can) changed = await Task.Run(() => SessionWorktrees.HasChanges(next));
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "worktree availability check failed");
            problem = e.Message;
        }
        if (turn != check) return;
        checking = false;
        repository = can;
        dirty = changed;
        failure = problem;
        Sync();
    }

    private void Sync()
    {
        var name = folder is null ? "" : Folder(folder);
        path.Text = folder ?? "";
        path.Visibility = folder is null ? Visibility.Collapsed : Visibility.Visible;
        newOptions.Visibility = existing ? Visibility.Collapsed : Visibility.Visible;
        existingOptions.Visibility = existing ? Visibility.Visible : Visibility.Collapsed;
        modeNote.Text = Detail(mode);
        modeWarning.Visibility = mode == ClaudeMode.Auto ? Visibility.Visible : Visibility.Collapsed;
        worktreeOptions.Visibility = Offers ? Visibility.Visible : Visibility.Collapsed;
        worktreeNote.Text = worktree.IsChecked == true
            ? L.T("JiraImplement_WorktreeOn", "A separate checkout on a new claude/{slug}-… branch, so your current work stays untouched.").Replace("{slug}", WorktreeNames.Slug(JiraImplement.SessionName(issue)))
            : L.F("JiraImplement_WorktreeOff", "The agent works right in {0}, on whatever is checked out there.", name);
        dirtyNote.Text = failure is not null
            ? L.F("JiraImplement_Unchecked", "Couldn’t check whether a worktree can be created: {0}", failure)
            : dirty is null
                ? L.F("JiraImplement_DirtyUnchecked", "Couldn’t check {0} for uncommitted changes. They stay there.", name)
                : L.F("JiraImplement_Dirty", "Your uncommitted changes stay in {0}.", name);
        dirtyNote.Visibility = (failure is not null || dirty != false) && worktree.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        var text = Written;
        count.Text = L.F("JiraImplement_Characters", "{0} characters", text.Length);
        template.IsEnabled = text != filled && !Starting;
        place.Text = existing || folder is null || checking ? "" : L.F("JiraImplement_Place", "Added at the end: {0}", InWorktree ? JiraImplement.WorktreeLine : JiraImplement.CheckoutLine);
        place.Visibility = place.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        progressRow.Visibility = Starting && InWorktree ? Visibility.Visible : Visibility.Collapsed;
        back.IsEnabled = !Starting;
        scroll.IsEnabled = !Starting;
        start.IsEnabled = Ready;
    }

    private bool Ready => !Starting && Written.Trim().Length > 0 && (existing ? Target is not null : folder is not null && !checking);

    private void Show(string? message)
    {
        JiraUi.ShowError(error, message, announce: false);
        if (!string.IsNullOrEmpty(message)) JiraUi.Announce(start, message);
    }

    private async Task Start()
    {
        if (!Ready) return;
        Show(null);
        if (existing)
        {
            await SendTo(Target!);
            return;
        }
        if (!JiraImplement.IsFolder(folder))
        {
            Show(L.T("JiraImplement_FolderMissing", "That folder is no longer there. Choose another project."));
            return;
        }
        var chosen = folder!;
        var text = Written;
        var separate = InWorktree;
        var with = mode;
        var offered = Offers;
        var name = JiraImplement.SessionName(issue);
        var profile = (accounts.SelectedItem as ComboBoxItem)?.Tag as string;
        var work = chosen;
        SessionWorktree? created = null;
        Starting = true;
        Sync();
        try
        {
            if (separate)
            {
                created = await Task.Run(() => SessionWorktrees.Create(chosen, name));
                work = created.WorkFolder;
            }
        }
        catch (Exception e)
        {
            Starting = false;
            Sync();
            Show(L.F("JiraImplement_WorktreeFailed", "Couldn’t create a worktree: {0}", e.Message));
            start.Focus(FocusState.Programmatic);
            return;
        }
        if (AppViewModel.Shared.Phase != Phase.LoggedIn)
        {
            Starting = false;
            Sync();
            if (created is null) return;
            var left = L.F("JiraImplement_SignedOut", "You signed out before the session started. The new worktree stays in {0}.", created.Path);
            Show(left);
            ShellView.Toast(left, true);
            return;
        }
        settings.Set(JiraImplement.FolderKey(issue), chosen);
        if (profile is not null) settings.Set(JiraImplement.ProfileKey, profile);
        if (offered) settings.Set(JiraImplement.WorktreeKey, separate);
        JiraImplement.SaveMode(settings, with);
        workspace.NewSession(work, JiraImplement.Final(text, separate), name, with, ClaudeTabKind.Chat, profile);
        if (created?.Warning is { } warning) ShellView.Toast(WorktreeDialogs.HookText(warning), true);
        Done(profile ?? ClaudeProfiles.Shared.ActiveId);
    }

    private async Task SendTo(JiraDestination to)
    {
        Starting = true;
        Sync();
        ClaudeTab? tab;
        try
        {
            tab = await workspace.SendTo(new SessionChoice(to.Tab, to.Session), Written, () => AppViewModel.Shared.Phase == Phase.LoggedIn);
        }
        catch (Exception e)
        {
            Starting = false;
            Sync();
            Show(e.Message);
            return;
        }
        if (tab is null)
        {
            Starting = false;
            Show(L.T("JiraImplement_CannotSend", "That session can’t receive prompts. Pick a chat session."));
            FillSessions();
            Sync();
            return;
        }
        Done(to.Session is { } session ? ClaudeWorkspace.OwnerId(session) : tab.Profile?.Id ?? ClaudeProfiles.DefaultId);
    }

    private void Done(string profile)
    {
        filled = Written;
        if (workspace.AccountFilter is { } filter && filter != profile) workspace.AccountFilter = profile;
        AppViewModel.Shared.Section = Section.Claude;
        OnStarted();
    }
}
