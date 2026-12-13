using PurchaseDesk.Parity;

namespace PurchaseDesk.ParityCheck;

/// <summary>What one golden request got from each side, and how the answers compare.</summary>
public sealed record FileResult(
    string Name,
    int LegacyStatus,
    int NewStatus,
    IReadOnlyList<string> LegacyVsGolden,
    IReadOnlyList<string> NewVsLegacy,
    IReadOnlyList<string> Routing,
    string? KnownDifference)
{
    public bool Equal => KnownDifference is null && LegacyVsGolden.Count == 0 && NewVsLegacy.Count == 0 && Routing.Count == 0;
}

/// <summary>
/// Parity against the deployed pair (Phase 6.4). Each read golden request goes through the front door twice, forced
/// to legacy and then to new with the override header, carrying both credentials as clients do during the
/// transition. Legacy is compared with the golden file (the deployed data still matches the recording) and new with
/// legacy (the pass mark). X-Served-By must name the forced side, so a request the router did not force cannot
/// pass by being compared with itself.
/// </summary>
public sealed class DeployedParity(HttpClient frontDoor, IReadOnlyDictionary<string, string> credentials, string overrideToken)
{
    public const string ServedBy = "X-Served-By";

    public async Task<FileResult> CheckAsync(GoldenFile golden, CancellationToken cancel)
    {
        if (KnownDifferences.All.TryGetValue(golden.Name, out var reason))
        {
            // Sent as recorded: with no credentials. Both sides refuse; only the bodies differ.
            var legacyOnly = await SendAsync(golden, "legacy", withCredentials: false, cancel);
            var newOnly = await SendAsync(golden, "new", withCredentials: false, cancel);
            return new FileResult(golden.Name, legacyOnly.Snapshot.Status, newOnly.Snapshot.Status, [], [], [], reason);
        }

        var legacy = await SendAsync(golden, "legacy", withCredentials: true, cancel);
        var @new = await SendAsync(golden, "new", withCredentials: true, cancel);
        var routing = new List<string>();
        if (legacy.ServedBy != "legacy") routing.Add($"forced to legacy, but X-Served-By was '{legacy.ServedBy}'");
        if (@new.ServedBy != "new") routing.Add($"forced to new, but X-Served-By was '{@new.ServedBy}'");
        return new FileResult(
            golden.Name,
            legacy.Snapshot.Status,
            @new.Snapshot.Status,
            ResponseComparer.Compare(golden.Expected, legacy.Snapshot, golden.TimesAreNow),
            ResponseComparer.Compare(legacy.Snapshot, @new.Snapshot, golden.TimesAreNow),
            routing,
            null);
    }

    /// <summary>
    /// Wakes the new side before comparing: a cold start plus an Aurora resume can pass API Gateway's 30 seconds, and
    /// a 503 or 504 there is not a behaviour difference. Retries until the path answers below 500.
    /// </summary>
    public async Task<bool> WarmUpAsync(string path, TimeSpan within, CancellationToken cancel)
    {
        var deadline = DateTime.UtcNow + within;
        var warm = new GoldenFile
        {
            Name = "warm-up", Method = "GET", Path = path,
            Expected = new ResponseSnapshot(200, null, null, ""),
        };
        while (true)
        {
            try
            {
                var answer = await SendAsync(warm, "new", withCredentials: true, cancel);
                if (answer.Snapshot.Status < 500)
                    return true;
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException && !cancel.IsCancellationRequested)
            {
                // a timeout or a dropped connection while it wakes: try again
            }
            if (DateTime.UtcNow >= deadline)
                return false;
            await Task.Delay(TimeSpan.FromSeconds(5), cancel);
        }
    }

    private async Task<(ResponseSnapshot Snapshot, string ServedBy)> SendAsync(
        GoldenFile golden, string side, bool withCredentials, CancellationToken cancel)
    {
        using var request = new HttpRequestMessage(new HttpMethod(golden.Method), golden.Path);
        request.Headers.Add("X-Force-Origin", side);
        request.Headers.Add("X-Override-Token", overrideToken);
        request.Headers.Add("X-Client-Id", "parity");
        if (withCredentials)
            foreach (var (name, value) in credentials)
                request.Headers.TryAddWithoutValidation(name, value);

        using var response = await frontDoor.SendAsync(request, cancel);
        var snapshot = new ResponseSnapshot(
            (int)response.StatusCode,
            response.Content.Headers.ContentType?.ToString(),
            response.Headers.Location?.ToString(),
            await response.Content.ReadAsStringAsync(cancel));
        var servedBy = response.Headers.TryGetValues(ServedBy, out var values) ? string.Join(",", values) : "";
        return (snapshot, servedBy);
    }

    /// <summary>"Name: value" from a private file written by scripts/lib.sh (with_api_key, with_token, with_override).</summary>
    public static KeyValuePair<string, string> ReadHeaderFile(string path)
    {
        var line = File.ReadAllText(path).Trim();
        var colon = line.IndexOf(':');
        if (colon <= 0 || colon == line.Length - 1)
            throw new InvalidDataException($"{path} does not hold one 'Name: value' header");
        return new(line[..colon].Trim(), line[(colon + 1)..].Trim());
    }
}
