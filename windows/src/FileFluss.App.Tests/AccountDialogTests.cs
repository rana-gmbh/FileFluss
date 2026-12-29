// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using FileFluss.App.Tests.Support;
using FileFluss.App.Views.Accounts;
using FileFluss.App.Views.Settings;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Tests;

/// <summary>
/// The Add Cloud Account window, built but not shown: its forms are generated, so each service's
/// is made here once, with every way to sign in it has.
/// </summary>
public sealed class AccountDialogTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("FileFluss-account-dialog-").FullName;

    public static TheoryData<CloudProviderType> Services
        => new(Enum.GetValues<ProviderSection>().SelectMany(s => s.Providers()));

    public void Dispose()
    {
        try
        {
            Directory.Delete(_folder, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    [Theory]
    [MemberData(nameof(Services))]
    public void EveryFieldOfAServiceIsOnItsForm(CloudProviderType type) => Bench.OnSta(() =>
    {
        using var dialog = new OpenDialog(_folder);
        dialog.Window.ShowForm(type);
        using var provider = dialog.Services.Accounts.CreateProvider(type, Guid.NewGuid());
        var modes = provider.ConnectSpec.Modes;
        for (var i = 0; i < modes.Count; i++)
        {
            if (modes.Count > 1)
            {
                dialog.All<RadioButton>().ElementAt(i).IsChecked = true;
            }

            dialog.LayOut();
            var named = dialog.All<Control>().Select(AutomationProperties.GetName).ToHashSet();
            Assert.All(
                modes[i].Fields.Where(f => f.HasValue && f.Kind != ConnectFieldKind.FileContents),
                field => Assert.Contains(RemarkedLabel.Of(L(field.Label)).Name, named));
        }
    });

    [Theory]
    [InlineData(ProviderSection.CloudStorage)]
    [InlineData(ProviderSection.Nas)]
    [InlineData(ProviderSection.Protocols)]
    [InlineData(ProviderSection.CodeAndDevices)]
    public void ASectionShowsAButtonForEachOfItsServices(ProviderSection section) => Bench.OnSta(() =>
    {
        using var dialog = new OpenDialog(_folder);
        dialog.Window.ShowSection(section);
        dialog.LayOut();
        var buttons = dialog.All<Button>().Select(AutomationProperties.GetName).ToList();
        Assert.All(section.Providers(), type => Assert.Contains(type.LocalizedName(), buttons));
    });

    /// <summary>Connect waits for the required fields, and Back forgets what was typed.</summary>
    [Fact]
    public void ConnectNeedsTheRequiredFieldsAndBackForgetsThem() => Bench.OnSta(() =>
    {
        using var dialog = new OpenDialog(_folder);
        Button Connect() => dialog.All<Button>().Single(b => b.IsDefault);
        List<TextBox> Inputs() => [.. dialog.All<TextBox>().Where(t => AutomationProperties.GetName(t) != L("Find a service"))];

        dialog.Window.ShowForm(CloudProviderType.WebDav);
        Assert.False(Connect().IsEnabled);
        foreach (var input in Inputs())
        {
            input.Text = "https://dav.example.com";
        }

        foreach (var password in dialog.All<PasswordBox>())
        {
            password.Password = "secret";
        }

        Assert.True(Connect().IsEnabled);

        dialog.Window.ShowSection(ProviderSection.Protocols);
        Assert.DoesNotContain(dialog.All<Button>(), b => b.IsDefault);
        dialog.Window.ShowForm(CloudProviderType.WebDav);
        Assert.False(Connect().IsEnabled);
        Assert.All(Inputs(), input => Assert.DoesNotContain("example.com", input.Text));
    });

    [Fact]
    public void ASearchListsWhatMatchesInEverySection() => Bench.OnSta(() =>
    {
        using var dialog = new OpenDialog(_folder);
        dialog.Window.ShowSection(ProviderSection.CloudStorage);
        var search = dialog.All<TextBox>().Single();
        search.Text = "webdav";
        var found = dialog.All<Button>().Select(AutomationProperties.GetName).Where(n => n.Length > 0 && n != L("Cancel")).ToList();
        Assert.Equal(ProviderCatalog.Matching("webdav").Select(t => t.LocalizedName()), found);

        var sections = dialog.All<ListBox>().Single();
        Assert.Null(sections.SelectedItem);
        search.Text = string.Empty;
        Assert.Equal(ProviderSection.CloudStorage, Assert.IsType<PageListItem>(sections.SelectedItem).Key);
    });

    private sealed class OpenDialog : IDisposable
    {
        public OpenDialog(string folder)
        {
            Services = new AppServices(Directory.CreateDirectory(Path.Combine(folder, Guid.NewGuid().ToString("N"))).FullName);
            Window = new AccountDialog(Services, null);
        }

        public AppServices Services { get; }

        public AccountDialog Window { get; }

        public IEnumerable<T> All<T>()
            where T : DependencyObject
            => Below(Window).OfType<T>();

        /// <summary>Measures and arranges the window's content, as opening it would.</summary>
        public void LayOut()
        {
            var content = (FrameworkElement)Window.Content;
            content.Measure(new Size(980, 580));
            content.Arrange(new Rect(0, 0, 980, 580));
            content.UpdateLayout();
        }

        public void Dispose() => Window.Close();

        private static IEnumerable<DependencyObject> Below(DependencyObject parent)
            => LogicalTreeHelper.GetChildren(parent).OfType<DependencyObject>().SelectMany(child => Below(child).Prepend(child));
    }
}
