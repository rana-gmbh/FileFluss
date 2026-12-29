// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows.Media;
using FileFluss.App.Mvvm;
using FileFluss.App.Services;
using FileFluss.Core.Formatting;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Native;
using static FileFluss.Core.Localization;

namespace FileFluss.App.ViewModels;

/// <summary>One row of a file list: an item plus everything the columns display.</summary>
public sealed class FileRowViewModel : Observable
{
    private readonly bool _isLocal;
    private readonly bool _hideExtension;
    private readonly CloudProvider? _previewSource;
    private ImageSource? _icon;
    private ImageSource? _thumbnail;
    private bool _iconLoaded;
    private ImageSource? _tileIcon;
    private ImageSource? _tileThumbnail;
    private bool _tileIconLoaded;
    private string? _kind;
    private bool _isRenaming;
    private string _editName = string.Empty;
    private bool _isCut;
    private bool _isDropTarget;
    private long? _folderSize;
    private IReadOnlyList<FileTag> _tags = FileTags.None;
    private IReadOnlyList<TagColor> _tagColors = [];
    private VaultFolderState? _vault;

    /// <param name="previewSource">The cloud account whose service (or a small download) gives this row's gallery tile a preview; null for local files, archives and the offline index.</param>
    public FileRowViewModel(CloudFileItem item, bool isLocal, bool hideExtension, CloudProvider? previewSource = null)
    {
        Item = item;
        _isLocal = isLocal;
        _hideExtension = hideExtension;
        _previewSource = previewSource;
    }

    public CloudFileItem Item { get; }

    /// <summary>Whether a refreshed listing can keep this row (with its icon, thumbnail and folder size) for <paramref name="item"/>.</summary>
    public bool CanReuseFor(CloudFileItem item, bool isLocal, bool hideExtension, CloudProvider? previewSource = null)
        => _isLocal == isLocal && _hideExtension == hideExtension && ReferenceEquals(_previewSource, previewSource) && Item == item;

    public string Name => Item.Name;

    public string Path => Item.Path;

    public bool IsDirectory => Item.IsDirectory;

    public bool IsDrive => Item.IconOverride?.StartsWith("drive", StringComparison.Ordinal) == true;

    public string DisplayName
        => _hideExtension && !Item.IsDirectory && System.IO.Path.HasExtension(Item.Name) && !Item.Name.StartsWith('.')
            ? System.IO.Path.GetFileNameWithoutExtension(Item.Name)
            : Item.Name;

    /// <summary>Hidden files are shown dimmed, as Explorer does, when "show hidden" is on.</summary>
    public double Opacity => IsCut || Item.IsHidden ? 0.55 : 1.0;

    public bool IsCut
    {
        get => _isCut;
        set
        {
            if (Set(ref _isCut, value))
            {
                OnPropertyChanged(nameof(Opacity));
            }
        }
    }

    // MARK: - Tags

    /// <summary>
    /// The item's tags. Filled in after the listing, from FileFluss's own record: the row is
    /// on screen first and gains its dots a moment later.
    /// </summary>
    public IReadOnlyList<FileTag> Tags
    {
        get => _tags;
        set
        {
            if (_tags.SameAs(value))
            {
                return;
            }

            var tintBefore = FolderTint;
            _tags = value;
            _tagColors = value.DotColors();
            OnPropertyChanged();
            OnPropertyChanged(nameof(TagColors));
            if (tintBefore != FolderTint)
            {
                // A folder shows its tag in its colour too.
                OnPropertyChanged(nameof(Icon));
                OnPropertyChanged(nameof(TileImage));
            }
        }
    }

    /// <summary>The colours of the dots beside the name.</summary>
    public IReadOnlyList<TagColor> TagColors => _tagColors;

    /// <summary>The colour an ordinary folder is drawn in; drives and synthetic rows keep their own icon.</summary>
    private TagColor? FolderTint => IsPlainFolder ? _tags.FolderTint() : null;

    private bool IsPlainFolder => Item.IsDirectory && !IsDrive && Item.IconOverride is null;

