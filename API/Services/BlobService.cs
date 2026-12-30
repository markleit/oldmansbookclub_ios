using Azure.Identity;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Azure.Storage.Sas;

namespace BookClubApi.Services;

// Public members are `virtual` purely so the integration test suite can substitute a fake that
// returns deterministic URLs on a fake AccountHost — every real call here goes to Azure Storage
// over the network and needs an identity with the delegation roles, neither of which a CI runner
// has. Nothing in the app overrides these; if you add a public member, make it virtual too, or
// the fake will silently fall through to the real Azure client mid-test.
public class BlobService
{
    private readonly BlobServiceClient _client;
    private const string MediaContainer = "club-media";
    private const string AvatarContainer = "avatars";

    private UserDelegationKey? _cachedKey;
    private DateTimeOffset _cachedKeyExpiry;

    // #300 — a read link can't outlive the key that signed it, so how long a key is reused is how
    // much shorter than a week a link can be. The key used to be reused until an hour before it
    // expired, and links signed near the end lasted hours, or minutes. Renewed daily, every link
    // lasts at least 5 days 23 hours (7 days, less a day of reuse and GenerateFreshReadUrl's hour).
    private static readonly TimeSpan ReadKeyLifetime = TimeSpan.FromDays(7);
    private static readonly TimeSpan ReadKeyReuse = TimeSpan.FromDays(1);

    private readonly TimeProvider _time;

    private bool ReadKeyIsFresh => _cachedKeyExpiry - _time.GetUtcNow() > ReadKeyLifetime - ReadKeyReuse;
    private readonly SemaphoreSlim _keySemaphore = new(1, 1);

    // Dev and prod are two separate real Azure Storage accounts (not Azurite — SAS generation
    // goes through GetUserDelegationKeyAsync, an Azure AD user-delegation SAS, which Azurite only
    // supports via account-key SAS). Same branch pattern as Program.cs's SignalR dev/prod split.
    // NOTE: `oldmansbookclubdev` needs "Storage Blob Data Contributor" + "Storage Blob Delegator"
    // granted to whichever identity runs locally (DefaultAzureCredential falls back to your `az
    // login` session outside Azure) — without those roles, GetUserDelegationKeyAsync 403s.
    public BlobService(IHostEnvironment env, TimeProvider? time = null)
    {
        _time = time ?? TimeProvider.System;
        var accountUri = env.IsDevelopment()
            ? "https://oldmansbookclubdev.blob.core.windows.net"
            : "https://oldmansbookclubstore.blob.core.windows.net";
        _client = new BlobServiceClient(new Uri(accountUri), new DefaultAzureCredential());
    }

    /// The storage host this deployment actually writes to. Anything validating that a
    /// client-supplied media URL is one of ours has to compare against this rather than a
    /// hardcoded literal — dev and prod are different accounts (see the constructor), so a
    /// literal is necessarily wrong in one of them.
    public virtual string AccountHost => _client.Uri.Host;

    private static readonly HashSet<string> AllowedExtensions = new(StringComparer.OrdinalIgnoreCase) { "m4a", "jpg", "jpeg", "mp4" };

    public virtual async Task<(string UploadUrl, string MediaUrl)> GenerateUploadUrlAsync(Guid clubId, string? extension = null)
    {
        var ext = (extension ?? "m4a").TrimStart('.');
        if (!AllowedExtensions.Contains(ext)) ext = "m4a";  // safe default, container doesn't care
        var blobName = $"{clubId}/{Guid.NewGuid()}.{ext.ToLowerInvariant()}";
        // 60 min (was 10): large videos upload phone→blob via a background URLSession that iOS can
        // delay/suspend; a big clip on cellular can exceed a short window and 403 mid-upload. The
        // container is private and blob names are random GUIDs, so a longer write window is low-risk.
        var uploadUrl = await GenerateUserDelegationSasAsync(MediaContainer, blobName,
            BlobSasPermissions.Write | BlobSasPermissions.Create, TimeSpan.FromMinutes(60));
        // Plain URL — SAS is added fresh when serving messages, so it never expires in the DB
        var plainUrl = _client.GetBlobContainerClient(MediaContainer).GetBlobClient(blobName).Uri.ToString();
        return (uploadUrl, plainUrl);
    }

