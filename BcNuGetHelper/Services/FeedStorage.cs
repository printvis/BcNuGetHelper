using System.Collections.Concurrent;
using Azure;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Microsoft.Extensions.Hosting;

namespace BcNuGetHelper.Services;

/// <summary>
/// Stores packages as blobs using a NuGet flat-container-friendly layout:
/// packages/{feed}/{packageIdLower}/{versionLower}/{packageIdLower}.{versionLower}.nupkg
/// The package list per feed is scanned once at startup, kept in memory and updated on upload.
/// </summary>
public class FeedStorage(BlobServiceClient blobServiceClient)
{
    private readonly BlobContainerClient _container = blobServiceClient.GetBlobContainerClient("packages");
    private readonly SemaphoreSlim _lock = new(1, 1);
    // feed -> package id -> sorted versions; snapshots replaced wholesale so reads are lock-free
    private readonly ConcurrentDictionary<string, IReadOnlyDictionary<string, IReadOnlyList<string>>> _cache =
        new(StringComparer.OrdinalIgnoreCase);

    public async Task LoadAsync(CancellationToken ct = default)
    {
        foreach (var feed in PackageBuilder.Feeds)
        {
            _cache[feed] = await ScanFeedAsync(feed, ct);
        }
    }

    public async Task SavePackageAsync(string feed, string packageId, string version, byte[] nupkg, CancellationToken ct)
    {
        feed = feed.ToLowerInvariant();
        // Ensure the feed cache exists before updating it below
        await ListPackagesAsync(feed, ct);

        await _container.CreateIfNotExistsAsync(cancellationToken: ct);
        var blob = _container.GetBlobClient(BlobPath(feed, packageId, version));
        await blob.UploadAsync(new BinaryData(nupkg), overwrite: true, cancellationToken: ct);

        await _lock.WaitAsync(ct);
        try
        {
            var current = _cache.GetValueOrDefault(feed) ?? EmptyFeed;
            var updated = current.ToDictionary(kvp => kvp.Key, kvp => kvp.Value, StringComparer.OrdinalIgnoreCase);
            var id = packageId.ToLowerInvariant();
            var v = version.ToLowerInvariant();
            var versions = updated.GetValueOrDefault(id)?.ToList() ?? [];
            if (!versions.Contains(v))
            {
                versions.Add(v);
            }
            updated[id] = VersionHelper.Sort(versions).ToList();
            _cache[feed] = updated;
        }
        finally
        {
            _lock.Release();
        }
    }

    public async Task<IReadOnlyList<string>> GetVersionsAsync(string feed, string packageId, CancellationToken ct)
    {
        var packages = await ListPackagesAsync(feed, ct);
        return packages.GetValueOrDefault(packageId.ToLowerInvariant()) ?? [];
    }

    public async Task<IReadOnlyDictionary<string, IReadOnlyList<string>>> ListPackagesAsync(string feed, CancellationToken ct)
    {
        feed = feed.ToLowerInvariant();
        if (_cache.TryGetValue(feed, out var packages))
        {
            return packages;
        }

        await _lock.WaitAsync(ct);
        try
        {
            if (!_cache.TryGetValue(feed, out packages))
            {
                packages = await ScanFeedAsync(feed, ct);
                _cache[feed] = packages;
            }
            return packages;
        }
        finally
        {
            _lock.Release();
        }
    }

