// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using FileFluss.App.Services;
using FileFluss.App.Views.Dialogs;
using FileFluss.App.Views.Layout;
using FileFluss.App.Views.Settings;
using FileFluss.Core;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Net;
using FileFluss.Core.Providers;
using Microsoft.Win32;
using static FileFluss.Core.Localization;

using Glyphs = FileFluss.App.Services.Glyphs;
using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Accounts;

/// <summary>
/// Add Cloud Account, Edit Account and Reconnect. Adding shows the services by section, with a
/// search over all of them (macOS <c>AddCloudAccountView</c>), and then the sign-in form in the
/// same window; the other two are the form alone. The form is generated from the provider's
/// <see cref="ConnectSpec"/>, so every provider gets the same behaviour: Connect stays disabled
/// until required fields are filled, errors appear inline, a sign-in can be cancelled, and
/// nothing is saved unless it succeeded.
/// </summary>
public sealed class AccountDialog : Window, IConnectPrompt
{
    private readonly AppServices _services;
    private readonly Guid? _editingId;
    private readonly ContentControl _host = new() { Focusable = false };
    private readonly ScrollViewer _scroller;
    private readonly DockPanel _footer = new() { LastChildFill = false, Margin = new Thickness(24, 0, 24, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly Dictionary<string, Func<string>> _readers = [];

    // The left side, only when adding.
    private readonly ListBox _sections = new();
    private readonly TextBox _search = new();
    private ProviderSection _section = ProviderSection.CloudStorage;

    /// <summary>The section list or the search field is being set by code, not by the user.</summary>
    private bool _updating;

    /// <summary>The current mode's address field, which a <see cref="ConnectField.DefaultFollowsAddress"/> checkbox follows.</summary>
    private TextBox? _addressBox;

    private CloudProvider? _provider;
    private ConnectMode? _mode;
    private TextBlock? _status;
    private TextBlock? _error;
    private StackPanel? _fields;
    private Button? _connect;
    private CancellationTokenSource? _connecting;

    /// <summary>
    /// Opened from a panel or the sidebar because the account's sign-in stopped working, rather
    /// than to change it (macOS <c>isReconnecting</c>). Same form; the wording says what it's
    /// for, and Reconnect needs no edit — the saved details may be fine and only need trying again.
    /// </summary>
    private bool _reconnecting;

    private bool IsAdding => _editingId is null;

    internal AccountDialog(AppServices services, Guid? editingId)
    {
        _services = services;
        _editingId = editingId;
        Title = IsAdding ? L("Add Cloud Account") : L("Edit Account");

        // Adding: room for every cloud storage service without scrolling.
        Width = IsAdding ? 996 : 640;
        Height = Math.Min(IsAdding ? 624 : 680, Math.Max(460, SystemParameters.WorkArea.Height - 40));
        MinWidth = IsAdding ? 776 : 520;
        MinHeight = 460;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        LayoutTheme.UseDefaultIn(this);

        _scroller = new ScrollViewer
        {
            Content = _host,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
        };
        var bar = new Border { Height = 56, BorderThickness = new Thickness(0, 1, 0, 0), Child = _footer };
        bar.SetResourceReference(Border.BorderBrushProperty, "LayoutLineBrush");
        DockPanel.SetDock(bar, Dock.Bottom);

        var root = new DockPanel();
        root.SetResourceReference(Panel.BackgroundProperty, "LayoutPanelBrush");
        root.SetResourceReference(TextElement.ForegroundProperty, "LayoutInkBrush");
        if (IsAdding)
        {
            var side = BuildSide();
            DockPanel.SetDock(side, Dock.Left);
            root.Children.Add(side);
        }

        root.Children.Add(bar);
        root.Children.Add(_scroller);
        Content = root;

        Closing += (_, _) => _connecting?.Cancel();
        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape)
            {
                // As on macOS, Esc stops a sign-in first. Once more closes the window, should
                // the sign-in take its time to stop.
                if (_connecting is { IsCancellationRequested: false })
                {
                    CancelSignIn();
                }
                else
                {
                    Close();
                }

                e.Handled = true;
            }
        };
    }

    /// <summary>Shows the services, then the form. True when an account was added.</summary>
    public static bool Add(Window? owner, AppServices services, CloudProviderType? preselect = null)
    {
        var dialog = new AccountDialog(services, null) { Owner = MessageDialog.OwnerOrMain(owner) };
        dialog.ShowSection(ProviderSection.CloudStorage);
        if (preselect is { } type)
        {
            dialog.ShowForm(type);
        }
        else
        {
            dialog.Loaded += (_, _) => dialog._search.Focus();
        }

        return dialog.ShowDialog() == true;
    }

    /// <summary>The form for an existing account, prefilled with its non-secret values.</summary>
    public static bool Edit(Window? owner, AppServices services, Guid accountId)
    {
        if (services.Accounts.Find(accountId) is not { } account)
        {
            return false;
        }

        var dialog = new AccountDialog(services, accountId) { Owner = MessageDialog.OwnerOrMain(owner) };
        dialog.ShowForm(account.ProviderType);
        return dialog.ShowDialog() == true;
    }

