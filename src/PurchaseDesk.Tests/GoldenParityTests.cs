using PurchaseDesk.Parity;

namespace PurchaseDesk.Tests;

/// <summary>
/// Which golden file is checked where (ADR-0009). Every file in golden/api is in exactly one group, so none can be
/// skipped silently: a new golden file fails GoldenCatalogTests until it is placed.
/// </summary>
public static class GoldenCatalog
{
    public static readonly string Directory = GoldenFile.FindApiDirectory();
    public static readonly IReadOnlyList<GoldenFile> All = GoldenFile.LoadAll(Directory);

    /// <summary>Legacy behaviour the new system deliberately does not reproduce, and why (docs/measurements.md).</summary>
    public static readonly IReadOnlyDictionary<string, string> Differences = new Dictionary<string, string>
    {
        ["suppliers-no-api-key"] = "the API key check moves to API Gateway with Cognito (Phase 6.3), so the functions never see an unauthenticated request",
    };

    public static IEnumerable<GoldenFile> Reads =>
        All.Where(g => g.Method == "GET" && !Differences.ContainsKey(g.Name));

    public static IEnumerable<GoldenFile> Writes =>
        All.Where(g => g.Method != "GET" && !Differences.ContainsKey(g.Name));

    public static GoldenFile Get(string name) => All.Single(g => g.Name == name);

    public static TheoryData<string> Names(IEnumerable<GoldenFile> files) => new(files.Select(g => g.Name));
}

public class GoldenCatalogTests
{
    [Fact]
    public void Every_golden_file_is_in_exactly_one_group()
    {
        Assert.Equal(38, GoldenCatalog.All.Count); // ADR-0009: 38 API responses
        Assert.Equal(22, GoldenCatalog.Reads.Count());
        Assert.Equal(15, GoldenCatalog.Writes.Count());
        foreach (var name in GoldenCatalog.Differences.Keys)
            Assert.Contains(GoldenCatalog.All, g => g.Name == name);
        Assert.Equal(GoldenCatalog.All.Count,
            GoldenCatalog.Reads.Count() + GoldenCatalog.Writes.Count() + GoldenCatalog.Differences.Count);
    }

    public static TheoryData<string> WriteNames => GoldenCatalog.Names(GoldenCatalog.Writes);

    [Theory]
    [MemberData(nameof(WriteNames))]
    public void Write_waits_for_orders_write(string name)
    {
        Assert.NotNull(GoldenCatalog.Get(name));
        Assert.Skip("compared once orders-write exists (Phase 8)");
    }
}

/// <summary>
/// Each read golden file's request, sent to the function that serves its route (the API Gateway routes of Phase
/// 6.3), in memory against make dev-db. Equivalent means no difference under ADR-0009's rules.
/// </summary>
public class GoldenParityTests(ReadApiFixture api) : IClassFixture<ReadApiFixture>
{
    public static TheoryData<string> ReadNames => GoldenCatalog.Names(GoldenCatalog.Reads);

    [Theory]
    [MemberData(nameof(ReadNames))]
    public async Task Read_matches_legacy(string name)
    {
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");
        var golden = GoldenCatalog.Get(name);
        var client = golden.Path.StartsWith("/api/suppliers", StringComparison.Ordinal) ? api.Suppliers
            : golden.Path.StartsWith("/api/purchase-orders", StringComparison.Ordinal) ? api.Orders
            : throw new InvalidOperationException($"no function serves {golden.Path}");

        using var response = await client.GetAsync(golden.Path, TestContext.Current.CancellationToken);
        var actual = new ResponseSnapshot(
            (int)response.StatusCode,
            response.Content.Headers.ContentType?.ToString(),
            response.Headers.Location?.ToString(),
            await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));

        var differences = ResponseComparer.Compare(golden.Expected, actual, golden.TimesAreNow);
        Assert.True(differences.Count == 0,
            $"{name}: {differences.Count} difference(s) from golden/api/{name}.json:\n  " + string.Join("\n  ", differences));
    }
}
