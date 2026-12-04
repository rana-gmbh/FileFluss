// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Buffers.Binary;
using System.Globalization;
using System.IO.Compression;
using System.Text;

namespace FileFluss.Core.Providers.Telegram;

// Telegram's TL serialisation, driven by Telegram's published schema (telegram_api.tl and
// mtproto_api.tl, embedded from the macOS package's resources) — port of the macOS
// TelegramTL. The schema says how every object is laid out on the wire, so FileFluss decodes
// any answer without a hand-written type per object, and builds requests by constructor name.
//
// Values are plain .NET objects: int, long, double, byte[] (TL string and bytes), bool,
// TLRaw (int128/int256), List<object> (vectors), TLObject, and TLSerialized (an already
// serialised boxed object). A string is accepted wherever TL wants string or bytes.

/// <summary>int128 / int256: raw little-endian bytes.</summary>
internal sealed record TLRaw(byte[] Data);

/// <summary>An already serialised boxed object (a query nested in invokeWithLayer).</summary>
internal sealed record TLSerialized(byte[] Data);

internal sealed class TLObject
{
    public TLObject(string name, Dictionary<string, object>? fields = null)
    {
        Name = name;
        Fields = fields ?? new Dictionary<string, object>(StringComparer.Ordinal);
    }

    /// <summary>The constructor's name, e.g. <c>message</c> or <c>messages.sendMedia</c>.</summary>
    public string Name { get; }

    public Dictionary<string, object> Fields { get; }

    public object? this[string key]
    {
        get => Fields.GetValueOrDefault(key);
        set
        {
            if (value is null)
            {
                Fields.Remove(key);
            }
            else
            {
                Fields[key] = value;
            }
        }
    }

    public int? Int(string key) => Fields.GetValueOrDefault(key) as int?;

    public long? Long(string key) => Fields.GetValueOrDefault(key) switch
    {
        long l => l,
        int i => i,
        _ => null,
    };

    public byte[]? Bytes(string key) => Fields.GetValueOrDefault(key) switch
    {
        byte[] b => b,
        TLRaw r => r.Data,
        string s => Encoding.UTF8.GetBytes(s),
        _ => null,
    };

    public string? String(string key) => Fields.GetValueOrDefault(key) switch
    {
        byte[] b => Encoding.UTF8.GetString(b),
        string s => s,
        _ => null,
    };

    public TLObject? Object(string key) => Fields.GetValueOrDefault(key) as TLObject;

    public List<object>? Vector(string key) => Fields.GetValueOrDefault(key) as List<object>;

    public IEnumerable<TLObject> Objects(string key) => Vector(key)?.OfType<TLObject>() ?? [];

    /// <summary>A <c>flags.N?true</c> field.</summary>
    public bool Flag(string key) => Fields.GetValueOrDefault(key) is true;

    public override string ToString() => Name;
}

// MARK: - Wire primitives

internal sealed class TLWriter
{
    private readonly MemoryStream _stream = new(256);

    public int Length => (int)_stream.Length;

    public void UInt32(uint v)
    {
        Span<byte> b = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32LittleEndian(b, v);
        _stream.Write(b);
    }

    public void Int32(int v) => UInt32(unchecked((uint)v));

    public void Int64(long v)
    {
        Span<byte> b = stackalloc byte[8];
        BinaryPrimitives.WriteInt64LittleEndian(b, v);
        _stream.Write(b);
    }

    public void Double(double v) => Int64(BitConverter.DoubleToInt64Bits(v));

    public void Raw(ReadOnlySpan<byte> d) => _stream.Write(d);

    public void Bytes(ReadOnlySpan<byte> d)
    {
        int header;
        if (d.Length <= 253)
        {
            _stream.WriteByte((byte)d.Length);
            header = 1;
        }
        else
        {
            _stream.WriteByte(254);
            _stream.WriteByte((byte)(d.Length & 0xFF));
            _stream.WriteByte((byte)((d.Length >> 8) & 0xFF));
            _stream.WriteByte((byte)((d.Length >> 16) & 0xFF));
            header = 4;
        }

        _stream.Write(d);
        var padding = (4 - (header + d.Length) % 4) % 4;
        for (var i = 0; i < padding; i++)
        {
            _stream.WriteByte(0);
        }
    }

