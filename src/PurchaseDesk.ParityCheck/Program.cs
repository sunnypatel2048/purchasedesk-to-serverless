using PurchaseDesk.Parity;
using PurchaseDesk.ParityCheck;

// make parity (scripts/parity.sh): dotnet run --project src/PurchaseDesk.ParityCheck -- <front door URL>
// The three credentials arrive as files named by API_KEY_HEADER, TOKEN_HEADER and OVERRIDE_HEADER (scripts/lib.sh),
// never on a command line, and are never printed. Exit code 0 only when every compared file is equal.
if (args.Length != 1 || !Uri.TryCreate(args[0], UriKind.Absolute, out var frontDoorUrl))
{
    Console.Error.WriteLine("usage: PurchaseDesk.ParityCheck <front door URL>   (run by make parity)");
    return 2;
}

string HeaderFile(string variable) => Environment.GetEnvironmentVariable(variable)
    ?? throw new InvalidOperationException($"{variable} is not set (scripts/parity.sh sets it)");

var apiKey = DeployedParity.ReadHeaderFile(HeaderFile("API_KEY_HEADER"));
var token = DeployedParity.ReadHeaderFile(HeaderFile("TOKEN_HEADER"));
var overrideToken = DeployedParity.ReadHeaderFile(HeaderFile("OVERRIDE_HEADER")).Value;

using var http = new HttpClient { BaseAddress = frontDoorUrl, Timeout = TimeSpan.FromSeconds(40) };
var parity = new DeployedParity(http, new Dictionary<string, string> { [apiKey.Key] = apiKey.Value, [token.Key] = token.Value },
    overrideToken);
using var cancel = new CancellationTokenSource(TimeSpan.FromMinutes(10));

foreach (var path in new[] { "/api/suppliers/1", "/api/purchase-orders/1" })
{
    if (!await parity.WarmUpAsync(path, TimeSpan.FromSeconds(120), cancel.Token))
    {
        Console.WriteLine($"RESULT parity warm-up path={path} status=FAIL (the new side answered 5xx for 2 minutes)");
        return 1;
    }
}
Console.WriteLine("warm-up: both functions answer through the front door");

var all = GoldenFile.LoadAll(GoldenFile.FindApiDirectory());
var reads = all.Where(g => g.Method == "GET").ToList();
var results = new List<FileResult>();
foreach (var golden in reads)
{
    var result = await parity.CheckAsync(golden, cancel.Token);
    results.Add(result);
    if (result.KnownDifference is not null)
    {
        Console.WriteLine($"RESULT parity file={result.Name} legacy={result.LegacyStatus} new={result.NewStatus} status=KNOWN-DIFFERENCE");
        Console.WriteLine($"    {result.KnownDifference}");
        continue;
    }
    Console.WriteLine($"RESULT parity file={result.Name} legacy={result.LegacyStatus} new={result.NewStatus} " +
        $"legacy_vs_golden={Count(result.LegacyVsGolden)} new_vs_legacy={Count(result.NewVsLegacy)} " +
        $"status={(result.Equal ? "PASS" : "FAIL")}");
    foreach (var line in result.Routing) Console.WriteLine($"    routing: {line}");
    foreach (var line in result.LegacyVsGolden) Console.WriteLine($"    legacy vs golden: {line}");
    foreach (var line in result.NewVsLegacy) Console.WriteLine($"    new vs legacy: {line}");
}

var compared = results.Where(r => r.KnownDifference is null).ToList();
var equal = compared.Count(r => r.Equal);
var passed = equal == compared.Count && compared.Count > 0;
Console.WriteLine($"RESULT parity compared={compared.Count} equal={equal} known_differences={results.Count - compared.Count} " +
    $"writes_skipped={all.Count - reads.Count} status={(passed ? "PASS" : "FAIL")}");
return passed ? 0 : 1;

static string Count(IReadOnlyList<string> differences) => differences.Count == 0 ? "equal" : $"{differences.Count}-differences";
