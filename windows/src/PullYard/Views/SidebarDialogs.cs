using System.Collections.ObjectModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Shell;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class SidebarDialogs
{
    public static async Task Rename(XamlRoot? root, SidebarRow row)
    {
        if (root is null) return;
        var layout = SidebarLayout.Shared;
        var box = new TextBox { Text = layout.Name(row.Id, row.Title), PlaceholderText = row.Title };
        Ui.Named(box, L.T("Sidebar_NameField", "Name"));
        var note = Ui.Text(L.T("Sidebar_RenameNote", "Leave empty to use the original name."), 12, "muted", wrap: true);
        var d = Dialogs.Create(root, L.F("Sidebar_RenameTitle", "Rename “{0}”", row.Title), Ui.V(8, box, note), L.T("Sidebar_RenameButton", "Rename"));
        d.Opened += (_, _) =>
        {
            box.Focus(FocusState.Programmatic);
            box.SelectAll();
        };
        if (await Dialogs.ShowAsync(d) == ContentDialogResult.Primary) layout.Rename(row.Id, box.Text, row.Title);
    }

    public static async Task Customize(XamlRoot? root)
    {
        if (root is null || AppViewModel.Shared.Phase != Phase.LoggedIn) return;
        var layout = SidebarLayout.Shared;
        var editor = new SidebarEditor(layout);
        var scroll = new ScrollViewer { Content = editor, MaxHeight = 520, Padding = new Thickness(0, 0, 12, 0) };
        var d = Dialogs.Create(root, L.T("Sidebar_CustomizeTitle", "Customize Sidebar"), scroll, L.T("Sidebar_ShowAll", "Show All"), L.T("Sidebar_Reset", "Reset Sidebar"), L.T("Common_Done", "Done"), 480);
        d.DefaultButton = ContentDialogButton.Close;
        void Sync()
        {
            d.IsPrimaryButtonEnabled = layout.HasHidden;
            d.IsSecondaryButtonEnabled = layout.IsCustomised;
        }
        d.PrimaryButtonClick += (_, e) =>
        {
            e.Cancel = true;
            layout.ShowAll();
            editor.Render();
        };
        d.SecondaryButtonClick += (_, e) =>
        {
            e.Cancel = true;
            layout.Reset();
            editor.Render();
        };
        layout.Changed += Sync;
        Sync();
        try
        {
            await Dialogs.ShowAsync(d);
        }
        finally
        {
            layout.Changed -= Sync;
        }
    }
}

public sealed class SidebarEditor : StackPanel
{
    private readonly SidebarLayout layout;
    private readonly IReadOnlyList<SidebarGroup> groups = SidebarModel.Groups(AppViewModel.Shared);
    private readonly Dictionary<(string Group, int Delta), Button> arrows = new();

    public SidebarEditor(SidebarLayout layout)
    {
        this.layout = layout;
        Spacing = 12;
        Render();
    }

    public void Render()
    {
        Children.Clear();
        arrows.Clear();
        Children.Add(Ui.Text(L.T("Sidebar_CustomizeText", "Show, hide and reorder rows and sections. Drag rows to reorder them."), 13, "muted", wrap: true));
        foreach (var group in SidebarModel.Arranged(groups, layout))
        {
            var rows = RowList(group);
            Children.Add(Ui.V(4, Header(group, rows), rows));
        }
    }

    private Grid Header(SidebarGroup group, ListView rows)
    {
        var title = Ui.Text(group.Title, 14, "text", FontWeights.SemiBold);
        if (group.Key == SidebarIds.TopSection) return Ui.Columns((title, Ui.Star));
        rows.Opacity = layout.IsSectionHidden(group.Key) ? 0.45 : 1;
        var toggle = Switch(L.F("Sidebar_ShowSection", "Show {0} section", group.Title), !layout.IsSectionHidden(group.Key), on =>
        {
            layout.SetSectionHidden(group.Key, !on);
            rows.Opacity = on ? 1 : 0.45;
        });
        var header = Ui.Columns(
            (title, Ui.Star),
            (Arrow(group, -1, "\uE70E", L.F("Sidebar_SectionUp", "Move {0} up", group.Title)), Ui.Auto),
            (Arrow(group, 1, "\uE70D", L.F("Sidebar_SectionDown", "Move {0} down", group.Title)), Ui.Auto),
            (toggle, Ui.Auto));
        header.ColumnSpacing = 4;
        header.Padding = new Thickness(0, 0, 12, 0);
        return header;
    }

    private Button Arrow(SidebarGroup group, int delta, string glyph, string hint)
    {
        var keys = SidebarModel.Keys(groups);
        var button = Ui.IconButton(glyph, hint, () =>
        {
            layout.MoveSection(keys, layout.Sections(keys), group.Key, delta);
            Render();
            DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
            {
                var next = arrows[(group.Key, delta)];
                (next.IsEnabled ? next : arrows[(group.Key, -delta)]).Focus(FocusState.Programmatic);
            });
        });
        button.IsEnabled = SidebarLayout.CanMove(layout.Sections(keys), group.Key, delta);
        arrows[(group.Key, delta)] = button;
        return button;
    }

    private ListView RowList(SidebarGroup group)
    {
        var rows = new ObservableCollection<object>(group.Arranged(layout).Select(r => new SidebarEditorRow(r, layout)));
        var list = ListSupport.Create("GenericRowTemplate", ListViewSelectionMode.None);
        list.IsItemClickEnabled = false;
        list.CanReorderItems = true;
        list.CanDragItems = true;
        list.AllowDrop = true;
        list.ItemsSource = rows;
        Ui.Named(list, group.Title);
        ScrollViewer.SetVerticalScrollMode(list, ScrollMode.Disabled);
        ScrollViewer.SetVerticalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        void Save()
        {
            var ids = rows.OfType<SidebarEditorRow>().Select(r => r.Row.Id).ToList();
            if (ids.Count == group.Rows.Count && !ids.SequenceEqual(layout.Rows(group.Key, group.Ids))) layout.PlaceRows(group.Key, group.Ids, ids);
        }
        list.DragItemsCompleted += (_, _) => Save();
        rows.CollectionChanged += (_, _) => DispatcherQueue.TryEnqueue(Save);
        return list;
    }

    internal static ToggleSwitch Switch(string name, bool on, Action<bool> changed)
    {
        var toggle = new ToggleSwitch { IsOn = on, OnContent = "", OffContent = "", MinWidth = 0, VerticalAlignment = VerticalAlignment.Center };
        Ui.Named(toggle, name);
        toggle.Toggled += (_, _) => changed(toggle.IsOn);
        return toggle;
    }
}

public sealed record SidebarEditorRow(SidebarRow Row, SidebarLayout Layout) : IRowContent
{
    private string Name => Layout.Name(Row.Id, Row.Title);

    public string? SpokenName => Name;

    public UIElement BuildRow()
    {
        var toggle = SidebarEditor.Switch(L.F("Sidebar_ShowRow", "Show {0}", Name), !Layout.IsHidden(Row.Id), on => Layout.SetHidden(Row.Id, !on));
        var row = Ui.Columns((Ui.Glyph(Row.Glyph, 14), Ui.Auto), (Ui.Text(Name, 13, maxLines: 1), Ui.Star), (toggle, Ui.Auto));
        row.ColumnSpacing = 10;
        return row;
    }
}
