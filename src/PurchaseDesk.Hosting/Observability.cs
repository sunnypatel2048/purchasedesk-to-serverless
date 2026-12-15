using AWS.Lambda.Powertools.Tracing;
using PurchaseDesk.Domain;

namespace PurchaseDesk.Hosting;

/// <summary>
/// X-Ray tracing for every function (ADR-0017). Lambda records each invocation; this adds subsegments for the AWS
/// SDK calls (DynamoDB for idempotency keys, S3 for the export) and for each database operation. Outside Lambda
/// (tests, dotnet run) Powertools records nothing.
/// </summary>
public static class Observability
{
    private static int tracingEnabled;

    /// <summary>Once per process, before any AWS SDK client is created.</summary>
    public static void EnableTracing()
    {
        if (Interlocked.Exchange(ref tracingEnabled, 1) == 1)
            return;
        Tracing.RegisterForAllServices();
        DatabaseTrace.Tracer = operation => Tracing.BeginSubsegment($"Aurora {operation}");
    }
}
