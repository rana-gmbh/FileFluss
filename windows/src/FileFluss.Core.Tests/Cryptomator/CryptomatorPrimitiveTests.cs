// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Security.Cryptography;
using System.Text;
using FileFluss.Core.Cryptomator;
using static FileFluss.Core.Tests.Cryptomator.CryptomatorTestSupport;

namespace FileFluss.Core.Tests.Cryptomator;

/// <summary>
/// Known answers from the RFCs and from Cryptomator's own test suites — the same vectors the
/// Mac's tests use, so both apps are pinned to what Cryptomator writes, not to each other.
/// </summary>
public sealed class CryptomatorPrimitiveTests
{
    [Fact]
    public void CmacMatchesRfc4493()
    {
        var key = Hex("2b7e151628aed2a6abf7158809cf4f3c");
        var message = Hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710");
        Assert.Equal(Hex("bb1d6929e95937287fa37d129b756746"), CryptomatorPrimitives.Cmac(key, []));
        Assert.Equal(Hex("070a16b46b4d4144f79bdd9dd04a287c"), CryptomatorPrimitives.Cmac(key, message.AsSpan(0, 16)));
        Assert.Equal(Hex("dfa66747de9ae63030ca32611497c827"), CryptomatorPrimitives.Cmac(key, message.AsSpan(0, 40)));
        Assert.Equal(Hex("51f0bebf7e3b9d92fc49741779363cfe"), CryptomatorPrimitives.Cmac(key, message));
    }

    [Fact]
    public void SivMatchesRfc5297WithOneAssociatedDatum()
    {
        var ctrKey = Hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
        var macKey = Hex("fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0");
        var ad = Hex("101112131415161718191a1b1c1d1e1f2021222324252627");
        var plaintext = Hex("112233445566778899aabbccddee");
        var ciphertext = CryptomatorPrimitives.SivEncrypt(ctrKey, macKey, plaintext, [ad]);
        Assert.Equal(Hex("85632d07c6e8f37f950acd320a2ecc9340c02b9690c4dc04daef7f6afe5c"), ciphertext);
        Assert.Equal(plaintext, CryptomatorPrimitives.SivDecrypt(ctrKey, macKey, ciphertext, [ad]));

        ciphertext[20] ^= 1;
        var failure = Assert.Throws<CryptomatorCryptoException>(() => CryptomatorPrimitives.SivDecrypt(ctrKey, macKey, ciphertext, [ad]));
        Assert.True(failure.Unauthentic);
    }

    [Fact]
    public void SivMatchesRfc5297WithSeveralAssociatedData()
    {
        var ctrKey = Hex("404142434445464748494a4b4c4d4e4f");
        var macKey = Hex("7f7e7d7c7b7a79787776757473727170");
        var ad1 = Hex("00112233445566778899aabbccddeeffdeaddadadeaddadaffeeddccbbaa99887766554433221100");
        var ad2 = Hex("102030405060708090a0");
        var nonce = Hex("09f911029d74e35bd84156c5635688c0");
        var plaintext = Encoding.UTF8.GetBytes("this is some plaintext to encrypt using SIV-AES");
        Assert.Equal(
            Hex("7bdb6e3b432667eb06f4d14bff2fbd0fcb900f2fddbe404326601965c889bf17dba77ceb094fa663b7a3f748ba8af829ea64ad544a272e9c485b62a3fd5c0d"),
            CryptomatorPrimitives.SivEncrypt(ctrKey, macKey, plaintext, [ad1, ad2, nonce]));
    }

    [Fact]
    public void ScryptMatchesRfc7914()
    {
        Assert.Equal(
            Hex("77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906"),
            CryptomatorScrypt.Derive([], [], 16, 1, 1, 64));
        Assert.Equal(
            Hex("fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640"),
            CryptomatorScrypt.Derive(Encoding.UTF8.GetBytes("password"), Encoding.UTF8.GetBytes("NaCl"), 1024, 8, 16, 64));
        Assert.Throws<CryptomatorCryptoException>(() => CryptomatorScrypt.Derive([], [], 15, 1, 1, 32));
    }

    [Fact]
    public void KeyWrapRoundTripsAndAWrongKeyFails()
    {
        var kek = Repeat(0x55, 32);
        var key = Repeat(0x77, 32);
        var wrapped = CryptomatorPrimitives.AesKeyWrap(kek, key);
        Assert.Equal(40, wrapped.Length);
        Assert.Equal(key, CryptomatorPrimitives.AesKeyUnwrap(kek, wrapped));
        Assert.Throws<CryptomatorCryptoException>(() => CryptomatorPrimitives.AesKeyUnwrap(Repeat(0x56, 32), wrapped));
    }

