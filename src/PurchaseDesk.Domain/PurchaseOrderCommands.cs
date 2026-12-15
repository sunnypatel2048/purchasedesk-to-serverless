using System.Globalization;
using System.Security.Cryptography;
using Dapper;
using Npgsql;

namespace PurchaseDesk.Domain;

/// <summary>POST /api/purchase-orders, as the legacy API bound it. Absent numbers are 0, as in legacy.</summary>
public sealed class CreatePurchaseOrderRequest
{
    public int SupplierId { get; set; }
    public DateTime? RequiredBy { get; set; }
    public string? Notes { get; set; }
    public string? CreatedBy { get; set; }
    public IList<CreatePurchaseOrderLine?>? Lines { get; set; }
}

public sealed class CreatePurchaseOrderLine
{
    public string? Sku { get; set; }
    public string? Description { get; set; }
    public int Quantity { get; set; }
    public decimal UnitPrice { get; set; }
    public decimal DiscountPercent { get; set; }
}

/// <summary>POST /api/purchase-orders/{id}/approve and /reject.</summary>
public sealed class DecisionRequest
{
    public string? DecidedBy { get; set; } // trusted as sent, as in legacy
    public byte[]? Version { get; set; }   // the Version from the last GET
}

public enum Decision { Approved, Rejected }

/// <summary>
/// The order writes: usp_CreatePurchaseOrder and usp_SetPurchaseOrderStatus, and the checks the legacy controller
/// made before calling them. Each write is one transaction, and the rules run in legacy's order, so a request that
/// breaks two rules gets the same message on both sides.
/// </summary>
public sealed class PurchaseOrderCommands(NpgsqlDataSource dataSource)
{
    // The legacy messages (controller first, then the procedures). Clients and the golden files see them.
    public const string BodyRequired = "A request body is required.";
    public const string LineNeedsSkuAndDescription = "Each line needs a Sku and a Description.";
    public const string CreatedByRequired = "CreatedBy is required.";
    public const string NeedsALine = "An order needs at least one line.";
    public const string TooManyLines = "An order can have at most 50 lines.";
    public const string LineOutOfRange =
        "Each line needs a positive quantity, a price of zero or more and a discount from 0 to 100.";
    public const string SupplierNotFound = "Supplier not found or inactive.";
    public const string VersionRequired = "Version must be the Version from the purchase order you loaded.";
    public const string DecidedByRequired = "DecidedBy is required.";
    public const string OrderNotFound = "Purchase order not found.";
    public const string StaleVersion = "The purchase order was changed by someone else. Reload it and try again.";
    public const string NotPending = "Only a Pending purchase order can be approved or rejected.";
    public const string OverApprovalLimit = "The order total is over the approval limit.";

    public const int MaxLines = 50;

    /// <summary>Creates the order and returns its id.</summary>
    public async Task<int> CreateAsync(CreatePurchaseOrderRequest? request, CancellationToken cancellationToken = default)
    {
        // The controller's checks.
        if (request is null)
            throw new InvalidRequestException(BodyRequired);
        var sent = request.Lines ?? [];
        if (sent.Any(l => l is null || string.IsNullOrWhiteSpace(l.Sku) || string.IsNullOrWhiteSpace(l.Description)))
            throw new InvalidRequestException(LineNeedsSkuAndDescription);

        // The values as the procedure received them: numbered in the order sent, the price as money (four decimals)
        // and the discount as decimal(5,2), each rounded half away from zero as SQL Server converts them.
        var lines = sent.Select((l, i) => new Line(
            (short)(i + 1), l!.Sku!, l.Description!, l.Quantity,
            Math.Round(l.UnitPrice, 4, MidpointRounding.AwayFromZero),
            Math.Round(l.DiscountPercent, 2, MidpointRounding.AwayFromZero))).ToList();

        // The procedure's checks, before its transaction.
        if (IsBlank(request.CreatedBy))
            throw new InvalidRequestException(CreatedByRequired);
        if (lines.Count == 0)
            throw new InvalidRequestException(NeedsALine);
        if (lines.Count > MaxLines)
            throw new InvalidRequestException(TooManyLines);
        if (lines.Any(l => l.Quantity <= 0 || l.UnitPrice < 0 || l.DiscountPercent is < 0 or > 100))
            throw new InvalidRequestException(LineOutOfRange);

        var total = lines.Sum(l => l.Amount);

        using var trace = DatabaseTrace.Begin("order create");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);

        var active = await connection.ExecuteScalarAsync<bool>(new CommandDefinition(
            "select exists (select 1 from purchasedesk.suppliers where id = @SupplierId and is_active)",
            new { request.SupplierId }, transaction, cancellationToken: cancellationToken));
        if (!active)
            throw new NotFoundException(SupplierNotFound);

        // The id first, so the one insert carries the final number: no placeholder row (behaviour 13).
        var id = await connection.ExecuteScalarAsync<int>(new CommandDefinition(
            "select nextval('purchasedesk.purchase_orders_id_seq')::int",
            transaction: transaction, cancellationToken: cancellationToken));
        var orderNumber = OrderNumberFor(id);

