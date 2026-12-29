using System.Collections.ObjectModel;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.System;

namespace PullYard.Views;

public sealed record JiraDrag(string Url, string? Connection)
{
    public const string Format = "pullyard.jira.issue";

    public static JiraDrag? Current { get; private set; }

    public static void Begin(DataPackage data, JiraIssue issue)
    {
        Current = new JiraDrag(issue.Url, issue.ConnectionId);
        data.SetData(Format, issue.Url);
        data.RequestedOperation = DataPackageOperation.Move;
    }

    public static void End() => Current = null;

    public static JiraDrag? Accepted(DataPackageView data, string? connection) =>
        Current is { } drag && drag.Connection == connection && data.Contains(Format) ? drag : null;
}

public static class JiraLists
{
    private const int MostChanges = 64;
    private const double Edge = 48;

    public static ListViewItem? ContainerOf(object? element)
    {
        var node = element as DependencyObject;
        while (node is not null && node is not ListViewItem) node = VisualTreeHelper.GetParent(node);
        return node as ListViewItem;
    }

    public static ScrollViewer? Scroller(DependencyObject root)
    {
        if (root is ScrollViewer found) return found;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (Scroller(VisualTreeHelper.GetChild(root, i)) is { } inner) return inner;
        return null;
    }

    public static ObservableCollection<T> Fill<T>(ListView list, ObservableCollection<T> shown, IReadOnlyList<T> wanted) where T : class
    {
        if (shown.Count == 0 && wanted.Count > 0 || Math.Abs(shown.Count - wanted.Count) > MostChanges)
        {
            var fresh = new ObservableCollection<T>(wanted);
            list.ItemsSource = fresh;
            return fresh;
        }
        ListSync.Apply(shown, wanted);
        return shown;
    }

    public static double Pull(double at, double length)
    {
        if (at < Edge) return -Math.Clamp(Edge - at, 2, Edge) / 3;
        return at > length - Edge ? Math.Clamp(at - length + Edge, 2, Edge) / 3 : 0;
    }

    public static bool Focus(ListView list, object item, FocusState state)
    {
        list.ScrollIntoView(item);
        list.UpdateLayout();
        return list.ContainerFromItem(item) is Control container && container.Focus(state == FocusState.Unfocused ? FocusState.Programmatic : state);
    }

    public static void OnContext(ListView list, Func<object, MenuFlyout?> menu)
    {
        list.ContextRequested += (_, e) =>
        {
            if (ContainerOf(e.OriginalSource) is not { } container || list.ItemFromContainer(container) is not { } item || menu(item) is not { } flyout) return;
            e.Handled = true;
            if (e.TryGetPosition(container, out var point)) flyout.ShowAt(container, new FlyoutShowOptions { Position = point });
            else flyout.ShowAt(container, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
        };
    }
}

public sealed class JiraColumnView : Grid
{
    public const double ColumnWidth = 292;

    private static Style? cardStyle;

