using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Services;

namespace PullYard.Views;

public sealed class JiraFieldsForm : StackPanel
{
    private readonly IReadOnlyList<JiraField> fields;
    private readonly Dictionary<string, string> values = new();
    private readonly List<Control> controls = new();
    private readonly TextBlock error = Ui.Text("", 12, "red", wrap: true, select: true);

    public event Action? Changed;

    public JiraFieldsForm(IReadOnlyList<JiraField> fields)
    {
        this.fields = fields;
        Spacing = 12;
        foreach (var field in fields)
        {
            var control = Editor(field);
            Ui.Named(control, field.Name);
            controls.Add(control);
            Children.Add(Ui.V(4, Ui.Text(field.Name, 12, "muted"), control));
        }
        error.Visibility = Visibility.Collapsed;
        Children.Add(error);
    }

    public static string Title(JiraFieldQuestion question) => L.F("Jira_MoveKeyTo", "Move {0} to {1}", question.Issue.Key, question.Transition.To);

    public IReadOnlyDictionary<string, string> Values => new Dictionary<string, string>(values);

    public bool Complete => JiraEditRules.Answers(fields, values) is not null;

    public string? Error
    {
        set => JiraUi.ShowError(error, value, announce: false);
    }

    public bool Editable
    {
        set
        {
            foreach (var control in controls) control.IsEnabled = value;
        }
    }

    public void FocusFirst() => controls.FirstOrDefault()?.Focus(FocusState.Programmatic);

    private void Set(JiraField field, string? value)
    {
        values[field.Id] = value ?? "";
        Changed?.Invoke();
    }

    private Control Editor(JiraField field)
    {
        switch (field.Kind)
        {
            case JiraFieldKind.Choice:
                var choice = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
                foreach (var option in field.Options) choice.Items.Add(new ComboBoxItem { Content = option.Name, Tag = option.Id });
                choice.SelectionChanged += (_, _) => Set(field, (choice.SelectedItem as ComboBoxItem)?.Tag as string);
                return choice;
            case JiraFieldKind.Date:
                var date = new CalendarDatePicker { HorizontalAlignment = HorizontalAlignment.Stretch };
                date.DateChanged += (_, e) => Set(field, e.NewDate?.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture));
                return date;
            default:
                var text = new TextBox { HorizontalAlignment = HorizontalAlignment.Stretch, TextWrapping = TextWrapping.Wrap };
                if (field.Kind == JiraFieldKind.Number) text.InputScope = new Microsoft.UI.Xaml.Input.InputScope { Names = { new Microsoft.UI.Xaml.Input.InputScopeName(Microsoft.UI.Xaml.Input.InputScopeNameValue.Number) } };
                text.TextChanged += (_, _) => Set(field, text.Text);
                return text;
        }
    }
}

public sealed class JiraFieldsPage : Grid
{
    private readonly JiraFieldsForm form;
    private readonly Button move;
    private readonly Button cancel;
    private TaskCompletionSource<IReadOnlyDictionary<string, string>?>? answer;

    public JiraFieldsPage(JiraFieldQuestion question)
    {
        form = new JiraFieldsForm(question.Fields);
        move = Ui.Button(L.T("Jira_MoveButton", "Move"), () => Give(form.Values), accent: true);
        cancel = Ui.Button(L.T("Jira_Cancel", "Cancel"), Cancel);
        form.Changed += Sync;
        var title = Ui.Text(JiraFieldsForm.Title(question), 17, "text", Microsoft.UI.Text.FontWeights.SemiBold, wrap: true);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHeadingLevel(title, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level1);
        var scroll = new ScrollViewer { Content = form, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var actions = Ui.H(8, move, cancel);
        RowSpacing = 16;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        SetRow(scroll, 1);
        SetRow(actions, 2);
        Children.Add(title);
        Children.Add(scroll);
        Children.Add(actions);
    }

    public void FocusFirst() => form.FocusFirst();

    public void Cancel()
    {
        if (answer is not null) Give(null);
    }

    public Task<IReadOnlyDictionary<string, string>?> Ask(string? error)
    {
        var waiting = answer = new TaskCompletionSource<IReadOnlyDictionary<string, string>?>();
        form.Error = error;
        Sync();
        if (!string.IsNullOrEmpty(error))
        {
            form.FocusFirst();
            JiraUi.Announce(this, error);
        }
        return waiting.Task;
    }

    public void Give(IReadOnlyDictionary<string, string>? values)
    {
        if (answer is not { } waiting) return;
        answer = null;
        form.Error = null;
        Sync();
        waiting.TrySetResult(values);
    }

    private void Sync()
    {
        form.Editable = answer is not null;
        move.IsEnabled = answer is not null && form.Complete;
        cancel.IsEnabled = answer is not null;
    }
}

public sealed class JiraTransitionDialog : IDisposable
{
    private readonly XamlRoot? root;
    private ContentDialog? dialog;
    private JiraFieldsForm? form;
    private TaskCompletionSource<IReadOnlyDictionary<string, string>?>? answer;

    public JiraTransitionDialog(XamlRoot? root)
    {
        this.root = root;
    }

    public Task<IReadOnlyDictionary<string, string>?> Ask(JiraFieldQuestion question)
    {
        if (root is null) return Task.FromResult<IReadOnlyDictionary<string, string>?>(null);
        var waiting = new TaskCompletionSource<IReadOnlyDictionary<string, string>?>();
        answer = waiting;
        if (dialog is null) Open(root, question);
        else Unlock(question.Error);
        return waiting.Task;
    }

    private void Open(XamlRoot host, JiraFieldQuestion question)
    {
        var fields = form = new JiraFieldsForm(question.Fields) { Error = question.Error };
        var shown = dialog = Dialogs.Create(host, JiraFieldsForm.Title(question), new ScrollViewer { Content = fields, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }, L.T("Jira_MoveButton", "Move"), maxWidth: 460);
        shown.IsPrimaryButtonEnabled = fields.Complete;
        fields.Changed += () => shown.IsPrimaryButtonEnabled = fields.Complete;
        shown.PrimaryButtonClick += (_, e) =>
        {
            e.Cancel = true;
            if (!fields.Complete || answer is not { } waiting) return;
            answer = null;
            shown.IsPrimaryButtonEnabled = false;
            fields.Editable = false;
            fields.Error = null;
            waiting.TrySetResult(fields.Values);
        };
        shown.Opened += (_, _) => fields.FocusFirst();
        Wait(shown).Forget();
    }

    private async Task Wait(ContentDialog shown)
    {
        await Dialogs.ShowAsync(shown);
        if (!ReferenceEquals(dialog, shown)) return;
        dialog = null;
        answer?.TrySetResult(null);
        answer = null;
    }

    private void Unlock(string? error)
    {
        if (dialog is not { } shown || form is not { } fields) return;
        fields.Editable = true;
        fields.Error = error;
        shown.IsPrimaryButtonEnabled = fields.Complete;
        fields.FocusFirst();
        if (!string.IsNullOrEmpty(error)) JiraUi.Announce(shown, error);
    }

    public void Dispose()
    {
        var shown = dialog;
        dialog = null;
        answer?.TrySetResult(null);
        answer = null;
        shown?.Hide();
    }
}
