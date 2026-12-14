using Dapper;
using Npgsql;
using PurchaseDesk.Domain;
using PurchaseDesk.Hosting;

namespace PurchaseDesk.Tests;

/// <summary>
/// The order writes against make dev-db's copy of the seed (purchasedesk_writes), so the orders made here never
/// change what the read tests count. The commands sign in as orders_write (migration 0006), so a statement its grants
/// do not cover fails here first; the checks read back as postgres. Each test makes its own orders.
/// Skipped unless PURCHASEDESK_TEST_DB is set (make app-test sets it).
/// </summary>
public sealed class WriteDatabase : IAsyncDisposable
{
    public const string Name = "purchasedesk_writes";
    public const decimal ApprovalLimit = 25000.00m; // legacy Web.config

    public static readonly string? ConnectionString = ReadApiFixture.ConnectionString is { } s
        ? new NpgsqlConnectionStringBuilder(s) { Database = Name }.ConnectionString
        : null;

    public NpgsqlDataSource Writer { get; }
    public NpgsqlDataSource Admin { get; }

    public WriteDatabase()
    {
        var connection = ConnectionString ?? "Host=unused";
        Writer = ReadApi.CreateDataSource(new NpgsqlConnectionStringBuilder(connection) { Username = "orders_write" }.ConnectionString);
        Admin = ReadApi.CreateDataSource(connection);
    }

    public static void SkipUnlessSet() =>
        Assert.SkipWhen(ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");

    public async ValueTask DisposeAsync()
    {
        await Writer.DisposeAsync();
        await Admin.DisposeAsync();
    }
}

public class WriteCommandsTests(WriteDatabase db) : IClassFixture<WriteDatabase>
{
    private static CancellationToken Token => TestContext.Current.CancellationToken;
    private PurchaseOrderCommands Commands => new(db.Writer);
    private PurchaseOrderQueries Queries => new(db.Writer);

    private static CreatePurchaseOrderLine Line(string sku = "SKU-T", decimal price = 10m, int quantity = 1,
        decimal discount = 0m) =>
        new() { Sku = sku, Description = "Test line", Quantity = quantity, UnitPrice = price, DiscountPercent = discount };

    private static CreatePurchaseOrderRequest Order(params CreatePurchaseOrderLine?[] lines) =>
        new() { SupplierId = 1, CreatedBy = "write.test", Notes = "Write test", Lines = lines };

    private async Task<PurchaseOrder> CreateAsync(CreatePurchaseOrderRequest request) =>
        (await Queries.GetAsync(await Commands.CreateAsync(request, Token), Token))!;

    private async Task<T> ScalarAsync<T>(string sql, object? parameters = null)
    {
        await using var connection = await db.Admin.OpenConnectionAsync(Token);
        return (await connection.ExecuteScalarAsync<T>(sql, parameters))!;
    }

    private Task<string> AuditAsync(int id, string action) => ScalarAsync<string>(
        "select actor || ' | ' || detail from purchasedesk.audit_log where purchase_order_id = @id and action = @action",
        new { id, action });

    /// <summary>A CreatedBy no other test uses: the other write tests create orders at the same time.</summary>
    private static string Marker() => "write.test." + Guid.NewGuid().ToString("N")[..12];

    private Task<long> OrdersByAsync(string createdBy) => ScalarAsync<long>(
        "select count(*) from purchasedesk.purchase_orders where created_by = @createdBy", new { createdBy });

    private static DecisionRequest By(PurchaseOrder order, string who = "write.approver") =>
        new() { DecidedBy = who, Version = order.Version };