    /// <summary>
    /// A folder in its tag's colour, or without one in the colour the window's layout gives
    /// folders; a vault's with its lock on top.
    /// </summary>
    private ImageSource? Tinted(ImageSource? icon)
        => Coloured(icon) is { } coloured && _vault is { } vault ? Views.VaultFolderIcon.Apply(coloured, vault) : Coloured(icon);

    private ImageSource? Coloured(ImageSource? icon)
        => icon is null ? null
            : FolderTint is { } tag ? Views.TagIconTint.Apply(icon, tag)
            : LayoutTheme.FolderTint is { } tint && IsPlainFolder ? Views.TagIconTint.Apply(icon, tint)
            : icon;

    /// <summary>
    /// The Cryptomator vault this folder is, drawn with a lock and named in the Kind column.
    /// Like the tags it is filled in once the rows are there.
    /// </summary>
    public VaultFolderState? Vault
    {
        get => _vault;
        set
        {
            if (!IsPlainFolder || !Set(ref _vault, value))
            {
                return;
            }

            OnPropertyChanged(nameof(Icon));
            OnPropertyChanged(nameof(TileImage));
            OnPropertyChanged(nameof(KindText));
            OnPropertyChanged(nameof(ToolTip));
        }
    }

    /// <summary>The window's layout changed the colour of folders.</summary>
    public void OnFolderColorChanged()
    {
        if (IsPlainFolder)
        {
            OnPropertyChanged(nameof(Icon));
            OnPropertyChanged(nameof(TileImage));
        }
    }

    /// <summary>
    /// The type icon, or — for local images and PDFs, as on macOS — a content thumbnail once
    /// it has been made. Read only while the row is on screen (the list virtualizes), so only
    /// visible rows ask for thumbnails; one that scrolled away before its turn asks again
    /// when it comes back.
    /// </summary>
    public ImageSource? Icon
    {
        get
        {
            if (_thumbnail is not null)
            {
                return _thumbnail;
            }

            if (!_iconLoaded)
            {
                // Folder, drive and program icons are read from the item itself on a background
                // thread; the generic type icon shows meanwhile (never a blocked UI thread).
                var (icon, isFinal) = IconCache.ForRow(Item, _isLocal, IsDrive, 16, OnIconLoaded);
                _icon = icon ?? _icon;
                _iconLoaded = isFinal;
            }

            if (ThumbnailCache.ShouldUseThumbnail(Item, _isLocal) && !IsDrive)
            {
                _thumbnail = ThumbnailCache.Get(Item, OnThumbnailLoaded);
                if (_thumbnail is not null)
                {
                    return _thumbnail;
                }
            }

            return Tinted(_icon);
        }
    }

    /// <summary>The size gallery tiles ask the shell for: its 256-px jumbo icons.</summary>
    private const double TileIconDips = 256;

    /// <summary>
    /// The image on the row's gallery tile (macOS gallery view): a content thumbnail for local
    /// files the shell can draw — images, videos, PDFs, documents — and for cloud photos,
    /// videos and PDFs a preview from the service or a small download; otherwise the large
    /// type icon. Like <see cref="Icon"/> it is only read while the tile is on screen.
    /// </summary>
    public ImageSource? TileImage
    {
        get
        {
            if (_tileThumbnail is not null)
            {
                return _tileThumbnail;
            }

            if (!_tileIconLoaded)
            {
                var (icon, isFinal) = IconCache.ForRow(Item, _isLocal, IsDrive, TileIconDips, OnTileIconLoaded);
                _tileIcon = icon ?? _tileIcon;
                _tileIconLoaded = isFinal;
            }

            if (!IsDrive && ThumbnailCache.ShouldUseGalleryThumbnail(Item, _isLocal))
            {
                _tileThumbnail = ThumbnailCache.Get(Item, OnTileThumbnailLoaded, ThumbnailCache.GalleryPixelSize);
                if (_tileThumbnail is not null)
                {
                    return _tileThumbnail;
                }
            }
            else if (_previewSource is not null && CloudThumbnailRules.WantsThumbnail(Item))
            {
                _tileThumbnail = CloudThumbnailCache.Get(_previewSource, Item, OnTileThumbnailLoaded, ThumbnailCache.GalleryPixelSize);
                if (_tileThumbnail is not null)
                {
                    return _tileThumbnail;
                }
            }

            return Tinted(_tileIcon);
        }
    }

