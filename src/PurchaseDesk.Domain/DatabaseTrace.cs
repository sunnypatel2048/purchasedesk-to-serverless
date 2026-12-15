namespace PurchaseDesk.Domain;

/// <summary>
/// Each database operation as one timed unit in a trace (ADR-0017): opening the connection (an IAM token, or Aurora
/// resuming from a pause) and the queries. The domain knows nothing of X-Ray: the host sets <see cref="Tracer"/>
/// (PurchaseDesk.Hosting sets a Powertools subsegment); until then nothing is recorded.
/// </summary>
public static class DatabaseTrace
{
    /// <summary>Starts a unit named after the operation; disposing it ends the unit. Null records nothing.</summary>
    public static Func<string, IDisposable?> Tracer { get; set; } = _ => null;

    internal static IDisposable? Begin(string operation) => Tracer(operation);
}
