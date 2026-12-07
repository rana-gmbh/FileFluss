// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Security;

namespace FileFluss.Native.Tests;

public sealed class DpapiCredentialStoreTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "ff-credentials-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(_directory))
        {
            Directory.Delete(_directory, recursive: true);
        }
    }

    [Fact]
    public void SecretsRoundTripAndAreNotStoredInTheClear()
    {
        var store = new DpapiCredentialStore(_directory);
        var secret = Encoding.UTF8.GetBytes("""{"refreshToken":"very-secret-refresh-token"}""");

        store.Save("dropbox.0000", secret);

        Assert.Equal(secret, store.Load("dropbox.0000"));
        var file = Assert.Single(Directory.GetFiles(_directory));
        Assert.DoesNotContain("very-secret", Encoding.UTF8.GetString(File.ReadAllBytes(file)), StringComparison.Ordinal);
        Assert.DoesNotContain("dropbox", Path.GetFileName(file), StringComparison.Ordinal);
    }

    [Fact]
    public void CorruptOrTruncatedDataReadsAsAbsent()
    {
        var store = new DpapiCredentialStore(_directory);
        store.Save("box.1", [1, 2, 3]);
        var file = Assert.Single(Directory.GetFiles(_directory));

        File.WriteAllBytes(file, [0xDE, 0xAD]);
        Assert.Null(store.Load("box.1"));

        File.WriteAllBytes(file, []);
        Assert.Null(store.Load("box.1"));
    }

    /// <summary>macOS logs a keychain read that fails for any reason but a missing item: unreadable is not deleted.</summary>
    [Fact]
    public void AnUnreadableSecretIsLoggedWithoutItsContentsOrPath()
    {
        var store = new DpapiCredentialStore(_directory);
        var key = "box." + Guid.NewGuid().ToString("N");
        var missing = "box." + Guid.NewGuid().ToString("N");
        store.Save(key, Encoding.UTF8.GetBytes("very-secret"));
        File.WriteAllBytes(Assert.Single(Directory.GetFiles(_directory)), [0xDE, 0xAD]);
        var since = DateTimeOffset.Now.AddSeconds(-1);

        Assert.Null(store.Load(key));
        Assert.Null(store.Load(missing));

        var entry = Assert.Single(SupportLogger.Shared.Snapshot(since), e => e.Message.Contains(key, StringComparison.Ordinal));
        Assert.Equal((LogLevel.Error, CredentialStoreExtensions.LogCategory), (entry.Level, entry.Category));
        Assert.Contains(nameof(System.Security.Cryptography.CryptographicException), entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(_directory, entry.Message, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain(SupportLogger.Shared.Snapshot(since), e => e.Message.Contains(missing, StringComparison.Ordinal));
    }

    /// <summary>A secret that can't be deleted (antivirus holding it) stays behind; the log must say so.</summary>
    [Fact]
    public void AFailedDeleteIsLoggedWithoutItsContentsOrPath()
    {
        var store = new DpapiCredentialStore(_directory);
        var key = "box." + Guid.NewGuid().ToString("N");
        store.Save(key, Encoding.UTF8.GetBytes("very-secret"));
        var since = DateTimeOffset.Now.AddSeconds(-1);

        using (new FileStream(Assert.Single(Directory.GetFiles(_directory)), FileMode.Open, FileAccess.Read, FileShare.None))
        {
            store.Delete(key);
        }

        var entry = Assert.Single(SupportLogger.Shared.Snapshot(since), e => e.Message.Contains(key, StringComparison.Ordinal));
        Assert.Equal((LogLevel.Error, CredentialStoreExtensions.LogCategory), (entry.Level, entry.Category));
        Assert.Contains(nameof(IOException), entry.Message, StringComparison.Ordinal);
        Assert.Contains("0x", entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(_directory, entry.Message, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("very-secret", entry.Message, StringComparison.Ordinal);
        Assert.Single(Directory.GetFiles(_directory));
    }

    [Fact]
    public void OverwritingLeavesNoTemporaryFiles()
    {
        var store = new DpapiCredentialStore(_directory);
        store.Save("k", [1]);
        store.Save("k", [2]);
        store.Delete("k");
        store.Delete("k");

        Assert.Empty(Directory.GetFiles(_directory));
        Assert.Null(store.Load("k"));
    }

    [Fact]
    public void TheFolderIsPrivateToThisUser()
    {
        new DpapiCredentialStore(_directory).Save("k", [1]);

        var security = new DirectoryInfo(_directory).GetAccessControl();
        Assert.True(security.AreAccessRulesProtected);
        var allowed = security.GetAccessRules(includeExplicit: true, includeInherited: true, typeof(SecurityIdentifier))
            .Cast<FileSystemAccessRule>()
            .Where(r => r.AccessControlType == AccessControlType.Allow)
            .Select(r => (SecurityIdentifier)r.IdentityReference)
            .ToHashSet();
        Assert.Equal(
            new HashSet<SecurityIdentifier> { WindowsIdentity.GetCurrent().User!, new(WellKnownSidType.LocalSystemSid, null) },
            allowed);

        // The secret file inherits it.
        var file = Assert.Single(Directory.GetFiles(_directory));
        var fileRules = new FileInfo(file).GetAccessControl()
            .GetAccessRules(includeExplicit: true, includeInherited: true, typeof(SecurityIdentifier))
            .Cast<FileSystemAccessRule>()
            .Select(r => (SecurityIdentifier)r.IdentityReference)
            .ToHashSet();
        Assert.DoesNotContain(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), fileRules);
        Assert.DoesNotContain(new SecurityIdentifier(WellKnownSidType.WorldSid, null), fileRules);
        Assert.DoesNotContain(new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null), fileRules);
    }

    [Fact]
    public void APrivateFolderTakesFilesAlreadyInsideWithIt()
    {
        // A cache folder on a data drive: other signed-in users could change what's in it.
        Directory.CreateDirectory(_directory);
        var shared = new DirectoryInfo(_directory).GetAccessControl();
        shared.AddAccessRule(new FileSystemAccessRule(
            new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null),
            FileSystemRights.Modify,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None,
            AccessControlType.Allow));
        new DirectoryInfo(_directory).SetAccessControl(shared);
        var staged = Path.Combine(_directory, "dl-1");
        File.WriteAllText(staged, "x");

        Assert.True(PrivateFolder.Apply(_directory));
        Assert.True(PrivateFolder.Apply(_directory));

        var rules = new FileInfo(staged).GetAccessControl()
            .GetAccessRules(includeExplicit: true, includeInherited: true, typeof(SecurityIdentifier))
            .Cast<FileSystemAccessRule>()
            .Select(r => (SecurityIdentifier)r.IdentityReference)
            .ToHashSet();
        Assert.DoesNotContain(new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null), rules);
        Assert.Contains(WindowsIdentity.GetCurrent().User!, rules);
    }
}
