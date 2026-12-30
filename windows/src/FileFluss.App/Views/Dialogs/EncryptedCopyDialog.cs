// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using FileFluss.App.Services;
using FileFluss.Core.Cryptomator;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Dialogs;

/// <summary>
/// "Copy Encrypted…" — the macOS <c>EncryptedCopySheet</c> (also the Sync window's vault chooser). Finds the vault in the folder the
/// items were dropped on (the folder itself, or one inside it), unlocks it, or creates one;
/// the answer is the unlocked vault to copy into. A vault whose password is kept opens
/// without asking.
/// </summary>
public sealed class EncryptedCopyDialog : Window
{
    /// <summary>What the vault is wanted for (macOS <c>VaultChooserSheet.Purpose</c>).</summary>
    public enum Purpose
    {
        /// <summary>Items dropped with "Copy Encrypted…".</summary>
        Copy,

        /// <summary>The destination of a sync, from the Sync window's option.</summary>
        Sync,

        /// <summary>A sync side that is a locked vault: only unlocking it.</summary>
        Unlock,
    }

    private const int MinimumPasswordLength = 8;
    private const string CryptomatorDownloads = "https://cryptomator.org/downloads/";

    private enum Phase
    {
        Searching,
        Unlock,
        Create,
        Failed,
    }

    private readonly CryptomatorVaultSessions _sessions;
    private readonly Guid _accountId;
    private readonly string _folderPath;
    private readonly string _folderName;
    private readonly Purpose _purpose;