    /// #204 design v2 — where a reserved video will go: a new blob named like every other message
    /// file (`{clubId}/{guid}.{ext}`). Only a name; nothing is created in storage.
    public virtual string NewMediaBlobUrl(Guid clubId, string extension) =>
        _client.GetBlobContainerClient(MediaContainer)
            .GetBlobClient($"{clubId}/{Guid.NewGuid()}.{extension.ToLowerInvariant()}").Uri.ToString();

    /// A create-only upload link for a reserved video's blob, valid as long as the send token, so
    /// the upload can wait for the network as long as the message can. Create-only, so once the
    /// file has landed nobody holding the link can replace it — Azure refuses the overwrite with
    /// 403 UnauthorizedBlobOverwrite (checked against the dev account, 2026-10-12).
    public virtual async Task<string> GenerateVideoUploadUrlAsync(string mediaUrl, TimeSpan validity)
    {
        var (container, blobName) = SplitBlobUrl(mediaUrl)
            ?? throw new ArgumentException("Not a blob URL.", nameof(mediaUrl));
        return await GenerateUserDelegationSasAsync(container, blobName, BlobSasPermissions.Create, validity);
    }

    /// #204 design v2 — a landed file's metadata (a slot upload carries its message's details there),
    /// or null if there's no such file. Throws on anything but "not found", so a storage hiccup is
    /// retried by the caller rather than taken as "no file".
    public virtual async Task<IDictionary<string, string>?> GetBlobMetadataAsync(string storedUrl)
    {
        if (SplitBlobUrl(storedUrl) is not { } blob) return null;
        try
        {
            var props = await _client.GetBlobContainerClient(blob.Container).GetBlobClient(blob.BlobName).GetPropertiesAsync();
            return new Dictionary<string, string>(props.Value.Metadata, StringComparer.OrdinalIgnoreCase);
        }
        catch (Azure.RequestFailedException e) when (e.Status == 404)
        {
            return null;
        }
    }

    private static (string Container, string BlobName)? SplitBlobUrl(string storedUrl)
    {
        if (!Uri.TryCreate(storedUrl.Split('?')[0], UriKind.Absolute, out var uri)) return null;
        var segments = uri.AbsolutePath.TrimStart('/').Split('/', 2);
        return segments.Length < 2 ? null : (segments[0], segments[1]);
    }

    private volatile bool _mediaContainerEnsured;

    /// #204 — store a message's file sent as the request body (the one-request voice/photo send)
    /// and return its plain URL, named exactly like an upload-link blob (`{clubId}/{guid}.{ext}`)
    /// so everything downstream — size checks, fresh read SAS, IsOwnBlobUrl — treats the two
    /// paths identically. `content` may be non-seekable; the SDK uploads it in blocks, and a
    /// stream that throws mid-way leaves only uncommitted blocks, never a partial blob.
    public virtual async Task<string> UploadMediaAsync(Guid clubId, string extension, Stream content,
        string contentType, CancellationToken ct)
    {
        var container = _client.GetBlobContainerClient(MediaContainer);
        if (!_mediaContainerEnsured)
        {
            await container.CreateIfNotExistsAsync(PublicAccessType.None, cancellationToken: ct);
            _mediaContainerEnsured = true;
        }
        var blobClient = container.GetBlobClient($"{clubId}/{Guid.NewGuid()}.{extension.ToLowerInvariant()}");
        await blobClient.UploadAsync(content,
            new BlobUploadOptions { HttpHeaders = new BlobHttpHeaders { ContentType = contentType } }, ct);
        return blobClient.Uri.ToString();
    }

