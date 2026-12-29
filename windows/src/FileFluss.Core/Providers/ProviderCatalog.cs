// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using FileFluss.Core.Models;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Providers;

/// <summary>The sections of the Add Cloud Account window (macOS <c>ProviderSection</c>), in the order they are listed.</summary>
public enum ProviderSection
{
    CloudStorage,
    Nas,
    Protocols,
    CodeAndDevices,
}

/// <summary>What the Add Cloud Account window lists: the services by section, what each one is, and the search over them.</summary>
public static class ProviderCatalog
{
    public static ProviderSection Section(this CloudProviderType type) => type.Category() switch
    {
        ProviderCategory.Nas => ProviderSection.Nas,
        ProviderCategory.OtherProtocols => ProviderSection.Protocols,
        ProviderCategory.CodeHosting or ProviderCategory.Devices => ProviderSection.CodeAndDevices,
        _ => ProviderSection.CloudStorage,
    };

    public static string Title(this ProviderSection section) => section switch
    {
        ProviderSection.CloudStorage => L("Cloud Storage"),
        ProviderSection.Nas => L("NAS"),
        ProviderSection.Protocols => L("Other Protocols"),
        _ => L("Code & Devices"),
    };

    /// <summary>The service's name, with what macOS translates of it: "Google Drive (Selected Folders)".</summary>
    public static string LocalizedName(this CloudProviderType type) => L(type.DisplayName());

    /// <summary>
    /// What the service is or what it needs, where the name alone doesn't say. Null for the
    /// cloud storage services, which people know by name.
    /// </summary>
    public static string? Summary(this CloudProviderType type) => type switch
    {
        CloudProviderType.Asustor => L("With your ADM account, over WebDAV"),
        CloudProviderType.Qnap => L("With your QTS account"),
        CloudProviderType.SynologyDrive => L("With your DSM account, also over QuickConnect"),
        CloudProviderType.Ugreen => L("With your UGOS account, over WebDAV"),
        CloudProviderType.Ftp => L("Plain FTP, or encrypted with FTPS"),
        CloudProviderType.S3 => L("Buckets at Amazon, with an access key"),
        CloudProviderType.S3Compatible => L("Such as Hetzner, MinIO, Wasabi, Backblaze B2 or Cloudflare R2"),
        CloudProviderType.Sftp => L("Servers over SSH, with a password or a key"),
        CloudProviderType.WebDav => L("Any server that offers WebDAV"),
        CloudProviderType.WordPress => L("Your website, with an application password"),
        CloudProviderType.GitHub => L("Browse repositories and copy files out, read-only"),
        CloudProviderType.GoPro => L("Over USB, the camera's Wi-Fi or your home network"),
        _ => null,
    };

    /// <summary>The section's services that this build can connect to, by name.</summary>
    public static IReadOnlyList<CloudProviderType> Providers(this ProviderSection section)
        => ByName(Enum.GetValues<CloudProviderType>().Where(t => t.Section() == section));

    /// <summary>The services whose name or summary contains the text, by name.</summary>
    public static IReadOnlyList<CloudProviderType> Matching(string text)
    {
        var wanted = text.Trim();
        return wanted.Length == 0
            ? []
            : ByName(Enum.GetValues<CloudProviderType>().Where(t => Contains(t.LocalizedName(), wanted) || Contains(t.Summary(), wanted)));
    }

    private static List<CloudProviderType> ByName(IEnumerable<CloudProviderType> types)
        => types.Where(CloudProviderRegistry.IsAvailable)
            .OrderBy(t => t.LocalizedName(), StringComparer.Create(Culture, ignoreCase: true))
            .ToList();

    private static bool Contains(string? text, string wanted)
        => text is not null && Culture.CompareInfo.IndexOf(text, wanted, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;
}

/// <summary>
/// A label such as "Server URL (e.g. https://…)" as the two things it says: what belongs here,
/// and the remark in brackets (macOS <c>RemarkedLabel</c>). Translations into Chinese use
/// full-width brackets.
/// </summary>
public readonly record struct RemarkedLabel(string Name, string? Remark)
{
    public static RemarkedLabel Of(string text)
    {
        var start = text.IndexOfAny(['(', '（']);
        if (start <= 0 || text[^1] is not (')' or '）'))
        {
            return new(text, null);
        }

        var name = text[..start].Trim();
        var remark = text[(start + 1)..^1].Trim();
        return name.Length == 0 || remark.Length == 0 ? new(text, null) : new(name, remark);
    }
}
