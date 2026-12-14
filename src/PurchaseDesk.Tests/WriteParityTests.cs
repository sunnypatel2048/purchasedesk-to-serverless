using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.TestHost;
using Npgsql;
using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersRead;
using PurchaseDesk.Parity;

namespace PurchaseDesk.Tests;

/// <summary>
/// Legacy's rowversions, as the write golden files' requests carry them, mapped to the new side's versions. The
/// recording replaced every Version in a response with &lt;rowversion&gt;, so a decision's Version is only known as the
/// legacy bytes the client sent. The first time a legacy value is sent it stood for the order's current version (the
/// client had just loaded it); sending it again means the same, now possibly stale, version.
/// </summary>
public sealed class LegacyVersions
{
    private readonly Dictionary<string, string> sent = new(StringComparer.Ordinal);
    private readonly Dictionary<int, string> current = [];

    /// <summary>A response showed the order at this version.</summary>
    public void Saw(int orderId, string version) => current[orderId] = version;

    public string Translate(int orderId, string legacyVersion)
    {
        if (!sent.TryGetValue(legacyVersion, out var version))
        {
            version = current.TryGetValue(orderId, out var latest) ? latest
                : throw new InvalidOperationException($"order {orderId} has not been seen, so {legacyVersion} cannot be mapped");
            sent[legacyVersion] = version;
        }
        return version;
    }
}

/// <summary>
/// The write golden files' scenario replayed once, in recorded order, against a fresh copy of the seed
/// (make dev-db's purchasedesk_seed, copied to purchasedesk_parity): the first new order is 2001, as when legacy was
/// recorded (ADR-0009). Requests go to orders-write in memory, signed in as orders_write, with no idempotency key, as
/// recorded. Skipped unless PURCHASEDESK_TEST_DB is set (make app-test sets it).
/// </summary>
public sealed partial class WriteParityFixture : IAsyncLifetime
{
    public const string Database = "purchasedesk_parity";
    public const string Template = "purchasedesk_seed";

    private readonly List<WebApplication> apps = [];

    /// <summary>Each replayed file's response, by golden file name.</summary>
    public Dictionary<string, ResponseSnapshot> Responses { get; } = [];

    /// <summary>orders-read against the same database, to read back what the writes stored.</summary>
    public HttpClient Orders { get; private set; } = null!;

    public NpgsqlDataSource? Admin { get; private set; }

    /// <summary>The highest line and audit ids before the replay: everything above them was written by it.</summary>
    public long SeedMaxLineId { get; private set; }
    public long SeedMaxAuditId { get; private set; }

    public async ValueTask InitializeAsync()
    {
        if (ReadApiFixture.ConnectionString is not { } seed)
            return;
        await RecreateAsync(seed);
        var connection = new NpgsqlConnectionStringBuilder(seed) { Database = Database }.ConnectionString;
        Admin = ReadApi.CreateDataSource(connection);
        SeedMaxLineId = await ScalarAsync("select coalesce(max(id), 0) from purchasedesk.purchase_order_lines");
        SeedMaxAuditId = await ScalarAsync("select coalesce(max(id), 0) from purchasedesk.audit_log");

        var writes = await WriteApiFixture.StartAsync(connection, approvalLimit: "25000.00");
        apps.Add(writes);
        Orders = await StartOrdersReadAsync(connection);
        await ReplayAsync(writes.GetTestClient());
    }

    // A database cannot be copied while anyone is connected to its template; purchasedesk_seed accepts no connections.
    private static async Task RecreateAsync(string seed)
    {
        var server = new NpgsqlConnectionStringBuilder(seed) { Database = "postgres", Pooling = false }.ConnectionString;
        await using var connection = new NpgsqlConnection(server);
        await connection.OpenAsync();
        foreach (var sql in new[]
                 {
                     $"drop database if exists {Database} with (force)",
                     $"create database {Database} template {Template}",
                 })
        {
            await using var command = new NpgsqlCommand(sql, connection);
            await command.ExecuteNonQueryAsync();
        }
    }

    private async Task<HttpClient> StartOrdersReadAsync(string connection)
    {
        var builder = ReadApi.CreateBuilder([]);
        builder.WebHost.UseTestServer();
        builder.Configuration[$"ConnectionStrings:{ReadApi.ConnectionStringName}"] =
            new NpgsqlConnectionStringBuilder(connection) { Username = "orders_read" }.ConnectionString;
        var app = ReadApi.Build(builder);
        app.MapOrders();
        await app.StartAsync();
        apps.Add(app);
        return app.GetTestClient();
    }