    /// <summary>The form for an account whose sign-in stopped working. True when it is signed in again.</summary>
    public static bool Reconnect(Window? owner, AppServices services, Guid accountId)
    {
        if (services.Accounts.Find(accountId) is not { } account)
        {
            return false;
        }

        var dialog = new AccountDialog(services, accountId)
        {
            Owner = MessageDialog.OwnerOrMain(owner),
            Title = L("Reconnect {0}", account.DisplayName),
            _reconnecting = true,
        };
        dialog.ShowForm(account.ProviderType);
        return dialog.ShowDialog() == true;
    }

    // MARK: - Sections and search

    private static readonly (ProviderSection Section, string Glyph)[] SectionGlyphs =
    [
        (ProviderSection.CloudStorage, Glyphs.Cloud),
        (ProviderSection.Nas, Glyphs.NetworkDrive),
        (ProviderSection.Protocols, Glyphs.Terminal),
        (ProviderSection.CodeAndDevices, Glyphs.Camera),
    ];

    private Border BuildSide()
    {
        var title = new TextBlock { Text = L("Add Cloud Account"), FontSize = 14, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(9, 0, 9, 14) };
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);

        _search.Padding = new Thickness(26, 5, 6, 5);
        _search.VerticalContentAlignment = VerticalAlignment.Center;
        AutomationProperties.SetName(_search, L("Find a service"));
        _search.TextChanged += (_, _) =>
        {
            if (_updating)
            {
                return;
            }

            if (string.IsNullOrWhiteSpace(_search.Text))
            {
                ShowSection(_section);
            }
            else
            {
                ShowMatches(_search.Text);
            }
        };
        _search.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter && ProviderCatalog.Matching(_search.Text) is [var first, ..])
            {
                e.Handled = true;
                ShowForm(first);
            }
        };
        var magnifier = SettingsKit.Glyph(Glyphs.Search, 12);
        magnifier.Margin = new Thickness(9, 0, 0, 0);
        magnifier.HorizontalAlignment = HorizontalAlignment.Left;
        magnifier.IsHitTestVisible = false;
        magnifier.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
        var search = WithPlaceholder(_search, L("Find a service"), 28);
        search.Children.Add(magnifier);
        search.Margin = new Thickness(0, 0, 0, 10);

        _sections.BorderThickness = new Thickness(0);
        _sections.Background = Brushes.Transparent;
        _sections.Padding = new Thickness(0);
        _sections.SetResourceReference(ItemsControl.ItemContainerStyleProperty, "SettingsPageItem");
        AutomationProperties.SetName(_sections, L("Add Cloud Account"));
        _sections.ItemsSource = SectionGlyphs
            .Select(s => new PageListItem(s.Section, s.Glyph, s.Section.Title(), s.Section.Providers().Count.ToString(Localization.Culture)))
            .ToList();
        _sections.SelectionChanged += (_, _) => ShowSelectedSection();

        // The section a form or a search came from is a click away as well.
        _sections.PreviewMouseLeftButtonUp += (_, e) =>
        {
            if (_mode is not null && ItemsControl.ContainerFromElement(_sections, (DependencyObject)e.OriginalSource) is ListBoxItem { IsSelected: true })
            {
                ShowSelectedSection();
            }
        };

        var stack = new StackPanel { Children = { title, search, _sections } };
        var side = new Border { Width = 220, BorderThickness = new Thickness(0, 0, 1, 0), Padding = new Thickness(10, 18, 10, 10), Child = stack };
        side.SetResourceReference(Border.BackgroundProperty, "LayoutSidebarBrush");
        side.SetResourceReference(Border.BorderBrushProperty, "LayoutLineBrush");
        return side;
    }

    private void ShowSelectedSection()
    {
        if (!_updating && _sections.SelectedItem is PageListItem { Key: ProviderSection section })
        {
            ShowSection(section);
        }
    }

    internal void ShowSection(ProviderSection section)
    {
        LeaveForm();
        SelectSection(section);
        ShowProviders(section.Title(), section.Providers(), describe: section != ProviderSection.CloudStorage);
    }

    private void ShowMatches(string text)
    {
        LeaveForm();
        _updating = true;
        _sections.SelectedItem = null;
        _updating = false;
        var found = ProviderCatalog.Matching(text);
        if (found.Count > 0)
        {
            ShowProviders(L("Search"), found, describe: false);
            return;
        }

        var none = SettingsKit.Muted(L("No service matches “{0}”. Many others can be connected with WebDAV, SFTP or S3.", text.Trim()), 13);
        none.TextWrapping = TextWrapping.Wrap;
        none.TextAlignment = TextAlignment.Center;
        none.MaxWidth = 420;
        none.Margin = new Thickness(24, 180, 24, 24);
        Show(none);
    }

    /// <summary>Marks the section in the list and ends a search, without reacting to either.</summary>
    private void SelectSection(ProviderSection section)
    {
        _section = section;
        _updating = true;
        _sections.SelectedItem = _sections.Items.Cast<PageListItem>().FirstOrDefault(i => section.Equals(i.Key));
        _search.Text = string.Empty;
        _updating = false;
    }

    private void Show(UIElement content)
    {
        _host.Content = content;
        _scroller.ScrollToTop();
        UpdateFooter();
    }

    // MARK: - Services

    private const double TileMinWidth = 104;
    private const double TileSpacing = 10;
    private const double CardSpacing = 12;

    /// <summary>
    /// The services as tiles, as many beside each other as fit; or, for a section with few of
    /// them, two columns of cards that say what each one is.
    /// </summary>
    private void ShowProviders(string title, IReadOnlyList<CloudProviderType> types, bool describe)
    {
        var heading = new TextBlock { Text = title, FontSize = 20, FontWeight = FontWeights.Bold, Margin = new Thickness(0, 0, 0, 16) };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);

        var connected = _services.Accounts.Accounts.Select(a => a.ProviderType).ToHashSet();
        var spacing = describe ? CardSpacing : TileSpacing;
        var grid = new UniformGrid { Columns = describe ? 2 : 6, Margin = new Thickness(-spacing / 2), HorizontalAlignment = HorizontalAlignment.Stretch };
        foreach (var type in types)
        {
            var tile = ProviderButton(type, describe ? Card(type) : Tile(type), connected.Contains(type));
            tile.Margin = new Thickness(spacing / 2);
            grid.Children.Add(tile);
        }

        if (!describe)
        {
            grid.SizeChanged += (_, e) => grid.Columns = Math.Max(1, (int)(e.NewSize.Width / (TileMinWidth + TileSpacing)));
        }

        Show(new StackPanel { Margin = new Thickness(24, 18, 24, 20), Children = { heading, grid } });
    }

    private Button ProviderButton(CloudProviderType type, FrameworkElement content, bool isConnected)
    {
        var layers = new Grid { Children = { content } };
        var button = new Button { Content = layers };
        button.SetResourceReference(StyleProperty, "ProviderTile");
        if (ThemeBrushes.IsDark)
        {
            button.SetResourceReference(BackgroundProperty, "LayoutSidebarBrush");
        }

        AutomationProperties.SetName(button, type.LocalizedName());
        if (type.Summary() is { } summary)
        {
            AutomationProperties.SetHelpText(button, summary);
        }

        if (isConnected)
        {
            // One account doesn't rule out another with the same service.
            var check = SettingsKit.Glyph(Glyphs.CheckMark, 9);
            check.HorizontalAlignment = HorizontalAlignment.Center;
            check.SetResourceReference(TextBlock.ForegroundProperty, "LayoutPanelBrush");
            var badge = new Border { Width = 16, Height = 16, CornerRadius = new CornerRadius(8), Margin = new Thickness(0, 7, 7, 0), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Child = check };
            badge.SetResourceReference(Border.BackgroundProperty, "LayoutGoodBrush");
            layers.Children.Add(badge);
            button.ToolTip = L("Connected");
            AutomationProperties.SetItemStatus(button, L("Connected"));
        }

        button.Click += (_, _) => ShowForm(type);
        return button;
    }

    /// <summary>The logo, and the name on up to two lines below: every tile the same size.</summary>
    private static Grid Tile(CloudProviderType type)
    {
        var label = RemarkedLabel.Of(type.LocalizedName());
        var name = new TextBlock
        {
            Text = label.Name,
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxHeight = 35,
        };
        var text = new StackPanel { Margin = new Thickness(0, 9, 0, 0), Children = { name } };
        if (label.Remark is { } remark)
        {
            var below = SettingsKit.Muted(remark, 11);
            below.TextAlignment = TextAlignment.Center;
            below.TextTrimming = TextTrimming.CharacterEllipsis;
            below.ToolTip = remark;
            text.Children.Add(below);
        }

        return new Grid { Height = 98, Children = { new StackPanel { Margin = new Thickness(3, 14, 3, 0), Children = { Logo(type, 38, 78), text } } } };
    }

    /// <summary>The logo, and beside it the name and what the service is.</summary>
    private static DockPanel Card(CloudProviderType type)
    {
        var logo = Logo(type, 48, 78);
        logo.Margin = new Thickness(0, 0, 14, 0);
        DockPanel.SetDock(logo, Dock.Left);
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { new TextBlock { Text = type.LocalizedName(), FontSize = 13, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap } } };
        if (type.Summary() is { } summary)
        {
            var sentence = SettingsKit.Muted(summary);
            sentence.TextWrapping = TextWrapping.Wrap;
            sentence.Margin = new Thickness(0, 3, 0, 0);
            text.Children.Add(sentence);
        }

        return new DockPanel { MinHeight = 90, Margin = new Thickness(16, 0, 16, 0), Children = { logo, text } };
    }

    /// <summary>Logos with black or dark blue lettering, or a white background of their own. In dark mode they stand on a light plate.</summary>
    private static readonly HashSet<CloudProviderType> NeedsLightPlate =
    [
        CloudProviderType.Filen, CloudProviderType.GmxCloud, CloudProviderType.Internxt, CloudProviderType.Jottacloud,
        CloudProviderType.PCloud, CloudProviderType.SynologyC2, CloudProviderType.Ftp, CloudProviderType.Sftp,
        CloudProviderType.WebDav, CloudProviderType.S3Compatible, CloudProviderType.GitHub, CloudProviderType.GoPro,
    ];

    private static FrameworkElement Logo(CloudProviderType type, double height, double width)
    {
        FrameworkElement logo;
        if (ThemeBrushes.IsDark && NeedsLightPlate.Contains(type) && IconCache.LogoTile(type, height - 8, width - 14) is { } dark)
        {
            logo = new Border { Background = Brushes.White, CornerRadius = new CornerRadius(8), Padding = new Thickness(7, 0, 7, 0), HorizontalAlignment = HorizontalAlignment.Center, Child = dark };
        }
        else if (IconCache.LogoTile(type, height, width) is { } image)
        {
            logo = image;
        }
        else
        {
            var glyph = SettingsKit.Glyph(Glyphs.Cloud, height * 0.7);
            glyph.HorizontalAlignment = HorizontalAlignment.Center;
            logo = glyph;
        }

        return new Grid { Width = width, Height = height, Children = { logo } };
    }

    // MARK: - Sign-in form

    internal void ShowForm(CloudProviderType type)
    {
        LeaveForm();
        try
        {
            _provider = _services.Accounts.CreateProvider(type, _editingId ?? Guid.NewGuid());
        }
        catch (NotSupportedException)
        {
            MessageDialog.Error(this, Title, L("This account type isn't available in this version."));
            return;
        }
        catch (Exception e)
        {
            // The account's stored settings couldn't be read back.
            MessageDialog.Error(this, Title, e.Message);
            return;
        }

        if (IsAdding)
        {
            SelectSection(type.Section());
        }

        var spec = _provider.ConnectSpec;
        var prefill = _editingId is { } editingId ? EditPrefill(editingId, _provider) : _services.Accounts.NewAccountPrefill(type, _provider);
        _mode = prefill.TryGetValue(ConnectSpec.ModeKey, out var modeId) && spec.Modes.FirstOrDefault(m => m.Id == modeId) is { } saved
            ? saved
            : spec.Modes[0];
        BuildForm(type, spec, prefill);
    }

    /// <summary>Forgets the form on screen; nothing typed for one service is kept for the next.</summary>
    private void LeaveForm()
    {
        _provider?.Dispose();
        _provider = null;
        _mode = null;
        _readers.Clear();
        _addressBox = null;
        _status = _error = null;
        _fields = null;
    }

    /// <summary>
    /// What the form for an existing account starts with: the saved details, or what the
    /// account kept of them when they can't be read any more; reconnecting adds the saved
    /// password, so that a sign-in that only needs trying again takes one click.
    /// </summary>
    private IReadOnlyDictionary<string, string> EditPrefill(Guid accountId, CloudProvider provider)
    {
        var values = new Dictionary<string, string>(provider.GetEditableConnectValues(), StringComparer.Ordinal);
        if (values.Count == 0 && _services.Accounts.Find(accountId)?.Connection is { } kept)
        {
            foreach (var (key, value) in kept)
            {
                values[key] = value;
            }
        }

        if (_reconnecting)
        {
            foreach (var (key, value) in provider.GetSavedSecretValues())
            {
                values[key] = value;
            }
        }

        return values;
    }

    private void BuildForm(CloudProviderType type, ConnectSpec spec, IReadOnlyDictionary<string, string> prefill)
    {
        var root = new StackPanel { MaxWidth = 560, Margin = new Thickness(24, 28, 24, 24) };
        root.Children.Add(Logo(type, 56, 110));
        var heading = new TextBlock
        {
            Text = _reconnecting && _services.Accounts.Find(_editingId!.Value) is { } account
                ? L("Reconnect {0}", account.DisplayName)
                : L("Sign in to {0}", type.LocalizedName()),
            FontSize = 20,
            FontWeight = FontWeights.Bold,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            Margin = new Thickness(0, 14, 0, 0),
        };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        root.Children.Add(heading);

        // Everything that must not change while a sign-in runs.
        _fields = new StackPanel();
        root.Children.Add(_fields);
        if (_reconnecting)
        {
            _fields.Children.Add(Note(L("FileFluss can no longer sign in to this account. Sign in again below — your folders, sync rules and favorites stay as they are.")));
        }

        if (spec.Modes.Count > 1)
        {
            var switcher = new SegmentedSwitch { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 16, 0, 0) };
            switcher.SetOptions([.. spec.Modes.Select(m => L(m.Title))]);
            switcher.Selected = spec.Modes.ToList().IndexOf(_mode!);
            switcher.Chosen += (_, _) =>
            {
                var current = CurrentValues().AsDictionary();
                _mode = spec.Modes[switcher.Selected];
                BuildForm(type, spec, current);
            };
            _fields.Children.Add(switcher);
        }

        _readers.Clear();
        _addressBox = null;
        BuildFields(_fields, _mode!.Fields, prefill);

        _status = Note(string.Empty);
        _status.Visibility = Visibility.Collapsed;
        _error = Note(string.Empty);
        _error.SetResourceReference(TextBlock.ForegroundProperty, "LayoutDangerBrush");
        _error.Visibility = Visibility.Collapsed;
        root.Children.Add(_status);
        root.Children.Add(_error);

        Show(root);
        Dispatcher.BeginInvoke(() => FirstInput(root)?.Focus(), System.Windows.Threading.DispatcherPriority.Input);
    }

    /// <summary>What to do, centred above the fields.</summary>
    private static TextBlock Note(string text)
    {
        var note = SettingsKit.Muted(text, 13);
        note.TextWrapping = TextWrapping.Wrap;
        note.TextAlignment = TextAlignment.Center;
        note.MaxWidth = 480;
        note.Margin = new Thickness(0, 14, 0, 0);
        return note;
    }

    /// <summary>
    /// The inputs as the rows of one card. What the provider explains before the first of them
    /// stands above the card, the rest below it, along with the remarks on single fields.
    /// </summary>
    private void BuildFields(StackPanel form, IReadOnlyList<ConnectField> fields, IReadOnlyDictionary<string, string> prefill)
    {
        var rows = new List<FrameworkElement>();
        var below = new List<FrameworkElement>();
        foreach (var field in fields)
        {
            if (field.HasValue)
            {
                rows.Add(BuildRow(field, prefill, below));
                if (field.Help is { } help && field.Kind != ConnectFieldKind.Checkbox)
                {
                    below.Add(SettingsKit.Caption(L(help)));
                }
            }
            else if (rows.Count == 0)
            {
                form.Children.Add(Text(field, isAbove: true));
            }
            else
            {
                below.Add(Text(field, isAbove: false));
            }
        }

        if (rows.Count > 0)
        {
            var card = SettingsKit.Card(rows);
            card.Margin = new Thickness(0, 16, 0, 4);
            form.Children.Add(card);
        }

        foreach (var element in below)
        {
            form.Children.Add(element);
        }
    }

    /// <summary>A line of the form without a value: an explanation, a warning or a link.</summary>
    private static TextBlock Text(ConnectField field, bool isAbove)
    {
        var block = isAbove ? Note(L(field.Label)) : SettingsKit.Caption(L(field.Label));
        switch (field.Kind)
        {
            case ConnectFieldKind.Warning:
                block.SetResourceReference(TextBlock.ForegroundProperty, "LayoutWarningBrush");
                break;
            case ConnectFieldKind.Link:
                var link = new Hyperlink(new Run(block.Text));
                link.SetResourceReference(TextElement.ForegroundProperty, "LayoutAccentBrush");
                link.Click += (_, _) => BrowserLauncher.Open(field.Url!);
                block.Text = string.Empty;
                block.Inlines.Add(link);
                break;
        }

        return block;
    }

    private static Control? FirstInput(DependencyObject root)
    {
        foreach (var child in LogicalTreeHelper.GetChildren(root).OfType<DependencyObject>())
        {
            if (child is TextBox or PasswordBox)
            {
                return (Control)child;
            }

            if (FirstInput(child) is { } found)
            {
                return found;
            }
        }

        return null;
    }

    /// <summary>A field of the form: its name, and the input beside it. Adds what belongs to it below the card to <paramref name="below"/>.</summary>
    private Border BuildRow(ConnectField field, IReadOnlyDictionary<string, string> prefill, List<FrameworkElement> below)
    {
        var initial = prefill.GetValueOrDefault(field.Key) ?? field.DefaultValue ?? string.Empty;
        var label = RemarkedLabel.Of(L(field.Label));

        // "Server URL (e.g. https://…)": what stands in brackets is shown in the empty field.
        var placeholder = field.Placeholder is null ? default : RemarkedLabel.Of(L(field.Placeholder));
        var remark = placeholder.Remark
            ?? (placeholder.Name == label.Name ? null : placeholder.Name)
            ?? label.Remark
            ?? (field.Required ? null : L("(optional)").Trim('(', ')', '（', '）'));

        FrameworkElement input;
        switch (field.Kind)
        {
            case ConnectFieldKind.Checkbox:
                return BuildToggle(field, label.Name, initial, followsAddress: field.DefaultFollowsAddress && !prefill.ContainsKey(field.Key));
            case ConnectFieldKind.Password:
                var password = new PasswordBox { Password = initial };
                password.PasswordChanged += (_, _) => UpdateConnectEnabled();
                _readers[field.Key] = () => password.Password;
                input = WithPlaceholder(password, remark);
                AutomationProperties.SetName(password, label.Name);
                break;
            case ConnectFieldKind.Choice:
                var combo = new ComboBox { IsEditable = field.AllowsCustomValue, DisplayMemberPath = "Label", SelectedValuePath = "Value", ItemsSource = field.Choices.Select(c => new ConnectChoice(c.Value, L(c.Label))).ToList() };
                if (field.AllowsCustomValue)
                {
                    combo.Text = initial;
                }

                combo.SelectedValue = initial;
                combo.SelectionChanged += (_, _) => UpdateConnectEnabled();
                combo.AddHandler(TextBoxBase.TextChangedEvent, new TextChangedEventHandler((_, _) => UpdateConnectEnabled()));
                _readers[field.Key] = () => combo.SelectedValue as string ?? (field.AllowsCustomValue ? combo.Text : string.Empty);
                combo.ToolTip = field.Placeholder is null ? null : L(field.Placeholder);
                AutomationProperties.SetName(combo, label.Name);
                input = combo;
                break;
            case ConnectFieldKind.FileContents:
                input = BuildFileChooser(field, initial);
                break;
            default:
                var text = new TextBox { Text = initial, ToolTip = remark };
                text.TextChanged += (_, _) => UpdateConnectEnabled();
                _readers[field.Key] = () => text.Text;
                AutomationProperties.SetName(text, label.Name);
                input = WithPlaceholder(text, remark);
                if (field.Kind == ConnectFieldKind.Url)
                {
                    _addressBox ??= text;
                    below.Add(PlainHttpWarning(text));
                }

                break;
        }

        var name = new TextBlock { Text = label.Name, FontSize = 13, Width = 176, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 16, 0) };
        input.VerticalAlignment = VerticalAlignment.Center;
        DockPanel.SetDock(name, Dock.Left);
        return SettingsKit.Row(new DockPanel { Children = { name, input } });
    }

    private Border BuildToggle(ConnectField field, string name, string initial, bool followsAddress)
    {
        var check = new CheckBox { IsChecked = bool.TryParse(initial, out var on) && on };
        _readers[field.Key] = () => (check.IsChecked == true).ToString();
        if (followsAddress && _addressBox is { } address)
        {
            // On a new account the switch follows the address — on for a NAS on the local
            // network, off for a public name — until the user decides for themselves.
            var decided = false;
            var following = false;
            void Changed()
            {
                decided |= !following;
            }

            void Follow()
            {
                if (!decided)
                {
                    following = true;
                    check.IsChecked = CredentialScope.IsLocalAddress(address.Text);
                    following = false;
                }
            }

            check.Checked += (_, _) => Changed();
            check.Unchecked += (_, _) => Changed();
            address.TextChanged += (_, _) => Follow();
            Follow();
        }

        var row = SettingsKit.Toggle(name, check);
        row.ToolTip = field.Help is null ? null : L(field.Help);
        return row;
    }

    /// <summary>"Choose File…" and the name of the chosen one; the value is what the file contains.</summary>
    private DockPanel BuildFileChooser(ConnectField field, string initial)
    {
        var name = SettingsKit.Muted(string.IsNullOrEmpty(initial) ? L("No file chosen") : L("Saved private key"));
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        name.VerticalAlignment = VerticalAlignment.Center;
        var contents = initial;
        _readers[field.Key] = () => contents;
        var choose = SettingsKit.Button(L("Choose File…"), () =>
        {
            var dialog = new OpenFileDialog { Filter = field.FileFilter ?? L("All files") + "|*.*" };
            var ssh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh");
            if (Directory.Exists(ssh))
            {
                dialog.InitialDirectory = ssh;
            }

            if (dialog.ShowDialog(this) == true)
            {
                try
                {
                    contents = File.ReadAllText(dialog.FileName);
                    name.Text = Path.GetFileName(dialog.FileName);
                    UpdateConnectEnabled();
                }
                catch (IOException e)
                {
                    ShowError(L("Could not read key file: {0}", e.Message));
                }
            }
        });
        choose.Margin = new Thickness(0, 0, 10, 0);
        DockPanel.SetDock(choose, Dock.Left);
        return new DockPanel { Children = { choose, name } };
    }

    /// <summary>
    /// macOS 1.6: a password sent to a plain-HTTP address beyond the local network crosses it
    /// unencrypted, and nothing said so.
    /// </summary>
    private static TextBlock PlainHttpWarning(TextBox address)
    {
        var warning = SettingsKit.Caption("⚠ " + L("This address uses plain HTTP, so your password would cross the network unencrypted. Use https:// unless you trust every network in between."));
        warning.SetResourceReference(TextBlock.ForegroundProperty, "LayoutWarningBrush");
        AutomationProperties.SetAutomationId(warning, "PlainHttpWarning");
        void Update() => warning.Visibility = CredentialScope.ExposesPassword(address.Text) ? Visibility.Visible : Visibility.Collapsed;
        address.TextChanged += (_, _) => Update();
        Update();
        return warning;
    }

    /// <summary>A text or password field with a hint in it for as long as it is empty.</summary>
    private static Grid WithPlaceholder(Control field, string? hint, double inset = 12)
    {
        var layers = new Grid { Children = { field } };
        if (hint is null)
        {
            return layers;
        }

        var placeholder = SettingsKit.Muted(hint, 13);
        placeholder.Opacity = 0.75;
        placeholder.IsHitTestVisible = false;
        placeholder.VerticalAlignment = VerticalAlignment.Center;
        placeholder.TextTrimming = TextTrimming.CharacterEllipsis;
        placeholder.Margin = new Thickness(inset, 0, 8, 0);
        AutomationProperties.SetHelpText(field, hint);
        void Update() => placeholder.Visibility = field is TextBox { Text.Length: 0 } or PasswordBox { SecurePassword.Length: 0 } ? Visibility.Visible : Visibility.Collapsed;
        switch (field)
        {
            case TextBox text:
                text.TextChanged += (_, _) => Update();
                break;
            case PasswordBox password:
                password.PasswordChanged += (_, _) => Update();
                break;
        }

        Update();
        layers.Children.Add(placeholder);
        return layers;
    }

    // MARK: - Buttons

    /// <summary>
    /// Back at the left, the window's buttons at the right; while a sign-in runs, only what stops
    /// it. As on macOS: editing a browser sign-in has nothing to save, so the button runs the
    /// flow again and says Re-authorize; a form opened to reconnect an account says Reconnect.
    /// </summary>
    private void UpdateFooter()
    {
        _footer.Children.Clear();
        _connect = null;
        var busy = _connecting is not null;
        var hasForm = _mode is not null;
        if (IsAdding && hasForm)
        {
            var back = SettingsKit.Button(L("Back"), () => ShowSection(_section), glyph: Glyphs.Back);
            back.IsEnabled = !busy;
            _footer.Children.Add(back);
        }

        var end = new List<UIElement>();
        if (busy)
        {
            end.Add(new ProgressBar { IsIndeterminate = true, Width = 90, Height = 3, VerticalAlignment = VerticalAlignment.Center });
            var stop = SettingsKit.Button(L("Cancel Sign-In"), CancelSignIn, SettingsKit.ButtonLook.Destructive);
            stop.IsEnabled = !_connecting!.IsCancellationRequested;
            end.Add(stop);
        }
        else
        {
            end.Add(SettingsKit.Button(L("Cancel"), Close));
            if (hasForm)
            {
                var primary = IsAdding ? L("Connect")
                    : _mode!.OpensBrowser ? L("Re-authorize")
                    : _reconnecting ? L("Reconnect")
                    : L("Save");
                _connect = SettingsKit.Button(primary, () => { }, SettingsKit.ButtonLook.Prominent);
                _connect.IsDefault = true;
                _connect.Click += async (_, _) => await ConnectAsync();
                end.Add(_connect);
            }
        }

        var buttons = SettingsKit.Buttons(end);
        DockPanel.SetDock(buttons, Dock.Right);
        _footer.Children.Add(buttons);
        UpdateConnectEnabled();
    }

    private void CancelSignIn()
    {
        _connecting?.Cancel();

        // A sign-in that stopped at once has the form's buttons back already.
        if (_connecting is not null)
        {
            UpdateFooter();
        }
    }

    private ConnectValues CurrentValues()
        => new(_mode?.Id ?? "default", _readers.ToDictionary(r => r.Key, r => r.Value()));

    private void UpdateConnectEnabled()
    {
        if (_connect is null || _mode is null)
        {
            return;
        }

        var values = CurrentValues();
        var missing = _mode.Fields.Any(f => f.Required && f.HasValue && f.Kind != ConnectFieldKind.Checkbox &&
                                            string.IsNullOrWhiteSpace(values.Get(f.Key)));
        _connect.IsEnabled = !missing && _connecting is null;
    }

    private async Task ConnectAsync()
    {
        // A second click (or Enter) while signing in must not start a second sign-in.
        if (_provider is null || _mode is null || _connecting is not null || _closed)
        {
            return;
        }

        ShowError(null);
        var connecting = _connecting = new CancellationTokenSource();
        SetBusy(true);
        if (_mode.OpensBrowser)
        {
            ShowStatus(L("Waiting for sign-in in browser…"));
        }

        var provider = _provider;
        try
        {
            var values = CurrentValues();
            var result = await provider.ConnectAsync(values, this, connecting.Token);

            // Closed (or cancelled) while the sign-in finished anyway: the dialog has already
            // disposed this provider and nobody is waiting for the account any more.
            if (_closed || connecting.IsCancellationRequested)
            {
                // A new account's sign-in was already stored under its fresh id; nothing will
                // ever refer to it, so it goes now. An edited account's is still in use.
                if (_editingId is null)
                {
                    try
                    {
                        await provider.DisconnectAsync();
                    }
                    catch (Exception e)
                    {
                        SupportLogger.Shared.Log($"Discarding the sign-in of an account not added: {e.GetType().Name}", "Accounts", LogLevel.Notice);
                    }
                }

                ShowStatus(null);
                RenewProvider(provider);
                return;
            }

            _provider = null;
            if (_editingId is { } id)
            {
                if (!_services.Accounts.Update(id, provider, result))
                {
                    // Removed while its form was open.
                    provider.Dispose();
                    Close();
                    return;
                }
            }
            else
            {
                _services.Accounts.Add(provider, result);
            }

            DialogResult = true;
        }
        catch (Exception e) when (e is OperationCanceledException or CloudProviderException { Kind: CloudErrorKind.Cancelled } || connecting.IsCancellationRequested)
        {
            // Cancelled here, or the user closed the browser flow (e.g. the Google folder
            // picker): stay on the form quietly, whatever the sign-in broke off with.
            ShowStatus(null);
            RenewProvider(provider);
        }
        catch (Exception e)
        {
            ShowStatus(null);
            ShowError(e.Message);
            RenewProvider(provider);
        }
        finally
        {
            _connecting = null;
            if (!_closed)
            {
                SetBusy(false);
            }
        }
    }

    /// <summary>A failed sign-in can leave the provider half-configured; the next try starts fresh.</summary>
    private void RenewProvider(CloudProvider failed)
    {
        if (_closed || !ReferenceEquals(_provider, failed))
        {
            return;
        }

        failed.Dispose();
        _provider = null;
        try
        {
            _provider = _services.Accounts.CreateProvider(failed.ProviderType, _editingId ?? Guid.NewGuid());
        }
        catch (Exception e)
        {
            ShowError(e.Message);
        }
    }

    /// <summary>While a sign-in runs, what it uses stays as it is: the form, and the way to another service.</summary>
    private void SetBusy(bool busy)
    {
        _sections.IsEnabled = _search.IsEnabled = !busy;
        if (_fields is not null)
        {
            _fields.IsEnabled = !busy;
        }

        UpdateFooter();
    }

    private void ShowError(string? message)
    {
        if (_error is null)
        {
            return;
        }

        _error.Text = message ?? string.Empty;
        _error.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    protected override void OnClosed(EventArgs e)
    {
        _closed = true;
        base.OnClosed(e);
        _provider?.Dispose();
        _provider = null;
    }

    private bool _closed;

    // MARK: - IConnectPrompt

    /// <summary>Called from the provider's thread too: queued, never waited for (a wait could deadlock a closing app).</summary>
    public void ShowStatus(string? message)
    {
        void Apply()
        {
            if (_status is null)
            {
                return;
            }

            _status.Text = message ?? string.Empty;
            _status.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
        }

        if (Dispatcher.CheckAccess())
        {
            Apply();
        }
        else if (!Dispatcher.HasShutdownStarted)
        {
            Dispatcher.BeginInvoke(Apply);
        }
    }

    public Task<string?> RequestCodeAsync(string title, string message, CancellationToken cancellationToken)
        => Dispatcher.InvokeAsync(() => MessageDialog.Prompt(this, title, message, string.Empty, L("Continue"))).Task;

    public Task<string?> RequestPasswordAsync(string title, string message, CancellationToken cancellationToken)
        => Dispatcher.InvokeAsync(() => MessageDialog.PromptSecret(this, title, message, L("Continue"))).Task;

    public Task<int?> ChooseAsync(string title, string message, IReadOnlyList<string> options, CancellationToken cancellationToken)
        => Dispatcher.InvokeAsync(() => ChoiceDialog.Ask(this, title, message, options)).Task;

    public Task<bool> ConfirmAsync(string title, string message, CancellationToken cancellationToken)
        => Dispatcher.InvokeAsync(() => MessageDialog.Confirm(this, title, message, L("Continue"), icon: DialogIcon.Question)).Task;

    public Task<string?> SignInOnWebPageAsync(WebSignInRequest request, CancellationToken cancellationToken)
        => Dispatcher.InvokeAsync(() => WebSignInWindow.ShowAsync(_closed ? null : this, request, cancellationToken)).Task.Unwrap();

    public async Task ShowImageAsync(byte[] png, string caption, Task until, CancellationToken cancellationToken)
    {
        Window? window = null;
        await Dispatcher.InvokeAsync(() =>
        {
            var image = new BitmapImage();
            image.BeginInit();
            image.StreamSource = new MemoryStream(png);
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.EndInit();
            window = new Window
            {
                // A closed dialog can't own a window (WPF throws).
                Owner = _closed ? null : this,
                Title = Title,
                SizeToContent = SizeToContent.WidthAndHeight,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                Content = new StackPanel
                {
                    Margin = new Thickness(24),
                    Children =
                    {
                        new Image { Source = image, Width = 240, Height = 240 },
                        new TextBlock { Text = caption, TextWrapping = TextWrapping.Wrap, MaxWidth = 280, Margin = new Thickness(0, 12, 0, 0), TextAlignment = TextAlignment.Center },
                    },
                },
            };
            window.Show();
        });
        try
        {
            await until.WaitAsync(cancellationToken);
        }
        finally
        {
            await Dispatcher.InvokeAsync(() => window?.Close());
        }
    }
}
