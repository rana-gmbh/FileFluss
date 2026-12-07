// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Text;

namespace FileFluss.Core.Diagnostics;

/// <summary>
/// For records that hold credentials. A record's compiler-generated <c>ToString</c> prints
/// every member, secrets included, so one <c>$"{credentials}"</c> in a log line, a debugger
/// tooltip or a failing test's message would show a password or token — and the log redactor
/// recognises only some of those shapes. Such records override <c>PrintMembers</c> with
/// <see cref="Print"/> and pass each secret through <see cref="Secret"/>, which keeps the
/// generated layout (<c>FtpCredentials { Host = nas, Password = *** }</c>). Equality and
/// <c>with</c> don't use <c>PrintMembers</c> and stay as generated.
/// </summary>
public static class SecretRecordPrinter
{
    public const string Mask = "***";

    /// <summary>Whether a secret is set, never what it is: null stays null, "" stays "", anything else is <see cref="Mask"/>.</summary>
    public static object? Secret(object? value) => value switch
    {
        null => null,
        string { Length: 0 } => string.Empty,
        _ => Mask,
    };

    /// <summary>Appends "Name = value, …" as the generated <c>PrintMembers</c> does; true when anything was printed.</summary>
    public static bool Print(StringBuilder builder, params ReadOnlySpan<(string Name, object? Value)> members)
    {
        for (var i = 0; i < members.Length; i++)
        {
            if (i > 0)
            {
                builder.Append(", ");
            }

            builder.Append(members[i].Name).Append(" = ").Append(members[i].Value);
        }

        return members.Length > 0;
    }
}
