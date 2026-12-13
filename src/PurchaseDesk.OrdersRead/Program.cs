using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersRead;

var app = ReadApi.Build(ReadApi.CreateBuilder(args));
app.MapOrders();
app.Run();
