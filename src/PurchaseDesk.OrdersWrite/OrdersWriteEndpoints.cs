using System.Text.Json;
using System.Text.Json.Serialization;
using PurchaseDesk.Domain;

namespace PurchaseDesk.OrdersWrite;

/// <summary>
/// The orders-write function: POST /api/purchase-orders, and /approve and /reject on one order. The rules are in
/// PurchaseOrderCommands; this binds the body as legacy's Web API did and answers with the order as GET returns it.
/// Creation also takes an Idempotency-Key header (IdempotentOrders).
/// </summary>
public static class OrdersWriteEndpoints
{
    /// <summary>Orders__ApprovalLimit in the environment: legacy's Web.config ApprovalLimit (25000.00).</summary>
    public const string ApprovalLimitSetting = "Orders:ApprovalLimit";

    /// <summary>
    /// A body that is not JSON for the request, or a value of the wrong type. Legacy answered 400 with this message
    /// and Web API's ModelState details; the details are left out (a documented difference).
    /// </summary>
    public const string InvalidBody = "The request is invalid.";

    // As Newtonsoft bound legacy's requests: names in any case, numbers also as strings, unknown names ignored.
    private static readonly JsonSerializerOptions BodyOptions = new(JsonSerializerDefaults.Web)
    {
        NumberHandling = JsonNumberHandling.AllowReadingFromString,
    };

    public static IServiceCollection AddOrderWrites(this IServiceCollection services)
    {
        services.AddSingleton<PurchaseOrderCommands>();
        services.AddSingleton(provider => IdempotentOrders.Create(provider.GetRequiredService<PurchaseOrderCommands>(),
            provider.GetRequiredService<IConfiguration>()));
        // Read when first needed, like the connection string; a missing limit fails the request, never approves.
        services.AddSingleton(provider => new WriteSettings(
            provider.GetRequiredService<IConfiguration>().GetValue<decimal?>(ApprovalLimitSetting)
            ?? throw new InvalidOperationException($"{ApprovalLimitSetting} is not set.")));
        return services;
    }

    public static IEndpointRouteBuilder MapOrderWrites(this IEndpointRouteBuilder app)
    {
        app.MapPost("/api/purchase-orders", async (HttpRequest http, PurchaseOrderCommands commands,
            IdempotentOrders idempotent, PurchaseOrderQueries orders, CancellationToken cancellationToken) =>
        {
            var request = await BodyAsync<CreatePurchaseOrderRequest>(http, cancellationToken);
            // With an Idempotency-Key a repeat answers with the first order; without one, legacy's behaviour.
            var id = IdempotentOrders.KeyOf(http.HttpContext) is { } key
                ? await idempotent.CreateAsync(key, request, http.HttpContext, cancellationToken)
                : await commands.CreateAsync(request, cancellationToken);
            // CreatedAtRoute: an absolute Location for the new order, and the order as GET returns it.
            var location = $"{http.Scheme}://{http.Host}{http.PathBase}/api/purchase-orders/{id}";
            return Results.Created(location, await orders.GetAsync(id, cancellationToken));
        });

        app.MapPost("/api/purchase-orders/{id:int}/approve", (int id, HttpRequest http, PurchaseOrderCommands commands,
                PurchaseOrderQueries orders, WriteSettings settings, CancellationToken cancellationToken) =>
            DecideAsync(id, Decision.Approved, http, commands, orders, settings, cancellationToken));

        app.MapPost("/api/purchase-orders/{id:int}/reject", (int id, HttpRequest http, PurchaseOrderCommands commands,
                PurchaseOrderQueries orders, WriteSettings settings, CancellationToken cancellationToken) =>
            DecideAsync(id, Decision.Rejected, http, commands, orders, settings, cancellationToken));

        return app;
    }

    private static async Task<IResult> DecideAsync(int id, Decision decision, HttpRequest http,
        PurchaseOrderCommands commands, PurchaseOrderQueries orders, WriteSettings settings,
        CancellationToken cancellationToken)
    {
        var request = await BodyAsync<DecisionRequest>(http, cancellationToken);
        await commands.DecideAsync(id, decision, request, settings.ApprovalLimit, cancellationToken);
        return Results.Ok(await orders.GetAsync(id, cancellationToken));
    }

    /// <summary>
    /// The body as legacy's [FromBody] gave it: null when there is none (the commands answer "A request body is
    /// required."), and the invalid-request 400 when it cannot be read as the request.
    /// </summary>
    public static async Task<T?> BodyAsync<T>(HttpRequest http, CancellationToken cancellationToken) where T : class
    {
        using var reader = new StreamReader(http.Body);
        var text = await reader.ReadToEndAsync(cancellationToken);
        if (string.IsNullOrWhiteSpace(text))
            return null;
        try
        {
            return JsonSerializer.Deserialize<T>(text, BodyOptions);
        }
        catch (JsonException)
        {
            throw new InvalidRequestException(InvalidBody);
        }
    }
}

/// <summary>The function's settings from its environment.</summary>
public sealed record WriteSettings(decimal ApprovalLimit);
