using Dapper;
using Npgsql;

namespace PurchaseDesk.Domain;

/// <summary>One supplier in GET /api/suppliers. Properties in the legacy JSON order.</summary>
public sealed class SupplierSummary
{
    public int Id { get; set; }
    public string Code { get; set; } = "";
    public string Name { get; set; } = "";
    public string? Email { get; set; }
    public bool IsActive { get; set; }
}

/// <summary>GET /api/suppliers/{id}: the summary plus CreatedAt.</summary>
public sealed class Supplier
{
    public int Id { get; set; }
    public string Code { get; set; } = "";
    public string Name { get; set; } = "";
    public string? Email { get; set; }
    public bool IsActive { get; set; }
    public DateTime CreatedAt { get; set; }
}

/// <summary>The supplier reads: usp_ListSuppliers and usp_GetSupplier.</summary>
public sealed class SupplierQueries(NpgsqlDataSource dataSource)
{
    // Legacy sorts by Name under a case-insensitive, accent-sensitive collation, with Id breaking ties
    // ('Northwind Traders' = 'northwind traders'; 'Ångström Labs' sorts among the A's). lower() makes case a tie,
    // and the ICU root collation puts accented letters next to their base letter (behaviour 2).
    // No cache: the legacy 10-minute in-memory cache served stale data and breaks with more than one instance.
    private const string ListSql = """
        select id as "Id", code as "Code", name as "Name", email as "Email", is_active as "IsActive"
        from purchasedesk.suppliers
        where is_active
        order by lower(name) collate "und-x-icu", id
        """;

    // Inactive suppliers are returned too; no row means 404.
    private const string GetSql = """
        select id as "Id", code as "Code", name as "Name", email as "Email", is_active as "IsActive",
               created_at as "CreatedAt"
        from purchasedesk.suppliers
        where id = @id
        """;

    public async Task<IReadOnlyList<SupplierSummary>> ListActiveAsync(CancellationToken cancellationToken = default)
    {
        using var trace = DatabaseTrace.Begin("suppliers list");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        var rows = await connection.QueryAsync<SupplierSummary>(
            new CommandDefinition(ListSql, cancellationToken: cancellationToken));
        return rows.AsList();
    }

    public async Task<Supplier?> GetAsync(int id, CancellationToken cancellationToken = default)
    {
        using var trace = DatabaseTrace.Begin("supplier get");
        await using var connection = await dataSource.OpenConnectionAsync(cancellationToken);
        return await connection.QuerySingleOrDefaultAsync<Supplier>(
            new CommandDefinition(GetSql, new { id }, cancellationToken: cancellationToken));
    }
}