    /// Best-effort delete of a media blob by its stored URL — used for a file-body send that lost
    /// a same-clientId race (its blob is referenced by nothing). Never throws: an orphan left
    /// behind costs a few KB, a failed send costs the user their message.
    public virtual async Task DeleteMediaAsync(string storedUrl)
    {
        try
        {
            var plainUrl = storedUrl.Split('?')[0];
            if (!Uri.TryCreate(plainUrl, UriKind.Absolute, out var uri)) return;
            var segments = uri.AbsolutePath.TrimStart('/').Split('/', 2);
            if (segments.Length < 2) return;
            await _client.GetBlobContainerClient(segments[0]).GetBlobClient(segments[1]).DeleteIfExistsAsync();
        }
        catch
        {
            // Deliberately swallowed — see above.
        }
    }

    public virtual async Task<(string UploadUrl, string AvatarUrl)> GenerateAvatarUploadUrlAsync(Guid userId)
    {
        var containerClient = _client.GetBlobContainerClient(AvatarContainer);
        await containerClient.CreateIfNotExistsAsync(PublicAccessType.None);

        var blobName = $"{userId}/avatar.jpg";
        var blobClient = containerClient.GetBlobClient(blobName);

        var uploadUrl = await GenerateUserDelegationSasAsync(AvatarContainer, blobName,
            BlobSasPermissions.Write | BlobSasPermissions.Create, TimeSpan.FromMinutes(10));

        return (uploadUrl, blobClient.Uri.ToString());
    }

    public virtual async Task<string> GenerateAvatarReadUrlAsync(Guid userId, DateTime? avatarUpdatedAt = null)
    {
        var blobName = $"{userId}/avatar.jpg";
        var url = await GenerateUserDelegationSasAsync(AvatarContainer, blobName,
            BlobSasPermissions.Read, TimeSpan.FromDays(7));
        // Cache-bust hint as a URL fragment. Fragments aren't sent over HTTP so the
        // blob fetch is unaffected, but iOS preserves the fragment in its image
        // cache key — so when the avatar is replaced, the version changes and the
        // path-based key no longer collides with the prior cached bytes.
        if (avatarUpdatedAt is DateTime t)
        {
            var unix = ((DateTimeOffset)DateTime.SpecifyKind(t, DateTimeKind.Utc)).ToUnixTimeSeconds();
            url += $"#v={unix}";
        }
        return url;
    }

    // Returns a delegation key valid for 7 days when fetched, reused for a day (see ReadKeyReuse).
    // If Azure won't give a new one, the old key is still good for days: keep using it.
    // Thread-safe via SemaphoreSlim — safe because BlobService is registered as Singleton.
    public virtual async Task<(UserDelegationKey Key, DateTimeOffset ExpiresOn)> GetReadDelegationKeyAsync()
    {
        if (_cachedKey != null && ReadKeyIsFresh)
            return (_cachedKey, _cachedKeyExpiry);

        await _keySemaphore.WaitAsync();
        try
        {
            if (_cachedKey != null && ReadKeyIsFresh)
                return (_cachedKey, _cachedKeyExpiry);

            var startsOn = _time.GetUtcNow().AddMinutes(-5);
            var expiresOn = _time.GetUtcNow().Add(ReadKeyLifetime);
            // 12.29 replaced the (startsOn, expiresOn) overload with an options object. StartsOn is
            // optional there (null = start immediately); we set it explicitly to keep the same
            // 5-minute clock-skew allowance the previous call had.
            UserDelegationKey key;
            try
            {
                key = await RequestReadKeyAsync(startsOn, expiresOn);
            }
            catch (Exception) when (_cachedKey != null && _cachedKeyExpiry > _time.GetUtcNow().AddHours(2))
            {
                return (_cachedKey, _cachedKeyExpiry);
            }
            _cachedKey = key;
            _cachedKeyExpiry = expiresOn;
            return (key, expiresOn);
        }
        finally
        {
            _keySemaphore.Release();
        }
    }