    private async Task ReplayAsync(HttpClient writes)
    {
        var versions = new LegacyVersions();
        foreach (var golden in GoldenCatalog.Writes.OrderBy(g => g.Name, StringComparer.Ordinal))
        {
            using var request = new HttpRequestMessage(new HttpMethod(golden.Method), golden.Path);
            if (golden.RequestBody is { } body)
                request.Content = new StringContent(WithNewVersion(golden.Path, body, versions), Encoding.UTF8,
                    "application/json");
            using var response = await writes.SendAsync(request);
            var snapshot = new ResponseSnapshot(
                (int)response.StatusCode,
                response.Content.Headers.ContentType?.ToString(),
                response.Headers.Location?.ToString(),
                await response.Content.ReadAsStringAsync());
            Responses[golden.Name] = snapshot;
            if (JsonNode.Parse(snapshot.Body.Length == 0 ? "null" : snapshot.Body) is JsonObject order
                && order["Id"] is { } id && order["Version"] is { } version)
                versions.Saw(id.GetValue<int>(), version.GetValue<string>());
        }
    }

    /// <summary>The recorded body, with a legacy Version replaced by the version it stood for on the new side.</summary>
    public static string WithNewVersion(string path, string body, LegacyVersions versions)
    {
        if (JsonNode.Parse(body) is not JsonObject json || json["Version"]?.GetValue<string>() is not { } legacy)
            return body;
        var orderId = int.Parse(OrderInPath().Match(path).Groups[1].Value);
        json["Version"] = versions.Translate(orderId, legacy);
        return json.ToJsonString();
    }

    [GeneratedRegex(@"^/api/purchase-orders/(\d+)/")]
    private static partial Regex OrderInPath();

    public async Task<long> ScalarAsync(string sql)
    {
        await using var command = Admin!.CreateCommand(sql);
        return Convert.ToInt64(await command.ExecuteScalarAsync());
    }

    public async ValueTask DisposeAsync()
    {
        foreach (var app in apps)
            await app.DisposeAsync();
        if (Admin is not null)
            await Admin.DisposeAsync();
    }
}

/// <summary>
/// Write parity (Phase 8.3): each write golden file's response from the replay, compared with what legacy answered
/// under ADR-0009's rules, as the reads are in GoldenParityTests.
/// </summary>
public class WriteParityTests(WriteParityFixture replay) : IClassFixture<WriteParityFixture>
{
    public static TheoryData<string> WriteNames => GoldenCatalog.Names(GoldenCatalog.Writes);

    private static void SkipUnlessSet() =>
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");

    [Theory]
    [MemberData(nameof(WriteNames))]
    public void Write_matches_legacy(string name)
    {
        SkipUnlessSet();
        var golden = GoldenCatalog.Get(name);
        var differences = ResponseComparer.Compare(golden.Expected, replay.Responses[name], golden.TimesAreNow);
        Assert.True(differences.Count == 0,
            $"{name}: {differences.Count} difference(s) from golden/api/{name}.json:\n  " + string.Join("\n  ", differences));
    }

    // The write golden files that answered with an order, in recorded order, each with its order parsed.
    private static IEnumerable<(GoldenFile File, JsonElement Order)> AnsweredWithAnOrder() =>
        GoldenCatalog.Writes.OrderBy(g => g.Name, StringComparer.Ordinal)
            .Where(g => g.Expected.Status is 200 or 201)
            .Select(g => (g, JsonDocument.Parse(g.Expected.Body).RootElement.Clone()));

