using System.Net;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersRead;
using PurchaseDesk.SuppliersRead;

namespace PurchaseDesk.Tests;

/// <summary>
/// The requests sent before a SnapStart snapshot (ReadApi.CreateBuilder) must never reach the database. Each function
/// gets a database nobody listens on, with IAM sign-in on: a request that opened a connection or asked for a token
/// would fail, and the error contract would turn that into a 500. No database needed.
/// </summary>
public class WarmUpTests
{
    private const string Unreachable = "Host=127.0.0.1;Port=1;Database=purchasedesk;Username=nobody;Timeout=2";

    public static TheoryData<string, string, HttpStatusCode> Requests()
    {
        var data = new TheoryData<string, string, HttpStatusCode>();
        foreach (var path in SuppliersEndpoints.WarmUpPaths)
            data.Add("suppliers-read", path, HttpStatusCode.NotFound);
        foreach (var path in OrdersEndpoints.WarmUpPaths)
            data.Add("orders-read", path, HttpStatusCode.BadRequest);
        return data;
    }

    [Theory]
    [MemberData(nameof(Requests))]
    public async Task Warm_up_requests_answer_without_the_database(string function, string path, HttpStatusCode expected)
    {
        var builder = ReadApi.CreateBuilder([]);
        builder.WebHost.UseTestServer();
        builder.Configuration[$"ConnectionStrings:{ReadApi.ConnectionStringName}"] = Unreachable;
        builder.Configuration[ReadApi.IamAuthenticationSetting] = "true";
        await using var app = ReadApi.Build(builder);
        if (function == "suppliers-read")
            app.MapSuppliers();
        else
            app.MapOrders();
        await app.StartAsync(TestContext.Current.CancellationToken);

        var response = await app.GetTestClient().GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal(expected, response.StatusCode);
        Assert.Equal("new", response.Headers.GetValues(ReadApi.ServedByHeader).Single());
    }
}