    // The call to Azure itself, apart so a test can stand in for it.
    protected virtual async Task<UserDelegationKey> RequestReadKeyAsync(DateTimeOffset startsOn, DateTimeOffset expiresOn) =>
        await _client.GetUserDelegationKeyAsync(new BlobGetUserDelegationKeyOptions(expiresOn) { StartsOn = startsOn });

    // Synchronous — strips any existing SAS query params, generates a fresh read SAS.
    // Handles both old DB rows (SAS URL) and new rows (plain URL).
    // Actual stored size of an uploaded blob, in bytes — used to enforce per-type size
    // limits server-side (a client can't bypass the limit by uploading a larger file).
    // Returns null if the blob can't be found / read.
    public virtual async Task<long?> GetBlobSizeAsync(string storedUrl)
    {
        var plainUrl = storedUrl.Split('?')[0];
        if (!Uri.TryCreate(plainUrl, UriKind.Absolute, out var uri)) return null;
        var segments = uri.AbsolutePath.TrimStart('/').Split('/', 2);
        if (segments.Length < 2) return null;
        try
        {
            var blobClient = _client.GetBlobContainerClient(segments[0]).GetBlobClient(segments[1]);
            var props = await blobClient.GetPropertiesAsync();
            return props.Value.ContentLength;
        }
        catch
        {
            return null;
        }
    }

    public virtual string? GenerateFreshReadUrl(string? storedUrl, UserDelegationKey key, DateTimeOffset keyExpiresOn)
    {
        if (storedUrl is null) return null;

        var plainUrl = storedUrl.Split('?')[0];
        if (!Uri.TryCreate(plainUrl, UriKind.Absolute, out var uri)) return storedUrl;

        var segments = uri.AbsolutePath.TrimStart('/').Split('/', 2);
        if (segments.Length < 2) return storedUrl;

        var containerName = segments[0];
        var blobName = segments[1];
        var blobUri = _client.GetBlobContainerClient(containerName).GetBlobClient(blobName).Uri;

        // SAS expiry must not exceed the key's own expiry
        var sasBuilder = new BlobSasBuilder
        {
            BlobContainerName = containerName,
            BlobName = blobName,
            Resource = "b",
            StartsOn = _time.GetUtcNow().AddMinutes(-5),
            ExpiresOn = keyExpiresOn.AddHours(-1)
        };
        sasBuilder.SetPermissions(BlobSasPermissions.Read);

        var sasParams = sasBuilder.ToSasQueryParameters(key, _client.AccountName);
        return new UriBuilder(blobUri) { Query = sasParams.ToString() }.Uri.ToString();
    }

    private async Task<string> GenerateUserDelegationSasAsync(
        string containerName, string blobName, BlobSasPermissions permissions, TimeSpan validity)
    {
        var containerClient = _client.GetBlobContainerClient(containerName);
        await containerClient.CreateIfNotExistsAsync(PublicAccessType.None);

        var startsOn = DateTimeOffset.UtcNow.AddMinutes(-5);
        var expiresOn = DateTimeOffset.UtcNow.Add(validity);

        var delegationKey = await _client.GetUserDelegationKeyAsync(
            new BlobGetUserDelegationKeyOptions(expiresOn) { StartsOn = startsOn });

        var sasBuilder = new BlobSasBuilder
        {
            BlobContainerName = containerName,
            BlobName = blobName,
            Resource = "b",
            StartsOn = startsOn,
            ExpiresOn = expiresOn
        };
        sasBuilder.SetPermissions(permissions);

        var sasParams = sasBuilder.ToSasQueryParameters(delegationKey, _client.AccountName);
        var blobUri = _client.GetBlobContainerClient(containerName).GetBlobClient(blobName).Uri;
        return new UriBuilder(blobUri) { Query = sasParams.ToString() }.Uri.ToString();
    }
}
