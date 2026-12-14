using Amazon.DynamoDBv2;
using Amazon.Lambda.APIGatewayEvents;
using Amazon.Lambda.AspNetCoreServer;
using Amazon.Lambda.Core;
using Amazon.Runtime;
using AWS.Lambda.Powertools.Idempotency;
using AWS.Lambda.Powertools.Idempotency.Exceptions;
using PurchaseDesk.Domain;

namespace PurchaseDesk.OrdersWrite;

/// <summary>
/// Order creation with an Idempotency-Key header (Phase 8.2; behaviour 17). Legacy had none, so a double submit made
/// two orders; with a key, the second submit answers with the first one's order instead. Without a key, creation is
/// exactly legacy's.
/// <para>
/// Powertools for AWS Lambda keeps one record per key in DynamoDB for 24 hours: in progress while the order is being
/// created, then the new order's id. Only the id is kept, and the order is read afresh for each answer: a failure
/// while reading it, after the order was committed, must not delete the record, which Powertools does when the
/// idempotent method throws. A repeat therefore shows the order as it is now.
/// </para>
/// <para>
/// One gap is left (recorded in behaviour 17): if the function dies after the order commits in Aurora but before the
/// record is marked complete, the record expires with the invocation, and a retry after that creates a second order.
/// </para>
/// </summary>
public sealed class IdempotentOrders(PurchaseOrderCommands commands, bool enabled)
{
    public const string Header = "Idempotency-Key";
    public const string TableNameSetting = "Idempotency:TableName";

    /// <summary>A local DynamoDB (make dev-db's DynamoDB Local); unset on AWS, where the SDK finds the endpoint.</summary>
    public const string ServiceUrlSetting = "Idempotency:ServiceUrl";

    public const int MaxKeyLength = 100;
    public static readonly TimeSpan Expiration = TimeSpan.FromHours(24);

    /// <summary>The client when no API Gateway JWT carries one: running locally or in the tests.</summary>
    public const string LocalClient = "local";

    public const string KeyInvalid = "The Idempotency-Key header must be 1 to 100 characters.";
    public const string KeyReused = "The idempotency key was already used with a different request.";
    public const string KeyInProgress = "A request with this idempotency key is in progress.";

    /// <summary>
    /// Sets up Powertools from the configuration once, when the function first needs it, and says whether keys can
    /// be kept. Without a table a request with a key fails, never creating an order it was asked not to repeat.
    /// </summary>
    public static IdempotentOrders Create(PurchaseOrderCommands commands, IConfiguration configuration)
    {
        var table = configuration[TableNameSetting];
        if (string.IsNullOrEmpty(table))
            return new IdempotentOrders(commands, enabled: false);
        var serviceUrl = configuration[ServiceUrlSetting];
        Idempotency.Configure(builder =>
        {
            builder.WithOptions(options => options
                .WithEventKeyJmesPath(nameof(IdempotentCreate.Key))
                .WithPayloadValidationJmesPath(nameof(IdempotentCreate.Request))
                .WithExpiration(Expiration));
            if (string.IsNullOrEmpty(serviceUrl))
                builder.UseDynamoDb(table);
            else
                builder.UseDynamoDb(store => store.WithTableName(table).WithDynamoDBClient(new AmazonDynamoDBClient(
                    new BasicAWSCredentials("local", "local"), new AmazonDynamoDBConfig { ServiceURL = serviceUrl })));
        });
        return new IdempotentOrders(commands, enabled: true);
    }

    /// <summary>
    /// The request's key, scoped to the calling client so two clients that choose the same key never see each
    /// other's orders; null when the request has none. A key that is empty or too long is refused.
    /// </summary>
    public static string? KeyOf(HttpContext http)
    {
        if (!http.Request.Headers.TryGetValue(Header, out var values))
            return null;
        var key = values.Count == 1 ? values[0] : null;
        if (string.IsNullOrWhiteSpace(key) || key.Length > MaxKeyLength)
            throw new InvalidRequestException(KeyInvalid);
        return $"{ClientOf(http)}:{key}";
    }

    /// <summary>The Cognito app client that signed the token (client_id), as API Gateway's authorizer passed it.</summary>
    public static string ClientOf(HttpContext http) =>
        http.Items[AbstractAspNetCoreFunction.LAMBDA_REQUEST_OBJECT] is APIGatewayHttpApiV2ProxyRequest request
        && request.RequestContext?.Authorizer?.Jwt?.Claims is { } claims
        && claims.TryGetValue("client_id", out var client) && !string.IsNullOrEmpty(client)
            ? client
            : LocalClient;

    /// <summary>Creates the order once per key: a repeat with the same request answers with the first order's id.</summary>
    public async Task<int> CreateAsync(string key, CreatePurchaseOrderRequest? request, HttpContext http,
        CancellationToken cancellationToken)
    {
        if (!enabled)
            throw new InvalidOperationException($"{TableNameSetting} is not set: an idempotency key cannot be kept.");
        // The invocation's deadline: a record left in progress by a function that died expires with it.
        if (http.Items[AbstractAspNetCoreFunction.LAMBDA_CONTEXT] is ILambdaContext context)
            Idempotency.RegisterLambdaContext(context);
        try
        {
            return await CreateOnceAsync(new IdempotentCreate(key, request), cancellationToken);
        }
        catch (IdempotencyValidationException)
        {
            throw new KeyReusedException(KeyReused);
        }
        catch (IdempotencyAlreadyInProgressException)
        {
            throw new ConflictException(KeyInProgress);
        }
    }

    // Powertools wraps this method: the key and a hash of the request are checked and recorded before it runs, and
    // its result after it returns. If it throws (a refused order, a database error) the record is deleted, so the
    // same key can be used again once the request is fixed.
    [Idempotent]
    private Task<int> CreateOnceAsync([IdempotencyKey] IdempotentCreate create, CancellationToken cancellationToken) =>
        commands.CreateAsync(create.Request, cancellationToken);
}

/// <summary>What Powertools records: the scoped key, and the request whose hash a repeat must match.</summary>
public sealed record IdempotentCreate(string Key, CreatePurchaseOrderRequest? Request);
