using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersRead;
using PurchaseDesk.SuppliersRead;

namespace PurchaseDesk.Tests;

/// <summary>
/// Both functions, in memory, against the local PostgreSQL that make dev-db loads with the legacy seed: the
/// read-side traps of docs/sqlserver-to-postgresql.md, checked on the JSON text clients receive. Each function
/// signs in as its own database user (migration 0004), so a query its grants do not cover fails here first.
/// Skipped unless PURCHASEDESK_TEST_DB holds a connection string (make app-test sets it).
/// </summary>
public sealed class ReadApiFixture : IAsyncLifetime
{
    public static readonly string? ConnectionString = Environment.GetEnvironmentVariable("PURCHASEDESK_TEST_DB");

    private readonly List<WebApplication> apps = [];
    public HttpClient Suppliers { get; private set; } = null!;
    public HttpClient Orders { get; private set; } = null!;

    public async ValueTask InitializeAsync()
    {
        if (ConnectionString is null)
            return;
        Suppliers = await StartAsync("suppliers_read", app => app.MapSuppliers());
        Orders = await StartAsync("orders_read", app => app.MapOrders());
    }

    private async Task<HttpClient> StartAsync(string databaseUser, Action<WebApplication> map)
    {
        var builder = ReadApi.CreateBuilder([]);
        builder.WebHost.UseTestServer();
        // make dev-db gives the functions' users its local password; on AWS they have none and use IAM tokens.
        var connection = new Npgsql.NpgsqlConnectionStringBuilder(ConnectionString) { Username = databaseUser };
        builder.Configuration[$"ConnectionStrings:{ReadApi.ConnectionStringName}"] = connection.ConnectionString;
        var app = ReadApi.Build(builder);
        map(app);
        await app.StartAsync();
        apps.Add(app);
        return app.GetTestClient();
    }

    public async ValueTask DisposeAsync()
    {
        foreach (var app in apps)
            await app.DisposeAsync();
    }
}

