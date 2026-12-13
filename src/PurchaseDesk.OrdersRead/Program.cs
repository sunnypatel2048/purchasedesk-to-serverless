using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersRead;

var app = ReadApi.Build(ReadApi.CreateBuilder(args, OrdersEndpoints.WarmUpPaths));
app.MapOrders();
app.Run();