    private readonly StackPanel _body = new();
    private readonly TextBlock _error = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 10, 0, 0), Visibility = Visibility.Collapsed };
    private readonly Button _switch = new() { MinWidth = 96, Visibility = Visibility.Collapsed };
    private readonly Button _confirm = new() { IsDefault = true, MinWidth = 96, Margin = new Thickness(8, 0, 0, 0) };
    private readonly Button _cancel = new() { Content = L("Cancel"), IsCancel = true, MinWidth = 96, Margin = new Thickness(8, 0, 0, 0) };
    private readonly ProgressBar _working = new() { IsIndeterminate = true, Width = 60, Height = 4, Margin = new Thickness(0, 0, 8, 0), Visibility = Visibility.Collapsed };

    private readonly ComboBox _vaultPicker = new() { MinWidth = 220 };
    private readonly PasswordBox _password = new();
    private readonly PasswordBox _repeated = new();
    private readonly TextBox _vaultName = new();
    private readonly CheckBox _remember = new() { Content = L("Remember password in Keychain"), Margin = new Thickness(0, 8, 0, 0) };

    private Phase _phase = Phase.Searching;
    private IReadOnlyList<string> _vaults = [];
    private bool _isWorking;

    private EncryptedCopyDialog(CryptomatorVaultSessions sessions, Guid accountId, string folderPath, string folderName, int itemCount, bool rememberPassword, Purpose purpose)
    {
        _sessions = sessions;
        _accountId = accountId;
        _folderPath = folderPath;
        _folderName = folderName;
        _purpose = purpose;

        var heading = purpose switch
        {
            Purpose.Sync => L("Encrypt with Cryptomator"),
            Purpose.Unlock => L("\"{0}\" is a Cryptomator vault.", folderName),
            _ => L("Copy Encrypted"),
        };
        var explanation = purpose switch
        {
            Purpose.Sync => L("The sync puts the files into a Cryptomator vault, encrypted before they are uploaded. Only someone with the vault's password can open them."),
            Purpose.Unlock => L("Enter its password to see and change the files in it. They stay encrypted in the cloud."),
            _ => itemCount == 1
                ? L("The item is encrypted with Cryptomator before it is uploaded. Only someone with the vault's password can open it.")
                : L("{0} items are encrypted with Cryptomator before they are uploaded. Only someone with the vault's password can open them.", itemCount),
        };

        Title = purpose == Purpose.Unlock ? L("Unlock") : heading;
        Width = 480;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        _error.Foreground = new System.Windows.Media.SolidColorBrush(System.Windows.Media.Color.FromRgb(0xC4, 0x2B, 0x1C));
        _remember.IsChecked = rememberPassword;
        _vaultName.Text = L("Vault");
        if (TryFindResource("AccentButtonStyle") is Style accent)
        {
            _confirm.Style = accent;
        }

        _confirm.Click += (_, _) => ConfirmAsync().Forget("copying encrypted");
        _switch.Click += (_, _) =>
        {
            _error.Visibility = Visibility.Collapsed;
            Show(_phase == Phase.Unlock ? Phase.Create : Phase.Unlock);
        };
        _vaultPicker.SelectionChanged += (_, _) => Show(Phase.Unlock);
        _password.PasswordChanged += (_, _) => UpdateConfirm();
        _repeated.PasswordChanged += (_, _) => UpdateConfirm();
        _vaultName.TextChanged += (_, _) => UpdateConfirm();

        var footer = new DockPanel { Margin = new Thickness(0, 18, 0, 0), LastChildFill = false };
        DockPanel.SetDock(_switch, Dock.Left);
        footer.Children.Add(_switch);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(_working);
        buttons.Children.Add(_cancel);
        buttons.Children.Add(_confirm);
        DockPanel.SetDock(buttons, Dock.Right);
        footer.Children.Add(buttons);

        _working.VerticalAlignment = VerticalAlignment.Center;
        Content = new StackPanel
        {
            Margin = new Thickness(24, 20, 24, 20),
            Children =
            {
                new TextBlock { Text = "\U0001F512 " + heading, FontSize = 18, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap },
                Secondary(explanation),
                _body,
                _error,
                footer,
            },
        };

        Show(Phase.Searching);
        Loaded += (_, _) => FindVaultsAsync().Forget("looking for a vault");
    }

    /// <summary>The unlocked vault to copy into, or null when cancelled.</summary>
    public KnownVault? Vault { get; private set; }

    public bool RememberPassword => _remember.IsChecked == true;

    public static (KnownVault Vault, bool RememberPassword)? Ask(Window? owner, CryptomatorVaultSessions sessions, Guid accountId, string folderPath, string folderName, int itemCount, bool rememberPassword, Purpose purpose = Purpose.Copy)
    {
        var dialog = new EncryptedCopyDialog(sessions, accountId, folderPath, folderName, itemCount, rememberPassword, purpose) { Owner = MessageDialog.OwnerOrMain(owner) };
        var shown = dialog.ShowDialog() == true;
        return shown && dialog.Vault is { } vault ? (vault, dialog.RememberPassword) : null;
    }

    // MARK: - Phases

    private string SelectedVault => _vaultPicker.SelectedItem is ComboBoxItem { Tag: string path } ? path : _vaults.FirstOrDefault() ?? string.Empty;

    private KnownVault? OpenVault => _sessions.Find(_accountId, SelectedVault) is { } vault && _sessions.IsUnlocked(vault) ? vault : null;

    private void Show(Phase phase)
    {
        _phase = phase;
        _body.Children.Clear();
        switch (phase)
        {
            case Phase.Searching:
                _body.Children.Add(new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Margin = new Thickness(0, 14, 0, 0),
                    Children =
                    {
                        new ProgressBar { IsIndeterminate = true, Width = 40, Height = 4, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) },
                        new TextBlock { Text = L("Looking for a vault in \"{0}\"…", _folderName) },
                    },
                });
                break;
            case Phase.Unlock:
                BuildUnlockForm();
                break;
            case Phase.Create:
                BuildCreateForm();
                break;
            case Phase.Failed:
                break;
        }

        _switch.Content = phase == Phase.Unlock ? L("New Vault…") : L("Use Existing Vault");
        _switch.Visibility = (phase == Phase.Unlock && _purpose != Purpose.Unlock && _sessions.CreationRefusal(_accountId) is null) || (phase == Phase.Create && _vaults.Count > 0) ? Visibility.Visible : Visibility.Collapsed;
        _confirm.Content = (_purpose, phase) switch
        {
            (Purpose.Copy, Phase.Create) => L("Create Vault and Copy"),
            (Purpose.Copy, _) => L("Copy"),
            (Purpose.Sync, Phase.Create) => L("Create Vault"),
            (Purpose.Sync, _) => L("Use Vault"),
            _ => L("Unlock"),
        };
        _confirm.Visibility = phase is Phase.Unlock or Phase.Create ? Visibility.Visible : Visibility.Collapsed;
        UpdateConfirm();
    }

    private void BuildUnlockForm()
    {
        var grid = FormGrid();
        if (_vaults.Count > 1)
        {
            AddRow(grid, L("Vault:"), _vaultPicker);
        }
        else
        {
            AddRow(grid, L("Vault:"), new TextBlock { Text = LastComponent(SelectedVault), VerticalAlignment = VerticalAlignment.Center });
        }

        if (OpenVault is not null)
        {
            AddRow(grid, L("Password:"), new TextBlock { Text = L("Unlocked"), VerticalAlignment = VerticalAlignment.Center });
            _body.Children.Add(grid);
        }
        else
        {
            AddRow(grid, L("Password:"), _password);
            _body.Children.Add(grid);
            _body.Children.Add(Detached(_remember));
            _password.Focus();
        }
    }

    private void BuildCreateForm()
    {
        if (_vaults.Count == 0)
        {
            _body.Children.Add(new TextBlock
            {
                Text = L("There is no vault in \"{0}\" yet. FileFluss creates one that Cryptomator can open.", _folderName),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 14, 0, 0),
            });
        }

        var grid = FormGrid();
        AddRow(grid, L("Vault name:"), _vaultName);
        AddRow(grid, L("Password:"), _password);
        AddRow(grid, L("Repeat password:"), _repeated);
        _body.Children.Add(grid);
        _body.Children.Add(Detached(_remember));
        _body.Children.Add(Secondary(L("If you forget this password, nobody can recover the files, not even with Cryptomator.")));

        // The vault is Cryptomator's own format: other devices open it there.
        var hint = Secondary(string.Empty);
        hint.Inlines.Clear();
        hint.Inlines.Add(new Run(L("To open the vault on other devices, use Cryptomator.") + " "));
        var link = new Hyperlink(new Run(L("Get Cryptomator"))) { NavigateUri = new Uri(CryptomatorDownloads) };
        link.RequestNavigate += (_, e) =>
        {
            Process.Start(new ProcessStartInfo(e.Uri.AbsoluteUri) { UseShellExecute = true })?.Dispose();
            e.Handled = true;
        };
        hint.Inlines.Add(link);
        _body.Children.Add(hint);
        _vaultName.Focus();
        _vaultName.SelectAll();
    }

    private void UpdateConfirm()
    {
        var name = _vaultName.Text.Trim();
        _confirm.IsEnabled = !_isWorking && _phase switch
        {
            Phase.Unlock => OpenVault is not null || _password.Password.Length > 0,
            Phase.Create => name.Length > 0 && name.IndexOfAny(['/', '\\']) < 0 && name is not "." and not ".."
                && _password.Password.Length >= MinimumPasswordLength && _password.Password == _repeated.Password,
            _ => false,
        };
    }

    // MARK: - Work

    private async Task FindVaultsAsync()
    {
        try
        {
            var found = await Task.Run(() => _sessions.VaultsInAsync(_accountId, _folderPath));
            // A vault whose password is kept opens without asking.
            if (found.Count == 1)
            {
                await _sessions.UnlockWithStoredPasswordAsync(_accountId, found[0]);
            }

            _vaults = found;
            _vaultPicker.Items.Clear();
            foreach (var path in found)
            {
                _vaultPicker.Items.Add(new ComboBoxItem { Content = LastComponent(path), Tag = path });
            }

            _vaultPicker.SelectedIndex = found.Count > 0 ? 0 : -1;
            if (_purpose == Purpose.Unlock && found.Count == 0)
            {
                Show(Phase.Failed);
                ShowError(L("This folder is not a Cryptomator vault."));
                return;
            }

            if (found.Count == 0 && _sessions.CreationRefusal(_accountId) is { } refusal)
            {
                Show(Phase.Failed);
                ShowError(refusal.Message);
                return;
            }

            Show(found.Count == 0 ? Phase.Create : Phase.Unlock);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            Show(Phase.Failed);
            ShowError(e.Message);
        }
    }

    private async Task ConfirmAsync()
    {
        if (!_confirm.IsEnabled)
        {
            return;
        }

        _error.Visibility = Visibility.Collapsed;
        SetWorking(true);
        var passphrase = _password.Password;
        var remember = RememberPassword;
        try
        {
            if (_phase == Phase.Create)
            {
                var name = _vaultName.Text.Trim();
                Vault = await _sessions.CreateAsync(_accountId, _folderPath, name, passphrase, remember);
            }
            else if (OpenVault is { } open)
            {
                Vault = open;
            }
            else
            {
                var path = SelectedVault;
                Vault = await _sessions.UnlockAsync(_accountId, path, passphrase, remember);
            }

            DialogResult = true;
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            SupportLogger.Shared.Log("Copy Encrypted: " + e.Message, "Cryptomator", LogLevel.Notice);
            SetWorking(false);
            ShowError(e.Message);
        }
    }

    private void SetWorking(bool working)
    {
        _isWorking = working;
        _working.Visibility = working ? Visibility.Visible : Visibility.Collapsed;
        _switch.IsEnabled = !working;
        UpdateConfirm();
    }

    private void ShowError(string message)
    {
        _error.Text = message;
        _error.Visibility = Visibility.Visible;
    }

    // MARK: - Layout

    private static string LastComponent(string path)
    {
        var name = path[(path.LastIndexOf('/') + 1)..];
        return name.Length == 0 ? path : name;
    }

    private static TextBlock Secondary(string text)
    {
        var block = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 0) };
        block.SetResourceReference(TextBlock.ForegroundProperty, SystemColors.GrayTextBrushKey);
        return block;
    }

    /// <summary>Controls are reused between the forms: each is taken off the one it was on first.</summary>
    private static T Detached<T>(T element)
        where T : FrameworkElement
    {
        switch (element.Parent)
        {
            case Panel panel:
                panel.Children.Remove(element);
                break;
            case ContentControl control:
                control.Content = null;
                break;
        }

        return element;
    }

    private static Grid FormGrid()
    {
        var grid = new Grid { Margin = new Thickness(0, 14, 0, 0) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        return grid;
    }

    private static void AddRow(Grid grid, string label, FrameworkElement control)
    {
        var row = grid.RowDefinitions.Count;
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var caption = new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 4, 12, 4) };
        Grid.SetRow(caption, row);
        grid.Children.Add(caption);
        Detached(control);
        control.Margin = new Thickness(0, 4, 0, 4);
        Grid.SetRow(control, row);
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
    }
}
