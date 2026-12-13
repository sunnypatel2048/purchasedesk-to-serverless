using PurchaseDesk.Hosting;
using PurchaseDesk.SuppliersRead;

var app = ReadApi.Build(ReadApi.CreateBuilder(args, SuppliersEndpoints.WarmUpPaths));
app.MapSuppliers();
app.Run();
