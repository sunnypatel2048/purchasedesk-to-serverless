using System.Text.Json;

namespace PurchaseDesk.Parity;

/// <summary>A response as a client sees it: what parity compares.</summary>
/// <param name="Body">The body text; empty when there is none.</param>
public sealed record ResponseSnapshot(int Status, string? ContentType, string? Location, string Body);

/// <summary>One recorded legacy exchange from golden/api (ADR-0009): the request, and what legacy answered.</summary>
public sealed class GoldenFile
{
    public required string Name { get; init; }
    public required string Method { get; init; }

    /// <summary>The path and query string, as sent: /api/purchase-orders?sort=RequiredBy&amp;dir=asc</summary>
    public required string Path { get; init; }

    /// <summary>The request body as JSON text, or null for none.</summary>
    public string? RequestBody { get; init; }

    public required ResponseSnapshot Expected { get; init; }

    /// <summary>
    /// Responses to writes carry times from the server's clock (OrderDate, DecidedAt), normalised to &lt;now&gt;.
    /// </summary>
    public bool TimesAreNow => !string.Equals(Method, "GET", StringComparison.OrdinalIgnoreCase);

    public static GoldenFile Load(string path)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(path));
        var root = document.RootElement;
        var request = root.GetProperty("request");
        var response = root.GetProperty("response");
        var headers = response.TryGetProperty("headers", out var h) ? h : default;
        var body = response.TryGetProperty("body", out var b) && b.ValueKind != JsonValueKind.Null ? b.GetRawText() : "";

        return new GoldenFile
        {
            Name = System.IO.Path.GetFileNameWithoutExtension(path),
            Method = request.GetProperty("method").GetString()!,
            Path = request.GetProperty("path").GetString()!,
            RequestBody = request.TryGetProperty("body", out var requestBody) ? requestBody.GetRawText() : null,
            Expected = new ResponseSnapshot(
                response.GetProperty("status").GetInt32(),
                Header(headers, "Content-Type"),
                Header(headers, "Location"),
                body),
        };
    }

    /// <summary>golden/api in the repository holding the current directory or this program.</summary>
    public static string FindApiDirectory()
    {
        foreach (var start in new[] { Directory.GetCurrentDirectory(), AppContext.BaseDirectory })
            for (var dir = new DirectoryInfo(start); dir is not null; dir = dir.Parent)
            {
                var candidate = System.IO.Path.Combine(dir.FullName, "golden", "api");
                if (Directory.Exists(candidate))
                    return candidate;
            }
        throw new DirectoryNotFoundException("golden/api not found above the current directory or the program");
    }

    /// <summary>Every golden API file, in name order.</summary>
    public static IReadOnlyList<GoldenFile> LoadAll(string directory) =>
        Directory.GetFiles(directory, "*.json").Order(StringComparer.Ordinal).Select(Load).ToList();

    private static string? Header(JsonElement headers, string name) =>
        headers.ValueKind == JsonValueKind.Object && headers.TryGetProperty(name, out var value) ? value.GetString() : null;
}
