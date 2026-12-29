using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using PullYard.Core.Git;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.ViewModels;
using PullYard.Views;

namespace PullYard.Services;

public sealed class JiraTourHold : DelegatingHandler
{
    private static TaskCompletionSource? gate;
    private static string held = "";

    public JiraTourHold(HttpMessageHandler inner) : base(inner)
    {
    }

    public static void Hold(string key)
    {
        held = $"/rest/api/2/issue/{key}/transitions";
        gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    public static void Release()
    {
        gate?.TrySetResult();
        gate = null;
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        if (gate is { } wait && request.Method == HttpMethod.Post && request.RequestUri?.AbsolutePath == held) await wait.Task.WaitAsync(ct);
        return await base.SendAsync(request, ct);
    }
}

public static class JiraTour
{
    private const string Name = "Acme board";
    private const string Host = "acme.atlassian.net";
    private const string Email = "alex@example.com";

    public static async Task Run(XamlRoot root, Func<string, Task> shot, Func<string, int, Task> step, Action<string> fail)
    {
        if (!JiraService.IsFixture)
        {
            await step("jira board skipped", 0);
            return;
        }
        var app = AppViewModel.Shared;
        var store = JiraService.Connections;
        var home = Path.Combine(Path.GetTempPath(), "PullYard", "tour-jira");
        var repo = Path.Combine(home, "web-app");

        async Task Picture(string name, Func<bool> ready, int settle = 1200)
        {
            await step(name, 200);
            if (!await Until(ready)) fail($"{name}: the view was not ready");
            await Task.Delay(settle);
            await shot(name);
        }

        async Task CloseItem()
        {
            JiraDetailDialog.CloseOpen();
            if (!await Until(() => !JiraDetailDialog.IsOpen)) fail("jira board: the window did not close");
            await step("jira close", 500);
        }

        bool Board(params string[] texts) => JiraBoardView.Last is { IsLoaded: true } view && texts.All(t => Shows(view, t));
        bool Item(params string[] texts) => OpenDialog(root) is { } dialog && texts.All(t => Shows(dialog, t));
        bool Popup(string text) => VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(p => p.Child is { } child && Shows(child, text));

        try
        {
            app.Section = Section.Jira;
            await Picture("20e-jira-board-empty", () => JiraBoardView.Last is { IsLoaded: true, Boards.State: JiraBoardState.NotConnected });
            await store.Add(Name, Host, Email, "demo");
            if (!await Until(() => Board("Web Sprint 11"))) fail("jira board: the sprint did not load");
            var view = JiraBoardView.Last!;
            var boards = view.Boards;
            view.ShowEveryone();
            await Picture("20a-jira-board", () => Board("WEB-47", "WEB-46", "WEB-51"));
            if (boards.Page?.Me is { } me) boards.SetPeople(new[] { me.Id });
            view.Find("search");
            await Picture("20b-jira-board-filter", () => Board("WEB-42") && !Board("WEB-47"));
            view.ShowEveryone();
            await Until(() => Board("WEB-47"));

            var issues = boards.Page!.Issues;
            var columns = boards.Page.Grouping.Groups.Select(g => g.Column).ToList();
            JiraIssue Find(string key) => issues.First(i => i.Key == key);

            JiraTourHold.Hold("WEB-44");
            var moving = view.Move(Find("WEB-44"), columns[1], null);
            await Picture("20c-jira-board-moving", () => JiraMove.IsRunning(Find("WEB-44")));
            JiraTourHold.Release();
            await Task.WhenAny(moving, Task.Delay(8000));
            await view.Move(Find("WEB-45"), columns[^1], null);
            await Picture("20d-jira-board-refused", () => boards.Page?.MoveError is not null);
            boards.DismissError();

            view.OpenItem(Find("WEB-46"));
            JiraFieldButton? person = null;
            await Until(() => OpenDialog(root) is { } dialog && (person = Search<JiraFieldButton>(dialog, b => b.Field == JiraFieldId.Assignee && b.IsEnabled)) is not null);
            person?.Flyout.ShowAt(person);
            await Picture("20f-jira-fields", () => Popup("Mia Chen"));
            person?.Flyout.Hide();
            await step("jira people closed", 500);
            JiraDetailDialog.EditDescription();
            await Picture("20g-jira-description", () => Item("Jira formatting") && OpenDialog(root) is { } dialog && Search<TextBox>(dialog, b => b.Text.Contains("Newest first by default") && b.Text.TrimEnd().EndsWith("figma.com/file/demo/search]", StringComparison.Ordinal)) is not null && Search<Button>(dialog, b => b.Content as string == L.T("Common_Save", "Save")) is { IsEnabled: false });
            await CloseItem();

            var asking = view.Move(Find("WEB-46"), columns[^1], null);
            await Picture("20h-jira-required", () => Item("Resolution"));
            OpenDialog(root)?.Hide();
            await Task.WhenAny(asking, Task.Delay(8000));
            await step("jira question closed", 500);

            view.OpenTab(JiraBoardStore.BacklogTab);
            await Until(() => Board("Web Sprint 12", "WEB-52"));
            view.BacklogView.Collapse(12);
            await Picture("20i-jira-backlog", () => Board("Web Sprint 11", "Web Sprint 12") && !Board("WEB-52"));
            view.OpenTab(JiraBoardStore.SprintTab);

            await Task.Run(() => Prepare(repo));
            JiraService.Prefs.Set(JiraImplement.FolderKey(Find("WEB-46")), repo);
            view.Implement(Find("WEB-46"));
            await Picture("20j-jira-implement", () => Item("Work in a new git worktree", "Reads and plans first, then asks"));
            await CloseItem();
        }
        catch (Exception e)
        {
            fail("jira board: " + e);
        }
        finally
        {
            JiraTourHold.Release();
            JiraDetailDialog.CloseOpen();
            foreach (var c in store.Connections.Where(c => c.Name == Name && c.Host == Host).ToList()) store.Remove(c.Id);
            await Task.Run(() => Discard(home));
        }
        await step("jira board closed", 500);
    }

    private static async Task Prepare(string repo)
    {
        Directory.CreateDirectory(repo);
        var made = await GitRunner.Shared.Run(repo, new[] { "init", "--quiet", "-b", "main" });
        if (!made.Ok) throw new GitException($"git init failed: {made.Reason}");
    }

    private static void Discard(string home)
    {
        if (!Directory.Exists(home)) return;
        try
        {
            foreach (var f in Directory.EnumerateFiles(home, "*", SearchOption.AllDirectories)) File.SetAttributes(f, FileAttributes.Normal);
            Directory.Delete(home, true);
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "tour repository was not deleted");
        }
    }

    private static ContentDialog? OpenDialog(XamlRoot root) =>
        VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Select(p => p.Child).OfType<ContentDialog>().FirstOrDefault();

    private static async Task<bool> Until(Func<bool> ready)
    {
        for (var i = 0; i < 100; i++)
        {
            if (ready()) return true;
            await Task.Delay(100);
        }
        return ready();
    }

    private static bool Shows(DependencyObject node, string text) =>
        Search<TextBlock>(node, block => block.Text.Contains(text, StringComparison.Ordinal)) is not null;

    private static T? Search<T>(DependencyObject node, Func<T, bool> fits) where T : class
    {
        if (node is UIElement { Visibility: Visibility.Collapsed }) return null;
        if (node is T hit && fits(hit)) return hit;
        var count = VisualTreeHelper.GetChildrenCount(node);
        for (var i = 0; i < count; i++)
            if (Search(VisualTreeHelper.GetChild(node, i), fits) is { } found) return found;
        return null;
    }
}
