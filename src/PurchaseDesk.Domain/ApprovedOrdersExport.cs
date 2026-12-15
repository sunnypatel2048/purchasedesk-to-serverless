using System.Globalization;
using System.Text;
using Dapper;
using Npgsql;

namespace PurchaseDesk.Domain;

/// <summary>One row of the export: one line of an approved order, in the legacy column order.</summary>
public sealed class ApprovedOrderLine
{
    public string OrderNumber { get; set; } = "";
    public string SupplierCode { get; set; } = "";
    public string SupplierName { get; set; } = "";
    public DateTime ApprovedAt { get; set; }
    public string? ApprovedBy { get; set; }
    public int LineNumber { get; set; }
    public string Sku { get; set; } = "";
    public string Description { get; set; } = "";
    public int Quantity { get; set; }
    public decimal UnitPrice { get; set; }
    public decimal DiscountPercent { get; set; }
    public decimal LineAmount { get; set; }
    public decimal OrderTotal { get; set; }
}

/// <summary>One day's export file: its name, its bytes and the number of data rows.</summary>
public sealed record ExportFile(string FileName, byte[] Content, int Rows);

/// <summary>
/// The nightly export (usp_ExportApprovedOrders and the legacy console program): approved orders decided in
/// [day, day + 1), one row per line, as approved-orders-yyyyMMdd.csv.
/// <para>
/// The file is the legacy bytes exactly (behaviour 18): the consumer has not agreed to a new format. So nothing here
/// depends on the platform's defaults: Windows-1252, not UTF-8 ('Müller' is the byte 0xFC; a character outside the
/// code page becomes '?', as on Windows); CRLF after every line; dates and amounts as an en-US server writes them
/// (<c>1/14/2026 9:00:52 AM</c>, <c>224.9200</c>), from fixed patterns with the invariant culture, not from culture
/// data, which differs between Windows and Linux and is absent under invariant globalization.
/// </para>
/// </summary>
public static class ApprovedOrdersExport
{
    public const string FilePrefix = "approved-orders-";

    /// <summary>The legacy header: the stored procedure's column names.</summary>
    public const string Header =
        "OrderNumber,SupplierCode,SupplierName,ApprovedAt,ApprovedBy,LineNumber,Sku,Description,Quantity,UnitPrice,"
        + "DiscountPercent,LineAmount,OrderTotal";

    // Times are stored as UTC without a zone (behaviour map, Times), so a day is a UTC day, as on the legacy server.
    // Order numbers are PO-nnnnnn: every collation sorts them the same, and "C" says so.
    private const string Sql = """
        select o.order_number as "OrderNumber", s.code as "SupplierCode", s.name as "SupplierName",
               o.decided_at as "ApprovedAt", o.decided_by as "ApprovedBy", l.line_number as "LineNumber",
               l.sku as "Sku", l.description as "Description", l.quantity as "Quantity",
               l.unit_price as "UnitPrice", l.discount_percent as "DiscountPercent", l.line_amount as "LineAmount",
               o.total_amount as "OrderTotal"
        from purchasedesk.purchase_orders o
        join purchasedesk.suppliers s on s.id = o.supplier_id
        join purchasedesk.purchase_order_lines l on l.purchase_order_id = o.id
        where o.status = 'Approved'
          and o.decided_at >= @from
          and o.decided_at < @to
        order by o.order_number collate "C", l.line_number
        """;

    private static readonly Encoding Windows1252 = CreateEncoding();

    private static Encoding CreateEncoding()
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        return Encoding.GetEncoding(1252);
    }

    public static string FileNameFor(DateOnly day) =>
        FilePrefix + day.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + ".csv";

    public static async Task<ExportFile> CreateAsync(
        NpgsqlDataSource dataSource, DateOnly day, CancellationToken cancellationToken = default)
    {
        var from = day.ToDateTime(TimeOnly.MinValue, DateTimeKind.Unspecified); // a timestamp without time zone
        using var trace = DatabaseTrace.Begin("export read");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        var rows = (await connection.QueryAsync<ApprovedOrderLine>(new CommandDefinition(
            Sql, new { from, to = from.AddDays(1) }, commandTimeout: 120, cancellationToken: cancellationToken))).AsList();
        return new ExportFile(FileNameFor(day), Render(rows), rows.Count);
    }

    /// <summary>The file's bytes: the header, then one line per row, each ending CRLF.</summary>
    public static byte[] Render(IEnumerable<ApprovedOrderLine> rows)
    {
        var text = new StringBuilder(Header).Append("\r\n");
        foreach (var row in rows)
        {
            string[] fields =
            [
                row.OrderNumber, row.SupplierCode, row.SupplierName, Date(row.ApprovedAt), row.ApprovedBy ?? "",
                Number(row.LineNumber), row.Sku, row.Description, Number(row.Quantity), Number(row.UnitPrice),
                Number(row.DiscountPercent), Number(row.LineAmount), Number(row.OrderTotal),
            ];
            text.AppendJoin(',', fields.Select(Field)).Append("\r\n");
        }
        return Windows1252.GetBytes(text.ToString());
    }

    // en-US "G": month and day without leading zeros, 12-hour clock, no milliseconds.
    private static string Date(DateTime value) => value.ToString("M/d/yyyy h:mm:ss tt", CultureInfo.InvariantCulture);

    // A decimal keeps its column's scale (numeric(19, 4): 224.9200), as SQL Server's money and decimal did.
    private static string Number(int value) => value.ToString(CultureInfo.InvariantCulture);

    private static string Number(decimal value) => value.ToString(CultureInfo.InvariantCulture);

    /// <summary>Quotes a field holding a comma, a quote or a line break, doubling any quotes inside.</summary>
    public static string Field(string value) =>
        value.AsSpan().IndexOfAny(",\"\r\n") < 0 ? value : "\"" + value.Replace("\"", "\"\"") + "\"";
}
