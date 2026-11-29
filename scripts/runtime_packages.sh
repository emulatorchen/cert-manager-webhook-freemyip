#!/bin/sh
# scripts/runtime_packages.sh — the OS packages the webhook image actually uses.
#
# The webhook is a static Go binary: it loads no shared library and starts no
# other program. What it takes from the image is the CA bundle it verifies TLS
# servers with. So the packages it uses are the ones that own those files, and
# the ones that own any library it would load, should it ever be linked
# dynamically. The weekly scan and the release pin packages and open CVE issues
# only for these; a CVE in any other package of the image cannot be reached
# through what the webhook does.
#
# Usage: runtime_packages.sh   (as root, in the runtime stage of the Dockerfile)
set -eu

webhook=/usr/local/bin/webhook
bundle=/etc/ssl/certs/ca-certificates.crt
for f in "$webhook" "$bundle"; do
    [ -e "$f" ] || { echo "runtime_packages.sh: $f is missing" >&2; exit 1; }
done

{
    echo "$webhook"
    echo "$bundle"
    # musl's ldd fails on a static binary, which is the expected case.
    ldd "$webhook" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "=>") { if ($(i+1) ~ /^\//) print $(i+1); next } }
                                      $1 ~ /^\// { print $1 }' || true
} | while read -r f; do
    readlink -f "$f"
done | sort -u | while read -r f; do
    apk info --who-owns "$f" 2>/dev/null | sed -n 's/.* is owned by \(.*\)-[^-]*-r[0-9]*$/\1/p'
done | sort -u