    [Fact]
    public async Task Create_rounds_half_away_from_zero_numbers_the_order_and_writes_the_audit_row()
    {
        WriteDatabase.SkipUnlessSet();
        // golden/api/write-01-create.json: 2.345 rounds to 2.35, and 3 x 1.675 less 12.5% = 4.396875 to 4.40.
        var order = await CreateAsync(Order(Line("SKU-GOLD-1", 2.3450m), Line("SKU-GOLD-2", 1.6750m, 3, 12.5m)));

        Assert.Equal(PurchaseOrderCommands.OrderNumberFor(order.Id), order.OrderNumber);
        Assert.Matches(@"^PO-\d{6}$", order.OrderNumber);
        Assert.Equal("Pending", order.Status);
        Assert.Equal(6.7500m, order.TotalAmount);
        Assert.Equal([2.3500m, 4.4000m], order.Lines.Select(l => l.LineAmount));
        Assert.Equal([1, 2], order.Lines.Select(l => l.LineNumber));
        Assert.Equal(8, order.Version.Length);
        Assert.Null(order.DecidedBy);
        Assert.InRange(order.OrderDate, DateTime.UtcNow.AddMinutes(-1), DateTime.UtcNow.AddMinutes(1));
        Assert.Equal($"write.test | Created {order.OrderNumber} for 6.75", await AuditAsync(order.Id, "OrderCreated"));
    }

    [Fact]
    public async Task Prices_and_discounts_are_stored_as_sql_server_received_them()
    {
        WriteDatabase.SkipUnlessSet();
        // money keeps four decimals and decimal(5,2) two, each rounded half away from zero, before the amount.
        var order = await CreateAsync(Order(Line(price: 2.34565m, discount: 10.005m)));

        var line = Assert.Single(order.Lines);
        Assert.Equal(2.3457m, line.UnitPrice);
        Assert.Equal(10.01m, line.DiscountPercent);
        Assert.Equal(2.11m, line.LineAmount); // 2.3457 x 0.8999 = 2.11089...
    }

    [Fact]
    public async Task Required_by_is_the_day_sent()
    {
        WriteDatabase.SkipUnlessSet();
        var request = Order(Line());
        request.RequiredBy = new DateTime(2026, 3, 1, 23, 30, 0, DateTimeKind.Utc);
        var order = await CreateAsync(request);
        Assert.Equal(new DateTime(2026, 3, 1), order.RequiredBy);
    }

    [Fact]
    public void Order_numbers_are_six_digits_and_keep_the_last_six_of_a_longer_id()
    {
        Assert.Equal("PO-002001", PurchaseOrderCommands.OrderNumberFor(2001));
        Assert.Equal("PO-234567", PurchaseOrderCommands.OrderNumberFor(1234567));
        Assert.Equal("30000.00", PurchaseOrderCommands.MoneyText(30000m));
        Assert.Equal("6.75", PurchaseOrderCommands.MoneyText(6.7500m));
    }

    public static TheoryData<string, CreatePurchaseOrderRequest?> RefusedCreates => new()
    {
        { PurchaseOrderCommands.BodyRequired, null },
        { PurchaseOrderCommands.LineNeedsSkuAndDescription, Order(Line(sku: " ")) },
        { PurchaseOrderCommands.LineNeedsSkuAndDescription, Order(Line(), null) },
        // The controller's check comes before the procedure's: no CreatedBy, but the line's message.
        { PurchaseOrderCommands.LineNeedsSkuAndDescription, new() { Lines = [Line(sku: "")] } },
        { PurchaseOrderCommands.CreatedByRequired, new() { CreatedBy = "   ", Lines = [Line()] } },
        { PurchaseOrderCommands.NeedsALine, Order() },
        { PurchaseOrderCommands.NeedsALine, new() { SupplierId = 1, CreatedBy = "write.test", Lines = null } },
        { PurchaseOrderCommands.TooManyLines, Order(Enumerable.Range(0, 51).Select(_ => Line()).ToArray()) },
        { PurchaseOrderCommands.LineOutOfRange, Order(Line(quantity: 0)) },
        { PurchaseOrderCommands.LineOutOfRange, Order(Line(price: -0.01m)) },
        { PurchaseOrderCommands.LineOutOfRange, Order(Line(discount: 100.01m)) },
    };

    [Theory]
    [MemberData(nameof(RefusedCreates))]
    public async Task A_create_the_rules_refuse_gets_legacys_message(string message, CreatePurchaseOrderRequest? request)
    {
        // These fail before any query, so they need no database.
        var e = await Assert.ThrowsAsync<InvalidRequestException>(() => Commands.CreateAsync(request, Token));
        Assert.Equal(message, e.Message);
    }

