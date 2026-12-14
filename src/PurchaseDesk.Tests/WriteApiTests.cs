using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Npgsql;
using PurchaseDesk.Domain;
using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersWrite;

namespace PurchaseDesk.Tests;

/// <summary>
/// The orders-write function in memory, signed in as orders_write to make dev-db's purchasedesk_writes: the HTTP
/// contract around PurchaseOrderCommands (body binding, statuses, error bodies, Location). The rules themselves are
/// in WriteCommandsTests. Skipped unless PURCHASEDESK_TEST_DB is set (make app-test sets it).
/// </summary>
public sealed class WriteApiFixture : IAsyncLifetime
{
    private WebApplication? app;
    public HttpClient Client { get; private set; } = null!;

    public async ValueTask InitializeAsync()
    {
        if (WriteDatabase.ConnectionString is null)
            return;
        app = await StartAsync(WriteDatabase.ConnectionString, approvalLimit: "25000.00");
        Client = app.GetTestClient();
    }

    public static async Task<WebApplication> StartAsync(string connectionString, string? approvalLimit,
        string? dynamoDb = null)
    {
        var builder = ReadApi.CreateBuilder([]);
        builder.WebHost.UseTestServer();
        builder.Services.AddOrderWrites();
        var connection = new NpgsqlConnectionStringBuilder(connectionString) { Username = "orders_write" };
        builder.Configuration[$"ConnectionStrings:{ReadApi.ConnectionStringName}"] = connection.ConnectionString;
        if (approvalLimit is not null)
            builder.Configuration[OrdersWriteEndpoints.ApprovalLimitSetting] = approvalLimit;
        if (dynamoDb is not null)
        {
            builder.Configuration[IdempotentOrders.TableNameSetting] = IdempotencyTests.Table;
            builder.Configuration[IdempotentOrders.ServiceUrlSetting] = dynamoDb;
        }
        var built = ReadApi.Build(builder);
        built.MapOrderWrites();
        await built.StartAsync();
        return built;
    }

    public async ValueTask DisposeAsync()
    {
        if (app is not null)
            await app.DisposeAsync();
    }
}

public class WriteApiTests(WriteApiFixture api) : IClassFixture<WriteApiFixture>
{
    private static CancellationToken Token => TestContext.Current.CancellationToken;

    private const string Created = """
        {"supplierid": "1", "CreatedBy": "api.test", "Notes": "Write API test", "RequiredBy": "2026-03-01",
         "Lines": [{"Sku": "SKU-API", "Description": "Line", "Quantity": 3, "UnitPrice": 1.6750, "DiscountPercent": 12.5}]}
        """;

    private async Task<(HttpStatusCode Status, JsonElement Body, HttpResponseMessage Response)> Post(string path, string? body)
    {
        WriteDatabase.SkipUnlessSet();
        var content = body is null ? null : new StringContent(body, Encoding.UTF8, "application/json");
        var response = await api.Client.PostAsync(path, content, Token);
        var text = await response.Content.ReadAsStringAsync(Token);
        return (response.StatusCode, text.Length == 0 ? default : JsonDocument.Parse(text).RootElement.Clone(), response);
    }

    private static string Decision(string version, string who = "api.approver") =>
        $$"""{"DecidedBy": "{{who}}", "Version": "{{version}}"}""";

    [Fact]
    public async Task Create_answers_201_with_the_order_a_location_and_the_side()
    {
        var (status, body, response) = await Post("/api/purchase-orders", Created);

        Assert.Equal(HttpStatusCode.Created, status);
        var id = body.GetProperty("Id").GetInt32();
        Assert.Equal($"http://localhost/api/purchase-orders/{id}", response.Headers.Location?.ToString());
        Assert.Equal("application/json; charset=utf-8", response.Content.Headers.ContentType?.ToString());
        Assert.Equal("new", Assert.Single(response.Headers.GetValues(ReadApi.ServedByHeader)));
        // The order as GET returns it, in legacy's JSON: PascalCase, four decimals, the date as legacy writes it.
        Assert.Equal("Pending", body.GetProperty("Status").GetString());
        Assert.Equal("4.4000", body.GetProperty("TotalAmount").GetRawText());
        Assert.Equal("2026-03-01T00:00:00", body.GetProperty("RequiredBy").GetString());
        Assert.Equal(JsonValueKind.Null, body.GetProperty("DecidedBy").ValueKind);
        Assert.Equal(8, Convert.FromBase64String(body.GetProperty("Version").GetString()!).Length);
    }

