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
        ["write-12-create-sku-41-chars"] = "an over-long line Sku is a 400 with legacy's too-long message where legacy answered 500 (behaviour 15, ADR-0009); the refusal also uses up an order number, which legacy's did not",
    };
}
