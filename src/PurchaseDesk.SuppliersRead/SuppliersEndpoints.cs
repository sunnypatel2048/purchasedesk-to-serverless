using PurchaseDesk.Domain;

namespace PurchaseDesk.SuppliersRead;

/// <summary>The suppliers-read function: GET /api/suppliers and GET /api/suppliers/{id}.</summary>
public static class SuppliersEndpoints
{
    /// <summary>Sent before a SnapStart snapshot: an id the route refuses, so 404 from routing and no database.</summary>
    public static readonly string[] WarmUpPaths = ["/api/suppliers/x"];

    public static IEndpointRouteBuilder MapSuppliers(this IEndpointRouteBuilder app)
    {
        app.MapGet("/api/suppliers", async (SupplierQueries suppliers, CancellationToken cancellationToken) =>
            Results.Ok(await suppliers.ListActiveAsync(cancellationToken)));

        // No row: 404 with no body, as legacy.
        app.MapGet("/api/suppliers/{id:int}", async (int id, SupplierQueries suppliers, CancellationToken cancellationToken) =>
            await suppliers.GetAsync(id, cancellationToken) is { } supplier ? Results.Ok(supplier) : Results.NotFound());

        return app;
    }
}
