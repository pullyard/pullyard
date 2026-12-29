using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Util;
using PullYard.Services;

namespace PullYard.Views;

public static class ConversationOrder
{
    private const string Newest = "newest";
    private const string Oldest = "oldest";

    public static event Action? Changed;

    public static bool NewestFirst
    {
        get => Settings.Shared.GetBool(Keys.ConversationNewestFirst, true);
        set
        {
            if (NewestFirst == value) return;
            Settings.Shared.Set(Keys.ConversationNewestFirst, value);
            Changed?.Invoke();
        }
    }

    public static FrameworkElement Switch()
    {
        var host = new Border { HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(16, 6, 16, 0) };
        void Build()
        {
            var segments = Dialogs.Segments(new (string, string, string?)[]
            {
                (Newest, L.T("Conversation_Newest", "Newest"), "\uE74B"),
                (Oldest, L.T("Conversation_Oldest", "Oldest"), "\uE74A")
            }, NewestFirst ? Newest : Oldest, id => NewestFirst = id == Newest, L.T("Conversation_Order", "Comment order"));
            if (segments is Border { Child: StackPanel row })
            {
                var names = new[] { L.T("Conversation_NewestFirst", "Newest first"), L.T("Conversation_OldestFirst", "Oldest first") };
                foreach (var (button, name) in row.Children.Zip(names)) AutomationProperties.SetName(button, name);
            }
            Ui.Tip(segments, L.T("Conversation_OrderTip", "Comment order — applies to every pull request and issue"));
            host.Child = segments;
        }
        Build();
        host.Loaded += (_, _) =>
        {
            Build();
            Changed -= Build;
            Changed += Build;
        };
        host.Unloaded += (_, _) => Changed -= Build;
        return host;
    }
}
