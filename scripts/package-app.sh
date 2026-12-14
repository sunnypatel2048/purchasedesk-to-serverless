#!/usr/bin/env bash
# Packages the new functions for Lambda (.NET 10 managed runtime, arm64; ADR-0006): one zip per function, plus a
# manifest with each zip's SHA-256 and the result of a vulnerability scan, as the legacy release has (ADR-0010).
#
#   scripts/package-app.sh [--commit SHA] [--out DIR]     (make package-app; CI runs it in app-release.yml)
#
# Writes suppliers-read.zip, orders-read.zip, orders-write.zip, export.zip and manifest.json to DIR (default
# artifacts/app-release). Uploading is not done here: app-release.yml publishes to releases/app/<commit>/ on merges to main.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
commit="$(git -C "$ROOT" rev-parse HEAD)"
out="$ROOT/artifacts/app-release"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --commit) commit="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    *) echo "usage: $0 [--commit SHA] [--out DIR]" >&2; exit 2 ;;
  esac
done
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "--commit must be a full 40-character SHA" >&2; exit 2; }

# function name (as deployed) and its project
functions=("suppliers-read:PurchaseDesk.SuppliersRead" "orders-read:PurchaseDesk.OrdersRead"
           "orders-write:PurchaseDesk.OrdersWrite" "export:PurchaseDesk.NightlyExport")

rm -rf "$out"
mkdir -p "$out"
out="$(cd "$out" && pwd)" # absolute: zip runs from inside each function's publish folder
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

# ---------------------------------------------------------------- vulnerability scan (before anything is built)
# Only the shipped projects; the test project never leaves CI. High or Critical fails the release.
echo '[]' > "$staging/findings.json"
for entry in "${functions[@]}"; do
  project="src/${entry#*:}/${entry#*:}.csproj"
  dotnet restore "$ROOT/$project" --verbosity quiet
  # A scan that cannot run stops the release (no release ships unscanned), and says why: its error goes to stdout.
  if ! dotnet list "$ROOT/$project" package --vulnerable --include-transitive --format json > "$staging/scan.json"; then
    echo "The vulnerability scan of $project could not run; no release without it. NuGet said:" >&2
    cat "$staging/scan.json" >&2
    exit 1
  fi
  # A project with no findings has no "frameworks" or "vulnerabilities", so every level is optional.
  jq --arg project "$project" --slurpfile scan "$staging/scan.json" '. + [
      $scan[0].projects[]? | .frameworks[]? | (.topLevelPackages[]?, .transitivePackages[]?) as $pkg
      | $pkg.vulnerabilities[]?
      | {project: $project, package: $pkg.id, version: $pkg.resolvedVersion, severity, advisory: .advisoryurl}
    ] | unique' "$staging/findings.json" > "$staging/findings.next" && mv "$staging/findings.next" "$staging/findings.json"
done
blocking="$(jq '[.[] | select(.severity == "High" or .severity == "Critical")] | length' "$staging/findings.json")"
echo "RESULT vulnerability-scan findings=$(jq length "$staging/findings.json") high_or_critical=$blocking"
jq -r '.[] | "  \(.severity) \(.package) \(.version) (\(.project)) \(.advisory)"' "$staging/findings.json"
[[ "$blocking" -eq 0 ]] || { echo "High or Critical vulnerabilities in shipped packages; no release" >&2; exit 1; }

# ---------------------------------------------------------------- publish and zip
# Framework-dependent for the managed runtime: the zip holds the function's own assemblies, not .NET itself.
echo '{}' > "$staging/files.json"
for entry in "${functions[@]}"; do
  name="${entry%%:*}" project="${entry#*:}"
  dotnet publish "$ROOT/src/$project/$project.csproj" --configuration Release --runtime linux-arm64 \
    --self-contained false --output "$staging/$name" --verbosity quiet -p:GenerateDocumentationFile=false
  [[ -f "$staging/$name/$project.dll" ]] || { echo "publish of $project produced no $project.dll" >&2; exit 1; }
  (cd "$staging/$name" && find . -type f | LC_ALL=C sort | zip -q -X "$out/$name.zip" -@)
  sha="$(shasum -a 256 "$out/$name.zip" | cut -d' ' -f1)"
  bytes="$(wc -c < "$out/$name.zip" | tr -d ' ')"
  jq --arg f "$name.zip" --arg sha "$sha" --argjson bytes "$bytes" --arg handler "$project" \
    '.[$f] = {sha256: $sha, bytes: $bytes, handler: $handler}' "$staging/files.json" > "$staging/files.next"
  mv "$staging/files.next" "$staging/files.json"
  echo "RESULT package $name.zip bytes=$bytes sha256=$sha"
done

run=null
[[ -n "${GITHUB_RUN_ID:-}" ]] && run="\"$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID\""
jq -n --arg commit "$commit" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson run "$run" \
  --slurpfile files "$staging/files.json" --slurpfile findings "$staging/findings.json" --argjson blocking "$blocking" '{
    commit: $commit, created: $created, workflow_run: $run,
    runtime: "dotnet10", architecture: "arm64",
    files: $files[0],
    vulnerability_scan: {tool: "dotnet list package --vulnerable --include-transitive",
                         high_or_critical: $blocking, findings: $findings[0]}
  }' > "$out/manifest.json"
echo "RESULT app-package commit=$commit dir=$out"
