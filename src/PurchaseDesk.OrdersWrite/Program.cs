using PurchaseDesk.Hosting;
using PurchaseDesk.OrdersWrite;

// No warm-up requests: every write reaches the database, and SnapStart is off (ADR-0016).
var builder = ReadApi.CreateBuilder(args);
builder.Services.AddOrderWrites();
var app = ReadApi.Build(builder);
app.MapOrderWrites();
app.Run();