    [Fact]
    public async Task Each_order_is_stored_as_its_last_golden_response_shows_it()
    {
        SkipUnlessSet();
        var last = AnsweredWithAnOrder().GroupBy(a => a.Order.GetProperty("Id").GetInt32()).Select(g => g.Last()).ToList();
        Assert.Equal([2001, 2002, 2003, 2004], last.Select(a => a.Order.GetProperty("Id").GetInt32()).Order());

        foreach (var (file, order) in last)
        {
            var id = order.GetProperty("Id").GetInt32();
            using var response = await replay.Orders.GetAsync($"/api/purchase-orders/{id}", TestContext.Current.CancellationToken);
            var actual = new ResponseSnapshot((int)response.StatusCode, response.Content.Headers.ContentType?.ToString(),
                null, await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
            // GET answers 200 with the order and no Location; the body is what the golden write answered last.
            var expected = file.Expected with { Status = 200, Location = null };
            var differences = ResponseComparer.Compare(expected, actual, timesAreNow: true);
            Assert.True(differences.Count == 0,
                $"order {id} as stored, against {file.Name}: {differences.Count} difference(s):\n  " + string.Join("\n  ", differences));
        }
    }

    [Fact]
    public async Task Only_the_recorded_orders_and_their_lines_were_added()
    {
        SkipUnlessSet();
        var created = AnsweredWithAnOrder().Where(a => a.File.Expected.Status == 201).ToList();
        var lines = created.Sum(a => a.Order.GetProperty("Lines").GetArrayLength());

        Assert.Equal(created.Count, await replay.ScalarAsync("select count(*) from purchasedesk.purchase_orders where id > 2000"));
        Assert.Equal(lines, await replay.ScalarAsync(
            $"select count(*) from purchasedesk.purchase_order_lines where id > {replay.SeedMaxLineId}"));
        Assert.Equal(lines, await replay.ScalarAsync(
            $"select count(*) from purchasedesk.purchase_order_lines where id > {replay.SeedMaxLineId} and purchase_order_id > 2000"));
    }

    [Fact]
    public async Task Each_accepted_write_left_legacys_audit_row()
    {
        SkipUnlessSet();
        // As the procedures write them: usp_CreatePurchaseOrder's CONCAT(N'Created ', OrderNumber, N' for ',
        // CONVERT(varchar(30), TotalAmount, 0)), money style 0 being two decimals with no separators, and
        // usp_SetPurchaseOrderStatus's CONCAT(Status, N' ', OrderNumber).
        var expected = AnsweredWithAnOrder().Select(a =>
        {
            var order = a.Order;
            var number = order.GetProperty("OrderNumber").GetString();
            var id = order.GetProperty("Id").GetInt32();
            if (a.File.Expected.Status == 201)
            {
                var total = Math.Round(order.GetProperty("TotalAmount").GetDecimal(), 2, MidpointRounding.AwayFromZero);
                return $"OrderCreated|{id}|{order.GetProperty("CreatedBy").GetString()}|Created {number} for "
                    + total.ToString("0.00", CultureInfo.InvariantCulture);
            }
            var status = order.GetProperty("Status").GetString();
            return $"Order{status}|{id}|{order.GetProperty("DecidedBy").GetString()}|{status} {number}";
        }).ToList();

        await using var command = replay.Admin!.CreateCommand(
            $"select action, purchase_order_id, actor, detail from purchasedesk.audit_log where id > {replay.SeedMaxAuditId} order by id");
        await using var reader = await command.ExecuteReaderAsync(TestContext.Current.CancellationToken);
        var actual = new List<string>();
        while (await reader.ReadAsync(TestContext.Current.CancellationToken))
            actual.Add($"{reader.GetString(0)}|{reader.GetInt32(1)}|{reader.GetString(2)}|{reader.GetString(3)}");

        Assert.Equal(6, expected.Count); // four orders created, one approved, one rejected
        Assert.Equal(expected, actual);
    }

    [Fact]
    public void A_legacy_version_stands_for_the_version_the_client_had_loaded()
    {
        var versions = new LegacyVersions();
        versions.Saw(2001, "created");
        Assert.Equal("""{"DecidedBy":"a","Version":"created"}""",
            WriteParityFixture.WithNewVersion("/api/purchase-orders/2001/approve", """{"DecidedBy":"a","Version":"F4M="}""", versions));

        versions.Saw(2001, "approved");
        Assert.Equal("created", versions.Translate(2001, "F4M=")); // sent again: the same, now stale, version
        Assert.Equal("approved", versions.Translate(2001, "F4Q=")); // new: the version the client just loaded

        Assert.Equal("""{"DecidedBy":"a"}""",
            WriteParityFixture.WithNewVersion("/api/purchase-orders/2001/reject", """{"DecidedBy":"a"}""", versions));
        Assert.Throws<InvalidOperationException>(() => versions.Translate(2002, "F4c="));
    }
}
