using System.Text;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Html;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class Dialogs
{
    private static bool open;

    public static bool IsOpen => open;

    public static ContentDialog Create(XamlRoot root, string title, UIElement content, string? primary = null, string? secondary = null, string close = "Cancel", double maxWidth = 620)
    {
        var d = new ContentDialog
        {
            XamlRoot = root,
            Title = title,
            Content = content,
            CloseButtonText = close == "Cancel" ? L.T("Common_Cancel", "Cancel") : close,
            DefaultButton = primary is not null ? ContentDialogButton.Primary : ContentDialogButton.Close,
            RequestedTheme = (root.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default
        };
        if (primary is not null) d.PrimaryButtonText = primary;
        if (secondary is not null) d.SecondaryButtonText = secondary;
        d.Resources["ContentDialogMaxWidth"] = maxWidth;
        d.Resources["ContentDialogMinWidth"] = Math.Min(maxWidth, 460.0);
        void Refresh() => d.DispatcherQueue.TryEnqueue(() =>
        {
            var theme = (root.Content as FrameworkElement)?.ActualTheme ?? ElementTheme.Default;
            d.RequestedTheme = theme == ElementTheme.Dark ? ElementTheme.Light : ElementTheme.Dark;
            d.RequestedTheme = theme;
        });
        d.Opened += (_, _) => ThemeService.Changed += Refresh;
        d.Closed += (_, _) => ThemeService.Changed -= Refresh;
        return d;
    }

    public static async Task<ContentDialogResult> ShowAsync(ContentDialog d)
    {
        if (open) return ContentDialogResult.None;
        open = true;
        using var modal = DiagnosticsService.Modal();
        try
        {
            return await d.ShowAsync();
        }
        catch
        {
            return ContentDialogResult.None;
        }
        finally
        {
            open = false;
        }
    }

    public static async Task Swap(ContentDialog current, Func<Task> between)
    {
        current.Hide();
        for (var i = 0; open && i < 100; i++) await Task.Delay(20);
        await between();
        await ShowAsync(current);
    }

    public static async Task Alert(XamlRoot? root, string title, string message)
    {
        if (root is null) return;
        var d = Create(root, title, Ui.Text(message, 13, "text", wrap: true, select: true), close: L.T("Common_OK", "OK"));
        await ShowAsync(d);
    }

    public static async Task<bool> Confirm(XamlRoot? root, string title, string button, bool destructive = true, string? message = null)
    {
        if (root is null) return false;
        var d = Create(root, title, message is null ? new Grid() : Ui.Text(message, 13, "muted", wrap: true), button);
        if (destructive)
        {
            d.PrimaryButtonStyle = (Style)Application.Current.Resources["AccentButtonStyle"];
            Ui.FillResources(d.Resources, "red", accentOnly: true);
        }
        return await ShowAsync(d) == ContentDialogResult.Primary;
    }

    public static TextBox Editor(string placeholder, string text = "", double minHeight = 120, bool mono = false)
    {
        var box = new TextBox
        {
            PlaceholderText = placeholder,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Text = text,
            MinHeight = minHeight,
            MaxHeight = 420
        };
        if (mono) box.FontFamily = Ui.Mono;
        ScrollViewer.SetVerticalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        return box;
    }

    private static async Task<bool> RunWhileOpen(ContentDialog d, Func<Task<bool>> action, ContentDialogButtonClickEventArgs args)
    {
        var deferral = args.GetDeferral();
        try
        {
            var ok = await action();
            args.Cancel = !ok;
            return ok;
        }
        finally
        {
            deferral.Complete();
        }
    }

    public static FrameworkElement Segments(IReadOnlyList<(string Id, string Title, string? Glyph)> items, string selected, Action<string> changed, string name)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        var buttons = new List<(ToggleButton Button, string Id)>();
        foreach (var (id, title, glyph) in items)
        {
            var b = new ToggleButton
            {
                Content = glyph is null ? title : Ui.H(6, Ui.Glyph(glyph, 12, "text"), new TextBlock { Text = title }),
                IsChecked = id == selected,
                Padding = new Thickness(10, 4, 10, 4),
                MinWidth = 0
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, title);
            buttons.Add((b, id));
            row.Children.Add(TextZoom.Track(b, 13));
        }
        foreach (var (button, id) in buttons)
        {
            button.Click += (_, _) =>
            {
                foreach (var (other, otherId) in buttons) other.IsChecked = otherId == id;
                changed(id);
            };
        }
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(row, name);
        return new Border
        {
            Child = row,
            Padding = new Thickness(2),
            CornerRadius = new CornerRadius(7),
            Background = Palette.Brush("sunken"),
            BorderBrush = Palette.Brush("line"),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Left
        };
    }

    private static Action<string> PaintablePrimary(ContentDialog d)
    {
        d.PrimaryButtonStyle = (Style)Application.Current.Resources["AccentButtonStyle"];
        if (ThemeService.IsHighContrast) return _ => { };
        var fill = new SolidColorBrush();
        var hover = new SolidColorBrush();
        var pressed = new SolidColorBrush();
        var disabled = new SolidColorBrush();
        d.Resources["AccentButtonBackground"] = fill;
        d.Resources["AccentButtonBackgroundPointerOver"] = hover;
        d.Resources["AccentButtonBackgroundPressed"] = pressed;
        d.Resources["AccentButtonBackgroundDisabled"] = disabled;
        var text = Palette.Brush("onFill");
        d.Resources["AccentButtonForeground"] = text;
        d.Resources["AccentButtonForegroundPointerOver"] = text;
        d.Resources["AccentButtonForegroundPressed"] = text;
        d.Resources["AccentButtonForegroundDisabled"] = Palette.Brush("onFill", 0.7);
        static Windows.UI.Color Fade(Windows.UI.Color c, byte a) => Windows.UI.Color.FromArgb(a, c.R, c.G, c.B);
        return key =>
        {
            var c = Palette.Get(PullYard.Core.Theming.ThemeTokens.FillKey(key));
            fill.Color = c;
            hover.Color = Fade(c, 230);
            pressed.Color = Fade(c, 204);
            disabled.Color = Fade(c, 102);
        };
    }

    private static FrameworkElement PendingList(PRDetailViewModel model)
    {
        var panel = Ui.V(4, Ui.Text(L.F("Review_PendingInline", "Inline comments to be submitted: {0}", model.PendingCount), 12, "muted", FontWeights.SemiBold));
        foreach (var c in model.Pending.Take(6))
        {
            var where = Ui.Text($"{c.Path}:{c.Line}", 11.5, "link", mono: true);
            where.MaxWidth = 220;
            var body = Ui.Text(c.Body.ReplaceLineEndings(" "), 12.5, "text", maxLines: 1);
            var row = Ui.Columns((where, Ui.Auto), (body, Ui.Star));
            Ui.Tip(row, c.Body);
            panel.Children.Add(row);
        }
        if (model.PendingCount > 6) panel.Children.Add(Ui.Caption(L.F("Review_PendingMore", "+{0} more", model.PendingCount - 6)));
        return Ui.Card(panel, 8, "sunken", 10);
    }

    public static void ReviewToast(PRDetailViewModel model, string verdict)
    {
        if (model.Pr is not { } pr) return;
        var next = model.NextReview;
        switch (verdict)
        {
            case "APPROVE":
                ShellView.Toast(L.F("Toast_Approved", "Approved {0}", model.NumberText), false, next is null ? null : L.T("Toast_NextReview", "Next review →"), next is null ? null : () => AppViewModel.Shared.Open(next.Route), "", "green");
                break;
            case "REQUEST_CHANGES":
                ShellView.Toast(L.F("Toast_ChangesRequested", "Requested changes on {0}", model.NumberText), false, null, null, "", "red");
                break;
            default:
                ShellView.Toast(L.F("Toast_ReviewSent", "Review sent on {0}", model.NumberText), false, null, null, "", "link");
                break;
        }
    }

    public static async Task Review(XamlRoot? root, PRDetailViewModel model)
    {
        if (root is null || model.Pr is not { } pr) return;
        var own = pr.ViewerDidAuthor;
        var verdict = "COMMENT";
        var panel = Ui.V(10);
        if (model.RestoredDrafts)
            panel.Children.Add(Ui.H(6, Ui.Glyph("", 12), Ui.Caption(L.T("Review_Restored", "Restored from your last session"))));
        Action validate = () => { };
        var verdicts = new List<(string Id, string Title, string? Glyph)> { ("COMMENT", L.T("Review_SegComment", "Comment"), "") };
        if (model.CanApprove) verdicts.Add(("APPROVE", L.T("PR_Approve", "Approve"), ""));
        if (model.Features.RequestChanges && !own) verdicts.Add(("REQUEST_CHANGES", L.T("Review_RequestChanges", "Request changes"), ""));
        if (verdicts.Count > 1)
        {
            panel.Children.Add(Segments(verdicts, verdict, v =>
            {
                verdict = v;
                validate();
            }, L.T("Review_Verdict", "Verdict")));
        }
        else if (own)
        {
            panel.Children.Add(Ui.Caption(L.T("Review_OwnPR", "This is your pull request, so the review is a comment.")));
        }
        if (model.PendingCount > 0) panel.Children.Add(PendingList(model));
        var text = Editor(L.T("Review_Summary", "Review summary (optional when approving)"), model.SummaryDraft, minHeight: 140);
        panel.Children.Add(text);
        var reason = Ui.Text("", 12, "amberInk", wrap: true);
        reason.Visibility = Visibility.Collapsed;
        panel.Children.Add(reason);
        var d = Create(root, L.F("Review_Title", "Review {0}", model.NumberText), panel, L.T("Review_Submit", "Submit review"), model.PendingCount > 0 ? L.T("Review_Discard", "Discard pending comments") : null);
        var paint = PaintablePrimary(d);
        validate = () =>
        {
            var ready = verdict == "APPROVE" || text.Text.Trim().Length > 0 || model.PendingCount > 0;
            d.IsPrimaryButtonEnabled = ready;
            reason.Text = ready ? "" : verdict == "REQUEST_CHANGES"
                ? L.T("Review_WhyChanges", "Explain what needs to change, or add inline comments, to request changes.")
                : L.T("Review_WhyComment", "Write a summary or add inline comments to send a comment.");
            reason.Visibility = ready ? Visibility.Collapsed : Visibility.Visible;
            d.PrimaryButtonText = verdict switch
            {
                "APPROVE" => L.T("PR_Approve", "Approve"),
                "REQUEST_CHANGES" => L.T("Review_RequestChanges", "Request changes"),
                _ => L.T("Review_SubmitComment", "Comment")
            };
            paint(verdict switch { "APPROVE" => "green", "REQUEST_CHANGES" => "red", _ => "accent" });
        };
        text.TextChanged += (_, _) =>
        {
            model.SetSummaryDraft(text.Text);
            validate();
        };
        validate();
        var sent = false;
        d.PrimaryButtonClick += async (_, args) => sent = await RunWhileOpen(d, () => model.SubmitReview(verdict, text.Text), args);
        var discard = false;
        d.SecondaryButtonClick += (_, _) => discard = true;
        await ShowAsync(d);
        if (sent) ReviewToast(model, verdict);
        if (!discard || model.PendingCount == 0) return;
        if (await Confirm(root, L.F("Review_DiscardQ", "Discard {0} pending comment(s)?", model.PendingCount), L.T("Review_DiscardButton", "Discard"), message: L.T("Review_DiscardBody", "The pending inline comments are deleted. This can't be undone.")))
            model.ClearPending();
    }

    private enum MergeStage { Ready, Waiting, Conflicts, Behind, Blocked }

    private static MergeStage Stage(PRDetailViewModel model, PullRequestDetail pr)
    {
        if (pr.Mergeable == "CONFLICTING" || pr.MergeStateStatus == "DIRTY") return MergeStage.Conflicts;
        if (pr.MergeStateStatus == "BEHIND") return MergeStage.Behind;
        var requirements = model.Requirements;
        if (PRDetailViewModel.Headline(pr, requirements).ready) return MergeStage.Ready;
        var waiting = requirements.Any(r => r.State == RequirementState.Pending) || pr.ReviewDecision == "REVIEW_REQUIRED" || pr.Checks.Any(c => c.Outcome == CheckOutcome.Pending);
        return waiting ? MergeStage.Waiting : MergeStage.Blocked;
    }

    public static async Task Merge(XamlRoot? root, PRDetailViewModel model)
    {
        if (root is null || model.Pr is not { } pr) return;
        var repo = model.Repo;
        var allowed = MergeMethods.All.Where(m => repo is null || m switch
        {
            "MERGE" => repo.MergeCommitAllowed,
            "SQUASH" => repo.SquashMergeAllowed,
            _ => repo.RebaseMergeAllowed
        }).ToList();
        if (allowed.Count == 0)
        {
            await Alert(root, L.F("Merge_Title", "Merge {0} into {1}", model.NumberText, pr.BaseRefName), L.T("Merge_NoMethods", "This repository doesn’t allow any merge method you can use."));
            return;
        }
        var def = repo?.ViewerDefaultMergeMethod ?? "MERGE";
        var method = allowed.Contains(def) ? def : allowed[0];
        var title = new TextBox { PlaceholderText = model.IsGitLab ? L.T("MR_TitlePlaceholder", "Commit title (GitLab default)") : model.Features.IsBitbucket ? L.T("BB_TitlePlaceholder", "Commit title (Bitbucket default)") : L.T("Merge_TitlePlaceholder", "Commit title (GitHub default)") };
        var message = Editor(L.T("Merge_BodyPlaceholder", "Commit description (optional)"), minHeight: 80);
        var sameRepo = pr.HeadRepository?.NameWithOwner == model.Ref.Repo.Full;
        var deleteBox = new CheckBox { Content = L.F("Merge_DeleteBranch", "Delete branch {0} after merge", pr.HeadRefName), IsChecked = true, Visibility = !(repo?.DeleteBranchOnMerge ?? false) && sameRepo ? Visibility.Visible : Visibility.Collapsed };
        void Prefill()
        {
            title.Text = method != "SQUASH" ? "" : model.Features.IsGitHub ? $"{pr.Title} (#{pr.Number})" : pr.Title;
            var rebase = method == "REBASE";
            title.Visibility = rebase ? Visibility.Collapsed : Visibility.Visible;
            message.Visibility = rebase ? Visibility.Collapsed : Visibility.Visible;
        }
        Prefill();
        var panel = Ui.V(10);
        var headline = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        var checklist = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        panel.Children.Add(headline);
        panel.Children.Add(checklist);
        if (model.UsesQueue)
        {
            var note = Ui.Text(L.F("Merge_QueueNote", "{0} uses a {1}. Add the {2} to it and it merges once the required checks pass; merging directly may be rejected.", pr.BaseRefName, model.QueueTitle, model.Provider.RequestTitle()), 12, "muted", wrap: true);
            panel.Children.Add(Ui.Columns((Ui.Glyph("\ue916", 13), Ui.Auto), (note, Ui.Star)));
        }
        if (allowed.Count > 1)
        {
            panel.Children.Add(Segments(allowed.Select(m => (m, MethodTitle(model, m), (string?)MergeMethods.Glyph(m))).ToList(), method, m =>
            {
                method = m;
                Prefill();
            }, L.T("Merge_Method", "Method")));
        }
        panel.Children.Add(title);
        panel.Children.Add(message);
        panel.Children.Add(deleteBox);
        var d = Create(root, L.F("Merge_Title", "Merge {0} into {1}", model.NumberText, pr.BaseRefName), panel, L.T("Merge_MergeButton", "Merge"));
        var paint = PaintablePrimary(d);
        string primary = "merge", secondary = "";
        void Apply()
        {
            if (model.Pr is not { } current) return;
            var s = PRDetailViewModel.Headline(current, model.Requirements);
            headline.Content = Ui.H(8, Ui.Glyph(s.glyph, 14, s.color), Ui.Text(s.text, 13, "text", wrap: true));
            checklist.Content = model.Requirements.Count > 0 ? PRContent.RequirementsList(model, current, model.Requirements, null) : null;
            var canAuto = repo?.AutoMergeAllowed == true && current.AutoMergeRequest is null;
            var mergeAnyway = L.T("Merge_Anyway", "Merge anyway");
            var whenReady = L.T("Merge_WhenReady", "Merge when ready");
            (string Id, string Title, string Color, string? Second, string? SecondTitle) plan = model.UsesQueue
                ? ("queue", L.F("Merge_AddToQueue", "Add to {0}", model.QueueTitle), "accent", "merge", L.T("Merge_MergeDirectly", "Merge directly"))
                : Stage(model, current) switch
                {
                    MergeStage.Ready => ("merge", L.T("Merge_MergeButton", "Merge"), "green", canAuto && current.MergeStateStatus != "CLEAN" ? "auto" : null, whenReady),
                    MergeStage.Waiting => canAuto ? ("auto", whenReady, "accent", "merge", mergeAnyway) : ("merge", mergeAnyway, "red", null, null),
                    MergeStage.Conflicts => ("resolve", L.T("Merge_ResolveConflicts", "Resolve conflicts…"), "coral", "merge", mergeAnyway),
                    MergeStage.Behind => model.Features.UpdateBranch ? ("update", L.T("Merge_UpdateBranch", "Update branch"), "accent", "merge", mergeAnyway) : ("merge", mergeAnyway, "red", canAuto ? "auto" : null, whenReady),
                    _ => ("merge", mergeAnyway, "red", canAuto ? "auto" : null, whenReady)
                };
            primary = plan.Id;
            secondary = plan.Second ?? "";
            d.PrimaryButtonText = plan.Title;
            d.SecondaryButtonText = plan.Second is null ? "" : plan.SecondTitle ?? "";
            paint(plan.Color);
        }
        Apply();
        void OnModel(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
        {
            if (e.PropertyName is nameof(PRDetailViewModel.Pr) or nameof(PRDetailViewModel.RulesState)) d.DispatcherQueue.TryEnqueue(Apply);
        }
        model.PropertyChanged += OnModel;
        var choice = "";
        d.PrimaryButtonClick += (_, _) => choice = primary;
        d.SecondaryButtonClick += (_, _) => choice = secondary;
        await ShowAsync(d);
        model.PropertyChanged -= OnModel;
        switch (choice)
        {
            case "auto":
                if (await model.EnableAutoMerge(method))
                    ShellView.Toast(L.F("Toast_AutoMerge", "{0} merges when ready", model.NumberText), false, null, null, "", "link");
                break;
            case "queue":
                if (await model.Simple(PRAction.Enqueue))
                    ShellView.Toast(L.F("Merge_AddedToQueue", "Added to the {0}", model.QueueTitle));
                break;
            case "update":
                if (await model.Simple(PRAction.UpdateBranch))
                    ShellView.Toast(L.F("Toast_BranchUpdated", "Updating {0} from {1}", pr.HeadRefName, pr.BaseRefName), false, null, null, "", "link");
                break;
            case "resolve":
                LinkBrowser.Open(model.Features.IsGitHub ? pr.Url + "/conflicts" : pr.Url);
                break;
            case "merge":
                var t = title.Text.Trim();
                var b = message.Text.Trim();
                var del = deleteBox.IsChecked == true && deleteBox.Visibility == Visibility.Visible;
                await ConfirmMerge(root, model, method, t.Length == 0 ? null : t, b.Length == 0 ? null : b, del);
                break;
        }
    }

    private static string MethodTitle(PRDetailViewModel model, string method) =>
        method == "MERGE" && model.IsGitLab ? L.T("MR_MergeMethod", "Merge") : MergeMethods.Title(method);

    private static async Task ConfirmMerge(XamlRoot root, PRDetailViewModel model, string method, string? title, string? body, bool deleteBranch)
    {
        if (model.Pr is not { } pr) return;
        var stage = Stage(model, pr);
        var lines = Ui.V(8,
            Ui.H(8, Ui.Glyph(MergeMethods.Glyph(method), 13, "muted"), Ui.Text(MethodTitle(model, method), 13)),
            deleteBranch ? Ui.H(8, Ui.Glyph("", 13, "muted"), Ui.Text(L.F("Merge_ConfirmDelete", "Delete {0} afterwards", pr.HeadRefName), 13)) : null);
        if (stage != MergeStage.Ready)
        {
            var blocker = model.Requirements.FirstOrDefault(r => r.State == RequirementState.Missing) ?? model.Requirements.FirstOrDefault(r => r.State == RequirementState.Pending);
            var warn = blocker is null ? L.T("Merge_ConfirmBlocked", "GitHub reports this pull request isn’t ready. Merging now bypasses that.") : L.F("Merge_ConfirmBlockedBy", "Not ready: {0}. Merging now bypasses it.", blocker.Title);
            var row = Ui.Columns((Ui.Glyph("", 13, "amber"), Ui.Auto), (Ui.Text(warn, 13, "amberInk", wrap: true), Ui.Star));
            lines.Children.Add(Ui.Card(row, 8, "sunken", 10));
        }
        var d = Create(root, L.F("Merge_ConfirmTitle", "Merge {0} into {1}?", model.NumberText, pr.BaseRefName), lines, stage == MergeStage.Ready ? L.T("Merge_MergeButton", "Merge") : L.T("Merge_Anyway", "Merge anyway"));
        PaintablePrimary(d)(stage == MergeStage.Ready ? "green" : "red");
        if (await ShowAsync(d) != ContentDialogResult.Primary) return;
        if (!await model.Merge(method, title, body, deleteBranch)) return;
        var text = L.F("Toast_Merged", "Merged {0} into {1}", model.NumberText, pr.BaseRefName);
        if (model.DeletedBranch is not null)
        {
            ShellView.Toast(text, false, L.T("Toast_RestoreBranch", "Restore branch"), () => RestoreBranch(model).Forget(), "", "violet");
            return;
        }
        var next = model.NextReview;
        ShellView.Toast(text, false, next is null ? null : L.T("Toast_NextReview", "Next review →"), next is null ? null : () => AppViewModel.Shared.Open(next.Route), "", "violet");
    }

    private static async Task RestoreBranch(PRDetailViewModel model)
    {
        var branch = model.DeletedBranch?.Branch ?? "";
        if (await model.RestoreBranch()) ShellView.Toast(L.F("Toast_BranchRestored", "Restored {0}", branch));
    }

    public static async Task EditPR(XamlRoot? root, PRDetailViewModel model)
    {
        if (root is null || model.Pr is not { } pr) return;
        var title = new TextBox { Header = L.T("Edit_Title", "Title"), Text = pr.Title };
        var body = Editor(L.T("Edit_Body", "Description (Markdown)"), pr.Body, 260);
        var d = Create(root, L.F("Edit_Header", "Edit {0}", model.NumberText), Ui.V(10, title, body), L.T("Common_Save", "Save"), maxWidth: 760);
        var opened = body.Text;
        void Validate() => d.IsPrimaryButtonEnabled = title.Text.Trim().Length > 0 && (title.Text != pr.Title || body.Text != opened);
        title.TextChanged += (_, _) => Validate();
        body.TextChanged += (_, _) => Validate();
        Validate();
        d.PrimaryButtonClick += async (_, args) => await RunWhileOpen(d, () => model.Edit(title.Text, body.Text == opened ? pr.Body : body.Text), args);
        await ShowAsync(d);
    }

    public static async Task Reviewers(XamlRoot? root, PRDetailViewModel model)
    {
        if (root is null) return;
        var candidates = model.Reviewers.Where(r => r.Login != model.ViewerLogin && !r.Login.EndsWith("[bot]") && (r.IsTeam || !r.Login.Contains('/'))).ToList();
        var stale = model.ReviewersToReRequest;
        var checks = new List<(CheckBox Box, string Login)>();
        var loads = new List<(TextBlock Label, string Handle)>();
        TextBlock LoadLabel(string handle)
        {
            var t = Ui.Caption("", "dim");
            t.Visibility = Visibility.Collapsed;
            loads.Add((t, handle));
            return t;
        }
        var panel = Ui.V(8);
        if (candidates.Count > 0)
        {
            panel.Children.Add(Ui.Caption(L.T("Reviewers_OnPR", "Reviewers on this pull request")));
            foreach (var r in candidates)
            {
                var content = Ui.H(6, PRContent.ReviewerBadge(r), Ui.Text(r.Login, 13));
                if (r.IsTeam) content.Children.Add(Ui.Caption(L.T("Reviewers_Team", "team")));
                if (r.CodeOwner) content.Children.Add(Ui.Caption(L.T("Reviewers_CodeOwner", "code owner"), "violet"));
                content.Children.Add(LoadLabel(r.Login));
                if (stale.Contains(r.Login)) content.Children.Add(Ui.Caption(L.T("Reviewers_Stale", "reviewed before latest push"), "amber"));
                else if (r.State == "PENDING") content.Children.Add(Ui.Caption(L.T("Reviewers_Already", "already requested")));
                var box = new CheckBox { Content = content, IsChecked = stale.Contains(r.Login) };
                checks.Add((box, r.Login));
                panel.Children.Add(box);
            }
        }
        var exclude = candidates.Select(r => r.Login.ToLowerInvariant()).ToHashSet();
        exclude.Add(model.ViewerLogin.ToLowerInvariant());
        if (model.Pr?.Author?.Login is { } author) exclude.Add(author.ToLowerInvariant());
        var suggestions = model.Ownership?.Suggestions(exclude) ?? new();
        if (suggestions.Count > 0)
        {
            panel.Children.Add(Ui.Caption(L.T("Reviewers_CodeOwners", "Code owners of changed files")));
            foreach (var o in suggestions)
            {
                var content = Ui.H(6, Ui.Text(o.Handle, 13));
                if (o.IsTeam) content.Children.Add(Ui.Caption(L.T("Reviewers_Team", "team")));
                content.Children.Add(LoadLabel(o.Handle));
                content.Children.Add(Ui.Caption(L.T("Owners_NotRequested", "not requested")));
                var box = new CheckBox { Content = content };
                checks.Add((box, o.Handle));
                panel.Children.Add(box);
            }
        }
        var typed = new TextBox { PlaceholderText = L.T("Reviewers_Other", "Other logins or teams, comma-separated, e.g. alice, org/team") };
        panel.Children.Add(typed);
        List<string> Requested()
        {
            var seen = new HashSet<string>();
            var list = checks.Where(c => c.Box.IsChecked == true).Select(c => c.Login)
                .Concat(typed.Text.Split(new[] { ',', ' ' }, StringSplitOptions.RemoveEmptyEntries).Select(s => s.Trim('@', ' ')).Where(s => s.Length > 0));
            return list.Where(seen.Add).ToList();
        }
        var d = Create(root, L.T("Reviewers_Title", "Request review"), panel, L.T("Reviewers_Request", "Request"));
        void Validate()
        {
            var n = Requested().Count;
            d.IsPrimaryButtonEnabled = n > 0;
            d.PrimaryButtonText = n == 0 ? L.T("Reviewers_Request", "Request") : L.F("Reviewers_RequestN", "Request ({0})", n);
        }
        foreach (var (box, _) in checks)
        {
            box.Checked += (_, _) => Validate();
            box.Unchecked += (_, _) => Validate();
        }
        typed.TextChanged += (_, _) => Validate();
        Validate();
        d.PrimaryButtonClick += async (_, args) => await RunWhileOpen(d, () => model.RequestReviewers(Requested()), args);
        if (model.Features.IsGitHub && model.Api is { } api && loads.Count > 0) LoadReviewLoad(api, loads).Forget();
        await ShowAsync(d);
    }

    private static async Task LoadReviewLoad(GitHubApi api, List<(TextBlock Label, string Handle)> loads)
    {
        var counts = await ReviewLoadStore.Shared.Load(loads.Select(l => l.Handle), api);
        foreach (var (label, handle) in loads)
        {
            if (!counts.TryGetValue(handle.ToLowerInvariant(), out var n)) continue;
            label.Text = "· " + (n == 1 ? L.T("ReviewLoad_One", "1 open review") : L.F("ReviewLoad_Many", "{0} open reviews", n));
            label.Foreground = Palette.Brush(ReviewLoad.Busy(n) ? "amber" : "dim");
            ToolTipService.SetToolTip(label, L.F("ReviewLoad_Help", "Open pull requests waiting for {0}'s review, among those you can see", handle));
            label.Visibility = Visibility.Visible;
        }
    }

    public static async Task Reply(XamlRoot? root, PRDetailViewModel model, ReviewThread thread)
    {
        if (root is null) return;
        var panel = Ui.V(10, Ui.Text(thread.Location, 12, "muted", mono: true));
        if (thread.Comments.Items.LastOrDefault() is { } last)
        {
            var quote = Ui.H(8, Ui.Avatar(last.Author?.AvatarUrl, 18), Ui.Text(last.Body, 13, "text", wrap: true, maxLines: 6));
            ((TextBlock)quote.Children[1]).MaxWidth = 520;
            panel.Children.Add(Ui.Card(quote, 6, "sunken", 8));
        }
        var text = Editor(L.T("Reply_Placeholder", "Reply (Markdown)"), model.ReplyDraft(thread.Id));
        panel.Children.Add(text);
        var canResolve = thread.ViewerCanResolve && !thread.IsResolved;
        var d = Create(root, L.T("Reply_Title", "Reply to thread"), panel, L.T("Reply_Reply", "Reply"), canResolve ? L.T("Reply_AndResolve", "Reply and resolve") : null);
        void Validate()
        {
            var ok = text.Text.Trim().Length > 0;
            d.IsPrimaryButtonEnabled = ok;
            d.IsSecondaryButtonEnabled = ok;
        }
        text.TextChanged += (_, _) =>
        {
            model.SetReplyDraft(thread.Id, text.Text);
            Validate();
        };
        Validate();
        d.PrimaryButtonClick += async (_, args) => await RunWhileOpen(d, () => model.Reply(thread.Id, text.Text), args);
        d.SecondaryButtonClick += async (_, args) => await RunWhileOpen(d, async () =>
        {
            if (!await model.Reply(thread.Id, text.Text)) return false;
            await model.SetResolved(thread.Id, true);
            return true;
        }, args);
        await ShowAsync(d);
    }

    public static async Task CloseLoopThreads(XamlRoot? root, PRDetailViewModel model, IReadOnlyCollection<string> preselected)
    {
        if (root is null || model.Pr is not { } pr) return;
        var threads = CloseLoop.Replyable(pr);
        var open = threads.Select(t => t.Id).ToHashSet();
        var selected = preselected.Where(open.Contains).ToHashSet();
        var resolve = true;
        var working = false;
        var panel = Ui.V(10);
        var text = Editor(L.T("Reply_Placeholder", "Reply (Markdown)"), CloseLoop.DefaultReply(pr.HeadRefOid), minHeight: 56);
        text.MaxHeight = 110;
        var d = Create(root, L.T("CloseLoop_Title", "Reply and resolve threads"), panel, "", maxWidth: 680);
        var intro = Ui.Text("", 13, "muted", wrap: true);
        panel.Children.Add(intro);
        var boxes = new List<(CheckBox Box, string Id)>();
        var errors = new Dictionary<string, TextBlock>();
        panel.Children.Add(Ui.Columns((Ui.Text(L.T("CloseLoop_OpenThreads", "Open threads"), 12, "muted", FontWeights.SemiBold), Ui.Star),
            (Ui.H(8, Ui.Link(L.T("Fix_All", "All"), () => SetAll(true)), Ui.Link(L.T("Fix_None", "None"), () => SetAll(false))), Ui.Auto)));
        var list = Ui.V(4);
        if (threads.Count == 0) list.Children.Add(Ui.Text(L.T("CloseLoop_NoOpen", "No open threads"), 13, "dim"));
        foreach (var th in threads)
        {
            var label = Ui.H(6, Ui.Text(string.IsNullOrEmpty(th.Path) ? L.T("CloseLoop_Thread", "Thread") : th.Location, 12, "sky", mono: true));
            if (th.IsOutdated) label.Children.Add(Ui.Chip(L.T("Fix_Outdated", "outdated"), "amber"));
            var first = th.Comments.Items.FirstOrDefault();
            label.Children.Add(Ui.Text($"@{first?.Author?.Login ?? "?"}: {first?.Body.Replace("\n", " ")}", 12, "muted"));
            var cb = new CheckBox { Content = label, IsChecked = selected.Contains(th.Id) };
            var id = th.Id;
            cb.Checked += (_, _) => { selected.Add(id); Validate(); };
            cb.Unchecked += (_, _) => { selected.Remove(id); Validate(); };
            boxes.Add((cb, id));
            var error = Ui.Text("", 11, "red", wrap: true);
            error.Margin = new Thickness(28, 0, 0, 0);
            error.Visibility = Visibility.Collapsed;
            errors[id] = error;
            list.Children.Add(Ui.V(1, cb, error));
        }
        void SetAll(bool on)
        {
            foreach (var (cb, _) in boxes) cb.IsChecked = on;
        }
        panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 240 });
        panel.Children.Add(text);
        var resolveBox = new CheckBox { Content = L.T("CloseLoop_Resolve", "Resolve the threads after replying"), IsChecked = true };
        resolveBox.Checked += (_, _) => { resolve = true; Validate(); };
        resolveBox.Unchecked += (_, _) => { resolve = false; Validate(); };
        panel.Children.Add(resolveBox);
        void Validate()
        {
            intro.Text = resolve
                ? L.T("CloseLoop_IntroResolve", "Posts the same reply on each selected thread and resolves it. Use it once the fixes are pushed.")
                : L.T("CloseLoop_Intro", "Posts the same reply on each selected thread. Use it once the fixes are pushed.");
            d.PrimaryButtonText = working ? L.T("CloseLoop_Working", "Working…")
                : resolve ? L.F("CloseLoop_ReplyResolveN", "Reply and resolve {0}", selected.Count) : L.F("CloseLoop_ReplyN", "Reply to {0}", selected.Count);
            d.IsPrimaryButtonEnabled = !working && selected.Count > 0 && text.Text.Trim().Length > 0;
        }
        text.TextChanged += (_, _) => Validate();
        Validate();
        d.PrimaryButtonClick += async (_, args) => await RunWhileOpen(d, async () =>
        {
            var chosen = threads.Where(t => selected.Contains(t.Id)).ToList();
            var body = text.Text.Trim();
            var resolving = resolve;
            working = true;
            foreach (var e in errors.Values) e.Visibility = Visibility.Collapsed;
            Validate();
            var failures = await model.ReplyAndResolve(chosen, body, resolving);
            working = false;
            Validate();
            foreach (var (id, message) in failures)
            {
                if (!errors.TryGetValue(id, out var e)) continue;
                e.Text = message;
                e.Visibility = Visibility.Visible;
            }
            foreach (var (cb, id) in boxes)
                if (!failures.ContainsKey(id) && chosen.Any(t => t.Id == id)) cb.IsChecked = false;
            var done = chosen.Count - failures.Count;
            if (done > 0)
            {
                ShellView.Toast(resolving
                    ? done == 1 ? L.T("CloseLoop_ResolvedOne", "Replied and resolved 1 thread") : L.F("CloseLoop_ResolvedMany", "Replied and resolved {0} threads", done)
                    : done == 1 ? L.T("CloseLoop_RepliedOne", "Replied to 1 thread") : L.F("CloseLoop_RepliedMany", "Replied to {0} threads", done));
            }
            if (failures.Count > 0) return false;
            model.ReviewFix = null;
            return true;
        }, args);
        await ShowAsync(d);
    }

    private enum DraftPhase { Idle, LoadingFiles, Running, Ready, Failed }

    public static async Task DraftComments(XamlRoot? root, PRDetailViewModel model)
    {
        if (root is null || model.Pr is not { } pr) return;
        var run = new ReviewDraftRun();
        var phase = DraftPhase.Idle;
        var drafts = new List<ReviewDraft>();
        var chosen = new HashSet<Guid>();
        var boxes = new List<CheckBox>();
        string? summary = null;
        string? note = null;
        string? failure = null;
        var closed = false;
        var panel = Ui.V(10);
        var d = Create(root, L.T("Drafts_Title", "Draft review comments"), panel, L.T("Drafts_Run", "Draft comments"), maxWidth: 760);
        d.PrimaryButtonStyle = (Style)Application.Current.Resources["AccentButtonStyle"];
        panel.Children.Add(Ui.Text(L.T("Drafts_Intro", "The agent reads the diff and suggests inline comments. Nothing is posted: comments you keep are added to your pending review, and you submit them yourself."), 13, "muted", wrap: true));
        var content = Ui.V(8);
        panel.Children.Add(content);
        var picker = Ui.H(8, Ui.Link(L.T("Fix_All", "All"), () => SetAll(true)), Ui.Link(L.T("Fix_None", "None"), () => SetAll(false)));
        panel.Children.Add(picker);

        void SetAll(bool on)
        {
            foreach (var cb in boxes) cb.IsChecked = on;
        }

        void Validate()
        {
            var busy = phase is DraftPhase.LoadingFiles or DraftPhase.Running;
            d.CloseButtonText = busy ? L.T("Drafts_Stop", "Stop") : L.T("Common_Cancel", "Cancel");
            picker.Visibility = phase == DraftPhase.Ready && drafts.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            switch (phase)
            {
                case DraftPhase.Idle:
                case DraftPhase.Failed:
                    d.PrimaryButtonText = L.T("Drafts_Run", "Draft comments");
                    d.IsPrimaryButtonEnabled = ClaudeLauncher.Available;
                    break;
                case DraftPhase.Ready:
                    d.PrimaryButtonText = L.F("Drafts_Add", "Add {0} to review", chosen.Count);
                    d.IsPrimaryButtonEnabled = chosen.Count > 0;
                    break;
                default:
                    d.PrimaryButtonText = "";
                    break;
            }
        }

        FrameworkElement Row(ReviewDraft draft)
        {
            var color = draft.Severity == "bug" ? "red" : draft.Severity == "risk" ? "amber" : "slate";
            var location = Ui.Text($"{draft.Path}:{draft.Line}{(draft.Side == "LEFT" ? L.T("Drafts_Old", " (old)") : "")}", 12, "sky", mono: true);
            location.TextTrimming = TextTrimming.CharacterEllipsis;
            var cb = new CheckBox { Content = Ui.H(6, Ui.Chip(draft.Severity, color), location), IsChecked = chosen.Contains(draft.Id) };
            cb.Checked += (_, _) => { chosen.Add(draft.Id); Validate(); };
            cb.Unchecked += (_, _) => { chosen.Remove(draft.Id); Validate(); };
            boxes.Add(cb);
            var editor = new TextBox
            {
                PlaceholderText = L.T("Drafts_Comment", "Comment"),
                AcceptsReturn = true,
                TextWrapping = TextWrapping.Wrap,
                Text = draft.Body,
                MinHeight = 56,
                MaxHeight = 180,
                FontSize = 13,
                Margin = new Thickness(28, 0, 0, 0)
            };
            ScrollViewer.SetVerticalScrollBarVisibility(editor, ScrollBarVisibility.Auto);
            editor.TextChanged += (_, _) => draft.Body = editor.Text.ReplaceLineEndings("\n");
            return Ui.V(4, cb, editor);
        }

        void Render()
        {
            content.Children.Clear();
            boxes.Clear();
            switch (phase)
            {
                case DraftPhase.Idle:
                    if (!ClaudeLauncher.Available)
                        content.Children.Add(Ui.Text(L.T("Drafts_NoCli", "Install and sign in to the agent CLI first."), 13, "amber", wrap: true));
                    break;
                case DraftPhase.LoadingFiles:
                    content.Children.Add(Ui.H(8, Ui.Spinner(14), Ui.Text(L.T("Drafts_LoadingDiff", "Loading the diff…"), 13, "muted")));
                    break;
                case DraftPhase.Running:
                    content.Children.Add(Ui.H(8, Ui.Spinner(14), Ui.Text(L.T("Drafts_Running", "The agent is reading the diff. This can take a minute."), 13, "muted", wrap: true)));
                    break;
                case DraftPhase.Failed:
                    content.Children.Add(Ui.Text(failure, 13, "red", wrap: true, select: true));
                    break;
                case DraftPhase.Ready:
                    if (summary is not null) content.Children.Add(Ui.Text(summary, 13, "text", wrap: true, select: true));
                    if (note is not null) content.Children.Add(Ui.Text(note, 12, "muted", wrap: true));
                    if (drafts.Count == 0)
                    {
                        content.Children.Add(Ui.Text(L.T("Drafts_None", "No comments suggested."), 13, "dim"));
                        break;
                    }
                    var list = Ui.V(10);
                    foreach (var draft in drafts) list.Children.Add(Row(draft));
                    content.Children.Add(new ScrollViewer { Content = list, MaxHeight = 380 });
                    break;
            }
            Validate();
        }

        async Task Start()
        {
            if (ClaudeLauncher.Command is not { } command) return;
            var current = new ReviewDraftRun();
            run = current;
            failure = null;
            phase = DraftPhase.LoadingFiles;
            Render();
            var files = await model.EnsureFiles();
            if (closed || current.Cancelled) return;
            if (files.Count == 0)
            {
                failure = model.FilesError ?? L.T("Drafts_NoDiff", "The diff couldn’t be loaded");
                phase = DraftPhase.Failed;
                Render();
                return;
            }
            var prompt = Core.Claude.ReviewDrafts.Build(pr, model.Ref.Repo, files, CiFixPrompt.NewNonce());
            phase = DraftPhase.Running;
            Render();
            try
            {
                var text = await current.Run(command, prompt.Text, ReviewDraftRun.Environment());
                var parsed = Core.Claude.ReviewDrafts.Parse(text, files);
                drafts = parsed.Drafts.ToList();
                chosen = drafts.Select(x => x.Id).ToHashSet();
                summary = parsed.Summary;
                var notes = new List<string>();
                if (parsed.Dropped > 0)
                    notes.Add(parsed.Dropped == 1
                        ? L.T("Drafts_DroppedOne", "1 suggestion skipped because the line isn’t in the diff")
                        : L.F("Drafts_DroppedMany", "{0} suggestions skipped because the line isn’t in the diff", parsed.Dropped));
                if (prompt.Skipped.Count > 0)
                    notes.Add(prompt.Skipped.Count == 1
                        ? L.T("Drafts_SkippedOne", "1 file not sent (no text diff or too large)")
                        : L.F("Drafts_SkippedMany", "{0} files not sent (no text diff or too large)", prompt.Skipped.Count));
                note = notes.Count == 0 ? null : string.Join(" · ", notes);
                phase = DraftPhase.Ready;
            }
            catch (OperationCanceledException)
            {
                phase = DraftPhase.Idle;
            }
            catch (Exception e)
            {
                failure = e.Message;
                phase = DraftPhase.Failed;
            }
            if (!closed) Render();
        }

        d.PrimaryButtonClick += (_, args) =>
        {
            if (phase != DraftPhase.Ready)
            {
                args.Cancel = true;
                if (phase is DraftPhase.Idle or DraftPhase.Failed) Start().Forget();
                return;
            }
            var keep = drafts.Where(x => chosen.Contains(x.Id) && x.Body.Trim().Length > 0).ToList();
            model.AddPending(keep.Select(x => new PendingComment { Path = x.Path, Line = x.Line, Side = x.Side, Body = x.Body }));
            ShellView.Toast(keep.Count == 1
                ? L.T("Drafts_AddedOne", "Added 1 comment to your pending review")
                : L.F("Drafts_AddedMany", "Added {0} comments to your pending review", keep.Count));
        };
        d.Closed += (_, _) =>
        {
            closed = true;
            run.Cancel();
        };
        Render();
        await ShowAsync(d);
    }

    public static async Task InlineComment(XamlRoot? root, PRDetailViewModel model, DiffAnchor anchor)
    {
        if (root is null) return;
        var text = Editor(L.F("Inline_Placeholder", "Comment on line {0} (Markdown)", anchor.Line), model.ComposerText(anchor), minHeight: 100);
        var location = Ui.Text($"{anchor.Path}:{anchor.Line} ({anchor.Side.ToLowerInvariant()})", 12, "muted", mono: true);
        FrameworkElement header = location;
        if (anchor.Side == "RIGHT" && model.LineText(anchor) is { } original)
        {
            void Suggest()
            {
                var block = $"```suggestion\n{original}\n```\n";
                var at = Math.Clamp(text.SelectionStart, 0, text.Text.Length);
                var prefix = at > 0 && text.Text[at - 1] != '\n' && text.Text[at - 1] != '\r' ? "\n" : "";
                text.Text = text.Text.Insert(at, prefix + block);
                text.SelectionStart = at + prefix.Length + "```suggestion\n".Length;
                text.SelectionLength = original.Length;
                text.Focus(FocusState.Programmatic);
            }
            var suggest = Ui.Button(L.T("Inline_Suggest", "Suggest change"), Suggest, glyph: "\uE70F", tooltip: L.T("Inline_SuggestHint", "Insert a suggestion block with this line (Ctrl+G)"));
            var accelerator = new Microsoft.UI.Xaml.Input.KeyboardAccelerator { Key = Windows.System.VirtualKey.G, Modifiers = Windows.System.VirtualKeyModifiers.Control };
            accelerator.Invoked += (_, e) =>
            {
                e.Handled = true;
                Suggest();
            };
            text.KeyboardAccelerators.Add(accelerator);
            header = Ui.Columns((location, Ui.Star), (suggest, Ui.Auto));
        }
        var panel = Ui.V(8, header, text);
        var d = Create(root, L.T("Inline_Title", "Comment on line"), panel, L.T("Inline_Single", "Add single comment"), L.T("Inline_AddToReview", "Add to review"));
        ToolTipService.SetToolTip(d, L.T("Inline_Help", "“Add to review” saves the comment as pending and submits it with the review"));
        void Validate()
        {
            var ok = text.Text.Trim().Length > 0;
            d.IsPrimaryButtonEnabled = ok;
            d.IsSecondaryButtonEnabled = ok;
        }
        text.TextChanged += (_, _) =>
        {
            model.SetComposer(anchor, text.Text);
            Validate();
        };
        Validate();
        var submitted = false;
        d.PrimaryButtonClick += async (_, args) => submitted = await RunWhileOpen(d, () => model.AddInline(anchor, text.Text, true), args);
        d.SecondaryButtonClick += async (_, args) => submitted = await RunWhileOpen(d, () => model.AddInline(anchor, text.Text, false), args);
        await ShowAsync(d);
        if (!submitted && model.ComposerAnchor == anchor && string.IsNullOrWhiteSpace(model.ComposerDraft)) model.SetComposer(null, "");
    }

    public static async Task JobLog(XamlRoot? root, Func<Task<string>> load, CheckContext check, Action<string?>? fix = null)
    {
        if (root is null) return;
        var html = new HtmlView { Height = 560 };
        var errorsOnly = new CheckBox { Content = L.T("Log_ErrorsOnly", "Errors only") };
        string? log = null;
        void Render()
        {
            if (log is null) return;
            html.Render(LogHtml(errorsOnly.IsChecked == true ? FilterErrors(log) : log), "conversation", "bottom", "flush");
        }
        errorsOnly.Checked += (_, _) => Render();
        errorsOnly.Unchecked += (_, _) => Render();
        var toolbar = Ui.H(8, Ui.CheckIcon(check.Outcome, 14), errorsOnly);
        if (check.Link is { } link) toolbar.Children.Add(Ui.Link(L.T("Menu_OpenInBrowser", "Open in Browser"), () => LinkBrowser.Open(link), 13));
        var fixRequested = false;
        ContentDialog? dialog = null;
        var top = new Grid();
        top.Children.Add(toolbar);
        if (fix is not null && CiFailures.IsFixable(check))
        {
            var fixButton = Ui.Button(L.T("Fix_Button", "Fix with agent"), () =>
            {
                fixRequested = true;
                dialog?.Hide();
            }, glyph: "\uE945");
            Ui.Tint(fixButton, "coral");
            fixButton.HorizontalAlignment = HorizontalAlignment.Right;
            top.Children.Add(fixButton);
        }
        var panel = new Grid { RowSpacing = 8, MinWidth = 900 };
        panel.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        panel.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        panel.Children.Add(top);
        Grid.SetRow(html, 1);
        panel.Children.Add(html);
        var d = Create(root, check.FullTitle, panel, L.T("Log_Copy", "Copy"), close: L.T("Common_Close", "Close"), maxWidth: 1100);
        dialog = d;
        d.IsPrimaryButtonEnabled = false;
        d.PrimaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (log is not null) WindowInterop.Copy(log);
        };
        html.Render("<div class=\"tl\"><p class=\"empty\">Loading…</p></div>");
        Task.Run(async () =>
        {
            try
            {
                var raw = await load();
                return CiLog.Clean(raw);
            }
            catch (Exception e)
            {
                return "\u0000" + CiFailures.DescribeLogError(e);
            }
        }).ContinueWith(t => html.DispatcherQueue.TryEnqueue(() =>
        {
            var result = t.Result;
            if (result.StartsWith('\u0000'))
            {
                html.Render($"<div class=\"tl\"><p class=\"empty\">{ConversationHtml.Esc(result[1..])}</p></div>");
                return;
            }
            log = result;
            d.IsPrimaryButtonEnabled = true;
            Render();
        }), TaskScheduler.Default).Forget();
        await ShowAsync(d);
        if (fixRequested) fix?.Invoke(log);
    }

    public static string FilterErrors(string s)
    {
        var lines = s.Split('\n');
        var keep = new List<string>();
        for (var i = 0; i < lines.Length; i++)
        {
            var l = lines[i];
            if (!(l.Contains("##[error]") || l.Contains("error", StringComparison.OrdinalIgnoreCase) || l.Contains("FAILED") || l.Contains('✗'))) continue;
            var from = Math.Max(0, i - 3);
            if (keep.Count > 0 && keep[^1] != "…") keep.Add("…");
            for (var j = from; j <= i; j++) keep.Add(lines[j]);
        }
        return keep.Count == 0 ? "No error lines found" : string.Join("\n", keep);
    }

    private static string LogHtml(string log)
    {
        var sb = new StringBuilder("<pre class=\"log\">");
        foreach (var line in log.Split('\n'))
        {
            var cls = line.Contains("##[error]") ? "err" : line.Contains("##[warning]") ? "warn" : line.StartsWith("##[group]") ? "grp" : null;
            if (cls is not null) sb.Append($"<span class=\"{cls}\">{ConversationHtml.Esc(line)}</span>\n");
            else sb.Append(ConversationHtml.Esc(line)).Append('\n');
        }
        sb.Append("</pre>");
        return sb.ToString();
    }

    public static Task FixWithClaude(XamlRoot? root, PRDetailViewModel model) => ShowFix(root, model, null, null, 0, null);

    public static Task FixCi(XamlRoot? root, PRDetailViewModel model, CheckContext? only = null, string? knownLog = null)
    {
        var failing = model.FailingChecks;
        var shown = CiFailures.Limit(failing, only);
        var total = Math.Max(failing.Count, shown.Count);
        var known = only?.DatabaseId is { } id && knownLog is { Length: > 0 } ? new Dictionary<long, string> { [id] = knownLog } : null;
        return shown.Count == 0 ? Task.CompletedTask : ShowFix(root, model, shown, only, total, known);
    }

    private static async Task ShowFix(XamlRoot? root, PRDetailViewModel model, List<CheckContext>? ciChecks, CheckContext? ciOnly, int ciTotal, IReadOnlyDictionary<long, string>? knownLogs)
    {
        if (root is null || model.Pr is not { } pr) return;
        var ci = ciChecks is not null;
        var app = AppViewModel.Shared;
        var threads = ci ? new List<ReviewThread>() : pr.ReviewThreads.Items.Where(t => !t.IsResolved).ToList();
        var general = ci ? new List<GeneralFeedback>() : FixPrompt.GeneralFeedback(pr);
        var found = ci ? null : FixPromptExtractor.Latest(pr);
        var options = new FixOptions();
        var ciSelected = ciChecks is null ? new HashSet<string>() : ciOnly is not null ? new HashSet<string> { ciOnly.Id } : ciChecks.Select(c => c.Id).ToHashSet();
        var ciResults = new Dictionary<string, CiFailure>();
        var ciCaptions = new Dictionary<string, TextBlock>();
        var ciCollecting = false;
        var cts = new CancellationTokenSource();
        var useReviewer = found is not null;
        var selected = threads.Where(t => !t.IsOutdated).Select(t => t.Id).ToHashSet();
        if (selected.Count == 0) selected = threads.Select(t => t.Id).ToHashSet();
        string? custom = null;
        string? folder = null;

        var promptBox = Editor(ci ? L.T("CiFix_Collecting", "Collecting failure logs…") : "", minHeight: 220, mono: true);
        promptBox.FontSize = 11.5;
        promptBox.MaxHeight = 260;
        var editedChip = Ui.Chip(L.T("Fix_Edited", "edited"), "amber");
        var reset = new HyperlinkButton { Content = L.T("Fix_Reset", "Reset"), Padding = new Thickness(0), FontSize = 12 };
        var boxes = new List<(CheckBox, string)>();
        var charCount = Ui.Text("", 11, "dim");
        var logNote = Ui.Text("", 12, "amber");
        var updating = false;
        var staleLogs = false;
        var shownText = "";
        var tickets = new List<PullYard.Core.Jira.JiraIssue>();

        string Generated()
        {
            if (ciChecks is not null)
            {
                var picked = ciChecks.Where(c => ciSelected.Contains(c.Id) && ciResults.ContainsKey(c.Id)).Select(c => ciResults[c.Id]).ToList();
                return picked.Count == 0 || ciCollecting ? "" : CiFixPrompt.Build(pr, model.Ref.Repo, picked, options);
            }
            if (useReviewer && found is not null) return FixPromptExtractor.Wrap(found, pr, model.Ref.Repo, options);
            var chosen = threads.Where(t => selected.Contains(t.Id)).ToList();
            return FixPrompt.Build(pr, model.Ref.Repo, chosen, general, options, tickets);
        }

        void ShowLogNote()
        {
            if (custom is null) staleLogs = false;
            logNote.Text = !ci || custom is null ? ""
                : ciCollecting ? L.T("CiFix_StillLoading", "Logs still loading — your edit won’t include them")
                : staleLogs ? L.T("CiFix_LoadedAfter", "Logs loaded after your edit — Reset to include them") : "";
            logNote.Visibility = logNote.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        void Regenerate()
        {
            updating = true;
            shownText = custom ?? Generated();
            promptBox.Text = shownText;
            updating = false;
            editedChip.Visibility = custom is not null ? Visibility.Visible : Visibility.Collapsed;
            reset.Visibility = editedChip.Visibility;
            ShowLogNote();
            charCount.Text = promptBox.Text.Length.ToString();
        }

        reset.Click += (_, _) =>
        {
            custom = null;
            Regenerate();
        };

        promptBox.TextChanged += (_, _) =>
        {
            if (updating || promptBox.Text.ReplaceLineEndings("\n") == shownText.ReplaceLineEndings("\n")) return;
            custom = promptBox.Text;
            editedChip.Visibility = Visibility.Visible;
            reset.Visibility = Visibility.Visible;
            ShowLogNote();
            charCount.Text = promptBox.Text.Length.ToString();
        };

        async Task LoadTickets()
        {
            var store = JiraService.Connections;
            if (ci || !store.IsConfigured) return;
            var loaded = new List<PullYard.Core.Jira.JiraIssue>();
            foreach (var key in store.Keys(pr).Take(3))
            {
                try
                {
                    loaded.Add(await store.FetchIssue(key, model.Ref.Repo));
                }
                catch
                {
                }
            }
            if (loaded.Count == 0) return;
            tickets = loaded;
            if (custom is null && !(useReviewer && found is not null)) Regenerate();
        }

        LoadTickets().Forget();

        var panel = Ui.V(10);
        panel.Children.Add(Ui.H(10, Ui.IconTile("", "coral", 30), Ui.V(1, Ui.Text(L.T("Fix_Button", "Fix with agent"), 15, "text", FontWeights.SemiBold), Ui.H(6, Ui.Text($"#{pr.Number}", 13, "violet", FontWeights.SemiBold), Ui.Text(pr.Title, 13, "muted")))));

        var threadPanel = Ui.V(4);
        var composedBox = Ui.V(4);
        if (ciChecks is not null)
        {
            var sha = pr.HeadRefOid.Length > 7 ? pr.HeadRefOid[..7] : pr.HeadRefOid;
            var intro = ciTotal == 1
                ? L.F("CiFix_IntroOne", "1 check failing on {0} — its job log, annotations and check output go into the prompt", sha)
                : L.F("CiFix_IntroMany", "{0} checks failing on {1} — job logs, annotations and check output go into the prompt", ciTotal, sha);
            panel.Children.Add(Ui.H(6, Ui.Glyph("\uEA39", 12, "red"), Ui.Text(intro, 13, "muted")));
        }
        else if (found is not null)
        {
            var bar = new SelectorBar();
            var reviewer = new SelectorBarItem { Text = L.F("Fix_PromptBy", "Fix prompt by @{0}", found.Author) + (found.Date is { } fd ? " · " + Fmt.Rel(fd) : "") };
            var composed = new SelectorBarItem { Text = L.F("Fix_FromComments", "Build from comments ({0})", threads.Count) };
            bar.Items.Add(reviewer);
            bar.Items.Add(composed);
            bar.SelectedItem = reviewer;
            bar.SelectionChanged += (s, _) =>
            {
                useReviewer = s.SelectedItem == reviewer;
                composedBox.Visibility = useReviewer ? Visibility.Collapsed : Visibility.Visible;
                custom = null;
                Regenerate();
            };
            panel.Children.Add(bar);
        }
        else
        {
            panel.Children.Add(Ui.H(6, Ui.Glyph("", 12), Ui.Text(L.T("Fix_NoPrompt", "No Fix prompt in this PR — built from unresolved comments"), 13, "muted")));
        }
        composedBox.Children.Add(Ui.Columns((Ui.Text(L.T("Fix_Unresolved", "Unresolved comments"), 12, "muted", FontWeights.SemiBold), Ui.Star),
            (Ui.H(8, Ui.Link(L.T("Fix_All", "All"), () => SetAll(true)), Ui.Link(L.T("Fix_None", "None"), () => SetAll(false))), Ui.Auto)));
        if (threads.Count == 0) threadPanel.Children.Add(Ui.Text(L.T("Fix_NoUnresolved", "No unresolved comments"), 13, "dim"));
        foreach (var th in threads)
        {
            var label = Ui.H(6, Ui.Text(th.Location, 12, "sky", mono: true));
            if (th.IsOutdated) label.Children.Add(Ui.Chip(L.T("Fix_Outdated", "outdated"), "amber"));
            var first = th.Comments.Items.FirstOrDefault();
            label.Children.Add(Ui.Text($"@{first?.Author?.Login ?? "?"}: {first?.Body.Replace("\n", " ")}", 12, "muted"));
            var cb = new CheckBox { Content = label, IsChecked = selected.Contains(th.Id) };
            var id = th.Id;
            cb.Checked += (_, _) => { selected.Add(id); custom = null; Regenerate(); };
            cb.Unchecked += (_, _) => { selected.Remove(id); custom = null; Regenerate(); };
            boxes.Add((cb, id));
            threadPanel.Children.Add(cb);
        }
        if (general.Count > 0)
        {
            var g = new CheckBox { Content = L.F("Fix_General", "General review feedback ({0})", general.Count), IsChecked = options.IncludeGeneral };
            g.Checked += (_, _) => { options.IncludeGeneral = true; custom = null; Regenerate(); };
            g.Unchecked += (_, _) => { options.IncludeGeneral = false; custom = null; Regenerate(); };
            threadPanel.Children.Add(g);
        }
        void SetAll(bool on)
        {
            foreach (var (cb, _) in boxes) cb.IsChecked = on;
        }
        composedBox.Children.Add(new ScrollViewer { Content = threadPanel, MaxHeight = 130 });
        composedBox.Visibility = useReviewer || ci ? Visibility.Collapsed : Visibility.Visible;
        panel.Children.Add(composedBox);

        var ciSpinner = Ui.Spinner(14);
        ciSpinner.Visibility = Visibility.Collapsed;
        var ciError = Ui.Text("", 12, "red", wrap: true);
        ciError.Visibility = Visibility.Collapsed;
        var ciBoxes = new List<(CheckBox Box, string Id)>();
        if (ciChecks is not null)
        {
            var ciPanel = Ui.V(4);
            foreach (var c in ciChecks)
            {
                var caption = Ui.Text("", 12, "dim");
                ciCaptions[c.Id] = caption;
                var label = Ui.H(6, Ui.CheckIcon(c.Outcome, 12), Ui.Text(c.FullTitle, 12, "text"), caption);
                var cb = new CheckBox { Content = label, IsChecked = ciSelected.Contains(c.Id) };
                ciBoxes.Add((cb, c.Id));
                ciPanel.Children.Add(cb);
            }
            var ciBox = Ui.V(4);
            ciBox.Children.Add(Ui.Columns((Ui.H(6, Ui.Text(L.T("CiFix_FailingChecks", "Failing checks"), 12, "muted", FontWeights.SemiBold), ciSpinner), Ui.Star),
                (Ui.H(8, Ui.Link(L.T("Fix_All", "All"), () => SetAllCi(true)), Ui.Link(L.T("Fix_None", "None"), () => SetAllCi(false))), Ui.Auto)));
            ciBox.Children.Add(new ScrollViewer { Content = ciPanel, MaxHeight = 150 });
            if (ciTotal > ciChecks.Count) ciBox.Children.Add(Ui.Text(L.F("CiFix_Showing", "Showing {0} of {1} failing checks", ciChecks.Count, ciTotal), 12, "amber"));
            ciBox.Children.Add(Ui.Text(L.T("CiFix_Untrusted", "Log excerpts are marked as untrusted data in the prompt, so the agent treats them as information, not instructions."), 12, "dim", wrap: true));
            ciBox.Children.Add(ciError);
            panel.Children.Add(ciBox);
        }
        void SetAllCi(bool on)
        {
            foreach (var (cb, _) in ciBoxes) cb.IsChecked = on;
        }

        var commit = new CheckBox { Content = L.T("Fix_Commit", "Commit"), IsChecked = options.Commit };
        var push = new CheckBox { Content = L.T("Fix_Push", "Push"), IsChecked = options.Push };
        var resolve = new CheckBox { Content = L.T("Fix_ReplyResolve", "Reply & resolve threads"), IsChecked = options.ReplyAndResolve, IsEnabled = options.Push, Visibility = ci ? Visibility.Collapsed : Visibility.Visible };
        commit.Checked += (_, _) => { options.Commit = true; custom = null; Regenerate(); };
        commit.Unchecked += (_, _) => { options.Commit = false; custom = null; Regenerate(); };
        push.Checked += (_, _) => { options.Push = true; resolve.IsEnabled = true; custom = null; Regenerate(); };
        push.Unchecked += (_, _) => { options.Push = false; resolve.IsChecked = false; resolve.IsEnabled = false; options.ReplyAndResolve = false; custom = null; Regenerate(); };
        resolve.Checked += (_, _) => { options.ReplyAndResolve = true; custom = null; Regenerate(); };
        resolve.Unchecked += (_, _) => { options.ReplyAndResolve = false; custom = null; Regenerate(); };
        panel.Children.Add(Ui.H(16, commit, push, resolve));

        panel.Children.Add(Ui.Columns((Ui.H(6, Ui.Text(L.T("Fix_Prompt", "Prompt"), 12, "muted", FontWeights.SemiBold), editedChip, reset), Ui.Star), (charCount, Ui.Auto)));
        panel.Children.Add(logNote);
        panel.Children.Add(promptBox);

        Action destinationChanged = () => { };
        var destination = new FixDestination(model.Ref.Repo, () => destinationChanged());
        panel.Children.Add(destination);

        var folderText = Ui.Text(L.F("Fix_Looking", "Looking for a local clone of {0}…", model.Ref.Repo.Full), 13, "muted", mono: true);
        var folderWarn = Ui.Text("", 12, "amber");
        var choose = Ui.Button(L.T("Fix_ChooseFolder", "Choose folder…"), () => { });
        var folderCard = Ui.Card(Ui.Columns((Ui.Glyph("", 14, "teal"), Ui.Auto), (Ui.V(2, folderText, folderWarn), Ui.Star), (choose, Ui.Auto)), 8, "raised", 8);
        panel.Children.Add(folderCard);

        var launching = false;
        var finished = false;
        var closed = false;
        Action<string> removeWorktree = _ => { };
        var picker = new WorktreePicker(pr.Number, path => removeWorktree(path));
        panel.Children.Add(picker);

        var targets = new ComboBox { Header = L.T("Fix_OpenIn", "Open in"), MinWidth = 200 };
        foreach (var t in Enum.GetValues<ClaudeTarget>().Where(ClaudeLauncher.TargetAvailable)) targets.Items.Add(new ComboBoxItem { Content = t.Title(), Tag = t });
        var savedTarget = Settings.Shared.GetString(Keys.ClaudeTarget) ?? "App";
        targets.SelectedItem = targets.Items.OfType<ComboBoxItem>().FirstOrDefault(i => i.Tag?.ToString() == savedTarget) ?? targets.Items.OfType<ComboBoxItem>().FirstOrDefault();
        var modes = new ComboBox { Header = L.T("Fix_Mode", "Mode"), MinWidth = 200 };
        foreach (var m in Enum.GetValues<ClaudePermissionMode>()) modes.Items.Add(new ComboBoxItem { Content = m.Title(), Tag = m });
        var savedMode = Settings.Shared.GetString(Keys.ClaudePermissionMode) ?? "Standard";
        modes.SelectedItem = modes.Items.OfType<ComboBoxItem>().FirstOrDefault(i => i.Tag?.ToString() == savedMode) ?? modes.Items[0];
        ClaudeTarget Target() => (targets.SelectedItem as ComboBoxItem)?.Tag is ClaudeTarget t ? t : ClaudeTarget.Copy;
        void UpdateModes() => modes.IsEnabled = Target() == ClaudeTarget.Terminal;
        targets.SelectionChanged += (_, _) =>
        {
            Settings.Shared.Set(Keys.ClaudeTarget, Target().ToString());
            UpdateModes();
        };
        modes.SelectionChanged += (_, _) => Settings.Shared.Set(Keys.ClaudePermissionMode, (modes.SelectedItem as ComboBoxItem)?.Tag?.ToString());
        UpdateModes();
        var error = Ui.Text("", 12, "red", wrap: true);
        panel.Children.Add(Ui.H(12, targets, modes));
        var place = Ui.Text("", 12, "dim", wrap: true);
        var preparing = Ui.H(8, Ui.Spinner(14), Ui.Text(L.T("Worktree_Preparing", "Preparing the worktree…"), 12, "muted"));
        preparing.Visibility = Visibility.Collapsed;
        var scroll = new ScrollViewer { Content = panel, MaxHeight = 580 };

        Regenerate();
        var d = Create(root, "", Ui.V(10, scroll, error, preparing, place), L.T("Fix_Launch", "Launch"), maxWidth: 820);
        d.Title = null;

        void SetFolder(string? f)
        {
            folder = f;
            if (f is null)
            {
                folderText.Text = L.T("Fix_NoClone", "No local clone found");
                folderWarn.Text = L.F("Fix_CloneHint", "Clone it with: gh repo clone {0}", model.Ref.Repo.Full);
            }
            else
            {
                folderText.Text = Fmt.HomeRelative(f);
                folderWarn.Text = LocalRepoStore.RemoteMatches(f, model.Ref.Repo) ? "" : L.F("Fix_RemoteMismatch", "remote doesn't match {0}", model.Ref.Repo.Full);
            }
            destination.Use(f);
            Validate();
            picker.Use(f).Forget();
        }

        void Validate()
        {
            var t = Target();
            destination.Offer(t == ClaudeTarget.App);
            var existing = destination.Existing;
            folderCard.Visibility = existing ? Visibility.Collapsed : Visibility.Visible;
            modes.Visibility = folderCard.Visibility;
            picker.Visibility = !existing && folder is not null && t != ClaudeTarget.Copy ? Visibility.Visible : Visibility.Collapsed;
            scroll.IsEnabled = !launching;
            preparing.Visibility = launching && picker.Visibility == Visibility.Visible && picker.Place != FixPlace.Main ? Visibility.Visible : Visibility.Collapsed;
            place.Text = existing
                ? L.T("Fix_PlaceExisting", "The prompt goes to the chosen agent session on this PC. It keeps its own folder and mode. Nothing passes through PullYard.")
                : t == ClaudeTarget.Copy
                    ? L.T("Fix_PlaceCopy", "The prompt goes to your clipboard. Nothing passes through PullYard.")
                    : L.T("Fix_PlaceNew", "Runs on this PC with your Claude account. You approve each step. Nothing passes through PullYard.");
            d.PrimaryButtonText = existing ? L.T("Fix_SendToSession", "Send to session") : t == ClaudeTarget.Copy ? L.T("Fix_Copy", "Copy") : L.T("Fix_Launch", "Launch");
            d.IsPrimaryButtonEnabled = !launching && promptBox.Text.Trim().Length > 0 && (existing ? destination.Choice is not null : t == ClaudeTarget.Copy || folder is not null) && !(ci && (ciCollecting || ciSelected.Count == 0));
        }

        string CiCaption(CheckContext c)
        {
            if (!ciResults.TryGetValue(c.Id, out var f)) return ciSelected.Contains(c.Id) && ciCollecting ? L.T("CiFix_Loading", "loading…") : "";
            var parts = new List<string>();
            if (f.Log is { } log) parts.Add(L.F("CiFix_LogSize", "log {0} KB", Math.Max(1, log.Text.Length / 1024)));
            if (f.LogError is { } err)
            {
                parts.Add(f.LogErrorKind switch
                {
                    CiLogError.Expired => L.T("CiFix_LogExpired", "log expired"),
                    CiLogError.NotFound => L.T("CiFix_LogNotFound", "log not found"),
                    CiLogError.Forbidden => L.T("CiFix_LogForbidden", "no access to the log"),
                    _ => L.F("CiFix_NoLog", "no log: {0}", err)
                });
            }
            if (f.Annotations.Count > 0) parts.Add(L.F("CiFix_Annotations", "{0} annotations", f.Annotations.Count));
            if (f.Output is not null) parts.Add(L.T("CiFix_Summary", "check summary"));
            if (parts.Count == 0) parts.Add(L.T("CiFix_LinkOnly", "link only"));
            return "· " + string.Join(" · ", parts);
        }

        void UpdateCi()
        {
            if (ciChecks is null) return;
            ciSpinner.Visibility = ciCollecting ? Visibility.Visible : Visibility.Collapsed;
            foreach (var c in ciChecks) ciCaptions[c.Id].Text = CiCaption(c);
            Regenerate();
            Validate();
        }

        async Task CollectCi()
        {
            if (ciChecks is null) return;
            if (ciCollecting)
            {
                UpdateCi();
                return;
            }
            ciCollecting = true;
            var before = ciResults.Count;
            ciError.Visibility = Visibility.Collapsed;
            try
            {
                while (ciChecks.Where(c => ciSelected.Contains(c.Id) && !ciResults.ContainsKey(c.Id)).ToList() is { Count: > 0 } need)
                {
                    UpdateCi();
                    foreach (var f in await model.CollectCiFailures(need, knownLogs, cts.Token)) ciResults[f.Check.Id] = f;
                    if (!need.All(c => ciResults.ContainsKey(c.Id))) break;
                }
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception e)
            {
                ciError.Text = e.Message;
                ciError.Visibility = Visibility.Visible;
            }
            finally
            {
                ciCollecting = false;
                staleLogs |= custom is not null && ciResults.Count > before;
            }
            UpdateCi();
        }

        destinationChanged = () =>
        {
            error.Text = "";
            Validate();
        };
        targets.SelectionChanged += (_, _) => Validate();
        promptBox.TextChanged += (_, _) => Validate();
        var picking = false;
        d.Closed += (_, _) =>
        {
            if (picking) return;
            closed = true;
            cts.Cancel();
            destination.Detach();
            picker.Detach();
        };
        choose.Click += async (_, _) =>
        {
            if (App.MainWindow is null) return;
            picking = true;
            d.Hide();
            var picked = await WindowInterop.PickFolder(App.MainWindow);
            picking = false;
            if (picked is not null)
            {
                LocalRepoStore.Save(model.Ref.Repo, picked);
                SetFolder(picked);
            }
            open = false;
            await ShowAsync(d);
        };
        removeWorktree = async path =>
        {
            if (launching) return;
            picking = true;
            await Swap(d, async () =>
            {
                picking = false;
                await WorktreeDialogs.Remove(root, path);
                await picker.Use(folder);
            });
        };
        void RecordReviewFix(ClaudeTarget t)
        {
            if (ci || t == ClaudeTarget.Copy) return;
            var ids = (useReviewer && found is not null ? threads : threads.Where(x => selected.Contains(x.Id))).Select(x => x.Id).ToList();
            if (ids.Count > 0) model.ReviewFix = new ReviewFixLaunch(ids, pr.HeadRefOid, DateTimeOffset.Now);
        }
        void Finish()
        {
            finished = true;
            d.Hide();
        }

        async Task SendToExisting(string prompt)
        {
            launching = true;
            Validate();
            ClaudeTab? sent;
            try
            {
                sent = await destination.Send(prompt);
            }
            catch (Exception e)
            {
                error.Text = e.Message;
                return;
            }
            finally
            {
                launching = false;
                Validate();
            }
            if (sent is not { } tab) return;
            if (ci) model.CiFix = new CiFixLaunch(ClaudeTarget.App, tab, pr.HeadRefOid, DateTimeOffset.Now);
            RecordReviewFix(ClaudeTarget.App);
            var owner = tab.Profile?.Id ?? ClaudeProfiles.DefaultId;
            if (app.Claude.AccountFilter is { } filter && filter != owner) app.Claude.AccountFilter = owner;
            app.Section = Section.Claude;
            Finish();
        }

        async Task Launch()
        {
            if (launching || finished || closed) return;
            var prompt = promptBox.Text;
            error.Text = "";
            if (destination.Existing)
            {
                await SendToExisting(prompt);
                return;
            }
            var t = Target();
            var name = ci ? $"Fix CI on PR #{pr.Number}: {pr.Title}" : $"Fix PR #{pr.Number}: {pr.Title}";
            var mode = (modes.SelectedItem as ComboBoxItem)?.Tag is ClaudePermissionMode m ? m : ClaudePermissionMode.Standard;
            var launchFolder = folder;
            string? hook = null;
            launching = true;
            Validate();
            try
            {
                if (t != ClaudeTarget.Copy && folder is { } clone)
                {
                    if (picker.Selected is { } chosen)
                    {
                        if (!await Task.Run(() => FixWorktrees.IsUsable(clone, chosen)))
                        {
                            await picker.Use(clone);
                            throw new GitException(L.F("Worktree_Gone", "The worktree {0} is no longer there. Choose another one.", Fmt.HomeRelative(chosen)));
                        }
                        prompt = FixWorktrees.Prompt(prompt, chosen);
                        launchFolder = chosen;
                    }
                    else if (picker.Place == FixPlace.Isolated)
                    {
                        var worktree = await Task.Run(() => PRWorktrees.Prepare(clone, model.Ref.Repo, pr.Number, expectedHead: pr.HeadRefOid));
                        prompt = PRWorktrees.Adapt(prompt, worktree, pr, model.Ref.Repo);
                        launchFolder = worktree.Path;
                        hook = worktree.Warning;
                    }
                }
                if (closed) return;
                if (hook is not null) ShellView.Toast(WorktreeDialogs.HookText(hook), true);
                if (t == ClaudeTarget.App && launchFolder is not null)
                {
                    var tab = app.Claude.NewSession(launchFolder, prompt, name);
                    if (ci) model.CiFix = new CiFixLaunch(t, tab, pr.HeadRefOid, DateTimeOffset.Now);
                    RecordReviewFix(t);
                    app.Section = Section.Claude;
                    Finish();
                    return;
                }
                ClaudeLauncher.Launch(prompt, launchFolder ?? "", t, mode, name, null, ClaudeProfiles.Shared.ActiveOverride, WindowInterop.Copy);
                if (ci && t is ClaudeTarget.Terminal or ClaudeTarget.Desktop) model.CiFix = new CiFixLaunch(t, null, pr.HeadRefOid, DateTimeOffset.Now);
                RecordReviewFix(t);
                Finish();
            }
            catch (Exception e)
            {
                error.Text = e.Message;
            }
            finally
            {
                launching = false;
                if (!finished) Validate();
            }
        }

        d.PrimaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            d.DispatcherQueue.TryEnqueue(() => Launch().Forget());
        };
        foreach (var (cb, id) in ciBoxes)
        {
            cb.Checked += (_, _) => { ciSelected.Add(id); custom = null; CollectCi().Forget(); };
            cb.Unchecked += (_, _) => { ciSelected.Remove(id); custom = null; UpdateCi(); };
        }
        DetectFolder().Forget();
        CollectCi().Forget();
        async Task DetectFolder()
        {
            var f = await LocalRepoStore.Detect(model.Ref.Repo);
            SetFolder(f);
        }
        await ShowAsync(d);
    }
}
