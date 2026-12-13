using PurchaseDesk.Hosting;
using PurchaseDesk.SuppliersRead;

var app = ReadApi.Build(ReadApi.CreateBuilder(args));
app.MapSuppliers();
app.Run();