    public byte[] ToArray() => _stream.ToArray();
}

internal sealed class TLReader(byte[] buffer)
{
    public byte[] Buffer { get; } = buffer;

    public int Position { get; private set; }

    public int Remaining => Buffer.Length - Position;

    public byte[] Raw(int count)
    {
        if (count < 0 || Position + count > Buffer.Length)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var value = Buffer[Position..(Position + count)];
        Position += count;
        return value;
    }

    public uint UInt32()
    {
        if (Position + 4 > Buffer.Length)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var v = BinaryPrimitives.ReadUInt32LittleEndian(Buffer.AsSpan(Position, 4));
        Position += 4;
        return v;
    }

    public int Int32() => unchecked((int)UInt32());

    public long Int64()
    {
        if (Position + 8 > Buffer.Length)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        var v = BinaryPrimitives.ReadInt64LittleEndian(Buffer.AsSpan(Position, 8));
        Position += 8;
        return v;
    }

    public double Double() => BitConverter.Int64BitsToDouble(Int64());

    public byte[] Bytes()
    {
        if (Position >= Buffer.Length)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        int length = Buffer[Position];
        var header = 1;
        if (length == 254)
        {
            if (Position + 4 > Buffer.Length)
            {
                throw new TelegramException(TelegramErrorKind.Malformed);
            }

            length = Buffer[Position + 1] | Buffer[Position + 2] << 8 | Buffer[Position + 3] << 16;
            header = 4;
        }

        Position += header;
        var value = Raw(length);
        var padding = (4 - (header + length) % 4) % 4;
        if (Position + padding > Buffer.Length)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        Position += padding;
        return value;
    }
}

// MARK: - Schema

internal enum TLKind
{
    Flags,
    Int,
    Long,
    Double,
    String,
    Bytes,
    Int128,
    Int256,
    TrueFlag,
    Bool,
    Vector,

    /// <summary>A boxed object of the named type (or any object, for <c>!X</c>/<c>Object</c>).</summary>
    Boxed,

    /// <summary>A bare object: by combinator name, or <c>%Type</c> for a type's only constructor.</summary>
    Bare,
}

internal sealed record TLType(TLKind Kind, string Name = "", TLType? Inner = null, bool BoxedVector = false)
{
    public static TLType Parse(string text)
    {
        switch (text)
        {
            case "#": return new(TLKind.Flags);
            case "int": return new(TLKind.Int);
            case "long": return new(TLKind.Long);
            case "double": return new(TLKind.Double);
            case "string": return new(TLKind.String);
            case "bytes": return new(TLKind.Bytes);
            case "int128": return new(TLKind.Int128);
            case "int256": return new(TLKind.Int256);
            case "true": return new(TLKind.TrueFlag);
            case "Bool": return new(TLKind.Bool);
        }

        if (text.StartsWith('!'))
        {
            return new(TLKind.Boxed, text[1..]);
        }

        if (text.StartsWith('%'))
        {
            return new(TLKind.Bare, text);
        }

        foreach (var prefix in new[] { "Vector<", "vector<" })
        {
            if (text.StartsWith(prefix, StringComparison.Ordinal) && text.EndsWith('>'))
            {
                return new(TLKind.Vector, Inner: Parse(text[prefix.Length..^1]), BoxedVector: prefix == "Vector<");
            }
        }

        var last = text.Split('.')[^1];
        return last.Length > 0 && char.IsUpper(last[0]) ? new(TLKind.Boxed, text) : new(TLKind.Bare, text);
    }
}

