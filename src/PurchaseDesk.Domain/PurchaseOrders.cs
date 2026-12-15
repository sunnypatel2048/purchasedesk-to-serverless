using Dapper;
using Npgsql;

namespace PurchaseDesk.Domain;

/// <summary>One order in a search result. Properties in the legacy JSON order.</summary>
public sealed class PurchaseOrderSummary
{
    public int Id { get; set; }
    public string OrderNumber { get; set; } = "";
    public int SupplierId { get; set; }
    public string SupplierName { get; set; } = "";
    public string Status { get; set; } = "";
    public DateTime OrderDate { get; set; }
    public DateTime? RequiredBy { get; set; } // a date, written as legacy writes it: "2026-11-10T00:00:00"
    public decimal TotalAmount { get; set; }  // numeric(19,4) keeps four decimals: 15150.1200
    public int LineCount { get; set; }
}

public sealed class SearchResult
{
    public int TotalCount { get; set; }
    public int Page { get; set; }
    public int PageSize { get; set; }
    public IReadOnlyList<PurchaseOrderSummary> Items { get; set; } = [];
}

public sealed class PurchaseOrderLine
{
    public int LineNumber { get; set; }
    public string Sku { get; set; } = "";
    public string Description { get; set; } = "";
    public int Quantity { get; set; }
    public decimal UnitPrice { get; set; }
    public decimal DiscountPercent { get; set; }
    public decimal LineAmount { get; set; }
}

/// <summary>GET /api/purchase-orders/{id}: the header, then its lines.</summary>
public sealed class PurchaseOrder
{
    public int Id { get; set; }
    public string OrderNumber { get; set; } = "";
    public int SupplierId { get; set; }
    public string SupplierCode { get; set; } = "";
    public string SupplierName { get; set; } = "";
    public string Status { get; set; } = "";
    public DateTime OrderDate { get; set; }
    public DateTime? RequiredBy { get; set; }
    public string? Notes { get; set; }
    public decimal TotalAmount { get; set; }
    public string CreatedBy { get; set; } = "";
    public string? DecidedBy { get; set; }
    public DateTime? DecidedAt { get; set; }

    /// <summary>The concurrency token: the 8 bytes of the legacy rowversion, copied by DMS (behaviour 11).</summary>
    public byte[] Version { get; set; } = [];

    public IReadOnlyList<PurchaseOrderLine> Lines { get; set; } = [];
}

/// <summary>The order reads: usp_SearchPurchaseOrders and usp_GetPurchaseOrder.</summary>
public sealed class PurchaseOrderQueries(NpgsqlDataSource dataSource)
{
    private const string GetSql = """
        select o.id as "Id", o.order_number as "OrderNumber", o.supplier_id as "SupplierId",
               s.code as "SupplierCode", s.name as "SupplierName", o.status as "Status", o.order_date as "OrderDate",
               o.required_by as "RequiredBy", o.notes as "Notes", o.total_amount as "TotalAmount",
               o.created_by as "CreatedBy", o.decided_by as "DecidedBy", o.decided_at as "DecidedAt",
               o.row_version as "Version"
        from purchasedesk.purchase_orders o
        join purchasedesk.suppliers s on s.id = o.supplier_id
        where o.id = @id;

        select line_number as "LineNumber", sku as "Sku", description as "Description", quantity as "Quantity",
               unit_price as "UnitPrice", discount_percent as "DiscountPercent", line_amount as "LineAmount"
        from purchasedesk.purchase_order_lines
        where purchase_order_id = @id
        order by line_number;
        """;

    public async Task<PurchaseOrder?> GetAsync(int id, CancellationToken cancellationToken = default)
    {
        using var trace = DatabaseTrace.Begin("order get");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        await using var results = await connection.QueryMultipleAsync(
            new CommandDefinition(GetSql, new { id }, cancellationToken: cancellationToken));
        var order = await results.ReadSingleOrDefaultAsync<PurchaseOrder>();
        if (order is null)
            return null;
        order.Lines = (await results.ReadAsync<PurchaseOrderLine>()).AsList();
        return order;
    }

    public async Task<SearchResult> SearchAsync(SearchRequest request, CancellationToken cancellationToken = default)
    {
        // Only fixed SQL text is assembled here; every value the client sent travels as a parameter.
        var conditions = new List<string>();
        if (request.SupplierId is not null) conditions.Add("o.supplier_id = @SupplierId");
        if (request.Status is not null) conditions.Add("o.status = @Status");
        if (request.From is not null) conditions.Add("o.order_date >= @From"); // inclusive
        if (request.To is not null) conditions.Add("o.order_date < @To");      // exclusive
        // Case-insensitive like the legacy collation; % and _ stay wildcards, unescaped as in legacy. ESCAPE ''
        // makes a backslash plain text, as in SQL Server (PostgreSQL would otherwise treat it as an escape).
        // SQL Server's [...] character classes are not supported: a documented difference (behaviour 3).
        if (request.Pattern is not null)
            conditions.Add("(o.order_number ilike @Pattern escape '' or o.notes ilike @Pattern escape '')");
        var where = conditions.Count == 0 ? "" : "where " + string.Join(" and ", conditions);

        var sql = $"""
            select count(*)::int from purchasedesk.purchase_orders o {where};

            select o.id as "Id", o.order_number as "OrderNumber", o.supplier_id as "SupplierId",
                   s.name as "SupplierName", o.status as "Status", o.order_date as "OrderDate",
                   o.required_by as "RequiredBy", o.total_amount as "TotalAmount",
                   (select count(*) from purchasedesk.purchase_order_lines l where l.purchase_order_id = o.id)::int
                       as "LineCount"
            from purchasedesk.purchase_orders o
            join purchasedesk.suppliers s on s.id = o.supplier_id
            {where}
            order by {OrderBy(request)}o.id
            offset @Offset limit @PageSize;
            """;

        var parameters = new
        {
            request.SupplierId, request.Status, request.From, request.To, request.Pattern,
            request.Offset, request.PageSize,
        };
        using var trace = DatabaseTrace.Begin("orders search");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        await using var results = await connection.QueryMultipleAsync(
            new CommandDefinition(sql, parameters, cancellationToken: cancellationToken));
        var total = await results.ReadSingleAsync<int>();
        var items = (await results.ReadAsync<PurchaseOrderSummary>()).AsList();
        return new SearchResult { TotalCount = total, Page = request.Page, PageSize = request.PageSize, Items = items };
    }

    // The sort column first, then id so paging is stable. With no sort or no direction (legacy received NULL),
    // only id. NULL required-by dates sort first ascending and last descending, as in SQL Server (behaviour 4).
    private static string OrderBy(SearchRequest request) => (request.Sort, request.Descending) switch
    {
        (null, _) or (_, null) => "",
        (SortColumn.OrderDate, false) => "o.order_date asc, ",
        (SortColumn.OrderDate, true) => "o.order_date desc, ",
        (SortColumn.RequiredBy, false) => "o.required_by asc nulls first, ",
        (SortColumn.RequiredBy, true) => "o.required_by desc nulls last, ",
        (SortColumn.TotalAmount, false) => "o.total_amount asc, ",
        (SortColumn.TotalAmount, true) => "o.total_amount desc, ",
        (SortColumn.OrderNumber, false) => "o.order_number asc, ",
        (SortColumn.OrderNumber, true) => "o.order_number desc, ",
        _ => throw new ArgumentOutOfRangeException(nameof(request)),
    };
}