public class ReadApiTests(ReadApiFixture api) : IClassFixture<ReadApiFixture>
{
    private static async Task<(HttpStatusCode Status, string Body, string? ContentType)> Get(HttpClient client, string path)
    {
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");
        var response = await client.GetAsync(path, TestContext.Current.CancellationToken);
        return (response.StatusCode, await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken),
            response.Content.Headers.ContentType?.ToString());
    }

    private static JsonElement Json(string body) => JsonDocument.Parse(body).RootElement;

    [Theory]
    [InlineData("/api/suppliers/47", HttpStatusCode.OK)]
    [InlineData("/api/purchase-orders/999999", HttpStatusCode.NotFound)]
    [InlineData("/api/purchase-orders?pageSize=101", HttpStatusCode.BadRequest)]
    public async Task Every_answer_says_it_came_from_the_new_side(string path, HttpStatusCode expected)
    {
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");
        var client = path.StartsWith("/api/suppliers") ? api.Suppliers : api.Orders;
        var response = await client.GetAsync(path, TestContext.Current.CancellationToken);
        Assert.Equal(expected, response.StatusCode);
        Assert.Equal("new", Assert.Single(response.Headers.GetValues(ReadApi.ServedByHeader)));
    }

    [Fact]
    public async Task Supplier_list_is_in_legacy_collation_order()
    {
        // Behaviour 2: 'Ångström Labs' sorts among the A's, first; equal names keep id order (28 before 42).
        var (status, body, contentType) = await Get(api.Suppliers, "/api/suppliers");
        Assert.Equal((HttpStatusCode.OK, "application/json; charset=utf-8"), (status, contentType));
        var ids = Json(body).EnumerateArray().Select(s => s.GetProperty("Id").GetInt32()).ToList();
        Assert.Equal([49, 28, 42], ids.Take(3));
        Assert.StartsWith("[{\"Id\":49,\"Code\":\"S049\",\"Name\":\"Ångström Labs\",", body);
    }

    [Fact]
    public async Task Supplier_is_PascalCase_unescaped_and_has_CreatedAt()
    {
        var (status, body, _) = await Get(api.Suppliers, "/api/suppliers/47");
        Assert.Equal(HttpStatusCode.OK, status);
        Assert.Equal("""{"Id":47,"Code":"S047","Name":"Müller GmbH","Email":"s047@example.com","IsActive":true,"CreatedAt":"2025-10-21T09:00:00"}""", body);
    }

    [Theory]
    [InlineData("/api/suppliers/999")]
    [InlineData("/api/purchase-orders/999999")]
    public async Task Not_found_is_404_with_no_body(string path)
    {
        var (status, body, contentType) = await Get(path.StartsWith("/api/suppliers") ? api.Suppliers : api.Orders, path);
        Assert.Equal((HttpStatusCode.NotFound, "", null), (status, body, contentType));
    }

    [Fact]
    public async Task Order_keeps_money_scale_nulls_dates_and_an_8_byte_version()
    {
        var (_, body, _) = await Get(api.Orders, "/api/purchase-orders/4");
        Assert.Contains("\"TotalAmount\":16806.9000,", body);   // behaviour 7: numeric(19,4) keeps four decimals
        Assert.Contains("\"DiscountPercent\":10.00,", body);
        Assert.Contains("\"RequiredBy\":null,\"Notes\":null,", body); // behaviour 8: nulls included
        Assert.Contains("\"OrderDate\":\"2026-01-06T00:01:11\",", body);
        Assert.Equal(8, Json(body).GetProperty("Version").GetBytesFromBase64().Length); // behaviour 11
    }

    [Theory] // behaviour 5: datetime's 1/300 s values survive; behaviour 6: a date is written as legacy writes it
    [InlineData(125, "\"OrderDate\":\"2026-01-23T14:13:54.997\"")]
    [InlineData(250, "\"OrderDate\":\"2026-02-10T19:09:03.003\"")]
    [InlineData(14, "\"RequiredBy\":\"2026-01-21T00:00:00\"")]
    public async Task Times_and_dates_have_the_legacy_text(int id, string expected)
    {
        var (_, body, _) = await Get(api.Orders, $"/api/purchase-orders/{id}");
        Assert.Contains(expected, body);
    }

    [Fact]
    public async Task Missing_required_by_dates_sort_first_ascending_and_last_descending()
    {
        // Behaviour 4: PostgreSQL's default is the other way round.
        var (_, ascending, _) = await Get(api.Orders, "/api/purchase-orders?sort=RequiredBy&dir=asc&pageSize=1");
        Assert.Equal(JsonValueKind.Null, Json(ascending).GetProperty("Items")[0].GetProperty("RequiredBy").ValueKind);
        var (_, descending, _) = await Get(api.Orders, "/api/purchase-orders?sort=RequiredBy&dir=desc&pageSize=1");
        Assert.NotEqual(JsonValueKind.Null, Json(descending).GetProperty("Items")[0].GetProperty("RequiredBy").ValueKind);
    }

    [Fact]
    public async Task Text_search_is_case_insensitive_with_legacy_wildcards()
    {
        // Behaviour 3: 'urgent' finds 'URGENT', and % matches everything, as in SQL Server.
        var (_, urgent, _) = await Get(api.Orders, "/api/purchase-orders?q=urgent");
        var (_, upper, _) = await Get(api.Orders, "/api/purchase-orders?q=URGENT");
        Assert.Equal(202, Json(urgent).GetProperty("TotalCount").GetInt32()); // as golden/api/search-text-urgent-...
        Assert.Equal(202, Json(upper).GetProperty("TotalCount").GetInt32());
        var (_, all, _) = await Get(api.Orders, "/api/purchase-orders?q=%25");
        Assert.Equal(2000, Json(all).GetProperty("TotalCount").GetInt32());
        // A backslash is plain text, as in SQL Server: no order contains '\urgent'. Without ESCAPE '', PostgreSQL
        // would read it as an escaped 'u' and find the 202 'urgent' orders.
        var (_, backslash, _) = await Get(api.Orders, "/api/purchase-orders?q=%5Curgent");
        Assert.Equal(0, Json(backslash).GetProperty("TotalCount").GetInt32());
    }

    [Fact]
    public async Task A_refused_search_is_400_with_the_procedures_message()
    {
        var (status, body, contentType) = await Get(api.Orders, "/api/purchase-orders?pageSize=101");
        Assert.Equal((HttpStatusCode.BadRequest, "application/json; charset=utf-8"), (status, contentType));
        Assert.Equal("""{"Message":"Page must be 1 or more and PageSize from 1 to 100."}""", body);
    }

    [Fact]
    public async Task An_empty_sort_is_id_order_and_query_names_ignore_case()
    {
        var (_, body, _) = await Get(api.Orders, "/api/purchase-orders?sort=&PAGESIZE=3");
        var result = Json(body);
        Assert.Equal(3, result.GetProperty("PageSize").GetInt32());
        Assert.Equal([1, 2, 3], result.GetProperty("Items").EnumerateArray().Select(o => o.GetProperty("Id").GetInt32()));
    }
}
