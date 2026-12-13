using System.Data.SqlTypes;
using System.Globalization;

namespace PurchaseDesk.Domain;

/// <summary>
/// The query string of GET /api/purchase-orders as the legacy API's model binding handed it to
/// usp_SearchPurchaseOrders: a parameter that is absent keeps the legacy default (these defaults), and one that is
/// present but empty is null, as Web API's ConvertEmptyStringToNull makes it.
/// </summary>
public sealed record SearchArguments
{
    public string? SupplierId { get; init; }
    public string? Status { get; init; }
    public string? From { get; init; }
    public string? To { get; init; }
    public string? Text { get; init; }
    public string? Sort { get; init; } = "OrderDate";
    public string? Dir { get; init; } = "DESC";
    public string? Page { get; init; } = "1";
    public string? PageSize { get; init; } = "25";
}

public enum SortColumn { OrderDate, RequiredBy, TotalAmount, OrderNumber }

/// <summary>
/// A search the rules accept: usp_SearchPurchaseOrders' checks and its argument handling, ported exactly.
/// Sort and Descending are null when legacy received NULL for them: no error, and the results come in id order.
/// </summary>
public sealed record SearchRequest(
    int? SupplierId,
    string? Status,
    DateTime? From,
    DateTime? To,
    string? Pattern,
    SortColumn? Sort,
    bool? Descending,
    int Page,
    int PageSize)
{
    public const string SortMessage = "SortBy must be OrderDate, RequiredBy, TotalAmount or OrderNumber.";
    public const string DirMessage = "SortDir must be ASC or DESC.";
    public const string StatusMessage = "Status must be Pending, Approved or Rejected.";
    public const string PageMessage = "Page must be 1 or more and PageSize from 1 to 100.";

    private static readonly string[] Statuses = ["Pending", "Approved", "Rejected"];

    /// <summary>Rows skipped before the page. Legacy computes it in int, so an absurd page overflows (a 500).</summary>
    public int Offset => checked((Page - 1) * PageSize);

    /// <summary>Applies the legacy rules, in the procedure's order; throws <see cref="InvalidRequestException"/>.</summary>
    public static SearchRequest Create(SearchArguments arguments)
    {
        // ADO.NET sends at most the declared size of each parameter (varchar(20), varchar(4), varchar(10),
        // nvarchar(100)) and silently drops the rest: 'descending' arrives as 'desc', which is valid.
        var sortText = Truncate(arguments.Sort, 20);
        var dirText = Truncate(arguments.Dir, 4);
        var statusText = Truncate(arguments.Status, 10);
        var text = Truncate(arguments.Text, 100);

        SortColumn? sort = null;
        if (sortText is not null)
            sort = Enum.GetValues<SortColumn>().Where(c => SqlEquals(sortText, c.ToString())).Cast<SortColumn?>()
                       .FirstOrDefault() ?? throw new InvalidRequestException(SortMessage);

        bool? descending = null;
        if (dirText is not null)
            descending = SqlEquals(dirText, "DESC") ? true
                       : SqlEquals(dirText, "ASC") ? false
                       : throw new InvalidRequestException(DirMessage);

        string? status = null;
        if (statusText is not null)
            status = Statuses.FirstOrDefault(s => SqlEquals(statusText, s))
                     ?? throw new InvalidRequestException(StatusMessage);

        // A value the legacy binder could not read leaves the parameter at its default (to be confirmed against the
        // deployed legacy app in Phase 6.4; no golden file records it).
        var page = ParseInt(arguments.Page) ?? 1;
        var pageSize = ParseInt(arguments.PageSize) ?? 25;
        if (page < 1 || pageSize < 1 || pageSize > 100)
            throw new InvalidRequestException(PageMessage);

        // NULLIF(@Text, N''): under SQL Server's padded comparison, text of only spaces counts as empty too.
        var pattern = text is null || text.TrimEnd(' ').Length == 0 ? null : "%" + text + "%";

        return new SearchRequest(ParseInt(arguments.SupplierId), status, ParseDate(arguments.From),
            ParseDate(arguments.To), pattern, sort, descending, page, pageSize);
    }

    private static string? Truncate(string? value, int size) =>
        value is not null && value.Length > size ? value[..size] : value;

    // SQL Server's comparison under the legacy collation: case-insensitive, trailing spaces ignored.
    private static bool SqlEquals(string value, string expected) =>
        string.Equals(value.TrimEnd(' '), expected, StringComparison.OrdinalIgnoreCase);

    private static int? ParseInt(string? value) =>
        int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var number) ? number : null;

    // A date with an offset is converted to UTC (the legacy server's clock is UTC); without one it is taken as
    // written. Then rounded as SQL Server's datetime parameter rounds it, to 1/300 s (.001 becomes .000). A date
    // outside datetime's range fails as it does in ADO.NET (a 500).
    private static DateTime? ParseDate(string? value)
    {
        if (!DateTime.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal, out var date))
            return null;
        return DateTime.SpecifyKind(new SqlDateTime(date).Value, DateTimeKind.Unspecified);
    }
}
