// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using FileFluss.App.Tests.Support;
using FileFluss.App.Views.Dialogs;

namespace FileFluss.App.Tests;

/// <summary>The buttons of a dialog are all inside it, however many there are.</summary>
public sealed class MessageDialogTests
{
    [Theory]
    [InlineData("Cancel", "Copy Encrypted…", "Move", "Copy")]
    [InlineData("Abbrechen", "Verschlüsselt kopieren…", "Verschieben", "Kopieren")]
    public void NoButtonIsCutOff(params string[] captions) => Bench.OnSta(() =>
    {
        var dialog = new MessageDialog("Move or Copy?", "What would you like to do?", DialogIcon.Question,
            [.. captions.Select(c => new DialogButton(c, c))], null, false)
        {
            WindowStartupLocation = WindowStartupLocation.Manual,
            Left = -10000,
            ShowActivated = false,
        };
        dialog.Show();
        try
        {
            var content = (FrameworkElement)dialog.Content;
            var buttons = Descendants<Button>(content).ToList();
            Assert.Equal(captions.Length, buttons.Count);
            Assert.All(buttons, button =>
            {
                var bounds = button.TransformToAncestor(content).TransformBounds(new Rect(button.RenderSize));
                Assert.True(bounds.Left >= 0 && bounds.Right <= content.ActualWidth, $"{button.Content}: {bounds} in {content.ActualWidth}");
            });
        }
        finally
        {
            dialog.Close();
        }
    });

    private static IEnumerable<T> Descendants<T>(DependencyObject parent)
        where T : DependencyObject
        => Enumerable.Range(0, VisualTreeHelper.GetChildrenCount(parent))
            .Select(i => VisualTreeHelper.GetChild(parent, i))
            .SelectMany(child => (child is T match ? [match] : Array.Empty<T>()).Concat(Descendants<T>(child)));
}