    [Fact]
    public void Base32AndBase64Url()
    {
        Assert.Equal("MZXW6YTBOI", CryptomatorPrimitives.Base32(Encoding.UTF8.GetBytes("foobar")));
        Assert.Equal(
            CryptomatorPrimitives.DecodeBase64Url("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w=="),
            CryptomatorPrimitives.DecodeBase64Url("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w"));
        Assert.Null(CryptomatorPrimitives.DecodeBase64Url("GP7+XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w=="));
    }
}

public sealed class CryptomatorFormatTests
{
    /// <summary>cryptolib-swift's test masterkey: 32 × 0x55 and 32 × 0x77.</summary>
    private static readonly CryptomatorMasterkey TestKey = new(Repeat(0x55, 32), Repeat(0x77, 32));

    /// <summary>Randomness that is always 0xF0, as in cryptolib-swift's fixtures.</summary>
    private static CryptomatorCryptor Cryptor(CryptomatorCipherCombo combo) => new(TestKey, combo, count => Repeat(0xF0, count));

    [Fact]
    public void AMasterkeyFileUnlocksWithCryptomatorsTestPassphrase()
    {
        const string json = """
            {
                "version": 7,
                "scryptSalt": "AAAAAAAAAAA=",
                "scryptCostParam": 2,
                "scryptBlockSize": 8,
                "primaryMasterKey": "mM+qoQ+o0qvPTiDAZYt+flaC3WbpNAx1sTXaUzxwpy0M9Ctj6Tih/Q==",
                "hmacMasterKey": "mM+qoQ+o0qvPTiDAZYt+flaC3WbpNAx1sTXaUzxwpy0M9Ctj6Tih/Q==",
                "versionMac": "cn2sAK6l9p1/w9deJVUuW3h7br056mpv5srvALiYw+g="
            }
            """;
        var file = CryptomatorMasterkeyFile.Parse(Encoding.UTF8.GetBytes(json));
        var key = file.Unlock("asd");
        Assert.Equal(new byte[32], key.EncryptionKey);
        Assert.Equal(new byte[32], key.MacKey);
        var wrong = Assert.Throws<CryptomatorVaultException>(() => file.Unlock("asdf"));
        Assert.Equal(CryptomatorVaultErrorKind.WrongPassphrase, wrong.Kind);
    }

    [Theory]
    [InlineData(CryptomatorCipherCombo.SivGcm)]
    [InlineData(CryptomatorCipherCombo.SivCtrMac)]
    public void FolderIdsHashAsCryptomatorsDo(CryptomatorCipherCombo combo)
    {
        var cryptor = Cryptor(combo);
        Assert.Equal("VLWEHT553J5DR7OZLRJAYDIWFCXZABOD", cryptor.HashDirId([]));
        Assert.Equal("7C3USOO3VU7IVQRKFMRFV3QE4VEZJECV", cryptor.HashDirId(Encoding.UTF8.GetBytes("918acfbd-a467-3f77-93f1-f4a44f9cfe9c")));
        Assert.Equal("d/VL/WEHT553J5DR7OZLRJAYDIWFCXZABOD", cryptor.DirectoryPath(string.Empty));
    }

    [Fact]
    public void NamesEncryptAsCryptomatorsDoAndOnlyDecryptInTheirOwnFolder()
    {
        var cryptor = Cryptor(CryptomatorCipherCombo.SivGcm);
        Assert.Equal("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w==", cryptor.EncryptName("hello.txt", "foo"));
        Assert.Equal("hello.txt", cryptor.DecryptName("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w", "foo"));
        Assert.Throws<CryptomatorCryptoException>(() => cryptor.DecryptName("GP71XB0uM6ZWwDYeBdhucSXBPpIiDAQz2w==", "bar"));
        // Names are encrypted in NFC, whatever form they arrive in.
        Assert.Equal(cryptor.EncryptName("M\u00E4rz", string.Empty), cryptor.EncryptName("Ma\u0308rz", string.Empty));
    }

    [Fact]
    public void AGcmFileHeaderEncryptsAndDecryptsAsCryptomatorsDoes()
    {
        var cryptor = Cryptor(CryptomatorCipherCombo.SivGcm);
        byte[] expected = [.. Repeat(0xF0, 12), .. Hex("1c8719f03122868fdb9d9703a08608d5885896c2e6604bb9ea6431d4a05d476fe41f3231f2c0611f6d42988243f21f43f644fd6df7a93f0b")];
        Assert.Equal(expected, cryptor.EncryptHeader(cryptor.CreateHeader()));
        var decrypted = cryptor.DecryptHeader(expected);
        Assert.Equal(Repeat(0xF0, 12), decrypted.Nonce);
        Assert.Equal(Repeat(0xF0, 32), decrypted.ContentKey);
    }

