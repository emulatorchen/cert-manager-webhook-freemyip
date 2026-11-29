#!/usr/bin/env bash
# scripts/reachable_cves.sh — the CRITICAL and HIGH findings this project acts on.
#
# Usage: reachable_cves.sh <trivy-json> <runtime-packages> <govulncheck-json> [--all]
#
# One finding per line, tab-separated: <id> <severity> <package> <fixed or -> <kind>.
# Trivy finds them; the kind says what the pipeline does with each:
#   os         an OS package the webhook uses (the image lists them in
#              runtime-packages): a pin can fix it, so the weekly scan may open a
#              pull request, and it gets an issue
#   go         a Go module the webhook's code really calls into (govulncheck finds a
#              call path to the vulnerable function): a module bump can fix it, so
#              the weekly scan may open a pull request, and it gets an issue
#   toolchain  the Go standard library, called by the webhook: fixed by building
#              with a newer Go; it gets an issue
#   upstream   a called module whose version cert-manager dictates (k8s.io/*,
#              controller-runtime): only a cert-manager release fixes it; it gets
#              an issue and never a pull request
#   unused     (only with --all) an OS package nothing uses, or a Go module the
#              code never calls into: no pull request and no issue
# Exit status: 0, or 2 when an input is missing or not what it should be.
set -euo pipefail

json=${1:-}
pkgs=${2:-}
vuln=${3:-}
mode=${4:-}
if [ ! -s "$json" ] || ! jq -e .SchemaVersion "$json" > /dev/null 2>&1; then
  echo "reachable_cves.sh: ${json:-<none>} is not a Trivy JSON report" >&2
  exit 2
fi
if [ ! -s "$pkgs" ]; then
  echo "reachable_cves.sh: ${pkgs:-<none>} is missing or empty" >&2
  exit 2
fi
# govulncheck -format json writes a stream of objects, starting with a config
# object; without one this is not its output at all. A run cut off part-way still
# has that object, so the workflows keep the report only once govulncheck exits 0.
if [ ! -s "$vuln" ] || ! jq -s -e 'map(select(.config)) | length > 0' "$vuln" > /dev/null 2>&1; then
  echo "reachable_cves.sh: ${vuln:-<none>} is not govulncheck JSON output" >&2
  exit 2
fi

# Every identifier (GO id, CVE and GHSA aliases) of a vulnerability govulncheck
# reached a vulnerable function of.
called=$(jq -s -r '
  ([.[] | select(.osv) | .osv | {key: .id, value: ([.id] + (.aliases // []))}] | from_entries) as $ids
  | [.[] | select(.finding) | .finding | select((.trace // [])[0].function != null) | .osv] | unique[]
  | ($ids[.] // [.])[]
' "$vuln" | LC_ALL=C sort -u)

jq -r --rawfile used "$pkgs" --arg called "$called" --arg mode "$mode" '
  ($used | split("\n") | map(select(length > 0) | {(.): true}) | add) as $u
  | ($called | split("\n") | map(select(length > 0) | {(.): true}) | add // {}) as $c
  | .Results[]? as $r
  | $r.Vulnerabilities[]?
  | select(.Severity == "CRITICAL" or .Severity == "HIGH")
  | (if $r.Class == "os-pkgs" then (if $u[.PkgName] then "os" else "unused" end)
     elif ($c[.VulnerabilityID] | not) then "unused"
     elif .PkgName == "stdlib" then "toolchain"
     elif (.PkgName | test("^k8s\\.io/|^sigs\\.k8s\\.io/controller-runtime$")) then "upstream"
     else "go" end) as $kind
  | select($kind != "unused" or $mode == "--all")
  | [.VulnerabilityID, .Severity, .PkgName,
     (if (.FixedVersion // "") == "" then "-" else .FixedVersion end), $kind]
  | @tsv
' "$json" | LC_ALL=C sort -u
