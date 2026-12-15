using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Amazon.RDS.Util;
using Microsoft.Extensions.Logging;
using Npgsql;
using PurchaseDesk.Domain;

namespace PurchaseDesk.Hosting;

/// <summary>
/// What every function shares. The same program runs locally with dotnet run (Kestrel) and on Lambda behind an
/// API Gateway HTTP API: AddAWSLambdaHosting does nothing outside Lambda.
/// </summary>
public static class ReadApi
{
    /// <summary>The connection string's name: ConnectionStrings__PurchaseDesk in the environment.</summary>
    public const string ConnectionStringName = "PurchaseDesk";

    /// <summary>
    /// Database__IamAuthentication=true in the environment: sign in with an IAM token instead of a password (on AWS).
    /// </summary>
    public const string IamAuthenticationSetting = "Database:IamAuthentication";

    /// <summary>A token lasts 15 minutes; Npgsql asks for a new one well before that.</summary>
    private static readonly TimeSpan TokenRefresh = TimeSpan.FromMinutes(10);

    /// <summary>The legacy API's answer to anything unexpected, as ASP.NET Web API writes it.</summary>
    public const string ErrorMessage = "An error has occurred.";

    /// <summary>
    /// The builder every function starts from. <paramref name="warmUpPaths"/> are sent through the app before a
    /// SnapStart snapshot is taken (Phase 6.6), so a restored function has its pipeline already run once. They must
    /// never reach the database: a connection or an IAM token in the snapshot would be stale after a restore, and when
    /// Terraform publishes a version the schema may not exist yet. WarmUpTests checks this.
    /// </summary>
    public static WebApplicationBuilder CreateBuilder(string[] args, params string[] warmUpPaths)
    {
        Observability.EnableTracing();
        var builder = WebApplication.CreateBuilder(args);
        builder.Services.AddAWSLambdaHosting(LambdaEventSource.HttpApi);
        foreach (var path in warmUpPaths)
            builder.Services.AddAWSLambdaBeforeSnapshotRequest(new HttpRequestMessage(HttpMethod.Get, path));

        // JSON as the legacy API writes it (behaviour 8): PascalCase names, nulls included, and text such as
        // 'Müller' as it is rather than escaped to ü.
        builder.Services.ConfigureHttpJsonOptions(options =>
        {
            options.SerializerOptions.PropertyNamingPolicy = null;
            options.SerializerOptions.Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping;
        });

        // Read when first needed, so tests and Lambda can supply the connection string after this point.
        builder.Services.AddSingleton(services =>
        {
            var configuration = services.GetRequiredService<IConfiguration>();
            return CreateDataSource(
                configuration.GetConnectionString(ConnectionStringName)
                ?? throw new InvalidOperationException($"ConnectionStrings:{ConnectionStringName} is not set."),
                configuration.GetValue<bool>(IamAuthenticationSetting));
        });
        builder.Services.AddSingleton<SupplierQueries>();
        builder.Services.AddSingleton<PurchaseOrderQueries>();
        return builder;
    }

    public const string ServedByHeader = "X-Served-By";

    public static WebApplication Build(WebApplicationBuilder builder)
    {
        var app = builder.Build();
        var logger = app.Services.GetRequiredService<ILoggerFactory>().CreateLogger("PurchaseDesk");

        // The legacy error contract (behaviour 14): a rule the request breaks gets its status and the rule's message;
        // anything else is a 500 with Web API's generic message, and the details go to the log only.
        app.Use(async (context, next) =>
        {
            // Which side answered, as the legacy server's X-Served-By: legacy: load tests through the front door
            // count requests per side with it. Golden files do not record it, so parity is unaffected.
            context.Response.Headers[ServedByHeader] = "new";
            try
            {
                await next(context);
            }
            catch (Exception e) when (!context.Response.HasStarted && RuleStatus(e) is { } rule)
            {
                context.Response.StatusCode = rule.Status;
                await context.Response.WriteAsJsonAsync(new ErrorBody(rule.Message));
            }
            catch (Exception e) when (!context.Response.HasStarted && e is not OperationCanceledException)
            {
                logger.LogError(e, "Unhandled error for {Method} {Path}", context.Request.Method, context.Request.Path);
                context.Response.StatusCode = StatusCodes.Status500InternalServerError;
                await context.Response.WriteAsJsonAsync(new ErrorBody(ErrorMessage));
            }
        });
        return app;
    }

    /// <summary>The legacy message for a value longer than its column, from SqlErrorExceptionFilter.</summary>
    public const string TooLongMessage = "A value is longer than the field allows.";

    /// <summary>
    /// The status and message legacy's SqlErrorExceptionFilter gave each THROW number (behaviour 14), or null for an
    /// unexpected error. A value longer than its column is a 400 as legacy's 2628 and 8152 were; the one case legacy
    /// answered 500, an over-long line Sku, is a documented difference (behaviour 15). A reused idempotency key, which
    /// legacy did not have, is a 422 (behaviour 17).
    /// </summary>
    public static (int Status, string Message)? RuleStatus(Exception exception) => exception switch
    {
        InvalidRequestException e => (StatusCodes.Status400BadRequest, e.Message),
        NotFoundException e => (StatusCodes.Status404NotFound, e.Message),
        ConflictException e => (StatusCodes.Status409Conflict, e.Message),
        ApprovalLimitException e => (StatusCodes.Status422UnprocessableEntity, e.Message),
        KeyReusedException e => (StatusCodes.Status422UnprocessableEntity, e.Message),
        PostgresException { SqlState: PostgresErrorCodes.StringDataRightTruncation } =>
            (StatusCodes.Status400BadRequest, TooLongMessage),
        _ => null,
    };

    /// <summary>
    /// The connection pool. Aurora Serverless v2 resumes from a pause in about 15 seconds, which is Npgsql's default
    /// connect timeout, so the first request after a pause would fail: the timeout is 30 seconds unless the
    /// connection string sets another.
    /// <para>
    /// With IAM authentication (ADR-0015) the connection string holds no password: the user has none. Npgsql asks
    /// for a fresh token every 10 minutes, signed locally with the function role's credentials (no network call, so
    /// no NAT or endpoint is needed), and Aurora accepts it only over TLS.
    /// </para>
    /// </summary>
    public static NpgsqlDataSource CreateDataSource(string connectionString, bool iamAuthentication = false)
    {
        var builder = new NpgsqlDataSourceBuilder(connectionString);
        var settings = builder.ConnectionStringBuilder;
        if (!connectionString.Contains("timeout", StringComparison.OrdinalIgnoreCase))
            settings.Timeout = 30;
        if (iamAuthentication)
        {
            if (!string.IsNullOrEmpty(settings.Password))
                throw new InvalidOperationException("IAM authentication: the connection string must not hold a password.");
            if (settings.SslMode is SslMode.Disable or SslMode.Allow or SslMode.Prefer)
                settings.SslMode = SslMode.Require;
            var (host, port, user) = (settings.Host!, settings.Port, settings.Username!);
            builder.UsePeriodicPasswordProvider(
                async (_, _) => await RDSAuthTokenGenerator.GenerateAuthTokenAsync(host, port, user),
                TokenRefresh, TimeSpan.FromSeconds(5));
        }
        return builder.Build();
    }
}

/// <summary>The legacy error body: {"Message": "..."}.</summary>
public sealed record ErrorBody(string Message);
