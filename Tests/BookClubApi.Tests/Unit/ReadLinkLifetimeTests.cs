using System.Web;
using Azure;
using Azure.Storage.Blobs.Models;
using BookClubApi.Services;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Time.Testing;

namespace BookClubApi.Tests.Unit;

/// #300 — how long the media links in a message last. The phone keeps them in its saved chat, so a
/// link that runs out early is a voice message that stops playing. Links are signed with a shared
/// key and can't outlive it; the real signing code runs here, only the call to Azure is replaced.
public class ReadLinkLifetimeTests
{
    private const string Stored = "https://oldmansbookclubdev.blob.core.windows.net/club-media/club/voice.m4a";

    private sealed class Service(FakeTimeProvider clock) : BlobService(new DevEnvironment(), clock)
    {
        public int KeysRequested;
        public bool AzureDown;

        protected override Task<UserDelegationKey> RequestReadKeyAsync(DateTimeOffset startsOn, DateTimeOffset expiresOn)
        {
            if (AzureDown) throw new RequestFailedException(503, "down");
            KeysRequested++;
            return Task.FromResult(BlobsModelFactory.UserDelegationKey(Guid.Empty.ToString(), Guid.Empty.ToString(),
                startsOn, expiresOn, "b", "2021-08-06", Convert.ToBase64String("key"u8.ToArray())));
        }

        /// How long a link handed out right now will work for.
        public async Task<TimeSpan> LinkLastsAsync()
        {
            var (key, expiresOn) = await GetReadDelegationKeyAsync();
            var link = new Uri(GenerateFreshReadUrl(Stored, key, expiresOn)!);
            return DateTimeOffset.Parse(HttpUtility.ParseQueryString(link.Query)["se"]!) - clock.GetUtcNow();
        }
    }

    private sealed class DevEnvironment : IHostEnvironment
    {
        public string EnvironmentName { get; set; } = Environments.Development;
        public string ApplicationName { get; set; } = "BookClubApi.Tests";
        public string ContentRootPath { get; set; } = AppContext.BaseDirectory;
        public IFileProvider ContentRootFileProvider { get; set; } = new NullFileProvider();
    }

    [Fact]
    public async Task Whenever_it_is_handed_out_a_link_lasts_nearly_six_days()
    {
        var clock = new FakeTimeProvider();
        var service = new Service(clock);

        // Every hour for two weeks, as members open chats.
        for (var hour = 0; hour < 24 * 14; hour++, clock.Advance(TimeSpan.FromHours(1)))
        {
            var lasts = await service.LinkLastsAsync();
            Assert.True(lasts >= TimeSpan.FromHours(6 * 24 - 1), $"a link from hour {hour} lasts only {lasts}");
            Assert.True(lasts <= TimeSpan.FromDays(7), $"Azure refuses links longer than a week: {lasts}");
        }
    }

    [Fact]
    public async Task The_key_is_shared_for_a_day_not_requested_per_link()
    {
        var clock = new FakeTimeProvider();
        var service = new Service(clock);
        for (var i = 0; i < 20; i++, clock.Advance(TimeSpan.FromHours(1))) await service.LinkLastsAsync();
        Assert.Equal(1, service.KeysRequested);
    }

    [Fact]
    public async Task If_azure_has_no_new_key_to_give_the_old_one_keeps_working()
    {
        var clock = new FakeTimeProvider();
        var service = new Service(clock);
        await service.LinkLastsAsync();

        service.AzureDown = true;
        clock.Advance(TimeSpan.FromDays(3));
        Assert.True(await service.LinkLastsAsync() > TimeSpan.FromDays(3));

        clock.Advance(TimeSpan.FromDays(4));   // now it really is used up
        await Assert.ThrowsAsync<RequestFailedException>(service.LinkLastsAsync);
    }
}