    [Fact]
    public async Task Approve_then_approve_again_is_200_then_409()
    {
        var (_, created, _) = await Post("/api/purchase-orders", Created);
        var id = created.GetProperty("Id").GetInt32();
        var loaded = created.GetProperty("Version").GetString()!;

        var (approved, body, _) = await Post($"/api/purchase-orders/{id}/approve", Decision(loaded));
        Assert.Equal(HttpStatusCode.OK, approved);
        Assert.Equal("Approved", body.GetProperty("Status").GetString());
        Assert.Equal("api.approver", body.GetProperty("DecidedBy").GetString());

        var (again, error, _) = await Post($"/api/purchase-orders/{id}/reject", Decision(loaded));
        Assert.Equal(HttpStatusCode.Conflict, again);
        Assert.Equal(PurchaseOrderCommands.StaleVersion, error.GetProperty("Message").GetString());
    }

    [Fact]
    public async Task Approving_over_the_limit_is_422()
    {
        var (_, created, _) = await Post("/api/purchase-orders", """
            {"SupplierId": 1, "CreatedBy": "api.test",
             "Lines": [{"Sku": "SKU-BULK", "Description": "Bulk", "Quantity": 200, "UnitPrice": 150.0}]}
            """);
        var id = created.GetProperty("Id").GetInt32();

        var (status, error, _) = await Post($"/api/purchase-orders/{id}/approve",
            Decision(created.GetProperty("Version").GetString()!));

        Assert.Equal((HttpStatusCode)422, status);
        Assert.Equal(PurchaseOrderCommands.OverApprovalLimit, error.GetProperty("Message").GetString());
    }

    [Theory]
    [InlineData("/api/purchase-orders/999999/approve", HttpStatusCode.NotFound, PurchaseOrderCommands.OrderNotFound)]
    [InlineData("/api/purchase-orders", HttpStatusCode.NotFound, PurchaseOrderCommands.SupplierNotFound)]
    public async Task Not_found_is_404_with_the_message(string path, HttpStatusCode expected, string message)
    {
        var body = path.EndsWith("/approve")
            ? Decision("AAAAAAAAAAA=")
            : """{"SupplierId": 999, "CreatedBy": "api.test", "Lines": [{"Sku": "X", "Description": "x", "Quantity": 1}]}""";
        var (status, error, _) = await Post(path, body);
        Assert.Equal(expected, status);
        Assert.Equal(message, error.GetProperty("Message").GetString());
    }

    [Theory]
    [InlineData(null, PurchaseOrderCommands.BodyRequired)]
    [InlineData("", PurchaseOrderCommands.BodyRequired)]
    [InlineData("null", PurchaseOrderCommands.BodyRequired)]
    [InlineData("{not json", OrdersWriteEndpoints.InvalidBody)]
    [InlineData("""{"SupplierId": "one"}""", OrdersWriteEndpoints.InvalidBody)]
    [InlineData("""{"SupplierId": 1, "CreatedBy": "api.test", "Lines": []}""", PurchaseOrderCommands.NeedsALine)]
    public async Task A_refused_create_is_400_with_legacys_message(string? body, string message)
    {
        var (status, error, _) = await Post("/api/purchase-orders", body);
        Assert.Equal(HttpStatusCode.BadRequest, status);
        Assert.Equal(message, error.GetProperty("Message").GetString());
    }

    [Fact]
    public async Task An_over_long_sku_is_400_where_legacy_answered_500()
    {
        // golden/api/write-12 records legacy's 500; the new side answers 400 (behaviour 15).
        var (status, error, _) = await Post("/api/purchase-orders",
            $$"""{"SupplierId": 1, "CreatedBy": "api.test", "Lines": [{"Sku": "{{new string('X', 41)}}", "Description": "x", "Quantity": 1}]}""");
        Assert.Equal(HttpStatusCode.BadRequest, status);
        Assert.Equal(ReadApi.TooLongMessage, error.GetProperty("Message").GetString());
    }

    [Fact]
    public async Task A_decision_without_a_version_is_400()
    {
        // golden/api/write-13.
        var (status, error, _) = await Post("/api/purchase-orders/1/reject", """{"DecidedBy": "golden.approver"}""");
        Assert.Equal(HttpStatusCode.BadRequest, status);
        Assert.Equal(PurchaseOrderCommands.VersionRequired, error.GetProperty("Message").GetString());
    }

    [Fact]
    public async Task Without_an_approval_limit_a_decision_fails_and_nothing_is_decided()
    {
        WriteDatabase.SkipUnlessSet();
        var (_, created, _) = await Post("/api/purchase-orders", Created);
        var id = created.GetProperty("Id").GetInt32();
        await using var unset = await WriteApiFixture.StartAsync(WriteDatabase.ConnectionString!, approvalLimit: null);

        var response = await unset.GetTestClient().PostAsync($"/api/purchase-orders/{id}/approve",
            new StringContent(Decision(created.GetProperty("Version").GetString()!), Encoding.UTF8, "application/json"), Token);

        Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
        var queries = unset.Services.GetRequiredService<PurchaseOrderQueries>();
        Assert.Equal("Pending", (await queries.GetAsync(id, Token))!.Status);
    }
}