    [Fact]
    public async Task Fifty_lines_and_a_discount_of_100_are_allowed()
    {
        WriteDatabase.SkipUnlessSet();
        var order = await CreateAsync(Order(Enumerable.Range(0, 50).Select(_ => Line(discount: 100m)).ToArray()));
        Assert.Equal(50, order.Lines.Count);
        Assert.Equal(0m, order.TotalAmount);
    }

    [Fact]
    public async Task A_missing_or_inactive_supplier_is_not_found_and_leaves_nothing_behind()
    {
        WriteDatabase.SkipUnlessSet();
        var inactive = await ScalarAsync<int>("select min(id) from purchasedesk.suppliers where not is_active");
        var marker = Marker();

        foreach (var supplier in new[] { 999, inactive })
        {
            var request = Order(Line());
            request.SupplierId = supplier;
            request.CreatedBy = marker;
            var e = await Assert.ThrowsAsync<NotFoundException>(() => Commands.CreateAsync(request, Token));
            Assert.Equal(PurchaseOrderCommands.SupplierNotFound, e.Message);
        }
        Assert.Equal(0L, await OrdersByAsync(marker));
    }

    [Fact]
    public async Task An_over_long_sku_fails_the_whole_order()
    {
        WriteDatabase.SkipUnlessSet();
        // golden/api/write-12: legacy answers 500 here; the new side 400 (behaviour 15, through ReadApi.RuleStatus).
        var request = Order(Line(), Line(new string('X', 41)));
        request.CreatedBy = Marker();
        var e = await Assert.ThrowsAsync<PostgresException>(() => Commands.CreateAsync(request, Token));
        Assert.Equal(PostgresErrorCodes.StringDataRightTruncation, e.SqlState);
        Assert.Equal(0L, await OrdersByAsync(request.CreatedBy));
    }

    [Fact]
    public async Task Approve_decides_the_order_changes_its_version_and_writes_the_audit_row()
    {
        WriteDatabase.SkipUnlessSet();
        var order = await CreateAsync(Order(Line()));

        await Commands.DecideAsync(order.Id, Decision.Approved, By(order), WriteDatabase.ApprovalLimit, Token);

        var decided = (await Queries.GetAsync(order.Id, Token))!;
        Assert.Equal("Approved", decided.Status);
        Assert.Equal("write.approver", decided.DecidedBy);
        Assert.NotNull(decided.DecidedAt);
        Assert.Equal(8, decided.Version.Length);
        Assert.NotEqual(order.Version, decided.Version);
        Assert.Equal($"write.approver | Approved {order.OrderNumber}", await AuditAsync(order.Id, "OrderApproved"));
    }

    [Fact]
    public async Task Reject_ignores_the_approval_limit()
    {
        WriteDatabase.SkipUnlessSet();
        // golden/api/write-05 and -07: 200 x 150.00 = 30000.00, over the 25000.00 limit.
        var order = await CreateAsync(Order(Line(price: 150m, quantity: 200)));
        await Commands.DecideAsync(order.Id, Decision.Rejected, By(order), WriteDatabase.ApprovalLimit, Token);
        Assert.Equal("Rejected", (await Queries.GetAsync(order.Id, Token))!.Status);
        Assert.Equal($"write.approver | Rejected {order.OrderNumber}", await AuditAsync(order.Id, "OrderRejected"));
    }

    [Fact]
    public async Task Approving_over_the_limit_is_refused_and_an_order_at_the_limit_is_not()
    {
        WriteDatabase.SkipUnlessSet();
        var over = await CreateAsync(Order(Line(price: 150m, quantity: 200)));
        var e = await Assert.ThrowsAsync<ApprovalLimitException>(() =>
            Commands.DecideAsync(over.Id, Decision.Approved, By(over), WriteDatabase.ApprovalLimit, Token));
        Assert.Equal(PurchaseOrderCommands.OverApprovalLimit, e.Message);
        Assert.Equal("Pending", (await Queries.GetAsync(over.Id, Token))!.Status);

        var at = await CreateAsync(Order(Line(price: 25000m)));
        await Commands.DecideAsync(at.Id, Decision.Approved, By(at), WriteDatabase.ApprovalLimit, Token);
    }

