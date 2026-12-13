using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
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

    /// <summary>The legacy API's answer to anything unexpected, as ASP.NET Web API writes it.</summary>
    public const string ErrorMessage = "An error has occurred.";

    public static WebApplicationBuilder CreateBuilder(string[] args)
    {
        var builder = WebApplication.CreateBuilder(args);
        builder.Services.AddAWSLambdaHosting(LambdaEventSource.HttpApi);

        // JSON as the legacy API writes it (behaviour 8): PascalCase names, nulls included, and text such as
        // 'Müller' as it is rather than escaped to ü.
        builder.Services.ConfigureHttpJsonOptions(options =>
        {
            options.SerializerOptions.PropertyNamingPolicy = null;
            options.SerializerOptions.Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping;
        });

        // Read when first needed, so tests and Lambda can supply the connection string after this point.
        builder.Services.AddSingleton(services => CreateDataSource(
            services.GetRequiredService<IConfiguration>().GetConnectionString(ConnectionStringName)
            ?? throw new InvalidOperationException($"ConnectionStrings:{ConnectionStringName} is not set.")));
        builder.Services.AddSingleton<SupplierQueries>();
        builder.Services.AddSingleton<PurchaseOrderQueries>();
        return builder;
    }

    public static WebApplication Build(WebApplicationBuilder builder)
    {
        var app = builder.Build();
        var logger = app.Services.GetRequiredService<ILoggerFactory>().CreateLogger("PurchaseDesk");

        // The legacy error contract (behaviour 14): a rule the request breaks is a 400 with the rule's message;
        // anything else is a 500 with Web API's generic message, and the details go to the log only.
        app.Use(async (context, next) =>
        {
            try
            {
                await next(context);
            }
            catch (InvalidRequestException e) when (!context.Response.HasStarted)
            {
                context.Response.StatusCode = StatusCodes.Status400BadRequest;
                await context.Response.WriteAsJsonAsync(new ErrorBody(e.Message));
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

    /// <summary>
    /// The connection pool. Aurora Serverless v2 resumes from a pause in about 15 seconds, which is Npgsql's default
    /// connect timeout, so the first request after a pause would fail: the timeout is 30 seconds unless the
    /// connection string sets another.
    /// </summary>
    public static NpgsqlDataSource CreateDataSource(string connectionString)
    {
        var builder = new NpgsqlDataSourceBuilder(connectionString);
        if (!connectionString.Contains("timeout", StringComparison.OrdinalIgnoreCase))
            builder.ConnectionStringBuilder.Timeout = 30;
        return builder.Build();
    }
}

/// <summary>The legacy error body: {"Message": "..."}.</summary>
public sealed record ErrorBody(string Message);