    [Fact]
    public void AGcmChunkDecryptsAsCryptomatorsDoes()
    {
        var cryptor = Cryptor(CryptomatorCipherCombo.SivGcm);
        var header = new CryptomatorCryptor.FileHeader(Repeat(0x55, 12), Repeat(0x77, 32));
        byte[] chunk = [.. Repeat(0x55, 12), .. Hex("52c5ee8d7fb44ef28aec55"), .. Hex("3cc70265e5352cb5a09a43ae0f5ca15d")];
        Assert.Equal(Encoding.UTF8.GetBytes("hello world"), cryptor.DecryptChunk(chunk, 0, header));
        // The chunk number is authenticated: chunk 0 can't pass as chunk 1.
        Assert.Throws<CryptomatorCryptoException>(() => cryptor.DecryptChunk(chunk, 1, header));
    }

    [Theory]
    [InlineData(CryptomatorCipherCombo.SivGcm, 70152, "69c5e2f68080d9ecde94c0eb75869808635a0057126d1e46d73521d04a54ee92")]
    [InlineData(CryptomatorCipherCombo.SivCtrMac, 70232, "0c22b73f0e99ef06c12db5d56784977921bb69dc477f32b7aea7fc17f3590dbe")]
    public void SeventyThousandBytesEncryptByteForByteAsInCryptomatorsFixture(CryptomatorCipherCombo combo, int size, string sha256)
    {
        var cryptor = Cryptor(combo);
        using var folder = new TempFolder();
        var original = Pattern(70000, 251);
        var source = folder.Write(original);
        var encrypted = folder.File();
        var roundTrip = folder.File();

        cryptor.EncryptFile(source, encrypted);
        var ciphertext = File.ReadAllBytes(encrypted);
        Assert.Equal(size, ciphertext.Length);
        Assert.Equal(sha256, Convert.ToHexStringLower(SHA256.HashData(ciphertext)));
        Assert.Equal(70000, cryptor.CleartextSize(size));
        Assert.Equal(size, cryptor.CiphertextSize(70000));

        cryptor.DecryptFile(encrypted, roundTrip);
        Assert.Equal(original, File.ReadAllBytes(roundTrip));
    }

    [Fact]
    public void SizesOfEmptyFilesWholeChunksAndImpossibleSizes()
    {
        var cryptor = Cryptor(CryptomatorCipherCombo.SivGcm);
        Assert.Equal(0, cryptor.CleartextSize(68));
        Assert.Null(cryptor.CleartextSize(67));
        Assert.Null(cryptor.CleartextSize(68 + 28));
        Assert.Equal(32768, cryptor.CleartextSize(68 + 32768 + 28));
        foreach (var size in new long[] { 0, 1, 32767, 32768, 32769, 1_000_000 })
        {
            Assert.Equal(size, cryptor.CleartextSize(cryptor.CiphertextSize(size)));
        }
    }

    [Fact]
    public void TheVaultConfigurationIsCheckedAgainstTheMasterkey()
    {
        var unverified = CryptomatorVaultConfig.Decode(TestVault.ConfigToken(TestKey));
        Assert.Equal(new CryptomatorVaultConfig(8, 220, CryptomatorCipherCombo.SivGcm, "masterkey.cryptomator"), CryptomatorVaultConfig.Verify(unverified, TestKey));

        var otherKey = new CryptomatorMasterkey(Repeat(1, 32), Repeat(2, 32));
        Assert.Equal(CryptomatorVaultErrorKind.DamagedConfiguration, Assert.Throws<CryptomatorVaultException>(() => CryptomatorVaultConfig.Verify(unverified, otherKey)).Kind);

        var format7 = CryptomatorVaultConfig.Decode(TestVault.ConfigToken(TestKey, format: 7));
        Assert.Equal(CryptomatorVaultErrorKind.UnsupportedFormat, Assert.Throws<CryptomatorVaultException>(() => CryptomatorVaultConfig.Verify(format7, TestKey)).Kind);

        var hub = CryptomatorVaultConfig.Decode(TestVault.ConfigToken(TestKey, keyId: "hub+https://hub.example/vaults/1"));
        Assert.Equal(CryptomatorVaultErrorKind.UnsupportedKeyLoader, Assert.Throws<CryptomatorVaultException>(() => CryptomatorVaultConfig.MasterkeyFileNameOf(hub)).Kind);
        var escaping = CryptomatorVaultConfig.Decode(TestVault.ConfigToken(TestKey, keyId: "masterkeyfile:../x"));
        Assert.Equal(CryptomatorVaultErrorKind.DamagedConfiguration, Assert.Throws<CryptomatorVaultException>(() => CryptomatorVaultConfig.MasterkeyFileNameOf(escaping)).Kind);
    }
}