    [Fact]
    public async Task A_stale_version_and_a_decided_order_are_conflicts_checked_in_that_order()
    {
        WriteDatabase.SkipUnlessSet();
        var order = await CreateAsync(Order(Line()));
        await Commands.DecideAsync(order.Id, Decision.Approved, By(order), WriteDatabase.ApprovalLimit, Token);

        // golden/api/write-03: the version the client loaded before the approval.
        var stale = await Assert.ThrowsAsync<ConflictException>(() =>
            Commands.DecideAsync(order.Id, Decision.Approved, By(order), WriteDatabase.ApprovalLimit, Token));
        Assert.Equal(PurchaseOrderCommands.StaleVersion, stale.Message);

        // golden/api/write-04: the current version, but the order is no longer Pending.
        var current = (await Queries.GetAsync(order.Id, Token))!;
        var decided = await Assert.ThrowsAsync<ConflictException>(() =>
            Commands.DecideAsync(order.Id, Decision.Rejected, By(current), WriteDatabase.ApprovalLimit, Token));
        Assert.Equal(PurchaseOrderCommands.NotPending, decided.Message);
    }

    [Fact]
    public async Task An_unknown_order_is_not_found()
    {
        WriteDatabase.SkipUnlessSet();
        var e = await Assert.ThrowsAsync<NotFoundException>(() => Commands.DecideAsync(
            int.MaxValue, Decision.Approved, new() { DecidedBy = "x", Version = new byte[8] }, WriteDatabase.ApprovalLimit, Token));
        Assert.Equal(PurchaseOrderCommands.OrderNotFound, e.Message);
    }

    public static TheoryData<string, DecisionRequest?> RefusedDecisions => new()
    {
        { PurchaseOrderCommands.BodyRequired, null },
        // golden/api/write-13: no Version, so the controller refuses before DecidedBy is looked at.
        { PurchaseOrderCommands.VersionRequired, new() { DecidedBy = "x" } },
        { PurchaseOrderCommands.VersionRequired, new() { Version = new byte[7] } },
        { PurchaseOrderCommands.DecidedByRequired, new() { DecidedBy = " ", Version = new byte[8] } },
    };

    [Theory]
    [MemberData(nameof(RefusedDecisions))]
    public async Task A_decision_the_rules_refuse_gets_legacys_message(string message, DecisionRequest? request)
    {
        var e = await Assert.ThrowsAsync<InvalidRequestException>(() =>
            Commands.DecideAsync(1, Decision.Approved, request, WriteDatabase.ApprovalLimit, Token));
        Assert.Equal(message, e.Message);
    }

    [Fact]
    public async Task Two_decisions_at_once_on_one_version_let_exactly_one_through()
    {
        WriteDatabase.SkipUnlessSet();
        var order = await CreateAsync(Order(Line()));

        var results = await Task.WhenAll(
            Attempt(Decision.Approved, "first"), Attempt(Decision.Rejected, "second"),
            Attempt(Decision.Approved, "third"), Attempt(Decision.Rejected, "fourth"));

        Assert.Single(results, r => r is null);
        Assert.All(results.Where(r => r is not null), r => Assert.Equal(PurchaseOrderCommands.StaleVersion, r));
        Assert.Equal(1L, await ScalarAsync<long>(
            "select count(*) from purchasedesk.audit_log where purchase_order_id = @id and action <> 'OrderCreated'",
            new { id = order.Id }));

        async Task<string?> Attempt(Decision decision, string who)
        {
            try
            {
                await Commands.DecideAsync(order.Id, decision, By(order, who), WriteDatabase.ApprovalLimit, Token);
                return null;
            }
            catch (ConflictException e)
            {
                return e.Message;
            }
        }
    }
}