/// <param name="Condition">For <c>flags.N?T</c>: the flags field and bit.</param>
internal sealed record TLParam(string Name, TLType Type, (string Field, int Bit)? Condition);

internal sealed record TLCombinator(string Name, uint Id, IReadOnlyList<TLParam> Params, string Type, bool IsFunction);

internal sealed class TLSchema
{
    public const uint VectorId = 0x1cb5c415;
    public const uint BoolTrueId = 0x997275b5;
    public const uint BoolFalseId = 0xbc799737;
    public const uint GzipPackedId = 0x3072cfa1;

    /// <summary>Must match the embedded <c>telegram_api.tl</c>.</summary>
    public const int Layer = 234;

    private static readonly Lazy<TLSchema> SharedSchema = new(() =>
    {
        var assembly = typeof(TLSchema).Assembly;
        var texts = new List<string>();
        foreach (var name in new[] { "mtproto_api.tl", "telegram_api.tl" })
        {
            var resource = assembly.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith(name, StringComparison.Ordinal));
            if (resource is null)
            {
                continue;
            }

            using var stream = assembly.GetManifestResourceStream(resource)!;
            using var reader = new StreamReader(stream, Encoding.UTF8);
            texts.Add(reader.ReadToEnd());
        }

        return new TLSchema(texts);
    });

    private readonly Dictionary<uint, TLCombinator> _byId = [];
    private readonly Dictionary<string, TLCombinator> _byName = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<TLCombinator>> _byType = new(StringComparer.Ordinal);

    public TLSchema(IEnumerable<string> texts)
    {
        foreach (var text in texts)
        {
            var isFunction = false;
            foreach (var rawLine in text.Split('\n'))
            {
                var line = rawLine.Trim();
                if (line.StartsWith("---functions---", StringComparison.Ordinal))
                {
                    isFunction = true;
                    continue;
                }

                if (line.StartsWith("---types---", StringComparison.Ordinal))
                {
                    isFunction = false;
                    continue;
                }

                if (line.StartsWith("//", StringComparison.Ordinal) || ParseLine(line, isFunction) is not { } combinator)
                {
                    continue;
                }

                _byId[combinator.Id] = combinator;
                _byName[combinator.Name] = combinator;
                if (!isFunction)
                {
                    if (!_byType.TryGetValue(combinator.Type, out var list))
                    {
                        _byType[combinator.Type] = list = [];
                    }

                    list.Add(combinator);
                }
            }
        }
    }

    /// <summary>The embedded schema.</summary>
    public static TLSchema Shared => SharedSchema.Value;

    public int Count => _byName.Count;

    public static TLCombinator? ParseLine(string line, bool isFunction)
    {
        var equals = line.LastIndexOf(" = ", StringComparison.Ordinal);
        if (!line.EndsWith(';') || equals < 0)
        {
            return null;
        }

        var head = line[..equals];
        var type = line[(equals + 3)..^1].Trim();
        var tokens = head.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length == 0)
        {
            return null;
        }

        var first = tokens[0];
        var hash = first.IndexOf('#', StringComparison.Ordinal);
        if (hash < 0)
        {
            return null;
        }

        var name = first[..hash];
        if (!uint.TryParse(first[(hash + 1)..], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var id) || name == "vector")
        {
            return null;
        }

        var parameters = new List<TLParam>();
        foreach (var token in tokens.Skip(1))
        {
            if (token.StartsWith('{'))
            {
                continue; // {X:Type}: a type parameter, not data
            }

            var colon = token.IndexOf(':', StringComparison.Ordinal);
            if (colon < 0)
            {
                return null;
            }

            var paramName = token[..colon];
            var typeText = token[(colon + 1)..];
            (string, int)? condition = null;
            var question = typeText.IndexOf('?', StringComparison.Ordinal);
            if (question >= 0)
            {
                var parts = typeText[..question].Split('.');
                if (parts.Length != 2 || !int.TryParse(parts[1], CultureInfo.InvariantCulture, out var bit))
                {
                    return null;
                }

                condition = (parts[0], bit);
                typeText = typeText[(question + 1)..];
            }

            parameters.Add(new TLParam(paramName, TLType.Parse(typeText), condition));
        }

        return new TLCombinator(name, id, parameters, type, isFunction);
    }

    public TLCombinator Combinator(string name)
        => _byName.TryGetValue(name, out var c) ? c : throw new TelegramException(TelegramErrorKind.UnknownConstructor, name);

    public TLCombinator? ById(uint id) => _byId.GetValueOrDefault(id);

    // MARK: Encoding

    public byte[] Encode(TLObject obj)
    {
        var w = new TLWriter();
        EncodeBoxed(obj, w);
        return w.ToArray();
    }

    private void EncodeBoxed(TLObject obj, TLWriter w)
    {
        var c = Combinator(obj.Name);
        w.UInt32(c.Id);
        EncodeFields(obj, c, w);
    }

    private void EncodeFields(TLObject obj, TLCombinator c, TLWriter w)
    {
        foreach (var param in c.Params)
        {
            if (param.Type.Kind == TLKind.Flags)
            {
                uint flags = 0;
                foreach (var other in c.Params)
                {
                    if (other.Condition is not { } cond || cond.Field != param.Name || obj[other.Name] is not { } value)
                    {
                        continue;
                    }

                    if (other.Type.Kind == TLKind.TrueFlag && value is not true)
                    {
                        continue;
                    }

                    flags |= 1u << cond.Bit;
                }

                w.UInt32(flags);
                continue;
            }

            var fieldValue = obj[param.Name];
            if (param.Condition is not null)
            {
                if (fieldValue is null || param.Type.Kind == TLKind.TrueFlag)
                {
                    continue;
                }

                EncodeValue(fieldValue, param.Type, w);
            }
            else
            {
                EncodeValue(fieldValue ?? throw new TelegramException(TelegramErrorKind.MissingField, $"{c.Name}.{param.Name}"), param.Type, w);
            }
        }
    }

    private void EncodeValue(object value, TLType type, TLWriter w)
    {
        switch (type.Kind, value)
        {
            case (TLKind.Int, int v):
                w.Int32(v);
                break;
            case (TLKind.Long, long v):
                w.Int64(v);
                break;
            case (TLKind.Long, int v):
                w.Int64(v);
                break;
            case (TLKind.Double, double v):
                w.Double(v);
                break;
            case (TLKind.String or TLKind.Bytes, byte[] d):
                w.Bytes(d);
                break;
            case (TLKind.String or TLKind.Bytes, string s):
                w.Bytes(Encoding.UTF8.GetBytes(s));
                break;
            case (TLKind.Int128, TLRaw { Data.Length: 16 } r):
                w.Raw(r.Data);
                break;
            case (TLKind.Int256, TLRaw { Data.Length: 32 } r):
                w.Raw(r.Data);
                break;
            case (TLKind.Bool, bool b):
                w.UInt32(b ? BoolTrueId : BoolFalseId);
                break;
            case (TLKind.Vector, List<object> items):
                if (type.BoxedVector)
                {
                    w.UInt32(VectorId);
                }

                w.Int32(items.Count);
                foreach (var item in items)
                {
                    EncodeValue(item, type.Inner!, w);
                }

                break;
            case (TLKind.Boxed, TLObject o):
                EncodeBoxed(o, w);
                break;
            case (TLKind.Boxed, TLSerialized s):
                w.Raw(s.Data);
                break;
            case (TLKind.Bare, TLObject o):
                EncodeFields(o, BareCombinator(type.Name, o.Name), w);
                break;
            default:
                throw new TelegramException(TelegramErrorKind.MissingField, $"type mismatch for {type.Kind} {type.Name}");
        }
    }

    private TLCombinator BareCombinator(string name, string? fallback = null)
    {
        if (name.StartsWith('%'))
        {
            if (_byType.TryGetValue(name[1..], out var only) && only.Count == 1)
            {
                return only[0];
            }

            return fallback is not null ? Combinator(fallback) : throw new TelegramException(TelegramErrorKind.UnknownConstructor, name);
        }

        return Combinator(name);
    }

    // MARK: Decoding

    public object Decode(byte[] data, string typeText) => DecodeValue(TLType.Parse(typeText), new TLReader(data));

    public TLObject DecodeObject(byte[] data, string typeText)
        => Decode(data, typeText) as TLObject ?? throw new TelegramException(TelegramErrorKind.Malformed);

    public object DecodeValue(TLType type, TLReader r)
    {
        switch (type.Kind)
        {
            case TLKind.Flags or TLKind.Int:
                return r.Int32();
            case TLKind.Long:
                return r.Int64();
            case TLKind.Double:
                return r.Double();
            case TLKind.String or TLKind.Bytes:
                return r.Bytes();
            case TLKind.Int128:
                return new TLRaw(r.Raw(16));
            case TLKind.Int256:
                return new TLRaw(r.Raw(32));
            case TLKind.TrueFlag:
                return true;
            case TLKind.Bool:
                return r.UInt32() switch
                {
                    BoolTrueId => true,
                    BoolFalseId => false,
                    _ => throw new TelegramException(TelegramErrorKind.Malformed),
                };
            case TLKind.Vector:
                if (type.BoxedVector)
                {
                    var id = r.UInt32();
                    if (id == GzipPackedId)
                    {
                        return DecodeValue(type, new TLReader(TelegramGzip.Inflate(r.Bytes())));
                    }

                    if (id != VectorId)
                    {
                        throw new TelegramException(TelegramErrorKind.Malformed);
                    }
                }

                var count = r.Int32();
                if (count < 0 || count > r.Remaining)
                {
                    throw new TelegramException(TelegramErrorKind.Malformed);
                }

                var items = new List<object>(count);
                for (var i = 0; i < count; i++)
                {
                    items.Add(DecodeValue(type.Inner!, r));
                }

                return items;
            case TLKind.Boxed:
                return DecodeBoxedObject(r);
            default:
                return DecodeFields(BareCombinator(type.Name), r);
        }
    }

    public TLObject DecodeBoxedObject(TLReader r)
    {
        var id = r.UInt32();
        if (id == GzipPackedId)
        {
            return DecodeBoxedObject(new TLReader(TelegramGzip.Inflate(r.Bytes())));
        }

        if (id == BoolTrueId)
        {
            return new TLObject("boolTrue");
        }

        if (id == BoolFalseId)
        {
            return new TLObject("boolFalse");
        }

        var c = ById(id) ?? throw new TelegramException(TelegramErrorKind.UnknownConstructor, $"#{id:x8}");
        return DecodeFields(c, r);
    }

    private TLObject DecodeFields(TLCombinator c, TLReader r)
    {
        var obj = new TLObject(c.Name);
        foreach (var param in c.Params)
        {
            if (param.Condition is { } cond)
            {
                if (obj.Int(cond.Field) is not { } flags || (unchecked((uint)flags) & (1u << cond.Bit)) == 0)
                {
                    continue;
                }
            }

            obj.Fields[param.Name] = DecodeValue(param.Type, r);
        }

        return obj;
    }
}

// MARK: - gzip

internal static class TelegramGzip
{
    /// <summary>Unpacks <c>gzip_packed</c> content.</summary>
    public static byte[] Inflate(byte[] data)
    {
        if (data.Length < 18 || data[0] != 0x1f || data[1] != 0x8b || data[2] != 8)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }

        try
        {
            using var input = new MemoryStream(data);
            using var gzip = new GZipStream(input, CompressionMode.Decompress);
            using var output = new MemoryStream();
            gzip.CopyTo(output);
            return output.ToArray();
        }
        catch (InvalidDataException)
        {
            throw new TelegramException(TelegramErrorKind.Malformed);
        }
    }
}
