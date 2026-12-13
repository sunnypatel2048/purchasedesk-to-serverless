using PurchaseDesk.Domain;

namespace PurchaseDesk.Tests;

/// <summary>usp_SearchPurchaseOrders' rules and argument handling, ported to C#. No database needed.</summary>
public class SearchRequestTests
{
    private static SearchRequest Create(SearchArguments arguments) => SearchRequest.Create(arguments);

    private static void Refused(SearchArguments arguments, string message) =>
        Assert.Equal(message, Assert.Throws<InvalidRequestException>(() => Create(arguments)).Message);

    [Fact]
    public void Defaults_are_order_date_descending_page_1_of_25()
    {
        var request = Create(new SearchArguments());
        Assert.Equal(new SearchRequest(null, null, null, null, null, SortColumn.OrderDate, true, 1, 25), request);
        Assert.Equal(0, request.Offset);
    }

    [Theory] // behaviour 9: the legacy collation compares these case-insensitively, trailing spaces ignored
    [InlineData("requiredby", "asc", "pending", SortColumn.RequiredBy, false, "Pending")]
    [InlineData("TOTALAMOUNT", "Desc", "APPROVED", SortColumn.TotalAmount, true, "Approved")]
    [InlineData("OrderNumber  ", "ASC ", "Rejected ", SortColumn.OrderNumber, false, "Rejected")]
    public void Sort_direction_and_status_ignore_case_and_trailing_spaces(
        string sort, string dir, string status, SortColumn column, bool descending, string canonical)
    {
        var request = Create(new SearchArguments { Sort = sort, Dir = dir, Status = status });
        Assert.Equal((column, descending, canonical), (request.Sort!.Value, request.Descending!.Value, request.Status));
    }

    [Fact]
    public void Each_rule_has_the_procedures_message()
    {
        Refused(new SearchArguments { Sort = "Supplier" }, SearchRequest.SortMessage);
        Refused(new SearchArguments { Dir = "UP" }, SearchRequest.DirMessage);
        Refused(new SearchArguments { Status = "Cancelled" }, SearchRequest.StatusMessage);
        Refused(new SearchArguments { Page = "0" }, SearchRequest.PageMessage);
        Refused(new SearchArguments { PageSize = "0" }, SearchRequest.PageMessage);
        Refused(new SearchArguments { PageSize = "101" }, SearchRequest.PageMessage);
        Assert.Equal(100, Create(new SearchArguments { PageSize = "100" }).PageSize);
    }

    [Fact]
    public void Rules_are_checked_in_the_procedures_order()
    {
        Refused(new SearchArguments { Sort = "x", Dir = "x", Status = "x", Page = "0" }, SearchRequest.SortMessage);
        Refused(new SearchArguments { Dir = "x", Status = "x", Page = "0" }, SearchRequest.DirMessage);
        Refused(new SearchArguments { Status = "x", Page = "0" }, SearchRequest.StatusMessage);
    }

    [Fact]
    public void Arguments_are_cut_to_their_parameter_sizes_as_ADO_NET_sends_them()
    {
        // varchar(4): 'descending' arrives as 'desc', which is valid; 'ascending' as 'asce', which is not.
        Assert.True(Create(new SearchArguments { Dir = "descending" }).Descending);
        Refused(new SearchArguments { Dir = "ascending" }, SearchRequest.DirMessage);
        // varchar(10) and varchar(20)
        Assert.Equal("Pending", Create(new SearchArguments { Status = "Pending   xyz" }).Status);
        Assert.Equal(SortColumn.OrderDate, Create(new SearchArguments { Sort = "OrderDate" + new string(' ', 11) + "x" }).Sort);
        // nvarchar(100)
        Assert.Equal("%" + new string('a', 100) + "%", Create(new SearchArguments { Text = new string('a', 150) }).Pattern);
    }

    [Fact]
    public void Null_sort_or_direction_is_no_error_and_means_id_order()
    {
        // A parameter present but empty reaches the procedure as NULL, and NULL NOT IN (...) is not true.
        var request = Create(new SearchArguments { Sort = null, Dir = null });
        Assert.Null(request.Sort);
        Assert.Null(request.Descending);
    }

    [Fact]
    public void Text_of_only_spaces_is_no_filter_and_other_text_is_wrapped_in_wildcards()
    {
        Assert.Null(Create(new SearchArguments { Text = "   " }).Pattern);
        Assert.Equal("%urgent%", Create(new SearchArguments { Text = "urgent" }).Pattern);
        Assert.Equal("%5[%]%", Create(new SearchArguments { Text = "5[%]" }).Pattern); // passed through unescaped
    }

    [Fact]
    public void Numbers_the_binder_cannot_read_are_missing()
    {
        var request = Create(new SearchArguments { SupplierId = "abc", Page = "two", PageSize = "" });
        Assert.Equal((null, 1, 25), (request.SupplierId, request.Page, request.PageSize));
        Assert.Equal(45, Create(new SearchArguments { SupplierId = "45" }).SupplierId);
    }

    [Fact]
    public void Dates_are_rounded_like_a_SQL_Server_datetime_and_offsets_become_UTC()
    {
        var request = Create(new SearchArguments { From = "2026-03-01T10:00:00.001", To = "2026-03-01T10:00:00.002" });
        Assert.Equal(new DateTime(2026, 3, 1, 10, 0, 0, 0), request.From);
        Assert.Equal(new DateTime(2026, 3, 1, 10, 0, 0, 3), request.To);
        Assert.Equal(DateTimeKind.Unspecified, request.From!.Value.Kind);
        Assert.Equal(new DateTime(2026, 3, 1, 8, 0, 0), Create(new SearchArguments { From = "2026-03-01T10:00:00+02:00" }).From);
        Assert.Null(Create(new SearchArguments { From = "not a date" }).From);
    }

    [Fact]
    public void An_absurd_page_overflows_as_the_procedures_int_arithmetic_does()
    {
        var request = Create(new SearchArguments { Page = int.MaxValue.ToString(), PageSize = "100" });
        Assert.Throws<OverflowException>(() => request.Offset);
    }
}

public class DataSourceTests
{
    [Fact]
    public void Locally_the_password_in_the_connection_string_is_used_and_the_timeout_allows_for_an_Aurora_resume()
    {
        using var source = PurchaseDesk.Hosting.ReadApi.CreateDataSource("Host=h;Database=d;Username=u;Password=p");
        var settings = new Npgsql.NpgsqlConnectionStringBuilder(source.ConnectionString);
        Assert.Equal((30, Npgsql.SslMode.Prefer), (settings.Timeout, settings.SslMode));
    }

    [Fact]
    public void With_IAM_authentication_TLS_is_required_and_a_password_is_refused()
    {
        using var source = PurchaseDesk.Hosting.ReadApi.CreateDataSource("Host=h;Database=d;Username=orders_read", iamAuthentication: true);
        Assert.Equal(Npgsql.SslMode.Require, new Npgsql.NpgsqlConnectionStringBuilder(source.ConnectionString).SslMode);
        Assert.Throws<InvalidOperationException>(() =>
            PurchaseDesk.Hosting.ReadApi.CreateDataSource("Host=h;Database=d;Username=u;Password=p", iamAuthentication: true));
    }
}
