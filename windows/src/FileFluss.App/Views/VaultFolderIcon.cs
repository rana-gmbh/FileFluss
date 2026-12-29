// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media;
using FileFluss.Core.Models;

namespace FileFluss.App.Views;

/// <summary>
/// The folder of a Cryptomator vault: the folder's icon with a round badge in its lower right
/// corner, a closed lock or — green — an open one (macOS <c>FileTypeIcon.folderIcon(vault:)</c>).
/// A badge rather than a lock on the folder itself: it reads at the lists' 16 pixels and on
/// every colour a folder can have.
/// </summary>
public static class VaultFolderIcon
{
    /// <summary>The icon is composed on a square of this side; as a drawing it stays sharp at every size.</summary>
    private const double Side = 32;

    private static readonly Geometry Closed = Frozen("M 20.3,22.3 H 25.8 A 1,1 0 0 1 26.8,23.3 V 27 A 1,1 0 0 1 25.8,28 H 20.3 A 1,1 0 0 1 19.3,27 V 23.3 A 1,1 0 0 1 20.3,22.3 Z");
    private static readonly Geometry ClosedShackle = Frozen("M 20.9,22.6 V 20.6 A 2.15,2.15 0 0 1 25.2,20.6 V 22.6");
    private static readonly Geometry Open = Frozen("M 18.9,22.3 H 23.5 A 1,1 0 0 1 24.5,23.3 V 26.9 A 1,1 0 0 1 23.5,27.9 H 18.9 A 1,1 0 0 1 17.9,26.9 V 23.3 A 1,1 0 0 1 18.9,22.3 Z");
    private static readonly Geometry OpenShackle = Frozen("M 23,22.6 V 20.6 A 2,2 0 0 1 27,20.6 V 21.8");

    private static readonly Brush LockedBrush = Frozen(Color.FromRgb(0x33, 0x33, 0x33));
    private static readonly Brush UnlockedBrush = Frozen(Color.FromRgb(0x2E, 0x99, 0x59));

    /// <summary>The badged icons, kept for as long as the folder icon they were made from.</summary>
    private static readonly ConditionalWeakTable<ImageSource, ImageSource> LockedIcons = [];
    private static readonly ConditionalWeakTable<ImageSource, ImageSource> UnlockedIcons = [];

    public static ImageSource Apply(ImageSource folder, VaultFolderState state)
        => (state == VaultFolderState.Unlocked ? UnlockedIcons : LockedIcons).GetValue(folder, icon => Draw(icon, state));

    private static ImageSource Draw(ImageSource folder, VaultFolderState state)
    {
        var open = state == VaultFolderState.Unlocked;
        var ring = new Pen(Brushes.White, 1.12);
        var shackle = new Pen(Brushes.White, 1.3) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        var group = new DrawingGroup
        {
            Children =
            {
                new ImageDrawing(folder, new Rect(0, 0, Side, Side)),
                new GeometryDrawing(open ? UnlockedBrush : LockedBrush, ring, new EllipseGeometry(new Point(23.04, 23.04), 8.32, 8.32)),
                new GeometryDrawing(Brushes.White, null, open ? Open : Closed),
                new GeometryDrawing(null, shackle, open ? OpenShackle : ClosedShackle),
            },
        };
        var image = new DrawingImage(group);
        image.Freeze();
        return image;
    }

    private static Geometry Frozen(string path)
    {
        var geometry = Geometry.Parse(path);
        geometry.Freeze();
        return geometry;
    }

    private static Brush Frozen(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }
}
