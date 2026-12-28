// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Media;

namespace FileFluss.App.Views.Layout;

/// <summary>A thin progress or usage bar (macOS <c>MeterBar</c>). Drawn directly: it changes several times a second.</summary>
public sealed class MeterBar : FrameworkElement
{
    public static readonly DependencyProperty FractionProperty = DependencyProperty.Register(
        nameof(Fraction), typeof(double), typeof(MeterBar), new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FillProperty = DependencyProperty.Register(
        nameof(Fill), typeof(Brush), typeof(MeterBar), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty TrackProperty = DependencyProperty.Register(
        nameof(Track), typeof(Brush), typeof(MeterBar), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    /// <summary>The fill is up to who uses it: set here it would win over the style that turns a nearly full account's bar orange.</summary>
    public MeterBar()
    {
        Height = 4;
        VerticalAlignment = VerticalAlignment.Center;
        IsHitTestVisible = false;
        SetResourceReference(TrackProperty, "LayoutTrackBrush");
    }

    /// <summary>From 0 to 1.</summary>
    public double Fraction
    {
        get => (double)GetValue(FractionProperty);
        set => SetValue(FractionProperty, value);
    }

    public Brush? Fill
    {
        get => (Brush?)GetValue(FillProperty);
        set => SetValue(FillProperty, value);
    }

    public Brush? Track
    {
        get => (Brush?)GetValue(TrackProperty);
        set => SetValue(TrackProperty, value);
    }

    protected override void OnRender(DrawingContext drawingContext)
    {
        var (width, height) = (RenderSize.Width, RenderSize.Height);
        var radius = height / 2;
        drawingContext.DrawRoundedRectangle(Track, null, new Rect(0, 0, width, height), radius, radius);
        var filled = width * (double.IsNaN(Fraction) ? 0 : Math.Clamp(Fraction, 0, 1));
        if (filled <= 0)
        {
            return;
        }

        // Clipped to the track's shape, so a bar of one or two per cent has round ends too.
        drawingContext.PushClip(new RectangleGeometry(new Rect(0, 0, width, height), radius, radius));
        drawingContext.DrawRoundedRectangle(Fill, null, new Rect(0, 0, filled, height), radius, radius);
        drawingContext.Pop();
    }
}

/// <summary>The transfers' overall progress as a ring, around the toolbar button's icon. Draws nothing without a <see cref="Fraction"/>.</summary>
public sealed class ProgressRing : FrameworkElement
{
    private const double Thickness = 2;

    public static readonly DependencyProperty FractionProperty = DependencyProperty.Register(
        nameof(Fraction), typeof(double?), typeof(ProgressRing), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FillProperty = DependencyProperty.Register(
        nameof(Fill), typeof(Brush), typeof(ProgressRing), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty TrackProperty = DependencyProperty.Register(
        nameof(Track), typeof(Brush), typeof(ProgressRing), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public ProgressRing()
    {
        Width = Height = 20;
        IsHitTestVisible = false;
        SetResourceReference(FillProperty, "LayoutProgressBrush");
        SetResourceReference(TrackProperty, "LayoutTrackBrush");
    }

    public double? Fraction
    {
        get => (double?)GetValue(FractionProperty);
        set => SetValue(FractionProperty, value);
    }

    public Brush? Fill
    {
        get => (Brush?)GetValue(FillProperty);
        set => SetValue(FillProperty, value);
    }

    public Brush? Track
    {
        get => (Brush?)GetValue(TrackProperty);
        set => SetValue(TrackProperty, value);
    }

    protected override void OnRender(DrawingContext drawingContext)
    {
        if (Fraction is not { } fraction)
        {
            return;
        }

        var center = new Point(RenderSize.Width / 2, RenderSize.Height / 2);
        var radius = (Math.Min(RenderSize.Width, RenderSize.Height) - Thickness) / 2;
        drawingContext.DrawEllipse(null, new Pen(Track, Thickness), center, radius, radius);
        fraction = Math.Clamp(fraction, 0, 1);
        var pen = new Pen(Fill, Thickness) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        if (fraction >= 0.999)
        {
            drawingContext.DrawEllipse(null, pen, center, radius, radius);
            return;
        }

        if (fraction <= 0)
        {
            return;
        }

        var angle = fraction * 2 * Math.PI;
        var arc = new StreamGeometry();
        using (var context = arc.Open())
        {
            context.BeginFigure(new Point(center.X, center.Y - radius), isFilled: false, isClosed: false);
            context.ArcTo(
                new Point(center.X + (radius * Math.Sin(angle)), center.Y - (radius * Math.Cos(angle))),
                new Size(radius, radius), 0, isLargeArc: angle > Math.PI, SweepDirection.Clockwise, isStroked: true, isSmoothJoin: false);
        }

        arc.Freeze();
        drawingContext.DrawGeometry(null, pen, arc);
    }
}
