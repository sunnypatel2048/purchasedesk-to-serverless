using System.Net;
using System.Text;
using System.Text.Json;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.AspNetCoreServer;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.TestHost;
using Npgsql;
using PurchaseDesk.Domain;
using PurchaseDesk.OrdersWrite;

namespace PurchaseDesk.Tests;

/// <summary>
/// The orders-write function with make dev-db's DynamoDB Local as its idempotency store. Skipped unless
/// PURCHASEDESK_TEST_DB and PURCHASEDESK_TEST_DYNAMODB are set (make app-test sets both).
/// </summary>
public sealed class IdempotencyFixture : IAsyncLifetime
{
    public static readonly string? DynamoDb = Environment.GetEnvironmentVariable("PURCHASEDESK_TEST_DYNAMODB");

    private WebApplication? app;
    public WebApplication App => app!;
    public NpgsqlDataSource Admin { get; } = Npgsql.NpgsqlDataSource.Create(WriteDatabase.ConnectionString ?? "Host=unused");

    public async ValueTask InitializeAsync()
    {
        if (WriteDatabase.ConnectionString is null || DynamoDb is null)
            return;
        app = await WriteApiFixture.StartAsync(WriteDatabase.ConnectionString, approvalLimit: "25000.00", DynamoDb);
    }

    public static void SkipUnlessSet()
    {
        WriteDatabase.SkipUnlessSet();
        Assert.SkipWhen(DynamoDb is null, "PURCHASEDESK_TEST_DYNAMODB is not set (make app-test sets it)");
    }

    public async ValueTask DisposeAsync()
    {
        if (app is not null)
            await app.DisposeAsync();
        await Admin.DisposeAsync();
    }
}

public class IdempotencyTests(IdempotencyFixture fixture) : IClassFixture<IdempotencyFixture>
{
    public const string Table = "purchasedesk-idempotency";

    private static CancellationToken Token => TestContext.Current.CancellationToken;

    private static string NewKey() => Guid.NewGuid().ToString("N");

    // Each test's orders carry their own CreatedBy, so counting them is not disturbed by other tests' orders.
    private static string Marker() => "idem.test." + Guid.NewGuid().ToString("N")[..12];

    private static string Order(string createdBy, int supplierId = 1, decimal price = 10m) => $$"""
        {"SupplierId": {{supplierId}}, "CreatedBy": "{{createdBy}}", "Notes": "Idempotency test",
         "Lines": [{"Sku": "SKU-IDEM", "Description": "Line", "Quantity": 2, "UnitPrice": {{price}}, "DiscountPercent": 0}]}
        """;

    private sealed record Answer(HttpStatusCode Status, JsonElement Body)
    {
        public int Id => Body.GetProperty("Id").GetInt32();
        public string Message => Body.GetProperty("Message").GetString()!;
    }

    // Through TestServer.SendAsync so a test can also give the request what API Gateway's authorizer would.
    private async Task<Answer> Create(string body, string? key, string? client = null, WebApplication? app = null)
    {
        var context = await (app ?? fixture.App).GetTestServer().SendAsync(http =>
        {
            http.Request.Method = "POST";
            http.Request.Path = "/api/purchase-orders";
            http.Request.ContentType = "application/json";
            http.Request.Body = new MemoryStream(Encoding.UTF8.GetBytes(body));
            if (key is not null)
                http.Request.Headers[IdempotentOrders.Header] = key;
            if (client is not null)
                http.Items[AbstractAspNetCoreFunction.LAMBDA_REQUEST_OBJECT] = WithClient(client);
        }, Token);
        var text = await new StreamReader(context.Response.Body).ReadToEndAsync(Token);
        return new Answer((HttpStatusCode)context.Response.StatusCode,
            text.Length == 0 ? default : JsonDocument.Parse(text).RootElement.Clone());
    }

    private static APIGatewayHttpApiV2ProxyRequest WithClient(string client) => new()
    {
        RequestContext = new APIGatewayHttpApiV2ProxyRequest.ProxyRequestContext
        {
            Authorizer = new APIGatewayHttpApiV2ProxyRequest.AuthorizerDescription
            {
                Jwt = new APIGatewayHttpApiV2ProxyRequest.AuthorizerDescription.JwtDescription
                {
                    Claims = new Dictionary<string, string> { ["client_id"] = client },
                },
            },
        },
    };

    private async Task<long> OrdersBy(string createdBy)
    {
        await using var command = fixture.Admin.CreateCommand(
            "select count(*) from purchasedesk.purchase_orders where created_by = $1");
        command.Parameters.Add(new NpgsqlParameter { Value = createdBy });
        return (long)(await command.ExecuteScalarAsync(Token))!;
    }

    [Fact]
    public async Task The_same_key_twice_answers_with_the_first_order_and_creates_one()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        var key = NewKey();

