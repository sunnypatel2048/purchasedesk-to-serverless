using PurchaseDesk.Parity;

namespace PurchaseDesk.Tests;

/// <summary>The comparer catches each kind of difference ADR-0009 cares about, so a parity pass means something.</summary>
public class ResponseComparerTests
{
    private const string Json = "application/json; charset=utf-8";

    private static ResponseSnapshot Ok(string body, string? location = null) => new(200, Json, location, body);

    private static IReadOnlyList<string> Compare(string expected, string actual, bool timesAreNow = false) =>
        ResponseComparer.Compare(Ok(expected), Ok(actual), timesAreNow);

    [Fact]
    public void Identical_responses_have_no_differences() =>
        Assert.Empty(Compare("""{"Id":4,"Total":16806.9000,"RequiredBy":null,"Lines":[{"Sku":"A"}]}""",
            """{ "Id": 4, "Total": 16806.9000, "RequiredBy": null, "Lines": [ { "Sku": "A" } ] }"""));

    [Fact]
    public void Money_must_keep_its_scale() =>
        Assert.Equal(["$.Total: expected 16806.9000, got 16806.9"],
            Compare("""{"Total":16806.9000}""", """{"Total":16806.9}"""));

    [Fact]
    public void A_null_property_must_be_written()
    {
        Assert.Equal(["$.RequiredBy: missing"], Compare("""{"Id":4,"RequiredBy":null}""", """{"Id":4}"""));
        Assert.Equal(["$.Extra: not expected"], Compare("""{"Id":4}""", """{"Id":4,"Extra":null}"""));
    }

    [Fact]
    public void Property_order_counts() =>
        Assert.Single(Compare("""{"Id":4,"Name":"a"}""", """{"Name":"a","Id":4}"""), d => d.Contains("different order"));

    [Fact]
    public void Array_order_and_length_count()
    {
        Assert.Equal(["$[0]: expected 1, got 2", "$[1]: expected 2, got 1"], Compare("[1,2]", "[2,1]"));
        Assert.Equal(["$: expected 2 items, got 1"], Compare("[1,2]", "[1]"));
    }

    [Fact]
    public void Dates_are_compared_as_written()
    {
        Assert.Equal(["""$.OrderDate: expected "2026-01-23T14:13:54.997", got "2026-01-23T14:13:54.996667" """.TrimEnd()],
            Compare("""{"OrderDate":"2026-01-23T14:13:54.997"}""", """{"OrderDate":"2026-01-23T14:13:54.996667"}"""));
        Assert.Single(Compare("""{"RequiredBy":"2026-01-21T00:00:00"}""", """{"RequiredBy":"2026-01-21"}"""));
    }

    [Fact]
    public void Version_is_normalised_everywhere() =>
        Assert.Empty(Compare("""{"Version":"AAAAAAAAF4M=","Lines":[{"Version":"AAAAAAAAB9E="}]}""",
            """{"Version":"AAAAAAAAAAE=","Lines":[{"Version":"AAAAAAAAAAI="}]}"""));

    [Fact]
    public void Server_times_are_normalised_only_in_writes_and_only_in_shape()
    {
        const string golden = """{"OrderDate":"2026-12-13T10:00:00.123","DecidedAt":"2026-12-13T10:00:01"}""";
        const string later = """{"OrderDate":"2026-12-14T09:30:00.5","DecidedAt":"2026-12-14T09:30:02.25"}""";
        Assert.Empty(Compare(golden, later, timesAreNow: true));
        Assert.Equal(2, Compare(golden, later, timesAreNow: false).Count);
        // A format change still shows: an offset is not the legacy shape.
        Assert.Single(Compare(golden, """{"OrderDate":"2026-12-14T09:30:00.5Z","DecidedAt":"2026-12-14T09:30:02"}""", timesAreNow: true));
    }

    [Fact]
    public void Types_must_match() =>
        Assert.Single(Compare("""{"SupplierId":45}""", """{"SupplierId":"45"}"""));

    [Fact]
    public void Status_content_type_and_location_path_count()
    {
        var golden = new ResponseSnapshot(201, Json, "http://localhost/api/purchase-orders/2001", "{}");
        Assert.Empty(ResponseComparer.Compare(golden,
            golden with { Location = "https://d123.cloudfront.net/api/purchase-orders/2001" }, timesAreNow: true));
        Assert.Single(ResponseComparer.Compare(golden, golden with { Location = "http://localhost/api/purchase-orders/2002" }, true));
        Assert.Single(ResponseComparer.Compare(golden, golden with { Status = 200 }, true));
        Assert.Single(ResponseComparer.Compare(golden, golden with { ContentType = "application/json" }, true));
    }

    [Fact]
    public void A_404_has_no_body_and_no_content_type()
    {
        var golden = new ResponseSnapshot(404, null, null, "");
        Assert.Empty(ResponseComparer.Compare(golden, golden, false));
        Assert.Equal(2, ResponseComparer.Compare(golden, new ResponseSnapshot(404, Json, null, """{"Message":"Not found"}"""), false).Count);
    }

    [Fact]
    public void Golden_files_load_with_their_exact_text()
    {
        var order = GoldenCatalog.Get("order-14-half-cent-line");
        Assert.Equal(("GET", "/api/purchase-orders/14", 200, Json),
            (order.Method, order.Path, order.Expected.Status, order.Expected.ContentType));
        Assert.Contains("\"RequiredBy\": \"2026-01-21T00:00:00\"", order.Expected.Body);
        var notFound = GoldenCatalog.Get("order-999999-not-found");
        Assert.Equal((404, null, ""), (notFound.Expected.Status, notFound.Expected.ContentType, notFound.Expected.Body));
        var write = GoldenCatalog.Get("write-01-create");
        Assert.True(write.TimesAreNow);
        Assert.Equal("http://localhost/api/purchase-orders/2001", write.Expected.Location);
        Assert.Contains("SKU-GOLD-1", write.RequestBody);
    }
}
