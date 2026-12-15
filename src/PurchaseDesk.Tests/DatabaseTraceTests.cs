using Npgsql;
using PurchaseDesk.Domain;
using PurchaseDesk.Hosting;

namespace PurchaseDesk.Tests;

[CollectionDefinition(nameof(DatabaseTraceTests), DisableParallelization = true)]
public sealed class DatabaseTraceCollection;

/// <summary>
/// Each database operation is one unit in a trace (ADR-0017), named after the operation, and the unit ends even when
/// the database cannot be reached. No database here: the connection fails at once. The tracer is process-wide, so
/// these tests run on their own.
/// </summary>
[Collection(nameof(DatabaseTraceTests))]
public sealed class DatabaseTraceTests : IDisposable
{
    private static readonly NpgsqlDataSource Unreachable =
        NpgsqlDataSource.Create("Host=127.0.0.1;Port=1;Timeout=1;Username=nobody;Database=none");

    private static CancellationToken Cancel => TestContext.Current.CancellationToken;

    private readonly Func<string, IDisposable?> previous = DatabaseTrace.Tracer;
    private readonly List<string> events = [];

    public DatabaseTraceTests() => DatabaseTrace.Tracer = operation =>
    {
        events.Add($"begin {operation}");
        return new Ended(() => events.Add($"end {operation}"));
    };

    public void Dispose() => DatabaseTrace.Tracer = previous;

    public static TheoryData<string> Operations() =>
        ["suppliers list", "supplier get", "order get", "orders search", "export read"];

    [Theory]
    [MemberData(nameof(Operations))]
    public async Task Each_operation_is_one_traced_unit_that_ends_when_the_database_fails(string operation)
    {
        Func<Task> call = operation switch
        {
            "suppliers list" => () => new SupplierQueries(Unreachable).ListActiveAsync(Cancel),
            "supplier get" => () => new SupplierQueries(Unreachable).GetAsync(1, Cancel),
            "order get" => () => new PurchaseOrderQueries(Unreachable).GetAsync(1, Cancel),
            "orders search" => () => new PurchaseOrderQueries(Unreachable)
                .SearchAsync(new SearchRequest(null, null, null, null, null, SortColumn.OrderDate, true, 1, 25), Cancel),
            _ => () => ApprovedOrdersExport.CreateAsync(Unreachable, new DateOnly(2026, 1, 14), Cancel),
        };

        await Assert.ThrowsAnyAsync<Exception>(call);
        Assert.Equal([$"begin {operation}", $"end {operation}"], events);
    }

    [Fact]
    public async Task A_request_refused_before_the_database_is_not_traced()
    {
        await Assert.ThrowsAsync<InvalidRequestException>(() => new PurchaseOrderCommands(Unreachable).CreateAsync(null, Cancel));
        Assert.Empty(events);
    }

    [Fact]
    public void Outside_Lambda_the_hosts_tracer_records_nothing_and_does_not_throw()
    {
        DatabaseTrace.Tracer = previous;
        Observability.EnableTracing();
        using (DatabaseTrace.Tracer("suppliers list"))
        {
        }
        Assert.Empty(events);
    }

    private sealed class Ended(Action onDispose) : IDisposable
    {
        public void Dispose() => onDispose();
    }
}