    private readonly JiraBoardView board;
    private readonly Border dot = new() { Width = 8, Height = 8, CornerRadius = new CornerRadius(4), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock name;
    private readonly TextBlock count = Ui.Caption("");
    private readonly ListView list;
    private readonly TextBlock empty = Ui.Text("", 13, "muted");
    private readonly Border line;
    private ObservableCollection<JiraCardItem> items = new();
    private ScrollViewer? scroller;
    private double offset;
    private double? pointer;

    public JiraColumn Column { get; private set; }

    public IReadOnlyList<JiraCardItem> Items => items;

    public FrameworkElement Anchor => name;

    public JiraColumnView(JiraBoardView board, JiraColumn column)
    {
        this.board = board;
        Column = column;
        Width = ColumnWidth * TextZoom.Scale;
        Background = Palette.Brush("sunken");
        CornerRadius = new CornerRadius(12);
        AllowDrop = true;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        name = Ui.Text(column.Name, 13, "text", FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(name, AutomationHeadingLevel.Level2);
        var header = Ui.Columns((dot, Ui.Auto), (name, Ui.Star), (count, Ui.Auto));
        header.Padding = new Thickness(14, 11, 14, 9);
        Children.Add(header);

        list = ListSupport.Create("GenericRowTemplate", ListViewSelectionMode.None);
        list.ItemContainerStyle = CardStyle;
        list.Padding = new Thickness(8, 0, 8, 4);
        list.ItemsSource = items;
        list.ItemClick += (_, e) =>
        {
            if (e.ClickedItem is JiraCardItem item) board.OpenItem(item.Issue);
        };
        list.DragItemsStarting += (_, e) =>
        {
            if (e.Items.FirstOrDefault() is not JiraCardItem item || !board.BeginDrag(item, e.Data)) e.Cancel = true;
        };
        list.DragItemsCompleted += (_, _) => board.EndDrag();
        list.PreviewKeyDown += OnKey;
        list.Loaded += (_, _) => Restore();
        JiraLists.OnContext(list, item => item is JiraCardItem card ? board.CardMenu(card, this) : null);
        SetRow(list, 1);
        Children.Add(list);

        empty.HorizontalAlignment = HorizontalAlignment.Center;
        empty.VerticalAlignment = VerticalAlignment.Top;
        empty.Margin = new Thickness(12, 24, 12, 0);
        empty.IsHitTestVisible = false;
        SetRow(empty, 1);
        Children.Add(empty);

        line = new Border
        {
            Height = 2,
            CornerRadius = new CornerRadius(1),
            Background = Palette.Brush("accent"),
            VerticalAlignment = VerticalAlignment.Top,
            IsHitTestVisible = false,
            Visibility = Visibility.Collapsed
        };
        SetRow(line, 1);
        Children.Add(line);

        DragOver += OnDragOver;
        DragLeave += (_, _) => Leave();
        Drop += OnDrop;
    }

    private static Style CardStyle
    {
        get
        {
            if (cardStyle is not null) return cardStyle;
            var style = new Style(typeof(ListViewItem)) { BasedOn = ListSupport.StretchItem };
            style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
            style.Setters.Add(new Setter(FrameworkElement.MarginProperty, new Thickness(0, 0, 0, 8)));
            style.Setters.Add(new Setter(Control.CornerRadiusProperty, new CornerRadius(10)));
            return cardStyle = style;
        }
    }

    public void Show(JiraColumn column, IReadOnlyList<JiraCardItem> cards, string category, bool canMove)
    {
        Column = column;
        dot.Background = Palette.Brush(JiraService.StatusColor(category));
        var total = cards.Count.ToString(Fmt.Culture);
        if (count.Text != total) count.Text = total;
        Ui.Named(list, $"{column.Name}, {total}");
        list.CanDragItems = canMove;
        items = JiraLists.Fill(list, items, cards);
        ShowEmpty();
    }

    public void ShowEmpty()
    {
        empty.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        empty.Text = JiraDrag.Current is not null ? L.T("Jira_DropHere", "Drop to move here") : L.T("Jira_NothingHere", "Nothing here");
    }

    private void Restore()
    {
        if (JiraLists.Scroller(list) is not { } found) return;
        if (!ReferenceEquals(found, scroller))
        {
            scroller = found;
            found.ViewChanged += (_, _) =>
            {
                if (list.IsLoaded) offset = found.VerticalOffset;
            };
        }
        if (offset <= 0) return;
        var wanted = offset;
        DispatcherQueue.TryEnqueue(() => found.ChangeView(null, wanted, null, true));
    }

    public JiraCardItem? Focused(object? element) =>
        element is ListViewItem container && ReferenceEquals(ItemsControl.ItemsControlFromItemContainer(container), list) ? list.ItemFromContainer(container) as JiraCardItem : null;

    public bool Focus(JiraCardItem item, FocusState state) => items.Contains(item) && JiraLists.Focus(list, item, state);

    public FrameworkElement? ContainerFor(JiraCardItem item)
    {
        if (!items.Contains(item)) return null;
        list.ScrollIntoView(item);
        list.UpdateLayout();
        return list.ContainerFromItem(item) as FrameworkElement;
    }

    public int IndexOf(JiraCardItem item) => items.IndexOf(item);

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is not (VirtualKey.Left or VirtualKey.Right) || e.KeyStatus.IsMenuKeyDown) return;
        if (Focused(e.OriginalSource) is not { } item) return;
        e.Handled = board.FocusBeside(this, items.IndexOf(item), e.Key == VirtualKey.Left ? -1 : 1);
    }

    private (JiraCardItem? Before, double Line) Place(double y)
    {
        var bottom = 0.0;
        if (list.ItemsPanelRoot is not ItemsStackPanel panel || panel.FirstVisibleIndex < 0) return (null, 0);
        for (var i = panel.FirstVisibleIndex; i <= panel.LastVisibleIndex && i < items.Count; i++)
        {
            if (list.ContainerFromIndex(i) is not ListViewItem container) continue;
            var top = container.TransformToVisual(list).TransformPoint(new Point(0, 0)).Y;
            if (y < top + container.ActualHeight / 2) return (items[i], Math.Max(0, top - 5));
            bottom = top + container.ActualHeight + 3;
        }
        var next = panel.LastVisibleIndex + 1;
        return (next < items.Count ? items[next] : null, Math.Min(bottom, Math.Max(0, list.ActualHeight - 2)));
    }

    private void ShowLine()
    {
        if (pointer is not { } y) return;
        line.Margin = new Thickness(10, Place(y).Line, 10, 0);
        line.Visibility = Visibility.Visible;
    }

    private void Leave()
    {
        pointer = null;
        line.Visibility = Visibility.Collapsed;
        Background = Palette.Brush("sunken");
        board.DragLeft(this);
    }

    private void OnDragOver(object sender, DragEventArgs e)
    {
        if (board.Accepted(e.DataView) is null)
        {
            e.AcceptedOperation = DataPackageOperation.None;
            return;
        }
        e.Handled = true;
        e.AcceptedOperation = DataPackageOperation.Move;
        e.DragUIOverride.IsCaptionVisible = false;
        e.DragUIOverride.IsGlyphVisible = false;
        pointer = e.GetPosition(list).Y;
        Background = Palette.Brush("selected");
        ShowLine();
        board.DragAt(this, e);
    }

    public void Pull()
    {
        if (pointer is not { } y || scroller is not { } view) return;
        var step = JiraLists.Pull(y, list.ActualHeight);
        if (step == 0) return;
        view.ChangeView(null, view.VerticalOffset + step, null, true);
        ShowLine();
    }

    private void OnDrop(object sender, DragEventArgs e)
    {
        var drag = board.Accepted(e.DataView);
        var before = Place(e.GetPosition(list).Y).Before;
        Leave();
        board.EndDrag();
        if (drag is null) return;
        e.Handled = true;
        board.Dropped(drag, Column, before?.Issue.Key);
    }
}
