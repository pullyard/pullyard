using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using PullYard.Core;
using PullYard.Core.Claude;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;
using PullYard.Views;
using Windows.System;

namespace PullYard;

public sealed partial class MainWindow : Window
{
    internal static Action<string>? AppShortcut;
    private readonly AppViewModel model = AppViewModel.Shared;
    private bool splashHold = true;
    private Phase? shownPhase;

    public MainWindow()
    {
        InitializeComponent();
        Title = AppInfo.DisplayName;
        TitleText.Text = AppInfo.DisplayName;
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarGrid);
        var mica = false;
        try
        {
            if (Microsoft.UI.Composition.SystemBackdrops.MicaController.IsSupported())
            {
                SystemBackdrop = new MicaBackdrop();
                mica = true;
            }
        }
        catch
        {
            mica = false;
        }
        Palette.MicaActive = mica;
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        var scale = WindowInterop.Scale(this);
        PlaceInitial(scale);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = (int)(960 * scale);
            presenter.PreferredMinimumHeight = (int)(600 * scale);
        }
        AppWindow.Closing += OnClosing;
        Activated += OnActivated;
        model.IsShown = () => AppWindow.IsVisible && AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized };
        ThemeService.Attach(RootGrid);
        ThemeService.Changed += ApplyBackground;
        ApplyBackground();
        AddAccelerators();
        TextZoom.Changed += OnTextZoom;
        RootGrid.Loaded += (_, _) => TextZoom.Apply(RootGrid);
        model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(AppViewModel.Phase)) UpdateContent();
        };
        model.ActivateRequested += () => App.ShowMainWindow();
        model.Updater.PresentRequested += () => UpdateDialog.Show(RootGrid.XamlRoot).Forget();
        model.SettingsRequested += () => SettingsDialog.Show(RootGrid.XamlRoot).Forget();
        model.AgentLinkRequested += url => AgentLinkDialog.Ask(() => RootGrid.XamlRoot, url).Forget();
        model.OpenLinkRequested += () => OpenLinkDialog.Show(RootGrid.XamlRoot).Forget();
        Host.Content = new SplashView();
        HoldSplash().Forget();
        WhatsNewDialog.CheckOnLaunch().Forget();
    }

    private void PlaceInitial(double scale)
    {
        var width = (int)(1380 * scale);
        var height = (int)(860 * scale);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary)?.WorkArea;
        if (area is { } work)
        {
            width = Math.Min(width, work.Width);
            height = Math.Min(height, work.Height);
            AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(work.X + (work.Width - width) / 2, work.Y + (work.Height - height) / 2, width, height));
        }
        else
        {
            AppWindow.Resize(new Windows.Graphics.SizeInt32(width, height));
        }
    }

    private async Task HoldSplash()
    {
        await Task.Delay(SplashView.Hold);
        splashHold = false;
        UpdateContent();
        await model.Updater.CheckOnLaunch();
    }

    private void UpdateContent()
    {
        if (splashHold || model.Phase == Phase.Checking)
        {
            if (!splashHold) shownPhase = null;
            if (Host.Content is not SplashView) Host.Content = new SplashView();
            return;
        }
        if (shownPhase == model.Phase) return;
        shownPhase = model.Phase;
        UIElement next = model.Phase switch
        {
            Phase.Locked when model.LockedAccount is { } locked => new LockScreen(locked),
            Phase.LoggedIn => new ShellView(),
            _ => new LoginView()
        };
        next.Transitions = new TransitionCollection { new EntranceThemeTransition { FromVerticalOffset = 12 } };
        if (next is FrameworkElement fe) TextZoom.ApplyWhenLoaded(fe);
        Host.Content = next;
        SubtitleText.Text = "";
    }

    public void SetSubtitle(string text) => SubtitleText.Text = text.Length > 0 ? "— " + text : "";

    private void ApplyBackground()
    {
        RootGrid.Background = Palette.Brush("window");
        TitleBarGrid.Background = Palette.Brush("bar");
        TitleText.Foreground = Palette.Brush("text");
        SubtitleText.Foreground = Palette.Brush("muted");
        var titleBar = AppWindow.TitleBar;
        if (ThemeService.IsHighContrast)
        {
            titleBar.ButtonBackgroundColor = null;
            titleBar.ButtonInactiveBackgroundColor = null;
            titleBar.ButtonForegroundColor = null;
            titleBar.ButtonInactiveForegroundColor = null;
            titleBar.ButtonHoverForegroundColor = null;
            titleBar.ButtonHoverBackgroundColor = null;
            titleBar.ButtonPressedForegroundColor = null;
            titleBar.ButtonPressedBackgroundColor = null;
            return;
        }
        var dark = ThemeService.IsDark;
        var under = PullYard.Core.Theming.ThemeTokens.Resolve("window", !ThemeService.IsBrand, dark);
        Windows.UI.Color Flat(string key) => Palette.Hex(PullYard.Core.Theming.ThemeTokens.Over(Palette.Argb(key), under) & 0xFFFFFF);
        var text = Flat("text");
        titleBar.ButtonBackgroundColor = Microsoft.UI.Colors.Transparent;
        titleBar.ButtonInactiveBackgroundColor = Microsoft.UI.Colors.Transparent;
        titleBar.ButtonForegroundColor = text;
        titleBar.ButtonInactiveForegroundColor = Flat("dim");
        titleBar.ButtonHoverForegroundColor = text;
        titleBar.ButtonHoverBackgroundColor = Palette.Hex(Palette.Argb("text") & 0xFFFFFF, (byte)(dark ? 0x20 : 0x18));
        titleBar.ButtonPressedForegroundColor = text;
        titleBar.ButtonPressedBackgroundColor = Palette.Hex(Palette.Argb("text") & 0xFFFFFF, (byte)(dark ? 0x34 : 0x28));
    }

    private void OnActivated(object sender, WindowActivatedEventArgs args)
    {
        var active = args.WindowActivationState != WindowActivationState.Deactivated;
        model.IsActive = active;
        if (!active) return;
        model.DidBecomeActive();
        CheckClipboard().Forget();
    }

    private async Task CheckClipboard()
    {
        if (model.Phase != Phase.LoggedIn) return;
        model.CheckClipboard(await WindowInterop.ReadClipboardText());
    }

    private void OnClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (App.Quitting || Program.SmokeUi) return;
        if (Settings.Shared.GetBool(Keys.CloseToTray, true) && App.TrayVisible)
        {
            args.Cancel = true;
            sender.Hide();
            return;
        }
        args.Cancel = true;
        App.Quit();
    }

    private void AddAccelerators()
    {
        void Add(VirtualKey key, VirtualKeyModifiers mods, Action action)
        {
            var acc = new KeyboardAccelerator { Key = key, Modifiers = mods };
            acc.Invoked += (_, e) =>
            {
                e.Handled = true;
                action();
            };
            RootGrid.KeyboardAccelerators.Add(acc);
        }
        void AddSignedIn(VirtualKey key, VirtualKeyModifiers mods, Action action) => Add(key, mods, () =>
        {
            if (model.Phase == Phase.LoggedIn) action();
        });
        void Go(Section section)
        {
            if (model.Forge is null || section.Kind is SectionKind.Claude or SectionKind.Overview || model.ForgeSupports(section)) model.Section = section;
        }
        RootGrid.KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
        AddSignedIn(VirtualKey.R, VirtualKeyModifiers.Control, () => model.Refresh());
        AddSignedIn(VirtualKey.F5, VirtualKeyModifiers.None, () => model.Refresh());
        AddSignedIn(VirtualKey.L, VirtualKeyModifiers.Control, () => { if (model.Forge is null) model.RequestOpenLink(); });
        Add((VirtualKey)188, VirtualKeyModifiers.Control, () => model.RequestSettings());
        AddSignedIn(VirtualKey.Number0, VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu, () => Go(Section.Overview));
        AddSignedIn(VirtualKey.Number1, VirtualKeyModifiers.Control, () => Go(Section.Prs(PRFilter.ReviewRequested)));
        AddSignedIn(VirtualKey.Number2, VirtualKeyModifiers.Control, () => Go(Section.Prs(PRFilter.Mine)));
        AddSignedIn(VirtualKey.Number3, VirtualKeyModifiers.Control, () => Go(Section.Notifications));
        AddSignedIn(VirtualKey.Number4, VirtualKeyModifiers.Control, () => Go(Section.Repos));
        AddSignedIn(VirtualKey.Number5, VirtualKeyModifiers.Control, () => Go(Section.Projects));
        AddSignedIn(VirtualKey.Number6, VirtualKeyModifiers.Control, () => Go(Section.Claude));
        AddSignedIn(VirtualKey.Left, VirtualKeyModifiers.Menu, () => ShellView.Current?.GoBack());
        AddSignedIn((VirtualKey)219, VirtualKeyModifiers.Control, () => ShellView.Current?.GoBack());
        AddSignedIn(VirtualKey.GoBack, VirtualKeyModifiers.None, () => ShellView.Current?.GoBack());
        AddSignedIn(VirtualKey.Right, VirtualKeyModifiers.Menu, () => ShellView.Current?.GoForward());
        AddSignedIn((VirtualKey)221, VirtualKeyModifiers.Control, () => ShellView.Current?.GoForward());
        AddSignedIn(VirtualKey.GoForward, VirtualKeyModifiers.None, () => ShellView.Current?.GoForward());
        Add(VirtualKey.K, VirtualKeyModifiers.Control, () => CommandPalette.Toggle(RootGrid.XamlRoot));
        AddSignedIn(VirtualKey.K, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => AgentQuickOpen.Show(RootGrid.XamlRoot).Forget());
        AppShortcut = id =>
        {
            switch (id)
            {
                case "quickopen": if (model.Phase == Phase.LoggedIn) AgentQuickOpen.Show(RootGrid.XamlRoot).Forget(); break;
                case "palette": CommandPalette.Toggle(RootGrid.XamlRoot); break;
                case "new": NewAgentSession().Forget(); break;
                case "next": CycleAgent(1); break;
                case "prev": CycleAgent(-1); break;
            }
        };
        Add(VirtualKey.N, VirtualKeyModifiers.Control, () => NewAgentSession().Forget());
        Add((VirtualKey)221, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => CycleAgent(1));
        Add((VirtualKey)219, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => CycleAgent(-1));
        var lockNow = new KeyboardAccelerator { Key = VirtualKey.L, Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu };
        lockNow.Invoked += (_, e) =>
        {
            if (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.RightMenu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) return;
            e.Handled = true;
            if (model.CanLock) model.LockNow();
        };
        RootGrid.KeyboardAccelerators.Add(lockNow);
        Add((VirtualKey)191, VirtualKeyModifiers.Control, () => ShortcutsDialog.Show(RootGrid.XamlRoot).Forget());
        Add(VirtualKey.F1, VirtualKeyModifiers.None, () => ShortcutsDialog.Show(RootGrid.XamlRoot).Forget());
        Add(VirtualKey.Q, VirtualKeyModifiers.Control, App.Quit);
        Add((VirtualKey)187, VirtualKeyModifiers.Control, TextZoom.ZoomIn);
        Add((VirtualKey)187, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, TextZoom.ZoomIn);
        Add(VirtualKey.Add, VirtualKeyModifiers.Control, TextZoom.ZoomIn);
        Add((VirtualKey)189, VirtualKeyModifiers.Control, TextZoom.ZoomOut);
        Add(VirtualKey.Subtract, VirtualKeyModifiers.Control, TextZoom.ZoomOut);
        Add(VirtualKey.Number0, VirtualKeyModifiers.Control, TextZoom.Reset);
        Add(VirtualKey.NumberPad0, VirtualKeyModifiers.Control, TextZoom.Reset);
    }

    private void CycleAgent(int delta)
    {
        if (model.Phase != Phase.LoggedIn || model.Claude.Tabs.Count == 0) return;
        model.Section = Section.Claude;
        model.Claude.CycleTab(delta);
    }

    private async Task NewAgentSession()
    {
        if (model.Phase != Phase.LoggedIn) return;
        model.Section = Section.Claude;
        if (!ClaudeAccountStore.Shared.IsLoggedIn) return;
        var ws = model.Claude;
        var folder = ws.SelectedTab?.Folder ?? ws.Projects.FirstOrDefault(p => p.Exists)?.Path;
        folder ??= await WindowInterop.PickFolder(this);
        if (folder is not null) ws.NewSession(folder);
    }

    private void OnTextZoom()
    {
        TextZoom.ApplyToWindow(RootGrid.XamlRoot, RootGrid);
        ShellView.Toast(L.F("Zoom_Toast", "Text size {0}%", (int)Math.Round(TextZoom.Scale * 100)));
    }
}
