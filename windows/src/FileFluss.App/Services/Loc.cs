// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Text;
using System.Windows;
using System.Windows.Data;
using System.Windows.Markup;
using FileFluss.Core;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Services;

/// <summary>
/// Indexer over <see cref="Localization.L(string)"/> that tells bindings to re-read when the
/// language changes — so switching language in Settings updates every open window at once,
/// like the macOS <c>LText</c>.
/// </summary>
public sealed class LocalizedStrings : INotifyPropertyChanged
{
    public static readonly LocalizedStrings Instance = new();

    private LocalizedStrings()
    {
        Localization.LanguageChanged += (_, _) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(Binding.IndexerName));
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public string this[string key] => Localization.L(key);
}

/// <summary><c>Text="{u:Loc 'Date Modified'}"</c> — a live-updating localized string.</summary>
[MarkupExtensionReturnType(typeof(object))]
public sealed class LocExtension : MarkupExtension
{
    public LocExtension()
    {
    }

    public LocExtension(string key)
    {
        Key = key;
    }

    [ConstructorArgument("key")]
    public string Key { get; set; } = string.Empty;

    public override object ProvideValue(IServiceProvider serviceProvider)
    {
        var binding = new Binding(Localized.Path(Key)) { Source = LocalizedStrings.Instance, Mode = BindingMode.OneWay };
        return binding.ProvideValue(serviceProvider);
    }
}

public static class Localized
{
    /// <summary>What <c>{u:Loc key}</c> does in XAML, for controls built in code: the text follows a change of language.</summary>
    public static void SetLocalized(this FrameworkElement element, DependencyProperty property, string key)
        => element.SetBinding(property, new Binding(Path(key)) { Source = LocalizedStrings.Instance, Mode = BindingMode.OneWay });

    /// <summary>
    /// The binding path of a text. Keys are English sentences, and a comma would start a second
    /// index: <c>^</c> takes the next character as it is.
    /// </summary>
    internal static string Path(string key)
    {
        var path = new StringBuilder("[", key.Length + 4);
        foreach (var character in key)
        {
            if (character is '^' or ',' or '[' or ']' or '(' or ')')
            {
                path.Append('^');
            }

            path.Append(character);
        }

        return path.Append(']').ToString();
    }
}
