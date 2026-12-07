// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Providers.Cloud115;
using FileFluss.Core.Providers.Ftp;
using FileFluss.Core.Providers.GoogleDrive;
using FileFluss.Core.Providers.Mega;
using FileFluss.Core.Providers.S3;
using FileFluss.Core.Providers.Sftp;
using FileFluss.Core.Providers.TeraBox;
using FileFluss.Core.Providers.WebDav;

namespace FileFluss.Core.Tests.Security;

/// <summary>
/// A credential record's generated ToString printed every member, so one <c>$"{credentials}"</c>
/// or a test failure message would show a password or token. They print masked now, keep the
/// non-secret members, and still compare and copy as records.
/// </summary>
public sealed class CredentialRecordPrintingTests
{
    private static readonly (object Record, string[] Secrets, string[] Shown)[] Records =
    [
        (
            new SftpCredentials { Host = "nas.example.test", Username = "robert", Password = "pw-SFTP-1", PrivateKey = "-----BEGIN KEY-SFTP-2", Passphrase = "phrase-SFTP-3" },
            ["pw-SFTP-1", "KEY-SFTP-2", "phrase-SFTP-3"],
            ["Host = nas.example.test", "Username = robert", "Password = ***", "PrivateKey = ***"]
        ),
        (
            new FtpCredentials { Host = "ftp.example.test", Username = "anna", Password = "pw-FTP-1" },
            ["pw-FTP-1"],
            ["Host = ftp.example.test", "Username = anna", "Password = ***"]
        ),
        (
            new WebDavCredentials("https://dav.example.test", "anna", "pw-DAV-1", "My DAV"),
            ["pw-DAV-1"],
            ["ServerUrl = https://dav.example.test", "Username = anna"]
        ),
        (
            new S3Credentials("AKIAEXAMPLE", "secret-S3-1", "eu-central-1", "Backup"),
            ["secret-S3-1"],
            ["AccessKeyId = AKIAEXAMPLE", "Region = eu-central-1"]
        ),
        (
            new MegaCredentials("session-MEGA-1", [1, 2, 3, 4], "me@example.test"),
            ["session-MEGA-1"],
            ["Email = me@example.test", "SessionId = ***", "MasterKey = ***"]
        ),
        (
            new GoogleToken("ya29.token-G-1", "1//refresh-G-2", DateTimeOffset.UnixEpoch),
            ["token-G-1", "refresh-G-2"],
            ["AccessToken = ***"]
        ),
        (
            new Cloud115Credentials { AccessToken = "at-115-1", RefreshToken = "rt-115-2", Cookie = "UID=1; SEID=seid-115-3", UserName = "anna" },
            ["at-115-1", "rt-115-2", "seid-115-3"],
            ["UserName = anna"]
        ),
        (
            new TeraBoxCredentials { Origin = "https://www.terabox.com", Cookies = new() { ["ndus"] = "ndus-TB-1" }, UserName = "anna" },
            ["ndus-TB-1"],
            ["Origin = https://www.terabox.com", "IsSignedIn = True"]
        ),
    ];

    [Fact]
    public void ToStringMasksSecretsAndKeepsTheRest()
    {
        foreach (var (record, secrets, shown) in Records)
        {
            var text = record.ToString()!;

            foreach (var secret in secrets)
            {
                Assert.DoesNotContain(secret, text, StringComparison.Ordinal);
            }

            foreach (var part in shown)
            {
                Assert.Contains(part, text, StringComparison.Ordinal);
            }

            Assert.StartsWith(record.GetType().Name + " { ", text, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void AnUnsetSecretStillShowsAsUnset()
    {
        var text = new SftpCredentials { Host = "h", Username = "u", Password = "" }.ToString();

        Assert.Contains("Password = ,", text, StringComparison.Ordinal);
        Assert.Contains("Passphrase = ,", text, StringComparison.Ordinal);
        Assert.Equal(SecretRecordPrinter.Mask, SecretRecordPrinter.Secret("x"));
    }

    [Fact]
    public void EqualityAndWithAreUnchanged()
    {
        var original = new S3Credentials("AKIA", "secret-1", "eu-central-1", "Backup");

        Assert.Equal(new S3Credentials("AKIA", "secret-1", "eu-central-1", "Backup"), original);
        Assert.NotEqual(original with { SecretAccessKey = "secret-2" }, original);
        Assert.Equal("secret-2", (original with { SecretAccessKey = "secret-2" }).SecretAccessKey);
    }
}