    private void OnTileIconLoaded(ImageSource icon)
    {
        _tileIconLoaded = true;
        if (!ReferenceEquals(icon, _tileIcon))
        {
            _tileIcon = icon;
            OnPropertyChanged(nameof(TileImage));
        }
    }

    private void OnTileThumbnailLoaded(ImageSource thumbnail)
    {
        if (_tileThumbnail is null)
        {
            _tileThumbnail = thumbnail;
            OnPropertyChanged(nameof(TileImage));
        }
    }

    private void OnIconLoaded(ImageSource icon)
    {
        _iconLoaded = true;
        if (!ReferenceEquals(icon, _icon))
        {
            _icon = icon;
            OnPropertyChanged(nameof(Icon));
        }
    }

    private void OnThumbnailLoaded(ImageSource thumbnail)
    {
        if (_thumbnail is null)
        {
            _thumbnail = thumbnail;
            OnPropertyChanged(nameof(Icon));
        }
    }

    public string SizeText
    {
        get
        {
            if (IsDrive)
            {
                return Item.Size > 0 ? ByteFormatter.Format(Item.Size) : string.Empty;
            }

            if (Item.IsDirectory)
            {
                return _folderSize is { } size ? ByteFormatter.Format(size) : "--";
            }

            return ByteFormatter.Format(Item.Size);
        }
    }

    /// <summary>Filled in by "Calculate Folder Size" so the Size column can show it.</summary>
    public long? FolderSize
    {
        get => _folderSize;
        set
        {
            if (Set(ref _folderSize, value))
            {
                OnPropertyChanged(nameof(SizeText));
            }
        }
    }

    public long SortSize => Item.IsDirectory ? _folderSize ?? -1 : Item.Size;

    public string DateText => Item.HasKnownModificationDate ? Item.ModificationDate.ToString("g", Culture) : "--";

    public string CreatedText => Item.CreationDate > CloudFileItem.UnknownDate ? Item.CreationDate.ToString("g", Culture) : "--";

    public string KindText => _vault is null ? TypeText : L("Cryptomator vault");

    /// <summary>The kind lists sort by: a vault keeps its place among the folders, whether or not it is known yet to be one.</summary>
    public string TypeText => _kind ??= ComputeKind();

    private string ComputeKind()
    {
        if (Item.KindOverride is { } kind)
        {
            return kind;
        }

        if (IsDrive)
        {
            return L("Drive");
        }

        if (Item.Role == CloudItemRole.VirtualContainer)
        {
            return L("Folder");
        }

        return ShellIcons.TypeName(Item.Name, Item.IsDirectory);
    }

    public string ToolTip => _vault is not null ? $"{Item.Name}\n{KindText}" : Item.IsDirectory ? Item.Name : $"{Item.Name}\n{SizeText} · {DateText}";

    // MARK: - Inline rename

    public bool IsRenaming
    {
        get => _isRenaming;
        set => Set(ref _isRenaming, value);
    }

    public string EditName
    {
        get => _editName;
        set => Set(ref _editName, value);
    }

    // MARK: - Drag & drop

    public bool IsDropTarget
    {
        get => _isDropTarget;
        set => Set(ref _isDropTarget, value);
    }

    public bool AcceptsDrops => Item.IsDirectory && Item.Role != CloudItemRole.VirtualContainer;

    public override string ToString() => Name;

    /// <summary>Dates and sizes are formatted in the chosen language; re-read them.</summary>
    public void OnLanguageChanged()
    {
        _kind = null;
        OnAllPropertiesChanged();
    }
}
