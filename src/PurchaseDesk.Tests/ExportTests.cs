using System.Text;
using PurchaseDesk.Domain;
using PurchaseDesk.Hosting;
using PurchaseDesk.NightlyExport;

namespace PurchaseDesk.Tests;

/// <summary>
/// The export's format, without a database: the legacy bytes (behaviour 18), whatever the platform's defaults.
/// </summary>
public class ExportFormatTests
{
    private static ApprovedOrderLine Line(string supplier = "Granite Electrical Partners", string description = "Hex bolts") => new()
    {
        OrderNumber = "PO-000041", SupplierCode = "S022", SupplierName = supplier,
        ApprovedAt = new DateTime(2026, 1, 14, 21, 5, 3, 997), ApprovedBy = "m.chen", LineNumber = 1, Sku = "SKU-0096",
        Description = description, Quantity = 27, UnitPrice = 224.9200m, DiscountPercent = 5.00m,
        LineAmount = 5769.2000m, OrderTotal = 27085.4800m,
    };

    private static string Latin1(byte[] bytes) => Encoding.Latin1.GetString(bytes); // one char per byte, for asserts

    [Fact]
    public void A_day_with_no_approvals_is_the_header_alone()
    {
        Assert.Equal(ApprovedOrdersExport.Header + "\r\n", Latin1(ApprovedOrdersExport.Render([])));
    }

    [Fact]
    public void A_row_is_written_as_an_en_US_Windows_server_wrote_it()
    {
        var text = Latin1(ApprovedOrdersExport.Render([Line()]));

        Assert.Equal(
            ApprovedOrdersExport.Header + "\r\n"
            + "PO-000041,S022,Granite Electrical Partners,1/14/2026 9:05:03 PM,m.chen,1,SKU-0096,Hex bolts,27,224.9200,"
            + "5.00,5769.2000,27085.4800\r\n",
            text);
    }

    [Fact]
    public void Fields_with_commas_or_quotes_are_quoted()
    {
        var text = Latin1(ApprovedOrdersExport.Render([Line(description: "Safety glasses, \"clear\", pack of 50")]));

        Assert.Contains(",\"Safety glasses, \"\"clear\"\", pack of 50\",", text);
    }

    [Fact]
    public void An_accented_name_is_one_Windows_1252_byte_and_a_character_outside_it_is_a_question_mark()
    {
        var bytes = ApprovedOrdersExport.Render([Line(supplier: "Müller Tools 東")]);

        Assert.Contains("Müller Tools ?", Latin1(bytes)); // 0xFC, not UTF-8's C3 BC
        Assert.DoesNotContain("Ã¼", Latin1(bytes));
    }

    [Fact]
    public void The_file_is_named_after_its_day()
    {
        Assert.Equal("approved-orders-20260114.csv", ApprovedOrdersExport.FileNameFor(new DateOnly(2026, 1, 14)));
    }

    [Theory]
    [InlineData("2026-12-14T01:30:00Z", null, "2026-12-13")]        // the schedule: yesterday in UTC
    [InlineData("2026-12-14T00:00:00Z", null, "2026-12-13")]
    [InlineData("2026-12-13T23:59:59-05:00", null, "2026-12-13")] // 04:59 UTC on the 14th
    [InlineData("2026-12-14T01:30:00Z", "2026-01-14", "2026-01-14")] // a rerun
    public void The_day_is_the_requested_date_or_yesterday_in_UTC(string now, string? date, string expected)
    {
        var day = ExportFunction.DayFor(new ExportRequest(date), DateTimeOffset.Parse(now, null));

        Assert.Equal(DateOnly.Parse(expected, null), day);
    }

    [Theory]
    [InlineData("14/01/2026")]
    [InlineData("2026-1-14")]
    [InlineData("")]
    public void A_date_not_in_yyyy_MM_dd_is_refused(string date)
    {
        Assert.Throws<ArgumentException>(() => ExportFunction.DayFor(new ExportRequest(date), DateTimeOffset.UtcNow));
    }
}

/// <summary>
/// The export against make dev-db's copy of the legacy seed, signed in as its own user (migration 0005): each file in
/// golden/export, recorded from the legacy program on Windows, reproduced byte for byte (ADR-0009). Skipped unless
/// PURCHASEDESK_TEST_DB holds a connection string (make app-test sets it).
/// </summary>
public class ExportGoldenTests
{
    private static readonly string Directory = FindExportDirectory();

    public static TheoryData<string> GoldenNames =>
        new(System.IO.Directory.GetFiles(Directory, "approved-orders-*.csv").Select(Path.GetFileName).Order()!);

    [Fact]
    public void Both_golden_export_files_are_checked()
    {
        Assert.Equal(2, GoldenNames.Count); // ADR-0009: 2 export files
    }

    [Theory]
    [MemberData(nameof(GoldenNames))]
    public async Task Export_matches_legacy_byte_for_byte(string name)
    {
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");
        var day = DateOnly.ParseExact(name["approved-orders-".Length..^".csv".Length], "yyyyMMdd", null);

        var file = await ExportAsync(day);

        var expected = await File.ReadAllBytesAsync(Path.Combine(Directory, name), TestContext.Current.CancellationToken);
        Assert.Equal(name, file.FileName);
        Assert.True(expected.AsSpan().SequenceEqual(file.Content), FirstDifference(expected, file.Content));
    }

    [Fact]
    public async Task A_day_with_no_approved_orders_still_writes_the_header()
    {
        Assert.SkipWhen(ReadApiFixture.ConnectionString is null, "PURCHASEDESK_TEST_DB is not set (make app-test sets it)");

        var file = await ExportAsync(new DateOnly(2001, 1, 1));

        Assert.Equal(0, file.Rows);
        Assert.Equal(ApprovedOrdersExport.Header + "\r\n", Encoding.Latin1.GetString(file.Content));
    }

    private static async Task<ExportFile> ExportAsync(DateOnly day)
    {
        // make dev-db gives export_read its local password; on AWS it has none and uses an IAM token.
        var connection = new Npgsql.NpgsqlConnectionStringBuilder(ReadApiFixture.ConnectionString) { Username = "export_read" };
        await using var dataSource = ReadApi.CreateDataSource(connection.ConnectionString);
        return await ApprovedOrdersExport.CreateAsync(dataSource, day, TestContext.Current.CancellationToken);
    }

    private static string FirstDifference(byte[] expected, byte[] actual)
    {
        var e = Encoding.Latin1.GetString(expected).Split("\r\n");
        var a = Encoding.Latin1.GetString(actual).Split("\r\n");
        for (var i = 0; i < Math.Max(e.Length, a.Length); i++)
        {
            var (el, al) = (i < e.Length ? e[i] : "<none>", i < a.Length ? a[i] : "<none>");
            if (el != al)
                return $"line {i + 1} differs:\n  legacy: {el}\n  new:    {al}";
        }
        return $"same lines, different bytes ({expected.Length} legacy, {actual.Length} new): line endings?";
    }

    private static string FindExportDirectory()
    {
        foreach (var start in new[] { System.IO.Directory.GetCurrentDirectory(), AppContext.BaseDirectory })
            for (var dir = new DirectoryInfo(start); dir is not null; dir = dir.Parent)
            {
                var candidate = Path.Combine(dir.FullName, "golden", "export");
                if (System.IO.Directory.Exists(candidate))
                    return candidate;
            }
        throw new DirectoryNotFoundException("golden/export not found above the current directory or the program");
    }
}
