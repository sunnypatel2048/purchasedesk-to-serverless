using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json.Serialization;
using Amazon.Lambda.Core;
using Amazon.S3;
using Amazon.S3.Model;
using Npgsql;
using PurchaseDesk.Domain;

namespace PurchaseDesk.NightlyExport;

/// <summary>
/// The input. EventBridge Scheduler sends <c>{}</c> at 01:30 UTC: yesterday, as the legacy task did on a UTC server.
/// <c>{"date": "2026-01-14"}</c> exports that day (reruns and backfills, like <c>--date</c>).
/// </summary>
public sealed record ExportRequest([property: JsonPropertyName("date")] string? Date);

/// <summary>What was written, for the invoker and the log.</summary>
public sealed record ExportResult(
    [property: JsonPropertyName("day")] string Day,
    [property: JsonPropertyName("bucket")] string Bucket,
    [property: JsonPropertyName("key")] string Key,
    [property: JsonPropertyName("rows")] int Rows,
    [property: JsonPropertyName("bytes")] int Bytes,
    [property: JsonPropertyName("sha256")] string Sha256);

[JsonSerializable(typeof(ExportRequest))]
[JsonSerializable(typeof(ExportResult))]
public sealed partial class ExportJson : JsonSerializerContext;

/// <summary>
/// Writes one day's export to <c>s3://bucket/approved-orders/approved-orders-yyyyMMdd.csv</c>. A rerun overwrites
/// the object, as the legacy program overwrote the file; the bucket keeps the previous version.
/// </summary>
public sealed class ExportFunction(NpgsqlDataSource dataSource, IAmazonS3 s3, string bucket, TimeProvider clock)
{
    public const string KeyPrefix = "approved-orders/";

    public async Task<ExportResult> HandleAsync(ExportRequest request, ILambdaContext context)
    {
        var day = DayFor(request, clock.GetUtcNow());
        // Stop a few seconds before Lambda would, so a slow resume or query fails with a clear error.
        using var timeout = new CancellationTokenSource(context.RemainingTime - TimeSpan.FromSeconds(5));
        var file = await ApprovedOrdersExport.CreateAsync(dataSource, day, timeout.Token);

        var key = KeyPrefix + file.FileName;
        using var content = new MemoryStream(file.Content, writable: false);
        await s3.PutObjectAsync(new PutObjectRequest
        {
            BucketName = bucket,
            Key = key,
            InputStream = content,
            ContentType = "text/csv; charset=windows-1252",
        }, timeout.Token);

        var result = new ExportResult(day.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), bucket, key,
            file.Rows, file.Content.Length, Convert.ToHexStringLower(SHA256.HashData(file.Content)));
        context.Logger.LogInformation("Exported {Rows} rows for {Day} to {Key}: {Bytes} bytes, sha256 {Sha256}",
            result.Rows, result.Day, result.Key, result.Bytes, result.Sha256);
        return result;
    }

    /// <summary>The day to export: the request's date, or yesterday in UTC.</summary>
    public static DateOnly DayFor(ExportRequest request, DateTimeOffset now)
    {
        if (request.Date is null)
            return DateOnly.FromDateTime(now.UtcDateTime).AddDays(-1);
        if (DateOnly.TryParseExact(request.Date, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None,
                out var day))
            return day;
        throw new ArgumentException($"date must be yyyy-MM-dd (got '{request.Date}').", nameof(request));
    }
}