        var first = await Create(Order(marker), key);
        var second = await Create(Order(marker), key);

        Assert.Equal(HttpStatusCode.Created, first.Status);
        Assert.Equal(HttpStatusCode.Created, second.Status);
        Assert.Equal(first.Id, second.Id);
        Assert.Equal(first.Body.GetProperty("OrderNumber").GetString(), second.Body.GetProperty("OrderNumber").GetString());
        Assert.Equal(1L, await OrdersBy(marker));
    }

    [Fact]
    public async Task Without_a_key_a_double_submit_creates_two_orders_as_legacy_did()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();

        var first = await Create(Order(marker), key: null);
        var second = await Create(Order(marker), key: null);

        Assert.NotEqual(first.Id, second.Id);
        Assert.Equal(2L, await OrdersBy(marker));
    }

    [Fact]
    public async Task The_same_key_with_a_different_request_is_422()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        var key = NewKey();

        await Create(Order(marker), key);
        var reused = await Create(Order(marker, price: 11m), key);

        Assert.Equal(HttpStatusCode.UnprocessableEntity, reused.Status);
        Assert.Equal(IdempotentOrders.KeyReused, reused.Message);
        Assert.Equal(1L, await OrdersBy(marker));
    }

    [Fact]
    public async Task Concurrent_requests_with_one_key_create_one_order()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        var key = NewKey();

        var answers = await Task.WhenAll(Enumerable.Range(0, 5).Select(_ => Create(Order(marker), key)));

        // Each either waited for nothing and got the order, or found the first still running: a retryable 409.
        Assert.Contains(answers, a => a.Status == HttpStatusCode.Created);
        Assert.Single(answers.Where(a => a.Status == HttpStatusCode.Created).Select(a => a.Id).Distinct());
        Assert.All(answers.Where(a => a.Status != HttpStatusCode.Created), a =>
        {
            Assert.Equal(HttpStatusCode.Conflict, a.Status);
            Assert.Equal(IdempotentOrders.KeyInProgress, a.Message);
        });
        Assert.Equal(1L, await OrdersBy(marker));
    }

    [Fact]
    public async Task A_refused_order_does_not_use_up_its_key()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        var key = NewKey();

        var refused = await Create(Order(marker, supplierId: 999), key);
        var fixedUp = await Create(Order(marker), key);

        Assert.Equal(HttpStatusCode.NotFound, refused.Status);
        Assert.Equal(HttpStatusCode.Created, fixedUp.Status);
        Assert.Equal(1L, await OrdersBy(marker));
    }

    [Fact]
    public async Task Two_clients_using_the_same_key_each_get_their_own_order()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        var key = NewKey();

        var first = await Create(Order(marker), key, client: "client-a");
        var second = await Create(Order(marker), key, client: "client-b");

        Assert.NotEqual(first.Id, second.Id);
        Assert.Equal(2L, await OrdersBy(marker));
    }

    [Theory]
    [InlineData(" ")]
    [InlineData("0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789X")]
    public async Task A_blank_or_over_long_key_is_400(string key)
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();

        var answer = await Create(Order(marker), key);

        Assert.Equal(HttpStatusCode.BadRequest, answer.Status);
        Assert.Equal(IdempotentOrders.KeyInvalid, answer.Message);
        Assert.Equal(0L, await OrdersBy(marker));
    }

    [Fact]
    public async Task Without_a_table_a_keyed_create_fails_and_creates_nothing()
    {
        IdempotencyFixture.SkipUnlessSet();
        var marker = Marker();
        await using var unset = await WriteApiFixture.StartAsync(WriteDatabase.ConnectionString!, "25000.00");

        var keyed = await Create(Order(marker), NewKey(), app: unset);
        Assert.Equal(HttpStatusCode.InternalServerError, keyed.Status);
        Assert.Equal(0L, await OrdersBy(marker));

        var unkeyed = await Create(Order(marker), key: null, app: unset);
        Assert.Equal(HttpStatusCode.Created, unkeyed.Status);
    }

    [Fact]
    public void The_key_is_scoped_to_the_client_in_the_token()
    {
        var http = new DefaultHttpContext();
        Assert.Null(IdempotentOrders.KeyOf(http));

        http.Request.Headers[IdempotentOrders.Header] = "abc";
        Assert.Equal("local:abc", IdempotentOrders.KeyOf(http));

        http.Items[AbstractAspNetCoreFunction.LAMBDA_REQUEST_OBJECT] = WithClient("client-a");
        Assert.Equal("client-a:abc", IdempotentOrders.KeyOf(http));

        http.Request.Headers[IdempotentOrders.Header] = new[] { "abc", "def" };
        Assert.Equal(IdempotentOrders.KeyInvalid, Assert.Throws<InvalidRequestException>(() => IdempotentOrders.KeyOf(http)).Message);
    }
}
