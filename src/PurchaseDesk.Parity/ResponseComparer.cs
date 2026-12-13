using System.Text.Json;
using System.Text.RegularExpressions;

namespace PurchaseDesk.Parity;

/// <summary>
/// Compares two responses the way ADR-0009 defines "equivalent". Only what cannot repeat is normalised: every
/// Version (a rowversion) and, in responses to writes, OrderDate and DecidedAt when they have a timestamp's shape.
/// Everything else counts: the status, Content-Type, the Location path, property names and their order, nulls, and
/// numbers exactly as written (16806.9000 is not 16806.9).
/// </summary>
public static partial class ResponseComparer
{
    private const int MaxDifferences = 25;

    /// <summary>Each difference with where it is, for example "$.Items[3].RequiredBy: expected null, got ..."; empty when equivalent.</summary>
    public static IReadOnlyList<string> Compare(ResponseSnapshot expected, ResponseSnapshot actual, bool timesAreNow)
    {
        var differences = new List<string>();
        if (expected.Status != actual.Status)
            differences.Add($"status: expected {expected.Status}, got {actual.Status}");
        if (!string.Equals(expected.ContentType, actual.ContentType, StringComparison.OrdinalIgnoreCase))
            differences.Add($"Content-Type: expected {Show(expected.ContentType)}, got {Show(actual.ContentType)}");
        // The path only: the host differs by design (legacy records http://localhost, CloudFront its own name).
        if (LocationPath(expected.Location) != LocationPath(actual.Location))
            differences.Add($"Location: expected {Show(expected.Location)}, got {Show(actual.Location)}");

        var expectedEmpty = string.IsNullOrWhiteSpace(expected.Body);
        var actualEmpty = string.IsNullOrWhiteSpace(actual.Body);
        if (expectedEmpty || actualEmpty)
        {
            if (expectedEmpty != actualEmpty)
                differences.Add($"body: expected {(expectedEmpty ? "none" : Clip(expected.Body))}, got {(actualEmpty ? "none" : Clip(actual.Body))}");
            return differences;
        }

        JsonDocument actualDocument;
        try
        {
            actualDocument = JsonDocument.Parse(actual.Body);
        }
        catch (JsonException)
        {
            differences.Add($"body: expected JSON, got {Clip(actual.Body)}");
            return differences;
        }
        using (actualDocument)
        using (var expectedDocument = JsonDocument.Parse(expected.Body))
            CompareElements(expectedDocument.RootElement, actualDocument.RootElement, "$", null, timesAreNow, differences);
        if (differences.Count >= MaxDifferences)
            differences.Add($"(stopped after {MaxDifferences} differences)");
        return differences;
    }

    private static void CompareElements(JsonElement expected, JsonElement actual, string path, string? property,
        bool timesAreNow, List<string> differences)
    {
        if (differences.Count >= MaxDifferences)
            return;
        if (expected.ValueKind != actual.ValueKind)
        {
            differences.Add($"{path}: expected {Clip(expected.GetRawText())}, got {Clip(actual.GetRawText())}");
            return;
        }

        switch (expected.ValueKind)
        {
            case JsonValueKind.Object:
                var expectedNames = expected.EnumerateObject().Select(p => p.Name).ToList();
                var actualNames = actual.EnumerateObject().Select(p => p.Name).ToList();
                foreach (var name in expectedNames.Except(actualNames))
                    differences.Add($"{path}.{name}: missing");
                foreach (var name in actualNames.Except(expectedNames))
                    differences.Add($"{path}.{name}: not expected");
                var common = expectedNames.Intersect(actualNames).ToList();
                if (!common.SequenceEqual(actualNames.Intersect(expectedNames)))
                    differences.Add($"{path}: properties in a different order: expected {string.Join(", ", common)}");
                foreach (var name in common)
                    CompareElements(expected.GetProperty(name), actual.GetProperty(name), $"{path}.{name}", name,
                        timesAreNow, differences);
                break;

            case JsonValueKind.Array:
                var expectedLength = expected.GetArrayLength();
                var actualLength = actual.GetArrayLength();
                if (expectedLength != actualLength)
                    differences.Add($"{path}: expected {expectedLength} items, got {actualLength}");
                for (var i = 0; i < Math.Min(expectedLength, actualLength); i++)
                    CompareElements(expected[i], actual[i], $"{path}[{i}]", null, timesAreNow, differences);
                break;

            case JsonValueKind.String:
                var expectedText = Normalise(property, expected.GetString()!, timesAreNow);
                var actualText = Normalise(property, actual.GetString()!, timesAreNow);
                if (expectedText != actualText)
                    differences.Add($"{path}: expected {Show(expectedText)}, got {Show(actualText)}");
                break;

            case JsonValueKind.Number: // as written: the scale is part of the contract
                if (expected.GetRawText() != actual.GetRawText())
                    differences.Add($"{path}: expected {expected.GetRawText()}, got {actual.GetRawText()}");
                break;
        }
    }

    /// <summary>ADR-0009's normalisation of one string value.</summary>
    public static string Normalise(string? property, string value, bool timesAreNow) => property switch
    {
        "Version" => "<rowversion>",
        "OrderDate" or "DecidedAt" when timesAreNow && TimestampShape().IsMatch(value) => "<now>",
        _ => value,
    };

    [GeneratedRegex(@"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?$")]
    private static partial Regex TimestampShape();

    private static string? LocationPath(string? location) =>
        location is null ? null
        : Uri.TryCreate(location, UriKind.Absolute, out var uri) ? uri.PathAndQuery
        : location;

    private static string Show(string? value) => value is null ? "none" : $"\"{value}\"";

    private static string Clip(string text) => text.Length <= 120 ? text : text[..117] + "...";
}
