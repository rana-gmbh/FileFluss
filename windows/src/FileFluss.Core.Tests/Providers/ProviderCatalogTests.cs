// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Models;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Tests.Providers;

/// <summary>What the Add Cloud Account window lists (macOS <c>ProviderCatalogTests</c>).</summary>
[Collection("Localization")]
public sealed class ProviderCatalogTests : IDisposable
{
    public ProviderCatalogTests() => Localization.Use(AppLanguage.English);

    public void Dispose() => Localization.Use(AppLanguage.System);

    [Fact]
    public void EveryServiceIsInExactlyOneSection()
    {
        var listed = Enum.GetValues<ProviderSection>().SelectMany(s => s.Providers()).ToList();
        Assert.Equal(listed.Count, listed.Distinct().Count());
        Assert.Equal(Enum.GetValues<CloudProviderType>().Where(CloudProviderRegistry.IsAvailable).Order(), listed.Order());
    }

    [Fact]
    public void ASectionIsSortedByName()
    {
        var names = ProviderSection.CloudStorage.Providers().Select(t => t.LocalizedName()).ToList();
        Assert.Equal(names.Order(StringComparer.InvariantCultureIgnoreCase), names);
    }

    /// <summary>The cards of these sections have room for a sentence, and would look empty without it.</summary>
    [Theory]
    [InlineData(ProviderSection.Nas)]
    [InlineData(ProviderSection.Protocols)]
    [InlineData(ProviderSection.CodeAndDevices)]
    public void EveryServiceOnACardSaysWhatItIs(ProviderSection section)
        => Assert.All(section.Providers(), type => Assert.False(string.IsNullOrEmpty(type.Summary()), type.ToString()));

    /// <summary>These texts are picked by a switch, where the scan of the sources can't see their keys.</summary>
    [Fact]
    public void TitlesAndSummariesAreTranslated()
    {
        var keys = Enum.GetValues<ProviderSection>().Select(s => s.Title())
            .Concat(Enum.GetValues<CloudProviderType>().Select(t => t.Summary()).OfType<string>())
            .ToList();
        Assert.All(keys, key => Assert.True(Localization.HasKey(key), key));

        Localization.Use(AppLanguage.German);
        Assert.Equal("Cloud-Speicher", ProviderSection.CloudStorage.Title());
        Assert.All(Enum.GetValues<CloudProviderType>().Select(t => t.Summary()).OfType<string>(), text => Assert.DoesNotContain(text, keys));
    }

    [Theory]
    [InlineData("drop", new[] { CloudProviderType.Dropbox })]
    [InlineData("  DROPBOX ", new[] { CloudProviderType.Dropbox })]
    [InlineData("synology", new[] { CloudProviderType.SynologyC2, CloudProviderType.SynologyDrive })]
    [InlineData("wasabi", new[] { CloudProviderType.S3Compatible })]
    [InlineData("no such service", new CloudProviderType[0])]
    [InlineData(" ", new CloudProviderType[0])]
    public void TheSearchLooksAtNamesAndSummaries(string text, CloudProviderType[] expected)
        => Assert.Equal(expected, ProviderCatalog.Matching(text));

    [Theory]
    [InlineData("Password", "Password", null)]
    [InlineData("Server URL (e.g. https://cloud.example.com)", "Server URL", "e.g. https://cloud.example.com")]
    [InlineData("服务器地址（例如 192.168.1.5）", "服务器地址", "例如 192.168.1.5")]
    [InlineData("(optional)", "(optional)", null)]
    [InlineData("Key ()", "Key ()", null)]
    [InlineData("Port (21) or none", "Port (21) or none", null)]
    [InlineData("", "", null)]
    public void ALabelsRemarkIsWhatItSaysInBrackets(string text, string name, string? remark)
        => Assert.Equal(new RemarkedLabel(name, remark), RemarkedLabel.Of(text));
}
