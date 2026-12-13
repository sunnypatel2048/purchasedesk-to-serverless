using System.Net;
using System.Text;
using PurchaseDesk.Parity;
using PurchaseDesk.ParityCheck;

namespace PurchaseDesk.Tests;

/// <summary>
/// make parity's checker against a fake front door that answers each forced side with the golden response, unless a
/// test changes one side. No AWS: the deployed run is in a session (docs/measurements.md).
/// </summary>
public class DeployedParityTests
{
    private const string OverrideToken = "override-test";

    private sealed class FakeFrontDoor(Func<string, GoldenFile, ResponseSnapshot> answer, Func<string, string>? servedBy = null)
        : HttpMessageHandler
    {
        public List<HttpRequestMessage> Requests { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancel)
        {
            Requests.Add(request);
            var side = request.Headers.GetValues("X-Force-Origin").Single();
            // suppliers-list and suppliers-no-api-key share a path: the key's presence tells them apart.
            var keyless = !request.Headers.Contains("X-Api-Key");
            var golden = GoldenCatalog.All.First(g => g.Method == request.Method.Method
                && g.Path == request.RequestUri!.PathAndQuery
                && (keyless || !KnownDifferences.All.ContainsKey(g.Name))
                && (!keyless || KnownDifferences.All.ContainsKey(g.Name)));
            var snapshot = answer(side, golden);
            var response = new HttpResponseMessage((HttpStatusCode)snapshot.Status)
            {
                Content = new StringContent(snapshot.Body, Encoding.UTF8),
            };
            response.Content.Headers.ContentType = snapshot.ContentType is null ? null
                : System.Net.Http.Headers.MediaTypeHeaderValue.Parse(snapshot.ContentType);
            response.Headers.Add(DeployedParity.ServedBy, servedBy?.Invoke(side) ?? side);
            return Task.FromResult(response);
        }
    }

    private static (DeployedParity Parity, FakeFrontDoor Door) Build(
        Func<string, GoldenFile, ResponseSnapshot>? answer = null, Func<string, string>? servedBy = null)
    {
        var door = new FakeFrontDoor(answer ?? ((_, golden) => golden.Expected), servedBy);
        var http = new HttpClient(door) { BaseAddress = new Uri("https://front-door.test") };
        var credentials = new Dictionary<string, string> { ["X-Api-Key"] = "key-test", ["Authorization"] = "Bearer token-test" };
        return (new DeployedParity(http, credentials, OverrideToken), door);
    }

    private static readonly GoldenFile SupplierList = GoldenCatalog.Get("suppliers-list");

    [Fact]
    public async Task Every_read_is_equal_when_both_sides_answer_as_recorded()
    {
        var (parity, _) = Build();
        foreach (var golden in GoldenCatalog.Reads)
        {
            var result = await parity.CheckAsync(golden, TestContext.Current.CancellationToken);
            Assert.True(result.Equal, $"{golden.Name}: {string.Join("; ", result.NewVsLegacy.Concat(result.LegacyVsGolden).Concat(result.Routing))}");
        }
    }

    [Fact]
    public async Task A_changed_body_on_the_new_side_is_a_difference_from_legacy()
    {
        var (parity, _) = Build((side, golden) => side == "new"
            ? golden.Expected with { Body = golden.Expected.Body.Replace("Ångström Labs", "Angstrom Labs") }
            : golden.Expected);
        var result = await parity.CheckAsync(SupplierList, TestContext.Current.CancellationToken);
        Assert.False(result.Equal);
        Assert.Empty(result.LegacyVsGolden);
        Assert.Contains(result.NewVsLegacy, d => d.Contains("Angstrom Labs"));
    }

    [Fact]
    public async Task A_request_the_router_did_not_force_cannot_pass()
    {
        // The override was refused (wrong token, say): both requests reached legacy and compare equal.
        var (parity, _) = Build(servedBy: _ => "legacy");
        var result = await parity.CheckAsync(SupplierList, TestContext.Current.CancellationToken);
        Assert.False(result.Equal);
        Assert.Contains(result.Routing, r => r.Contains("forced to new"));
    }

    [Fact]
    public async Task Each_side_gets_both_credentials_the_override_and_a_client_id()
    {
        var (parity, door) = Build();
        await parity.CheckAsync(SupplierList, TestContext.Current.CancellationToken);
        Assert.Equal(["legacy", "new"], door.Requests.Select(r => r.Headers.GetValues("X-Force-Origin").Single()));
        foreach (var request in door.Requests)
        {
            Assert.Equal("key-test", request.Headers.GetValues("X-Api-Key").Single());
            Assert.Equal("Bearer token-test", request.Headers.GetValues("Authorization").Single());
            Assert.Equal(OverrideToken, request.Headers.GetValues("X-Override-Token").Single());
            Assert.Equal("parity", request.Headers.GetValues("X-Client-Id").Single());
        }
    }

    [Fact]
    public async Task The_known_difference_is_sent_without_credentials_and_reported_not_compared()
    {
        var (parity, door) = Build((side, golden) => side == "new"
            ? new ResponseSnapshot(401, "application/json", null, """{"message":"Unauthorized"}""")
            : golden.Expected);
        var result = await parity.CheckAsync(GoldenCatalog.Get("suppliers-no-api-key"), TestContext.Current.CancellationToken);
        Assert.NotNull(result.KnownDifference);
        Assert.Equal((401, 401), (result.LegacyStatus, result.NewStatus));
        Assert.All(door.Requests, r => Assert.False(r.Headers.Contains("X-Api-Key") || r.Headers.Contains("Authorization")));
    }

    [Theory]
    [InlineData("X-Api-Key: abc\n", "X-Api-Key", "abc")]
    [InlineData("Authorization: Bearer a.b.c", "Authorization", "Bearer a.b.c")]
    public void A_header_file_holds_one_name_and_value(string text, string name, string value)
    {
        var path = Path.GetTempFileName();
        try
        {
            File.WriteAllText(path, text);
            Assert.Equal(new KeyValuePair<string, string>(name, value), DeployedParity.ReadHeaderFile(path));
        }
        finally { File.Delete(path); }
    }
}
