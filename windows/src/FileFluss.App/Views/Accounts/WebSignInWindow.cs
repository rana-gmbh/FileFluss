// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Threading;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Providers;
using FileFluss.Core.Settings;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Accounts;

/// <summary>
/// A service's own sign-in page in a window of its own (macOS <c>WebSignInWindow</c>), for
/// services that guard their sign-in with a captcha. The user signs in there, on the service's
/// page; FileFluss only reads what <see cref="WebSignInRequest.Script"/> (or
/// <see cref="WebSignInRequest.ReadCookies"/>) returns once the page says the sign-in is done.
/// Nothing typed on the page passes through FileFluss.
///
/// <para>The page runs in an InPrivate profile, so its cookies, storage and cache stay in memory
/// and are gone with the window — the macOS window's non-persistent data store. WebView2 still
/// needs a user-data folder for its browser process: each sign-in gets an empty one under
/// <c>WebSignIn</c> in the app's data folder (<c>FileFluss-Debug</c> for Debug builds), deleted
/// afterwards. Anything a crash left behind goes at the next start, exit or sign-in.</para>
/// </summary>
internal sealed class WebSignInWindow : Window
{
    private static readonly string ProfilesFolder = Path.Combine(SettingsStore.DataDirectory, "WebSignIn");

    /// <summary>Folders of sign-ins still running, which a cleanup must leave alone.</summary>
    private static readonly HashSet<string> ActiveProfiles = new(StringComparer.OrdinalIgnoreCase);
    private static readonly Lock ProfilesGate = new();

    private readonly WebSignInRequest _request;
    private readonly WebView2 _webView = new();
    private readonly DispatcherTimer _poll = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly TaskCompletionSource<string?> _result = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly string _profile;
    private bool _reading;

    private WebSignInWindow(WebSignInRequest request, string profile)
    {
        _request = request;
        _profile = profile;
        Title = request.Title;
        Width = 1000;
        Height = 780;
        MinWidth = 480;
        MinHeight = 400;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Content = _webView;
        _poll.Tick += (_, _) => _ = LookForResultAsync();
        Closed += (_, _) => Finish(null);
    }

    /// <summary>Shows the page; what the script read once signed in, or null when the window was closed first. Call on the UI thread.</summary>
    public static async Task<string?> ShowAsync(Window? owner, WebSignInRequest request, CancellationToken cancellationToken)
    {
        RemoveLeftoverProfiles();
        var profile = Path.Combine(ProfilesFolder, Guid.NewGuid().ToString("N"));
        lock (ProfilesGate)
        {
            ActiveProfiles.Add(profile);
        }

        CoreWebView2Environment environment;
        try
        {
            environment = await CoreWebView2Environment.CreateAsync(browserExecutableFolder: null, userDataFolder: profile);
        }
        catch (WebView2RuntimeNotFoundException e)
        {
            Release(profile);
            SupportLogger.Shared.Log("[WebSignIn] WebView2 Runtime not installed", "accounts", LogLevel.Error);
            throw CloudProviderException.CommandFailed(
                L("This sign-in needs the Microsoft Edge WebView2 Runtime, which isn't installed on this PC. Install it from Microsoft's website, then try again."), e);
        }

        var window = new WebSignInWindow(request, profile) { Owner = owner };
        using var registration = cancellationToken.Register(() => window.Dispatcher.BeginInvoke(window.Close));
        window.Show();
        try
        {
            // InPrivate: nothing the service sets reaches the disk.
            var options = environment.CreateCoreWebView2ControllerOptions();
            options.IsInPrivateModeEnabled = true;
            await window._webView.EnsureCoreWebView2Async(environment, options);
            window._webView.CoreWebView2.NavigationCompleted += (_, _) => _ = window.LookForResultAsync();
            window._webView.CoreWebView2.Navigate(request.StartUrl.AbsoluteUri);
            window._poll.Start();
        }
        catch (Exception e) when (e is COMException or InvalidOperationException or WebView2RuntimeNotFoundException)
        {
            SupportLogger.Shared.Log($"[WebSignIn] WebView2 failed: {e.GetType().Name}", "accounts", LogLevel.Error);
            window.Close();
            throw CloudProviderException.CommandFailed(
                L("This sign-in needs the Microsoft Edge WebView2 Runtime, which isn't installed on this PC. Install it from Microsoft's website, then try again."), e);
        }

        return await window._result.Task;
    }

    /// <summary>The web app may store what we wait for a moment after it opens, and move between its pages without a navigation, so this runs every second too.</summary>
    private async Task LookForResultAsync()
    {
        if (_reading || _result.Task.IsCompleted || _webView.CoreWebView2 is not { } core
            || !Uri.TryCreate(core.Source, UriKind.Absolute, out var url) || !_request.IsSignedIn(url))
        {
            return;
        }

        _reading = true;
        try
        {
            string? value;
            if (_request.ReadCookies is { } readCookies)
            {
                var cookies = await core.CookieManager.GetCookiesAsync(string.Empty);
                value = readCookies([.. cookies.Select(c => new WebCookie(c.Name, c.Value, c.Domain))], url);
            }
            else
            {
                value = Decode(await core.ExecuteScriptAsync(_request.Script));
            }

            if (value is { Length: > 0 })
            {
                Finish(value);
            }
        }
        catch (Exception e) when (e is COMException or InvalidOperationException or ObjectDisposedException)
        {
            // The page went away under the script; the next tick tries again.
        }
        finally
        {
            _reading = false;
        }
    }

    /// <summary>ExecuteScriptAsync answers in JSON: a quoted string, or "null".</summary>
    internal static string? Decode(string json)
    {
        try
        {
            return JsonSerializer.Deserialize<JsonElement>(json) is { ValueKind: JsonValueKind.String } text ? text.GetString() : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private void Finish(string? value)
    {
        if (!_result.TrySetResult(value))
        {
            return;
        }

        _poll.Stop();
        if (IsVisible)
        {
            Close();
        }

        _webView.Dispose();
        // The browser processes let go of the profile a moment after the control is gone.
        _ = Task.Delay(TimeSpan.FromSeconds(3)).ContinueWith(_ =>
        {
            TryDelete(_profile);
            Release(_profile);
        }, TaskScheduler.Default);
    }

    private static void Release(string profile)
    {
        lock (ProfilesGate)
        {
            ActiveProfiles.Remove(profile);
        }
    }

    /// <summary>
    /// Deletes the profile folders of sign-ins no longer running: what a crash, a quick exit or a
    /// folder still in use left behind. Called at startup and exit too, so a session never stays
    /// on disk until the next web sign-in, which may never come. Best effort and quick.
    /// </summary>
    internal static void RemoveLeftoverProfiles()
    {
        try
        {
            if (!Directory.Exists(ProfilesFolder))
            {
                return;
            }

            foreach (var folder in Directory.EnumerateDirectories(ProfilesFolder))
            {
                lock (ProfilesGate)
                {
                    if (ActiveProfiles.Contains(folder))
                    {
                        continue;
                    }
                }

                TryDelete(folder);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // The folder itself can't be read; the next attempt tries again.
        }
    }

    private static void TryDelete(string folder)
    {
        try
        {
            Directory.Delete(folder, recursive: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Still in use; the next sign-in removes it.
        }
    }
}
