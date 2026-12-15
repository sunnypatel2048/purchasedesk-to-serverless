using Amazon.Lambda.RuntimeSupport;
using Amazon.Lambda.Serialization.SystemTextJson;
using Amazon.S3;
using PurchaseDesk.Hosting;
using PurchaseDesk.NightlyExport;

Observability.EnableTracing(); // before the S3 client, so its calls are traced

// The same database settings as the read functions (ADR-0015): user from the connection string, IAM token sign-in.
var connectionString = Environment.GetEnvironmentVariable("ConnectionStrings__PurchaseDesk")
    ?? throw new InvalidOperationException("ConnectionStrings__PurchaseDesk is not set.");
var iam = string.Equals(Environment.GetEnvironmentVariable("Database__IamAuthentication"), "true",
    StringComparison.OrdinalIgnoreCase);
var bucket = Environment.GetEnvironmentVariable("EXPORT_BUCKET")
    ?? throw new InvalidOperationException("EXPORT_BUCKET is not set.");

var export = new ExportFunction(ReadApi.CreateDataSource(connectionString, iam), new AmazonS3Client(), bucket,
    TimeProvider.System);
await LambdaBootstrapBuilder
    .Create<ExportRequest, ExportResult>(export.HandleAsync, new SourceGeneratorLambdaJsonSerializer<ExportJson>())
    .Build()
    .RunAsync();