    /// <summary>Deletes every version of the given package ids from a feed and refreshes the cache.</summary>
    public async Task DeletePackageIdsAsync(string feed, IReadOnlyCollection<string> packageIds, CancellationToken ct)
    {
        feed = feed.ToLowerInvariant();
        if (packageIds.Count == 0)
        {
            return;
        }
        foreach (var id in packageIds)
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: $"{feed}/{id.ToLowerInvariant()}/", cancellationToken: ct))
            {
                await _container.DeleteBlobIfExistsAsync(blob.Name, cancellationToken: ct);
            }
        }

        await _lock.WaitAsync(ct);
        try
        {
            _cache[feed] = await ScanFeedAsync(feed, ct);
        }
        finally
        {
            _lock.Release();
        }
    }

    /// <summary>Deletes a single version of the given package ids from a feed and refreshes the cache.</summary>
    public async Task DeletePackageVersionsAsync(string feed, IReadOnlyCollection<string> packageIds, string version, CancellationToken ct)
    {
        feed = feed.ToLowerInvariant();
        if (packageIds.Count == 0)
        {
            return;
        }
        var v = version.ToLowerInvariant();
        foreach (var id in packageIds)
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: $"{feed}/{id.ToLowerInvariant()}/{v}/", cancellationToken: ct))
            {
                await _container.DeleteBlobIfExistsAsync(blob.Name, cancellationToken: ct);
            }
        }

        await _lock.WaitAsync(ct);
        try
        {
            _cache[feed] = await ScanFeedAsync(feed, ct);
        }
        finally
        {
            _lock.Release();
        }
    }

    /// <summary>Deletes the logos associated with the given package ids.</summary>
    public async Task DeleteLogosAsync(IReadOnlyCollection<string> packageIds, CancellationToken ct)
    {
        foreach (var id in packageIds)
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: $"logos/{id.ToLowerInvariant()}/", cancellationToken: ct))
            {
                await _container.DeleteBlobIfExistsAsync(blob.Name, cancellationToken: ct);
            }
        }
    }

    /// <summary>Deletes a single version's logo for the given package ids.</summary>
    public async Task DeleteLogoVersionsAsync(IReadOnlyCollection<string> packageIds, string version, CancellationToken ct)
    {
        var v = version.ToLowerInvariant();
        foreach (var id in packageIds)
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: $"logos/{id.ToLowerInvariant()}/{v}/", cancellationToken: ct))
            {
                await _container.DeleteBlobIfExistsAsync(blob.Name, cancellationToken: ct);
            }
        }
    }

    /// <summary>Deletes every package (and logo) from all feeds.</summary>
    public async Task DeleteAllAsync(CancellationToken ct)
    {
        await foreach (var blob in _container.GetBlobsAsync(cancellationToken: ct))
        {
            await _container.DeleteBlobIfExistsAsync(blob.Name, cancellationToken: ct);
        }

        await _lock.WaitAsync(ct);
        try
        {
            foreach (var feed in PackageBuilder.Feeds)
            {
                _cache[feed] = EmptyFeed;
            }
        }
        finally
        {
            _lock.Release();
        }
    }

    private static readonly IReadOnlyDictionary<string, IReadOnlyList<string>> EmptyFeed =
        new Dictionary<string, IReadOnlyList<string>>(StringComparer.OrdinalIgnoreCase);

    private async Task<IReadOnlyDictionary<string, IReadOnlyList<string>>> ScanFeedAsync(string feed, CancellationToken ct)
    {
        var result = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
        try
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: $"{feed}/", cancellationToken: ct))
            {
                var segments = blob.Name.Split('/');
                if (segments.Length != 4)
                {
                    continue;
                }
                if (!result.TryGetValue(segments[1], out var versions))
                {
                    versions = [];
                    result[segments[1]] = versions;
                }
                versions.Add(segments[2]);
            }
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
        {
            // No packages uploaded yet
        }
        return result.ToDictionary(
            kvp => kvp.Key,
            kvp => (IReadOnlyList<string>)VersionHelper.Sort(kvp.Value.Distinct()).ToList(),
            StringComparer.OrdinalIgnoreCase);
    }

    public async Task<Stream?> OpenPackageAsync(string feed, string packageId, string version, CancellationToken ct)
    {
        var blob = _container.GetBlobClient(BlobPath(feed, packageId, version));
        if (!await blob.ExistsAsync(ct))
        {
            // Fall back to matching on normalized version (e.g. 1.0.0 vs 1.0.0.0)
            var match = (await GetVersionsAsync(feed, packageId, ct))
                .FirstOrDefault(v => VersionHelper.AreEqual(v, version));
            if (match is null)
            {
                return null;
            }
            blob = _container.GetBlobClient(BlobPath(feed, packageId, match));
        }

        try
        {
            return await blob.OpenReadAsync(cancellationToken: ct);
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.BlobNotFound)
        {
            return null;
        }
    }

    private static string BlobPath(string feed, string packageId, string version)
    {
        var id = packageId.ToLowerInvariant();
        var v = version.ToLowerInvariant();
        return $"{feed}/{id}/{v}/{id}.{v}.nupkg";
    }

    public async Task SaveLogoAsync(string packageId, string version, byte[] content, string contentType, CancellationToken ct)
    {
        await _container.CreateIfNotExistsAsync(cancellationToken: ct);
        var blob = _container.GetBlobClient(LogoBlobPath(packageId, version));
        await blob.UploadAsync(
            new BinaryData(content),
            new BlobUploadOptions { HttpHeaders = new BlobHttpHeaders { ContentType = contentType } },
            ct);
    }

    public async Task<(Stream Content, string ContentType)?> OpenLogoAsync(string packageId, string? version, CancellationToken ct)
    {
        // Logos are app-level; resolve against the apps feed versions (default to the latest).
        var versions = await GetVersionsAsync(PackageBuilder.FeedApps, packageId, ct);
        var resolved = version is null
            ? versions.LastOrDefault()
            : versions.FirstOrDefault(v => VersionHelper.AreEqual(v, version)) ?? version;
        if (resolved is null)
        {
            return null;
        }

        var blob = _container.GetBlobClient(LogoBlobPath(packageId, resolved));
        try
        {
            var response = await blob.DownloadStreamingAsync(cancellationToken: ct);
            return (response.Value.Content, response.Value.Details.ContentType ?? "application/octet-stream");
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.BlobNotFound)
        {
            return null;
        }
    }

    private static string LogoBlobPath(string packageId, string version) =>
        $"logos/{packageId.ToLowerInvariant()}/{version.ToLowerInvariant()}/logo";

    // Dependency apps (the build's dependency artifact) live next to the app nupkg, in a
    // "dependencies" subfolder so the feed scan ignores them and deleting the app package removes
    // them too. Kept per app+version so runtime packages can be regenerated for new BC versions.
    public async Task SaveDependencyAsync(string packageId, string version, string fileName, byte[] content, CancellationToken ct)
    {
        await _container.CreateIfNotExistsAsync(cancellationToken: ct);
        var blob = _container.GetBlobClient(DependencyPath(packageId, version, fileName));
        await blob.UploadAsync(new BinaryData(content), overwrite: true, cancellationToken: ct);
    }

    public async Task<IReadOnlyList<string>> ListDependencyFileNamesAsync(string packageId, string version, CancellationToken ct)
    {
        var prefix = $"{PackageBuilder.FeedApps}/{packageId.ToLowerInvariant()}/{version.ToLowerInvariant()}/dependencies/";
        var names = new List<string>();
        try
        {
            await foreach (var blob in _container.GetBlobsAsync(prefix: prefix, cancellationToken: ct))
            {
                names.Add(blob.Name[prefix.Length..]);
            }
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
        {
            // No dependencies stored yet
        }
        return names;
    }

    public async Task<Stream?> OpenDependencyAsync(string packageId, string version, string fileName, CancellationToken ct)
    {
        var blob = _container.GetBlobClient(DependencyPath(packageId, version, fileName));
        try
        {
            return await blob.OpenReadAsync(cancellationToken: ct);
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.BlobNotFound)
        {
            return null;
        }
    }

    private static string DependencyPath(string packageId, string version, string fileName) =>
        $"{PackageBuilder.FeedApps}/{packageId.ToLowerInvariant()}/{version.ToLowerInvariant()}/dependencies/{Path.GetFileName(fileName)}";

    // An app uploaded with runtime=false carries a marker next to its app nupkg, so the scheduled
    // regeneration leaves it alone. The extra path segments keep it out of the feed scan, and
    // deleting the app package removes it too.
    public async Task SetRuntimeDisabledAsync(string packageId, string version, bool disabled, CancellationToken ct)
    {
        var blob = _container.GetBlobClient(RuntimeDisabledPath(packageId, version));
        if (disabled)
        {
            await _container.CreateIfNotExistsAsync(cancellationToken: ct);
            await blob.UploadAsync(new BinaryData("disabled"), overwrite: true, cancellationToken: ct);
        }
        else
        {
            try
            {
                await blob.DeleteIfExistsAsync(cancellationToken: ct);
            }
            catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
            {
                // Nothing stored yet
            }
        }
    }

    public async Task<bool> IsRuntimeDisabledAsync(string packageId, string version, CancellationToken ct)
    {
        try
        {
            return await _container.GetBlobClient(RuntimeDisabledPath(packageId, version)).ExistsAsync(ct);
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
        {
            return false;
        }
    }

    private static string RuntimeDisabledPath(string packageId, string version) =>
        $"{PackageBuilder.FeedApps}/{packageId.ToLowerInvariant()}/{version.ToLowerInvariant()}/runtime/disabled";

    /// <summary>
    /// Returns the publisher.name of the app a package id belongs to: the app and symbols packages
    /// (publisher.name.appId), the runtime indirect package (publisher.name.runtime.appId) and the
    /// compiled runtime packages (publisher.name.runtime-version). Null if the id doesn't follow the convention.
    /// </summary>
    public static string? GetAppPrefix(string packageId)
    {
        var parts = packageId.ToLowerInvariant().Split('.');
        if (parts.Length < 3 || parts[0].Length == 0 || parts[1].Length == 0)
        {
            return null;
        }
        var kind = parts[2];
        var isAppPackage = Guid.TryParse(kind, out _)
            || kind == "runtime"
            || kind.StartsWith("runtime-", StringComparison.Ordinal);
        return isAppPackage ? $"{parts[0]}.{parts[1]}" : null;
    }

    // A private app has a marker blob per publisher.name (shared by its app, symbols and runtime
    // packages) outside the feed prefixes, so the feed scan ignores it. It is read per request
    // instead of cached, so a change is effective on every function app instance at once.
    public async Task SetPrivateAsync(string appPrefix, bool isPrivate, CancellationToken ct)
    {
        var blob = _container.GetBlobClient(PrivateMarkerPath(appPrefix));
        if (isPrivate)
        {
            await _container.CreateIfNotExistsAsync(cancellationToken: ct);
            await blob.UploadAsync(new BinaryData("private"), overwrite: true, cancellationToken: ct);
        }
        else
        {
            try
            {
                await blob.DeleteIfExistsAsync(cancellationToken: ct);
            }
            catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
            {
                // Nothing stored yet
            }
        }
    }

    public async Task<bool> IsPrivateAsync(string packageId, CancellationToken ct)
    {
        var prefix = GetAppPrefix(packageId);
        if (prefix is null)
        {
            return false;
        }
        try
        {
            return await _container.GetBlobClient(PrivateMarkerPath(prefix)).ExistsAsync(ct);
        }
        catch (RequestFailedException ex) when (ex.ErrorCode == BlobErrorCode.ContainerNotFound)
        {
            return false;
        }
    }

    /// <summary>Removes the private markers of apps that were deleted entirely.</summary>
    public async Task DeletePrivateMarkersAsync(IEnumerable<string> appPrefixes, CancellationToken ct)
    {
        foreach (var prefix in appPrefixes)
        {
            await SetPrivateAsync(prefix, isPrivate: false, ct);
        }
    }

    private static string PrivateMarkerPath(string appPrefix) => $"private/{appPrefix.ToLowerInvariant()}";
}

/// <summary>Scans the package blobs into memory during startup.</summary>
public class FeedStorageLoader(FeedStorage storage) : IHostedService
{
    public Task StartAsync(CancellationToken cancellationToken) => storage.LoadAsync(cancellationToken);

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;
}
