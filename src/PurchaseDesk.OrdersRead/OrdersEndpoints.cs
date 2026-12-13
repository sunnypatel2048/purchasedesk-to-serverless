using PurchaseDesk.Domain;

namespace PurchaseDesk.OrdersRead;

/// <summary>The orders-read function: GET /api/purchase-orders (search) and GET /api/purchase-orders/{id}.</summary>
public static class OrdersEndpoints
{
    /// <summary>
    /// Sent before a SnapStart snapshot: a page size the search refuses, so the endpoint, the rules and the JSON error
    /// body run, and the 400 comes before any query.
    /// </summary>
    public static readonly string[] WarmUpPaths = ["/api/purchase-orders?pageSize=101"];

    public static IEndpointRouteBuilder MapOrders(this IEndpointRouteBuilder app)
    {
        app.MapGet("/api/purchase-orders", async (HttpRequest request, PurchaseOrderQueries orders,
            CancellationToken cancellationToken) =>
        {
            var search = SearchRequest.Create(Arguments(request.Query));
            return Results.Ok(await orders.SearchAsync(search, cancellationToken));
        });

        app.MapGet("/api/purchase-orders/{id:int}", async (int id, PurchaseOrderQueries orders,
            CancellationToken cancellationToken) =>
            await orders.GetAsync(id, cancellationToken) is { } order ? Results.Ok(order) : Results.NotFound());

        return app;
    }

    /// <summary>
    /// The query string as legacy's model binding read it: names in any case, the first value of a repeated name,
    /// an absent name keeps its default, and a present but empty value is null.
    /// </summary>
    public static SearchArguments Arguments(IQueryCollection query)
    {
        var defaults = new SearchArguments();
        string? Value(string name, string? fallback) =>
            query.TryGetValue(name, out var values) ? NullIfEmpty(values.FirstOrDefault()) : fallback;

        return new SearchArguments
        {
            SupplierId = Value("supplierId", defaults.SupplierId),
            Status = Value("status", defaults.Status),
            From = Value("from", defaults.From),
            To = Value("to", defaults.To),
            Text = Value("q", defaults.Text),
            Sort = Value("sort", defaults.Sort),
            Dir = Value("dir", defaults.Dir),
            Page = Value("page", defaults.Page),
            PageSize = Value("pageSize", defaults.PageSize),
        };
    }

    private static string? NullIfEmpty(string? value) => string.IsNullOrEmpty(value) ? null : value;
}
