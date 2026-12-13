namespace PurchaseDesk.Parity;

/// <summary>
/// Legacy behaviour the new system deliberately does not reproduce, and why (docs/measurements.md). Parity reports
/// these golden files separately instead of comparing them: locally (GoldenParityTests) and deployed (make parity).
/// </summary>
public static class KnownDifferences
{
    public static readonly IReadOnlyDictionary<string, string> All = new Dictionary<string, string>
    {
        ["suppliers-no-api-key"] = "the API key check moves to API Gateway with Cognito (ADR-0015): it answers 401 itself, with its own body, before any function runs",
    };
}