        // Times are UTC, written explicitly (behaviour 12); now() is the transaction's start, the same in each row.
        await connection.ExecuteAsync(new CommandDefinition("""
            insert into purchasedesk.purchase_orders
                (id, order_number, supplier_id, order_date, required_by, notes, total_amount, created_by, row_version)
            values
                (@id, @orderNumber, @SupplierId, now() at time zone 'utc', @RequiredBy::date, @Notes, @total,
                 @CreatedBy, @version);

            insert into purchasedesk.purchase_order_lines
                (purchase_order_id, line_number, sku, description, quantity, unit_price, discount_percent, line_amount)
            select @id, l.*
            from unnest(@numbers, @skus, @descriptions, @quantities, @prices, @discounts, @amounts) as l;

            insert into purchasedesk.audit_log (occurred_at, action, purchase_order_id, actor, detail)
            values (now() at time zone 'utc', 'OrderCreated', @id, @CreatedBy, @detail);
            """,
            new
            {
                id,
                orderNumber,
                request.SupplierId,
                // A date: the day as sent, whatever its time or zone (SqlDbType.Date took the DateTime's Date).
                RequiredBy = request.RequiredBy is { } day ? DateTime.SpecifyKind(day.Date, DateTimeKind.Unspecified) : (DateTime?)null,
                request.Notes,
                total,
                request.CreatedBy,
                version = NewVersion(),
                numbers = lines.Select(l => l.Number).ToArray(),
                skus = lines.Select(l => l.Sku).ToArray(),
                descriptions = lines.Select(l => l.Description).ToArray(),
                quantities = lines.Select(l => l.Quantity).ToArray(),
                prices = lines.Select(l => l.UnitPrice).ToArray(),
                discounts = lines.Select(l => l.DiscountPercent).ToArray(),
                amounts = lines.Select(l => l.Amount).ToArray(),
                detail = $"Created {orderNumber} for {MoneyText(total)}",
            },
            transaction, cancellationToken: cancellationToken));

        await transaction.CommitAsync(cancellationToken);
        return id;
    }

    /// <summary>Approves or rejects a Pending order whose Version the client last loaded.</summary>
    public async Task DecideAsync(int id, Decision decision, DecisionRequest? request, decimal approvalLimit,
        CancellationToken cancellationToken = default)
    {
        // The controller's checks, then the procedure's.
        if (request is null)
            throw new InvalidRequestException(BodyRequired);
        if (request.Version is not { Length: 8 })
            throw new InvalidRequestException(VersionRequired);
        if (IsBlank(request.DecidedBy))
            throw new InvalidRequestException(DecidedByRequired);

        using var trace = DatabaseTrace.Begin("order decision");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);

        // Locked until the commit, as UPDLOCK held it: a second decision on the same order waits here, then finds
        // the new Version and is refused as stale.
        var order = await connection.QuerySingleOrDefaultAsync<Current>(new CommandDefinition("""
            select order_number as "OrderNumber", status as "Status", total_amount as "Total", row_version as "Version"
            from purchasedesk.purchase_orders
            where id = @id
            for update
            """, new { id }, transaction, cancellationToken: cancellationToken));

        if (order is null)
            throw new NotFoundException(OrderNotFound);
        if (!order.Version.AsSpan().SequenceEqual(request.Version))
            throw new ConflictException(StaleVersion);
        if (order.Status != "Pending")
            throw new ConflictException(NotPending);
        if (decision == Decision.Approved && order.Total > approvalLimit)
            throw new ApprovalLimitException(OverApprovalLimit);

        var status = decision.ToString();
        await connection.ExecuteAsync(new CommandDefinition("""
            update purchasedesk.purchase_orders
            set status = @status, decided_by = @DecidedBy, decided_at = now() at time zone 'utc', row_version = @version
            where id = @id;

            insert into purchasedesk.audit_log (occurred_at, action, purchase_order_id, actor, detail)
            values (now() at time zone 'utc', @action, @id, @DecidedBy, @detail);
            """,
            new
            {
                id,
                status,
                request.DecidedBy,
                version = NewVersion(),
                action = decision == Decision.Approved ? "OrderApproved" : "OrderRejected",
                detail = $"{status} {order.OrderNumber}",
            },
            transaction, cancellationToken: cancellationToken));

        await transaction.CommitAsync(cancellationToken);
    }

    /// <summary>CONCAT('PO-', RIGHT(CONCAT('000000', @Id), 6)): six digits, the last six of a longer id.</summary>
    public static string OrderNumberFor(int id)
    {
        var digits = id.ToString("000000", CultureInfo.InvariantCulture);
        return "PO-" + digits[^6..];
    }

    /// <summary>The amount as CONVERT(varchar(30), money, 0) writes it in the audit text: 30000.00, no separators.</summary>
    public static string MoneyText(decimal amount) =>
        Math.Round(amount, 2, MidpointRounding.AwayFromZero).ToString("0.00", CultureInfo.InvariantCulture);

    /// <summary>
    /// A new concurrency token (behaviour 11): 8 bytes, so Version stays base64 of 8 bytes as clients know it. Random
    /// rather than a counter: the check only needs the value to change, and there is no counter to advance at cutover.
    /// </summary>
    private static byte[] NewVersion() => RandomNumberGenerator.GetBytes(8);

    /// <summary>NULLIF(LTRIM(RTRIM(x)), N'') IS NULL: null, empty or only spaces (not tabs).</summary>
    private static bool IsBlank(string? value) => value is null || value.Trim(' ').Length == 0;

    private sealed record Line(short Number, string Sku, string Description, int Quantity, decimal UnitPrice,
        decimal DiscountPercent)
    {
        /// <summary>ROUND(Quantity * UnitPrice * (1 - DiscountPercent / 100), 2): half away from zero (behaviour 1).</summary>
        public decimal Amount { get; } =
            Math.Round(Quantity * UnitPrice * (1 - DiscountPercent / 100), 2, MidpointRounding.AwayFromZero);
    }

    private sealed class Current
    {
        public string OrderNumber { get; set; } = "";
        public string Status { get; set; } = "";
        public decimal Total { get; set; }
        public byte[] Version { get; set; } = [];
    }
}
