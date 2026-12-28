using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core;
using PullYard.Core.Update;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class WhatsNewDialog
{
    private static readonly WhatsNewLoader Loader = new(Path.Combine(AppContext.BaseDirectory, "changelog.html"));
    private static bool showing;

#if DEBUG
    private static bool Development => true;
#else
    private static bool Development => AppInfo.Version.Contains('-');
#endif

    public static string Command => L.F("WhatsNew_Command", "What’s New in {0}", AppInfo.DisplayName);

    public static async Task CheckOnLaunch()
    {
        if (Program.SmokeUi || Program.SmokeTour || Demo.IsOn) return;
        var gate = new WhatsNewGate(Settings.Shared, AppInfo.Version, Development);
        if (await gate.Check(Loader.Exact) is not { } release) return;
        while (true)
        {
            await Task.Delay(TimeSpan.FromSeconds(1.5));
            if (App.Quitting) return;
            if (FreeRoot() is { } root && await Present(root, _ => Task.FromResult(new WhatsNewLoad(release, true)), gate.Store)) return;
        }
    }

    private static XamlRoot? FreeRoot()
    {
        if (AppViewModel.Shared.Phase != Phase.LoggedIn || !AppViewModel.Shared.IsShown() || ShellView.Current is not { IsLoaded: true, XamlRoot: { } root } || WelcomeTour.IsOpen) return null;
        return VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Count == 0 ? root : null;
    }

    public static Task Show(XamlRoot? root) => root is null ? Task.CompletedTask : Present(root, Loader.Latest, null);

    public static Task Preview(XamlRoot root, WhatsNewRelease release) => Present(root, _ => Task.FromResult(new WhatsNewLoad(release, true)), null);

    private static async Task<bool> Present(XamlRoot root, Func<string, Task<WhatsNewLoad>> load, Action? opened)
    {
        if (showing) return false;
        showing = true;
        var shown = false;
        try
        {
            var body = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
            body.Width = Math.Clamp(root.Size.Width - 96, 280, 572);
            var d = Dialogs.Create(root, Command, body, L.T("WhatsNew_Continue", "Continue"), close: L.T("WhatsNew_Skip", "Skip"), maxWidth: 620);
            d.Resources["ContentDialogMaxHeight"] = 660d;
            d.Opened += (_, _) =>
            {
                shown = true;
                opened?.Invoke();
                if (Find(d, "CloseButton") is { } close) Ui.Tip(close, L.T("WhatsNew_SkipHint", "Skip (Esc)"));
            };

            async Task Load()
            {
                var spinner = Ui.Loading(28);
                spinner.Height = 200;
                body.Content = spinner;
                var result = await load(AppInfo.Version);
                if (result.Release is { } release)
                {
                    d.Title = Title(release);
                    body.Content = Notes(release, root.Size.Height);
                    return;
                }
                body.Content = Ui.V(12,
                    Ui.Text(L.T("WhatsNew_Failed", "Couldn’t load the release notes."), 14, "text", wrap: true),
                    Ui.H(12, Ui.Button(L.T("Update_TryAgain", "Try Again"), () => Load().Forget()), FullChangelog(AppInfo.Version)));
            }

            Load().Forget();
            await Dialogs.ShowAsync(d);
        }
        finally
        {
            showing = false;
        }
        return shown;
    }

    private static string Title(WhatsNewRelease release) => release.Date is { } date
        ? L.F("WhatsNew_TitleDated", "What’s new in {0} · {1}", release.Version, date)
        : L.F("WhatsNew_Title", "What’s new in {0}", release.Version);

    private static Control? Find(DependencyObject node, string name)
    {
        if (node is Control control && control.Name == name) return control;
        var count = VisualTreeHelper.GetChildrenCount(node);
        for (var i = 0; i < count; i++)
            if (Find(VisualTreeHelper.GetChild(node, i), name) is { } found) return found;
        return null;
    }

    private static HyperlinkButton FullChangelog(string version) => Ui.Link(L.T("WhatsNew_Full", "Full changelog"), () => LinkBrowser.Open(WhatsNewPage.LinkTo(version)), 13);

    private static FrameworkElement Notes(WhatsNewRelease release, double windowHeight)
    {
        var heading = Ui.Text(release.Title, 20, "text", FontWeights.SemiBold, wrap: true);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHeadingLevel(heading, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
        var panel = Ui.V(12, heading);
        if (release.Lede.Length > 0) panel.Children.Add(Ui.Text(release.Lede, 13.5, "muted", wrap: true));
        var list = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        var scroll = new ScrollViewer { Content = list, Height = Math.Clamp(windowHeight - 420, 120, 320), HorizontalScrollMode = ScrollMode.Disabled, Padding = new Thickness(0, 0, 14, 0) };
        void Pick(WhatsNewGroup group)
        {
            var items = Ui.V(12);
            foreach (var item in group.Items) items.Children.Add(Item(item));
            list.Content = items;
            scroll.ChangeView(null, 0, null, true);
        }
        if (release.Groups.Count > 1)
        {
            var tabs = new SelectorBar();
            foreach (var group in release.Groups) tabs.Items.Add(new SelectorBarItem { Text = $"{group.Title} {group.Items.Count}", Tag = group });
            tabs.SelectedItem = tabs.Items[0];
            tabs.SelectionChanged += (sender, _) =>
            {
                if (sender.SelectedItem?.Tag is WhatsNewGroup group) Pick(group);
            };
            panel.Children.Add(tabs);
        }
        Pick(release.Groups[0]);
        panel.Children.Add(scroll);
        panel.Children.Add(Ui.Line());
        var count = release.Count == 1 ? L.T("WhatsNew_OneChange", "1 change") : L.F("WhatsNew_Changes", "{0} changes", release.Count);
        panel.Children.Add(Ui.Columns((Ui.Caption(count), Ui.Star), (FullChangelog(release.Version), Ui.Auto)));
        return panel;
    }

    private static FrameworkElement Item(WhatsNewItem item)
    {
        var text = Ui.Text(item.Text, 13, item.Headline is null ? "text" : "muted", wrap: true, select: true);
        return item.Headline is null ? text : Ui.V(2, Ui.Text(item.Headline, 13.5, "text", FontWeights.SemiBold, wrap: true), text);
    }
}
