#!/usr/bin/env bash
# scripts/validate.sh — supply-chain gate for .github/workflows/
#
# Encodes the harden-release-workflows rules as assertions so the same checks
# run locally and in CI. Exits non-zero on any failure.
#
# No python/pyyaml dependency — grep/sed/awk only, so it runs unchanged in an
# alpine CI container.
#
# Tools: actionlint and zizmor on PATH, or set TOOLS_DIR=<dir>.
# CI installs both with sha256 verification (the docker-nginx-lego pattern).

set -uo pipefail
# VALIDATE_ROOT points the rules at another tree: the rules gate's checkout of a
# pull request, or a test fixture without git.
cd "${VALIDATE_ROOT:-$(git rev-parse --show-toplevel)}" || exit 1

WF=".github/workflows"
TOOLS_DIR="${TOOLS_DIR:-}"
[ -n "$TOOLS_DIR" ] && PATH="$TOOLS_DIR:$PATH"

FAIL=0
ok()    { printf '  ok    %s\n' "$1"; }
bad()   { printf '  FAIL  %s\n' "$1"; FAIL=1; }
head_() { printf '\n== %s ==\n' "$1"; }

# triggers <file>: the names of a workflow's triggers, one per line. Accepts a
# quoted "on", a block of trigger keys (quoted or not), a scalar, an inline list
# (also spread over several lines) and an inline map.
triggers() {
  awk '
    function emit(v,    n, a, i, k) {
      gsub(/[][{},]/, " ", v); n = split(v, a, " ")
      for (i = 1; i <= n; i++) {
        k = a[i]
        if (k ~ /:$/) { sub(/:$/, "", k); print k }
        else if (k != "") print k
      }
    }
    { line = $0; if (line ~ /^ *#/) next; sub(/[ ]+#.*$/, "", line); gsub(/["\047]/, "", line) }
    inl { buf = buf " " line; if (line ~ /\]/) { emit(buf); inl = 0 }; next }
    !o && line ~ /^on:/ {
      v = line; sub(/^on: */, "", v)
      if (v ~ /^\[/ && v !~ /\]/) { inl = 1; buf = v; next }
      if (v != "") { emit(v); exit }
      o = 1; next
    }
    o && line ~ /^[^ ]/ { exit }
    o && match(line, /^  [A-Za-z_]+ *:/) { k = substr(line, RSTART, RLENGTH); gsub(/[ :]/, "", k); print k }
  ' "$1" | sort -u
}

# JOBS_AWK: the job reader the approval and secret rules share, put in front of
# a rule's own awk program. A job is a line '  <id>:' and its keys are lines
# '    <key>:'; rule 0b refuses every other way of writing them. For each job it
# keeps the environment (lowercase, "?" when it is not a plain name), the jobs
# it needs, its if: condition and the text of every ${{ }} in it (lowercase:
# GitHub ignores the case of secret names, functions and string comparisons).
# Its END block works out jcov[job]: the job runs only after the approval job
# (the awk variable APPROVAL) succeeded, directly or through other such jobs.
IFS= read -r -d '' JOBS_AWK <<'AWK'
  function jtrim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
  # The if: as a bare expression, or "!" when it cannot be read with certainty:
  # text around a ${{ }} makes GitHub read the whole if: as a string, and a #
  # can only be a comment there.
  function jexpr(c) {
    c = tolower(jtrim(c)); sub(/^[|>][-+]?/, "", c); c = jtrim(c)
    if (c ~ /^".*"$/) c = substr(c, 2, length(c) - 2)
    if (index(c, "${{")) {
      if (c !~ /^\$\{\{.*\}\}$/) return "!"
      c = substr(c, 4, length(c) - 5)
      if (index(c, "${{") || index(c, "}}")) return "!"
    }
    if (index(c, "#")) return "!"
    return jtrim(c)
  }
  # Splits c at each && outside parentheses and strings into jcj[1..n] and
  # returns n, or -1 when an || or an unbalanced parenthesis is outside them.
  function jconj(c,   i, ch, d, q, cur, n) {
    split("", jcj); d = 0; q = 0; cur = ""; n = 0
    for (i = 1; i <= length(c); i++) {
      ch = substr(c, i, 1)
      if (q) { cur = cur ch; if (ch == "\047") q = 0; continue }
      if (ch == "\047") q = 1
      else if (ch == "(") d++
      else if (ch == ")") { d--; if (d < 0) return -1 }
      else if (d == 0 && substr(c, i, 2) == "&&") { jcj[++n] = cur; cur = ""; i++; continue }
      else if (d == 0 && substr(c, i, 2) == "||") return -1
      cur = cur ch
    }
    if (d != 0 || q) return -1
    jcj[++n] = cur
    return n
  }
  # Whether job j needs job k and runs only if k succeeded. An if: without a
  # status function runs a job only when every job it needs succeeded. With one
  # (success, always, failure, cancelled) the if: must say so itself, as a
  # needs.<k>.result == 'success' joined to the rest with && at the top.
  function jafter(j, k,   c, n, i, t) {
    if (index(jneeds[j], " " tolower(k) " ") == 0) return 0
    c = jcond[j]
    if (c == "!") return 0
    if (c !~ /(success|always|failure|cancelled)[[:space:]]*\(/) return 1
    n = jconj(c)
    for (i = 1; i <= n; i++) {
      t = jcj[i]; gsub(/[[:space:]]/, "", t)
      if (t == "needs." tolower(k) ".result==\047success\047") return 1
    }
    return 0
  }
  {
    jline = $0; jx = ""
    if (jopen) {
      jp = index(jline, "}}")
      if (jp) { jx = substr(jline, 1, jp - 1); jline = substr(jline, jp + 2); jopen = 0 }
      else { jx = jline; jline = "" }
    }
    while ((jp = index(jline, "${{")) > 0) {
      jline = substr(jline, jp + 3); jq = index(jline, "}}")
      if (jq == 0) { jx = jx " " jline; jopen = 1; break }
      jx = jx " " substr(jline, 1, jq - 1); jline = substr(jline, jq + 2)
    }
    jx = tolower(jx)
  }
  /^jobs:/ { jin = 1; jcur = "" }
  jin && /^[^[:space:]#]/ && !/^jobs:/ { jin = 0; jcur = "" }
  jin && /^    [^ ]/ { jinif = 0; jinneeds = 0 }
  jin && /^  [A-Za-z_][A-Za-z0-9_-]*:/ {
    jcur = $1; sub(/:$/, "", jcur); jorder[++jm] = jcur; jinif = 0; jinneeds = 0
  }
  jin && jcur != "" && jinif && /^     / { jcond[jcur] = jcond[jcur] " " $0 }
  jin && jcur != "" && jinneeds && /^      - / {
    jv = $0; sub(/^      - /, "", jv); sub(/[[:space:]]#.*$/, "", jv); gsub(/["\047]/, "", jv)
    jneeds[jcur] = jneeds[jcur] tolower(jtrim(jv)) " "
  }
  jin && jcur != "" && /^    needs:/ {
    jv = $0; sub(/^    needs:/, "", jv); sub(/[[:space:]]#.*$/, "", jv); gsub(/[][,"\047]/, " ", jv)
    jv = tolower(jtrim(jv)); gsub(/[[:space:]]+/, " ", jv)
    jneeds[jcur] = " " jv; if (jv != "") jneeds[jcur] = jneeds[jcur] " "
    jinneeds = (jv == "")
  }
  jin && jcur != "" && /^    if:/ { jv = $0; sub(/^    if:/, "", jv); jcond[jcur] = jv; jinif = 1 }
  jin && jcur != "" && /^    environment:/ {
    jv = $0; sub(/^    environment:/, "", jv); sub(/[[:space:]]#.*$/, "", jv); jv = tolower(jtrim(jv))
    jenv[jcur] = (jv ~ /^[a-z0-9][a-z0-9_-]*$/) ? jv : "?"
  }
  jin && jcur != "" && /^    continue-on-error:/ { jcoe[jcur] = 1 }
  jin && jcur != "" { jsec[jcur] = jsec[jcur] " " jx }
  END {
    for (ji = 1; ji <= jm; ji++) {
      jj = jorder[ji]; jcond[jj] = jexpr(jcond[jj])
      # An approval that cannot fail approves nothing.
      if (jenv[jj] == APPROVAL && !(jj in jcoe)) jappr[jj] = 1
    }
    for (jpass = 1; jpass <= jm; jpass++) {
      jchanged = 0
      for (ji = 1; ji <= jm; ji++) {
        jj = jorder[ji]
        if (jj in jcov || jj in jappr) continue
        for (jk = 1; jk <= jm; jk++) {
          jo = jorder[jk]
          if ((jo in jappr || jo in jcov) && jafter(jj, jo)) { jcov[jj] = 1; jchanged = 1; break }
        }
      }
      if (!jchanged) break
    }
  }
AWK

# ── 0. the workflow directory holds only plain workflow files ────────────────
# Every rule below reads "$WF"/*.y*ml as text, and that glob skips a hidden
# file (.x.yml). Carriage returns or a byte-order mark change what the text
# rules see, not what GitHub runs. A symlink or a stray file such as a
# .gitignore is no workflow at all.
head_ "Workflow files are plain files the rules can read"
# A function, not a loop inside $( ): bash 3.2 cannot parse a case there.
plain_files() {
  local f n
  for f in "$WF"/* "$WF"/.[!.]* "$WF"/..?*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    n=$(basename "$f")
    if [ -L "$f" ] || [ ! -f "$f" ]; then echo "  FAIL  ${n}: not a regular file"; continue; fi
    case "$n" in
      .*.yml|.*.yaml) echo "  FAIL  ${n}: hidden, so the rules would not read it"; continue ;;
      *.yml|*.yaml)   ;;
      *)              echo "  FAIL  ${n}: not a workflow file"; continue ;;
    esac
    if LC_ALL=C grep -q "$(printf '\r')" "$f"; then echo "  FAIL  ${n}: carriage returns"; fi
    if [ "$(head -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "efbbbf" ]; then echo "  FAIL  ${n}: byte-order mark"; fi
  done
}
plain=$(plain_files)
if [ -n "$plain" ]; then printf '%s\n' "$plain"; FAIL=1; else ok "only plain .yml/.yaml files"; fi

# ── 0b. jobs are written in the one layout the rules read ────────────────────
# The rules read jobs as text: a job is a line '  <id>:', its keys are lines
# '    <key>:' and what a key holds starts six spaces in. YAML can write the same
# job in other ways (a quoted key, another indentation, a flow map, an anchor,
# an alias, a tag or a merge key), and each one would hide a job, its
# environment or its permissions from the rules, so every other way is
# refused. An environment is named plainly and in lowercase, as GitHub ignores
# the case of the name.
head_ "Jobs are written in the layout the rules read"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" '
    function no(m) { printf "  FAIL  %s:%d %s\n", F, NR, m }
    BEGIN { blk = -1 }
    /^[[:space:]]*$/ { next }
    { ind = match($0, /[^ ]/) - 1; c = substr($0, ind + 1, 1) }
    # The text of a | or > block is no YAML.
    blk >= 0 && ind > blk { next }
    { blk = -1 }
    c == "\t" && ind < 8 { no("indented with a tab"); next }
    c == "#" { next }
    $0 ~ /^[[:space:]]*(-[[:space:]]+)?["\047]?[A-Za-z0-9_.-]+["\047]?[[:space:]]*:[[:space:]]+[&*!]/ ||
    $0 ~ /^[[:space:]]*-[[:space:]]+[&*!]/ || $0 ~ /^[[:space:]]*(-[[:space:]]+)?<<[[:space:]]*:/ {
      no("a YAML anchor, alias, tag or merge key")
    }
    $0 ~ /:[[:space:]]+[|>][-+0-9]*[[:space:]]*(#.*)?$/ { blk = ind }
    ind == 0 {
      injobs = ($0 ~ /^jobs:[[:space:]]*(#.*)?$/); want = 0; text = 0
      if (!injobs && $0 ~ /^["\047]?jobs["\047]?[[:space:]]*:/) no("jobs: not written as \"jobs:\"")
      next
    }
    !injobs { next }
    want && ind != want { no("expected " want " spaces of indentation here, not " ind) }
    { want = 0 }
    # What a key with a value on its own line goes on to hold: a block of text,
    # a plain value or a flow list over several lines.
    text && ind > 4 { next }
    { text = 0 }
    ind == 2 {
      if ($0 ~ /^  [A-Za-z_][A-Za-z0-9_-]*:[[:space:]]*(#.*)?$/) want = 4
      else no("a job not written as \"  <id>:\"")
      next
    }
    ind == 4 {
      if ($0 !~ /^    [a-z][a-z0-9_-]*:([[:space:]]|$)/) { no("a job key not written as \"    <key>:\""); next }
      v = $0; sub(/^    [a-z0-9_-]+:[[:space:]]*/, "", v); sub(/[[:space:]]+#.*$/, "", v)
      if (v == "") want = 6
      else if (v ~ /^\{/ && v !~ /^\{[[:space:]]*\}$/) no("a job key holding a flow map")
      else text = 1
      if ($0 ~ /^    environment:/ && v !~ /^[a-z0-9][a-z0-9_-]*$/) no("an environment not named plainly in lowercase")
      next
    }
    # One level down a key may be quoted ("id-token"); the rules that read
    # these keys drop the quotes.
    ind == 6 {
      if ($0 !~ /^      (- |["\047]?[A-Za-z_][A-Za-z0-9_-]*["\047]?:([[:space:]]|$))/) no("a key under a job not written plainly")
      next
    }
    ind < 6 { no(ind " spaces of indentation among the jobs") }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_layout.txt
if [ -s /tmp/_layout.txt ]; then cat /tmp/_layout.txt; FAIL=1; else ok "every job in the plain layout"; fi
rm -f /tmp/_layout.txt

# ── 1. actionlint (also validates YAML syntax) ───────────────────────────────
head_ "actionlint / YAML syntax"
if command -v actionlint >/dev/null 2>&1; then
  # actionlint shells out to shellcheck for run: blocks and silently skips it
  # when absent. CI runners have it, so without this warning a local pass can
  # disagree with CI — which is exactly how SC2129 reached a pull request.
  command -v shellcheck >/dev/null 2>&1 \
    || echo "  warn  shellcheck missing — run: blocks will NOT be linted here, but will be in CI"
  if out=$(actionlint "$WF"/*.y*ml 2>&1); then ok "no findings"; else bad "findings:"; echo "$out"; fi
else
  bad "actionlint not installed"
fi

# ── 2. every external action pinned to a 40-hex SHA with a version comment ───
head_ "Rule 1 — actions pinned to commit SHAs"
grep -rh 'uses:' "$WF" 2>/dev/null | while IFS= read -r line; do
  ref=$(printf '%s' "$line" | sed 's/.*uses:[[:space:]]*//; s/[[:space:]]*#.*//')
  case "$ref" in ./*|docker://*|'') continue ;; esac
  sha=${ref##*@}
  if grep -qE '^[0-9a-f]{40}$' <<< "$sha"; then
    grep -q '#' <<< "$line" \
      && printf '  ok    %s\n' "$ref" \
      || printf '  FAIL  %s pinned but has no version comment\n' "$ref"
  else
    printf '  FAIL  %s is not a 40-char SHA pin\n' "$ref"
  fi
done > /tmp/_pin.txt
cat /tmp/_pin.txt; grep -q FAIL /tmp/_pin.txt && FAIL=1; rm -f /tmp/_pin.txt

# ── 2b. build helper images pinned by digest ─────────────────────────────────
#
# A pinned action can still run an unpinned image. setup-qemu starts
# tonistiigi/binfmt:latest privileged by default, and that image registers the
# interpreters every non-native RUN step of a multi-arch build goes through;
# setup-buildx boots a moby/buildkit image that does the build itself. A
# replaced image could change what gets built and still be attested, so both
# must name their image by digest, and nothing else may set QEMU or buildx up.
#
# Read line by line, so the rule is defensive about form: comments decide
# nothing, keys may be quoted, a step ends where the indentation falls back to
# its dash, only inputs under the step's own with: count, and every buildkit
# image= in driver-opts must be pinned, not just one of them.
head_ "Build helper images pinned by digest"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function pinned(s) { return match(s, /@sha256:[0-9a-f]+/) && RLENGTH == 72 }
    function report(good, what, okmsg, badmsg) {
      printf "  %s  %s:%d %s %s\n", (good ? "ok  " : "FAIL"), F, start, what, (good ? okmsg : badmsg)
    }
    function close_step() {
      if (kind == "qemu")
        report(img_ok && !img_bad, "setup-qemu", "image pinned",
               "without a digest-pinned image: (tonistiigi/binfmt:<tag>@sha256:...)")
      else if (kind == "buildx")
        report(img_ok && !img_bad, "setup-buildx", "buildkit pinned",
               "without a digest-pinned buildkit image (driver-opts: image=moby/buildkit:<tag>@sha256:...)")
      kind = ""; img_ok = 0; img_bad = 0; with_ind = -1; dopts_ind = -1
    }
    # One input value: image (qemu) or every image= in driver-opts (buildx).
    function check_value(key, v,    rest) {
      if (kind == "qemu" && key == "image") { if (pinned(v)) img_ok = 1; else img_bad = 1 }
      if (kind == "buildx" && key == "driver-opts") {
        rest = v
        # Keep the match position: pinned() calls match() itself and would
        # reset RSTART/RLENGTH, and this loop would never move forward.
        while (match(rest, /image=[^ ,]+/)) {
          s = RSTART; l = RLENGTH
          if (pinned(substr(rest, s, l))) img_ok = 1; else img_bad = 1
          rest = substr(rest, s + l)
        }
      }
    }
    BEGIN { with_ind = -1; dopts_ind = -1; last_dash = -1 }
    {
      line = $0
      if (line ~ /^ *#/ || line ~ /^ *$/) next
      sub(/[ ]+#.*$/, "", line); gsub(/["\047]/, "", line)
      i = ind(line)
      if (kind != "" && i <= step_ind) close_step()
      if (line ~ /^ *- /) last_dash = i
      if (match(line, /uses: *[^ ,}]+/)) {
        u = substr(line, RSTART, RLENGTH); sub(/uses: */, "", u); a = tolower(u); sub(/@.*/, "", a)
        if (a == "docker/setup-qemu-action" || a == "docker/setup-buildx-action") {
          kind = (a ~ /qemu/) ? "qemu" : "buildx"; start = NR
          step_ind = (line ~ /^ *- /) ? i : last_dash
          # A flow-style with: { ... } on the same line.
          if (match(line, /with: *\{.*\}/)) {
            w = substr(line, RSTART, RLENGTH)
            if (match(w, /image: *[^,}]+/)) check_value("image", substr(w, RSTART + 6, RLENGTH - 6))
            if (match(w, /driver-opts: *[^,}]+/)) check_value("driver-opts", substr(w, RSTART + 12, RLENGTH - 12))
          }
        } else if (a ~ /qemu|buildx/) {
          printf "  FAIL  %s:%d %s sets up QEMU or buildx itself; use the pinned docker/setup-* steps\n", F, NR, u
        }
        next
      }
      if (kind == "") next
      if (with_ind >= 0 && i <= with_ind) { with_ind = -1; dopts_ind = -1 }
      if (dopts_ind >= 0 && i <= dopts_ind) dopts_ind = -1
      if (line ~ /^ *with: *$/) { with_ind = i; next }
      if (with_ind < 0) next
      if (dopts_ind >= 0) { check_value("driver-opts", line); next }
      if (match(line, /^ *[A-Za-z_-]+ *:/)) {
        key = substr(line, RSTART, RLENGTH); gsub(/[ :]/, "", key)
        v = line; sub(/^ *[A-Za-z_-]+ *: */, "", v)
        if (key == "driver-opts" && v ~ /^[|>]/) { dopts_ind = i; next }
        check_value(key, v)
      }
    }
    END { if (kind != "") close_step() }
  ' "$f"
done > /tmp/_img.txt
cat /tmp/_img.txt; grep -q FAIL /tmp/_img.txt && FAIL=1; rm -f /tmp/_img.txt

# ── 3. no workflow-level write permission (must be job-scoped) ───────────────
head_ "Rule 4 — write permissions are job-scoped"
for f in "$WF"/*.y*ml; do
  # write-all, or a flow map, on the permissions: line itself counts too.
  w=$(awk '
    /^["\047]?permissions["\047]?[[:space:]]*:/ { inblk=1; v=$0; sub(/[[:space:]]#.*$/, "", v); if (v ~ /write/) print; next }
    inblk && /^[^[:space:]]/ {inblk=0}
    inblk && /:[[:space:]]*["\047]?write/ {print}
  ' "$f")
  if [ -z "$w" ]; then ok "$(basename "$f"): none"
  else bad "$(basename "$f"): workflow-level write permission"; printf '%s\n' "$w" | sed 's/^/        /'; fi
done

# ── 4. no publish credentials in pull_request-triggered workflows ────────────
head_ "Rule 2 — no publish credentials in PR-triggered workflows"
for f in "$WF"/*.y*ml; do
  grep -qE '^pull_request(_target)?$' <<< "$(triggers "$f")" || continue
  # Needles are written with an explicit space class before the colon so this
  # line does not itself look like a leaked credential to the outbound guard.
  hits=$(grep -nE 'password[[:space:]]*:|NODE_AUTH[_]TOKEN|PYPI_API[_]TOKEN|OSSRH[_]PASSWORD|push:[[:space:]]*true' "$f")
  if [ -z "$hits" ]; then ok "$(basename "$f"): clean"
  else bad "$(basename "$f"): PR-triggered and carries publish capability"; printf '%s\n' "$hits" | sed 's/^/        /'; fi
done

# ── 4b. every job states its own permissions ─────────────────────────────────
#
# A job with no `permissions:` block inherits the workflow default. That is fine
# until someone widens the default for one job's benefit and silently widens
# every other job with it — the token escalation nobody reviews, because the
# diff touches one line far away from the job it affects. Stating them per job
# makes the blast radius of any such change exactly one job.
#
# Jobs that call a reusable workflow are held to it too. GitHub supports
# `permissions:` on them, and it matters more there: a called workflow can only
# narrow the token its caller hands it, so the caller's block is the ceiling
# for every job inside.
head_ "Permissions are declared per job, never inherited"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" '
    /^jobs:/ {injobs=1; next}
    injobs && /^  #/ { next }
    injobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      if (job != "") flush()
      job=$1; sub(/:$/,"",job); perms=0; reusable=0; next
    }
    injobs && /^    permissions:/ { perms=1 }
    injobs && /^    uses:/ { reusable=1 }
    function flush() {
      if (perms) printf "  ok    %s:%s%s\n", F, job, (reusable ? " (reusable-workflow caller)" : "")
      else printf "  FAIL  %s:%s inherits the workflow default\n", F, job
    }
    END { if (job != "") flush() }
  ' "$f"
done > /tmp/_perm.txt
cat /tmp/_perm.txt; grep -q FAIL /tmp/_perm.txt && FAIL=1; rm -f /tmp/_perm.txt

# ── 4c. the published page is inert ──────────────────────────────────────────
#
# docs/pages/ is copied verbatim onto gh-pages by the release, so whatever is
# there is served from the project's own origin. A third-party script, an
# iframe, or a form on that page would be a credential-phishing surface wearing
# this project's URL — and it would arrive through an ordinary-looking docs
# commit rather than anything the release would question.
#
# Inline <script type="application/ld+json"> is structured metadata, carries no
# code, and is allowed. Everything else with a src, and every event handler, is
# not.
head_ "Published pages carry no executable or third-party content"
if [ -d docs/pages ]; then
  for f in docs/pages/*.html; do
    [ -e "$f" ] || continue
    bad=""
    grep -qiE '<script[^>]+src=' "$f"                         && bad="${bad} external-script"
    grep -qiE '<iframe|<object|<embed' "$f"                   && bad="${bad} embedded-frame"
    grep -qiE '<form|formaction=' "$f"                        && bad="${bad} form"
    grep -qiE ' on[a-z]+=' "$f"                               && bad="${bad} inline-event-handler"
    grep -qiE 'javascript:|vbscript:' "$f"                    && bad="${bad} script-url"
    # rel="stylesheet" specifically. A canonical or alternate <link> carries no
    # code and is exactly what the page is supposed to have.
    grep -qiE '<link[^>]+rel="stylesheet"' "$f" \
      && grep -qiE '<link[^>]+rel="stylesheet"[^>]+href="https?://' "$f" \
      && bad="${bad} external-stylesheet"
    # An inline <script> is allowed only for ld+json. -F, not a regex: `\+` in a
    # basic regular expression means "one or more d", not a literal plus, which
    # made this flag the very page it was written to allow.
    if grep -qiE '<script' "$f" && grep -qvF 'application/ld+json' <<< "$(grep -iE '<script' "$f")"; then
      bad="${bad} inline-script"
    fi
    if [ -z "$bad" ]; then ok "$(basename "$f"): inert"; else bad "$(basename "$f"):${bad}"; fi
  done
else
  ok "no published pages"
fi

# ── 5. publishing jobs sit behind the approval environment ───────────────────
#
# `environment:` alone is NOT the check. The approval and the publish
# credentials live in different environments on purpose — the reviewer sits on
# release-approval, the Docker Hub token sits on release, which carries no
# reviewer so that seven publishing jobs do not mean seven prompts. Treating
# any environment as "gated" would therefore pass a job that publishes with
# nobody approving anything. What has to hold is that every publishing job is,
# or descends from, a job in APPROVAL_ENV (JOBS_AWK's jcov).
head_ "Rule 4/5 — publishing jobs sit behind the approval environment"
APPROVAL_ENV="${APPROVAL_ENV:-release-approval}"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="$APPROVAL_ENV" "$JOBS_AWK"'
    # A comment block at job indentation introduces the job BELOW it, not the
    # one above. Buffering those and handing them to the next job is what stops
    # a comment mentioning another job being read as part of this one — which
    # made one job look gated and another look like it published.
    /^jobs:/ {injobs=1; next}
    injobs && /^  #/ { pend = pend $0 "\n"; next }
    injobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      if (job != "") flush()
      job=$1; sub(/:$/,"",job); body=pend; pend=""; next
    }
    injobs { if (pend != "") { body = body pend; pend = "" } body = body $0 "\n" }

    function flush() { bodies[job] = body; order[++n] = job }
    END {
      if (job != "") flush()
      # Reachability, not just direct needs (jcov). A publishing job four hops
      # below the approval is still governed by it, and checking one hop would
      # have forced every job to declare the environment — the seven-prompt
      # problem this split exists to solve.
      for (i = 1; i <= n; i++) {
        j = order[i]; b = bodies[j]
        pub = (b ~ /push:[[:space:]]*true/) || (b ~ /helm push/) \
              || (b ~ /gh release create/) || (b ~ /imagetools create/)
        if (!pub) continue
        # A job may opt out with a marker naming its reason. Only for work that
        # publishes nothing anyone would pull.
        if (b ~ /no-release-gate:/) { printf "  ok    %s:%s exempt, see marker\n", F, j; continue }
        if (j in jappr) { printf "  ok    %s:%s is the approval job\n", F, j; continue }
        if (j in jcov)  { printf "  ok    %s:%s behind %s\n", F, j, APPROVAL; continue }
        printf "  FAIL  %s:%s publishes without %s upstream\n", F, j, APPROVAL
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_env.txt
[ -s /tmp/_env.txt ] && cat /tmp/_env.txt || echo "  ok    no publishing jobs found"
grep -q FAIL /tmp/_env.txt && FAIL=1; rm -f /tmp/_env.txt

# ── 6. no untrusted context expanded inside run: blocks ──────────────────────
# Tracks run: blocks by indentation. Expansions in with:/env:/if: are fine —
# only shell interpolation is an injection sink.
head_ "Template injection — no \${{ }} in run: blocks"
for f in "$WF"/*.y*ml; do
  awk -v F="$f" '
    match($0, /^[[:space:]]*/) { ind = RLENGTH }
    /^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[|>]?[[:space:]]*$/ ||
    /^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[^|>[:space:]]/ {
      # In "- run: |" the key sits after the dash, so the keys of the step
      # (env:, if:) are indented to the key, not to the dash. Measuring from the
      # dash read the env: block below such a step as part of its script.
      inrun = 1; runind = ind
      if (match($0, /^[[:space:]]*-[[:space:]]+/)) runind = RLENGTH
      # A one-line run: is its own script. Check the line itself, which the
      # block logic below never sees.
      if ($0 ~ /run:[[:space:]]*[^|>[:space:]]/ && $0 ~ /\$\{\{/) printf "%s:%d:%s\n", F, NR, $0
      next
    }
    inrun && ind <= runind && NF > 0 { inrun = 0 }
    # Any expansion, not a list of contexts. Naming contexts is how this
    # missed ${{ needs.*.result }} in the status jobs, which zizmor caught
    # and this did not.
    inrun && /\$\{\{/ {
      printf "%s:%d:%s\n", F, NR, $0
    }
  ' "$f"
done > /tmp/_ti.txt
if [ -s /tmp/_ti.txt ]; then
  bad "expansions inside run: — pass via env: instead"; sed 's/^/        /' /tmp/_ti.txt
else
  ok "none"
fi
rm -f /tmp/_ti.txt

# ── 7. every checkout sets persist-credentials: false ────────────────────────
head_ "artipacked — checkout must not persist credentials"
# Anchored to the start of the line so a *comment* mentioning either string
# is not counted as one. An off-by-one here reads as a checkout missing the
# setting, which is the one finding in this file that must never be noise.
n_co=$(grep -rhE '^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*actions/checkout@' "$WF" 2>/dev/null | wc -l | tr -d ' ')
n_pc=$(grep -rhE '^[[:space:]]*persist-credentials:[[:space:]]*false' "$WF" 2>/dev/null | wc -l | tr -d ' ')
if [ "$n_co" = "$n_pc" ]; then ok "$n_pc/$n_co checkouts set persist-credentials: false"
else bad "$n_pc/$n_co checkouts set persist-credentials: false"; fi

# ── 8. concurrency declared ──────────────────────────────────────────────────
head_ "concurrency"
for f in "$WF"/*.y*ml; do
  if grep -q '^concurrency:' "$f"; then ok "$(basename "$f")"; else bad "$(basename "$f"): no concurrency group"; fi
done

# ── 9. release workflow is human-triggered only ──────────────────────────────
# A tag push is not an explicit release decision: anything that can create a
# ref can start it. workflow_dispatch forces a person to press the button.
#
# Withdrawing a release deletes published tags, so it is held to the same rule,
# and any trigger but workflow_dispatch counts: workflow_run, repository_dispatch
# or pull_request_target start a run that no person chose just as push does.
head_ "Rule 3 — release and withdraw run only on workflow_dispatch"
for f in "$WF"/release.y*ml "$WF"/withdraw_release.y*ml; do
  [ -e "$f" ] || continue
  trig=$(triggers "$f")
  grep -qx 'workflow_dispatch' <<< "$trig" || bad "$(basename "$f"): no workflow_dispatch trigger"
  other=$(grep -v '^$' <<< "$trig" | grep -vx 'workflow_dispatch' | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$other" ]; then
    bad "$(basename "$f"): triggers other than workflow_dispatch: ${other}"
  else
    ok "$(basename "$f"): workflow_dispatch only"
  fi
done

# ── 10. a cancelled or failed release is reverted ────────────────────────────
# Something must run when a release stops part-way after its first push, and
# undo it. That is the rollback_* jobs, in the same run, running the same
# scripts/withdraw/ steps as the withdraw workflow. The Docker Hub version tag,
# the only write that cannot be undone, is created last and in one step, so
# everything a stopped release can have written is reversible.
#
# Checked as a property: some cleanup_* or rollback* job runs with always(), so
# it still runs when the workflow is cancelled, and its condition takes a
# cancelled push into account.
head_ "Rule 6 — a cancelled or failed release is reverted"
for f in "$WF"/release.y*ml; do
  [ -e "$f" ] || continue
  hit=$(awk '
    /^  (rollback[A-Za-z0-9_]*|cleanup_[A-Za-z0-9_]+):[[:space:]]*$/ { injob=1; body=""; next }
    injob && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { injob=0 }
    injob { body = body $0 "\n" }
    injob && /^    (uses|steps):/ {
      if (body ~ /always\(\)/ && body ~ /cancelled/) { print "yes"; exit }
    }
  ' "$f")
  if [ "$hit" = "yes" ]; then
    ok "$(basename "$f"): a rollback runs on cancellation and failure"
  else
    bad "$(basename "$f"): nothing reverts a release cancelled or failed after its first push"
  fi
done

# ── 11. published images carry provenance and an SBOM ────────────────────────
head_ "Supply chain — published images are attested"
for f in "$WF"/release.y*ml; do
  [ -e "$f" ] || continue
  if grep -qE 'push:[[:space:]]*true' "$f"; then
    if grep -qE '^[[:space:]]*provenance:' "$f"; then ok "$(basename "$f"): provenance set"
    else bad "$(basename "$f"): pushes without provenance:"; fi
    if grep -qE '^[[:space:]]*sbom:' "$f"; then ok "$(basename "$f"): sbom set"
    else bad "$(basename "$f"): pushes without sbom:"; fi
  fi
done

# ── 12. Docker Hub credentials only inside environment-gated jobs ────────────
# Only credentials are gated. A repository variable holding the Docker Hub
# repository name is not one, so this matches secrets.DOCKERHUB* specifically.
#
# Two environments are allowed, and they are not interchangeable:
#   release            — the registry token, which can push and delete tags.
#   dockerhub-metadata — the account password, which the Hub web API demands
#                        for the description and which can do anything the
#                        account can. It is deliberately NOT in `release`, so
#                        no publishing job can read it.
#
# Secret names are matched in lowercase, as GitHub ignores their case. Reading
# a secret any other way than secrets.<NAME> is refused by rule 12a.
head_ "Rule 4 — Docker Hub credentials only in environment-gated jobs"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="${APPROVAL_ENV:-release-approval}" "$JOBS_AWK"'
    END {
      for (i = 1; i <= jm; i++) {
        j = jorder[i]; x = jsec[j]
        if (x !~ /secrets\.dockerhub/) continue
        if (jenv[j] != "release" && jenv[j] != "dockerhub-metadata") {
          printf "  FAIL  %s:%s uses Docker Hub credentials outside a gated environment\n", F, j
          continue
        }
        # The account password is strictly narrower than the rest: only the
        # metadata environment may hold it.
        if (x ~ /secrets\.dockerhub_password/ && jenv[j] != "dockerhub-metadata") {
          printf "  FAIL  %s:%s reads DOCKERHUB_PASSWORD outside environment: dockerhub-metadata\n", F, j
          continue
        }
        printf "  ok    %s:%s gated\n", F, j
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_dh.txt
[ -s /tmp/_dh.txt ] && cat /tmp/_dh.txt || echo "  ok    no Docker Hub usage found"
grep -q FAIL /tmp/_dh.txt && FAIL=1; rm -f /tmp/_dh.txt

# ── 12a. secrets are read by name, inside a job ──────────────────────────────
# The secret rules see a secret only as secrets.<NAME>. secrets['NAME'],
# secrets[some.value] and toJSON(secrets) read the same secrets, or all of
# them, under no name the rules could check. A secret read outside a job (the
# workflow's own env:) reaches every job without any of them naming it.
head_ "Secrets are read as secrets.<NAME>, inside a job"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" "$JOBS_AWK"'
    jx != "" {
      y = jx; gsub(/secrets\.[a-z0-9_]+/, "", y)
      if (y ~ /(^|[^a-z0-9_.])secrets([^a-z0-9_]|$)/) printf "  FAIL  %s:%d reads secrets other than as secrets.<NAME>\n", F, NR
      y = jx " "; gsub(/secrets\.github_token[^a-z0-9_]/, " ", y)
      if (jcur == "" && y ~ /secrets\./) printf "  FAIL  %s:%d reads a secret outside a job\n", F, NR
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_byname.txt
if [ -s /tmp/_byname.txt ]; then cat /tmp/_byname.txt; FAIL=1; else ok "every secret read by name inside a job"; fi
rm -f /tmp/_byname.txt

# ── 12b. every non-GITHUB_TOKEN secret sits behind an environment ────────────
# A workflow_dispatch can be started from any ref by anyone with write access,
# so a repository secret used by an ungated job is readable by whatever code
# that branch happens to contain. An environment with a branch policy is the
# only thing that stops it.
#
# FREEMYIP_TOKEN and CERTBOT_EMAIL are the deliberate exceptions: they have to
# be reachable from pull request jobs, and neither can publish anything — the
# token writes one TXT record, the address registers with Let's Encrypt staging.
head_ "Secrets other than GITHUB_TOKEN are environment-gated"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="${APPROVAL_ENV:-release-approval}" "$JOBS_AWK"'
    END {
      for (i = 1; i <= jm; i++) {
        j = jorder[i]; x = jsec[j]; priv = 0
        while (match(x, /secrets\.[a-z0-9_]+/)) {
          s = substr(x, RSTART + 8, RLENGTH - 8); x = substr(x, RSTART + RLENGTH)
          if (s !~ /^(github_token|freemyip_token|certbot_email|dockerhub_username)$/) priv = 1
        }
        if (!priv) continue
        if (jenv[j] != "") printf "  ok    %s:%s gated\n", F, j
        else               printf "  FAIL  %s:%s reads a privileged secret without an environment\n", F, j
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_sec.txt
[ -s /tmp/_sec.txt ] && cat /tmp/_sec.txt || echo "  ok    no privileged secrets outside GITHUB_TOKEN"
grep -q FAIL /tmp/_sec.txt && FAIL=1; rm -f /tmp/_sec.txt

# ── 12b. credential environments are reachable only through the approval ─────
#
# `release` carries no reviewer of its own — the reviewer sits
# on release-approval, so one decision covers a whole release instead of one
# prompt per job. That makes the environment check above necessary but not
# sufficient: any job on the default branch that declares `environment: release` receives the
# Docker Hub publish token, approved or not. What has to hold is that every such
# job is the approval job or descends from it through `needs`.
#
# dockerhub-metadata is listed too: the Docker Hub account password is used
# only by a release or a withdrawal, after the approval, and by nothing that
# runs on its own.
#
# "Descends from it" means runs only once the approval succeeded (JOBS_AWK's
# jcov): a job with if: always() also runs after the approval was rejected.
# An environment that is not a plain name ("?") may be any of them.
head_ "Credential environments are reachable only through the approval"
CRED_ENVS="${CRED_ENVS:-release dockerhub-metadata}"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="${APPROVAL_ENV:-release-approval}" -v CRED="$CRED_ENVS" "$JOBS_AWK"'
    BEGIN { n = split(CRED, c, " "); for (i = 1; i <= n; i++) cred[c[i]] = 1; cred["?"] = 1 }
    END {
      for (i = 1; i <= jm; i++) {
        j = jorder[i]
        if (jenv[j] == APPROVAL && (j in jcoe))
          printf "  FAIL  %s:%s is the approval with continue-on-error, so it cannot stop anything\n", F, j
        if (!(jenv[j] in cred)) continue
        if (j in jcov) printf "  ok    %s:%s (%s) behind %s\n", F, j, jenv[j], APPROVAL
        else           printf "  FAIL  %s:%s reads the %s environment without passing %s\n", F, j, jenv[j], APPROVAL
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_cred.txt
[ -s /tmp/_cred.txt ] && cat /tmp/_cred.txt || echo "  ok    no job uses a credential environment"
grep -q FAIL /tmp/_cred.txt && FAIL=1; rm -f /tmp/_cred.txt

# ── 12c. package write access is reachable only through the approval ─────────
#
# A run's GITHUB_TOKEN with packages: write can publish to this repository's
# packages — and, because GitHub gives the publishing repository the admin role
# on them, delete their versions. That is how the release publishes and how
# rollback and withdraw remove versions without any personal token. It is not
# an environment secret, so the rule above cannot see it: this one holds every
# job asking for packages: write to the same standard — the approval job, or
# downstream of it through `needs` (JOBS_AWK's jcov). write-all includes it.
head_ "Package write access is reachable only through the approval"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="${APPROVAL_ENV:-release-approval}" "$JOBS_AWK"'
    /^jobs:/ {injobs=1; next}
    injobs && /^  #/ { next }
    injobs && /^  [A-Za-z0-9_-]+:/ { job=$1; sub(/:$/,"",job); inperm=0; next }
    injobs && job != "" && /^    permissions:/ { inperm=1; if ($0 ~ /write-all/) pw[job]=1; next }
    injobs && job != "" && inperm && /^    [a-z]/ { inperm=0 }
    injobs && job != "" && inperm && /^      ["\047]?(packages|actions)["\047]?:[[:space:]]*["\047]?write/ { pw[job]=1 }
    END {
      for (i = 1; i <= jm; i++) {
        j = jorder[i]
        if (!(j in pw)) continue
        if (j in jcov || j in jappr) printf "  ok    %s:%s packages: write behind %s\n", F, j, APPROVAL
        else printf "  FAIL  %s:%s asks for packages: write without passing %s\n", F, j, APPROVAL
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_pkg.txt
[ -s /tmp/_pkg.txt ] && cat /tmp/_pkg.txt || echo "  ok    no job asks for packages: write"
grep -q FAIL /tmp/_pkg.txt && FAIL=1; rm -f /tmp/_pkg.txt

# ── 12d. no job may start workflows, and nothing is a called workflow ────────
# actions: write lets a job start any workflow in the repository. The release
# used it once, to start the withdrawal of a failed release as a separate run;
# the rollback now runs in the release's own run, so nothing needs it.
# No workflow here is called by another: a called workflow's jobs never
# received their environments' secrets.
head_ "No job can start workflows; nothing is a called workflow"
awjobs=$(awk '/^jobs:/{j=1;next} j && /^  [A-Za-z0-9_-]+:[[:space:]]*$/{job=$1} j && (/^      ["\047]?actions["\047]?:[[:space:]]*["\047]?write/ || /^    permissions:[[:space:]]*write-all/){print FILENAME":"job}' "$WF"/*.y*ml)
if [ -z "$awjobs" ]; then ok "no job has actions: write"; else bad "jobs that can start workflows: $(printf '%s' "$awjobs" | tr '\n' ' ')"; fi
calls=$(grep -rnE '^[[:space:]]+uses:[[:space:]]*\./\.github/workflows/' "$WF" 2>/dev/null || true)
if [ -z "$calls" ]; then ok "no job calls another workflow"
else bad "a job calls another workflow — its environment secrets would not arrive:"; printf '%s\n' "$calls" | sed 's/^/        /'; fi
callable=$(grep -lE '^[[:space:]]+workflow_call:' "$WF"/*.y*ml 2>/dev/null || true)
if [ -z "$callable" ]; then ok "no workflow is callable"; else bad "callable workflows: ${callable}"; fi

# ── 12e. a failed gh call is judged by its exit status ───────────────────────
# On an error, gh prints the response body — the error JSON — to stdout. So
# `x=$(gh api ... || true)` or `|| echo 0` keeps that error text as if it were
# the answer: a missing file's error read as its sha, a 404 read as a count.
# Every gh subcommand, not only gh api: `gh pr list ... || true` reads a
# failure as an empty list just the same.
# Continuation lines are joined first, so a call split over lines is caught.
head_ "gh results are judged by exit status, never by a fallback in the substitution"
for f in "$WF"/*.y*ml scripts/*.sh scripts/withdraw/*.sh; do
  awk -v F="$f" '
    # Comments are prose, and may quote the pattern — as this rule does.
    buf == "" && /^[[:space:]]*#/ { next }
    { line = $0; if (buf != "") { buf = buf " " line } else { buf = line; start = NR } }
    /\\$/ { sub(/\\$/, "", buf); next }
    { if (buf ~ /\$\(gh [a-z]/ && buf ~ /\|\|[[:space:]]*(true|echo)[^)]*\)/) printf "%s:%d\n", F, start; buf = "" }
  ' "$f"
done > /tmp/_ghfb.txt
if [ -s /tmp/_ghfb.txt ]; then bad "gh with an in-substitution fallback:"; sed 's/^/        /' /tmp/_ghfb.txt; else ok "none"; fi
rm -f /tmp/_ghfb.txt

# ── 12f. every undo job waits for its own approval ───────────────────────────
# Approving a release is not approving its deletion. The rollback_* jobs of a
# release and the withdraw_* jobs of a withdrawal remove what was published, so
# each must need its confirm job directly and run only once that job succeeded,
# and the confirm job must sit in the approval environment. Reachability alone
# (rule 5) would pass a rollback job hanging off the release's own approval.
head_ "Every undo job waits for its own approval"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v APPROVAL="${APPROVAL_ENV:-release-approval}" '
    /^jobs:/ {injobs=1; next}
    injobs && /^  #/ { next }
    injobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { job=$1; sub(/:$/,"",job); order[++m]=job; next }
    injobs && job != "" && /^    needs:/ { needs[job] = $0 }
    injobs && job != "" && /^    if:/ { cond[job] = $0 }
    injobs && job != "" && /^    environment:/ { env[job] = $2 }
    END {
      for (i = 1; i <= m; i++) {
        j = order[i]
        if (j !~ /^(rollback|withdraw)_/ || j == "rollback_plan" || j == "rollback_confirm") continue
        c = (j ~ /^rollback_/) ? "rollback_confirm" : "confirm"
        if (env[c] != APPROVAL) { printf "  FAIL  %s:%s — %s is not in %s\n", F, j, c, APPROVAL; continue }
        if (needs[j] !~ ("[[ ,]" c "[],]") || index(cond[j], "needs." c ".result == '\''success'\''") == 0)
          printf "  FAIL  %s:%s does not wait for %s\n", F, j, c
        else
          printf "  ok    %s:%s waits for %s\n", F, j, c
      }
    }
  ' "$f"
done > /tmp/_undo.txt
[ -s /tmp/_undo.txt ] && cat /tmp/_undo.txt || echo "  ok    no undo jobs"
grep -q FAIL /tmp/_undo.txt && FAIL=1; rm -f /tmp/_undo.txt

# ── 12g. nothing pushes to the default branch ────────────────────────────────
# The default branch changes through reviewed pull requests only; its ruleset
# refuses anything else. A workflow that pushes to it, or writes a file on it
# through the contents API, is either broken the day it runs or bypassing the
# review, so neither is allowed anywhere. Tags come from `gh release create`,
# and automation that proposes a change opens a pull request.
head_ "Nothing pushes to the default branch"
for f in "$WF"/*.y*ml scripts/*.sh scripts/withdraw/*.sh; do
  [ -e "$f" ] || continue
  # One logical command per line: a call split with trailing backslashes is
  # joined first, so its -f branch=... on a later line is seen with it.
  cmds=$(awk '
    buf == "" && /^[[:space:]]*#/ { next }
    { line = $0; if (buf != "") { buf = buf " " line } else { buf = line; start = NR } }
    /\\$/ { sub(/\\$/, "", buf); next }
    { printf "%d:%s\n", start, buf; buf = "" }
  ' "$f")
  # A push naming main, master or HEAD, or naming no branch at all (which
  # pushes the current one). Pushing a pull-request branch is how automation
  # proposes a change, and stays allowed.
  printf '%s\n' "$cmds" | grep -E '^[0-9]+:[^#]*git[[:space:]]+push' \
    | grep -E '(master|main|HEAD)([^A-Za-z0-9_/-]|$)|git[[:space:]]+push[[:space:]]*("[^"]*"|[^[:space:]]+)?[[:space:]]*$' \
    | sed "s|^|${f}:|"
  # A contents-API write that does not name the gh-pages branch lands on the
  # default branch.
  printf '%s\n' "$cmds" | grep -E '^[0-9]+:[^#]*gh api[^#]*(-X|--method)[[:space:]]*(PUT|DELETE)[^#]*contents/' \
    | grep -v 'branch=gh-pages' | sed "s|^|${f}:|"
done > /tmp/_push.txt
if [ -s /tmp/_push.txt ]; then bad "writes to a branch:"; sed 's/^/        /' /tmp/_push.txt; else ok "none"; fi
rm -f /tmp/_push.txt

# ── 12h. the GitHub App's key reaches only the jobs listed here ──────────────
# rules-gate and cve-autofix both hold the key of the owner's GitHub App, which
# posts the rules gate's verdict and opens the bots' pull requests. Any other
# job in either environment could post a passing verdict for any commit, so
# only these may name them; adding one changes this file, which the rules gate
# hands to the owner. An environment that is not a plain name ("?") counts.
head_ "The app's key reaches only the listed jobs"
APP_KEY_JOBS="rules-gate:rules_gate.yaml:verdict
  cve-autofix:scan_vulnerabilities.yaml:auto_fix
  cve-autofix:scan_vulnerabilities.yaml:go_fix"
for f in "$WF"/*.y*ml; do
  awk -v F="$(basename "$f")" -v LISTED="$(printf '%s' "$APP_KEY_JOBS" | tr '\n' ' ')" "$JOBS_AWK"'
    END {
      n = split(LISTED, a, " "); for (i = 1; i <= n; i++) listed[a[i]] = 1
      for (i = 1; i <= jm; i++) {
        j = jorder[i]; e = jenv[j]
        if (e != "rules-gate" && e != "cve-autofix" && e != "?") continue
        if ((e ":" F ":" j) in listed) printf "  ok    %s:%s (%s) listed\n", F, j, e
        else printf "  FAIL  %s:%s is in the %s environment and not listed\n", F, j, e
      }
    }
  ' "$f" || echo "  FAIL  $(basename "$f"): the rule could not read it"
done > /tmp/_appkey.txt
[ -s /tmp/_appkey.txt ] && cat /tmp/_appkey.txt || echo "  ok    no job in an environment with the app's key"
grep -q FAIL /tmp/_appkey.txt && FAIL=1; rm -f /tmp/_appkey.txt

# ── 13. every pin resolves to the version its comment claims ─────────────────
# A SHA that is real but belongs to a different release is indistinguishable
# from a correct pin by eye. Needs network and gh; skipped without them, and
# always runs in CI.
head_ "Rule 1 — pinned SHA matches the version in the comment"
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  grep -rhoE 'uses:[[:space:]]*[A-Za-z0-9._-]+/[A-Za-z0-9._/-]+@[0-9a-f]{40}[[:space:]]*#[[:space:]]*v[0-9A-Za-z.-]+' "$WF" \
    | sed -E 's/uses:[[:space:]]*//; s/[[:space:]]*#[[:space:]]*/ /' | sort -u \
    | while read -r ref tag; do
        repo="${ref%@*}"; sha="${ref##*@}"
        base=$(printf '%s' "$repo" | cut -d/ -f1,2)
        r=$(gh api "repos/$base/git/ref/tags/$tag" -q '.object.sha + " " + .object.type' 2>/dev/null)
        if [ -z "$r" ]; then printf '  FAIL  %s %s — tag not found upstream\n' "$base" "$tag"; continue; fi
        obj=$(printf '%s' "$r" | cut -d' ' -f1); typ=$(printf '%s' "$r" | cut -d' ' -f2)
        deref="$obj"
        [ "$typ" = "tag" ] && deref=$(gh api "repos/$base/git/tags/$obj" -q '.object.sha' 2>/dev/null)
        # Either the commit or the annotated-tag object is a sound pin: both
        # are content-addressed and immutable.
        if [ "$sha" = "$obj" ] || [ "$sha" = "$deref" ]; then
          printf '  ok    %s %s\n' "$base" "$tag"
        else
          printf '  FAIL  %s %s — file pins %s, upstream tag is %s\n' "$base" "$tag" "$sha" "$deref"
        fi
      done > /tmp/_pv.txt
  cat /tmp/_pv.txt; grep -q FAIL /tmp/_pv.txt && FAIL=1; rm -f /tmp/_pv.txt
else
  echo "  skip  gh unavailable or unauthenticated — pin/tag agreement not checked"
fi

# ── 14. zizmor — nothing at error level ──────────────────────────────────────
# BLOCK_SEVERITY follows the release workflow's input of the same name, so the
# bar tightens in one place. CRITICAL blocks on zizmor's error level only;
# CRITICAL,HIGH blocks on warnings too. Findings print either way, so the
# softer setting reports everything and just does not fail the build.
head_ "zizmor (blocking at ${BLOCK_SEVERITY:-CRITICAL})"
if command -v zizmor >/dev/null 2>&1; then
  # --no-config: a zizmor.yml added by the change under review must not be able
  # to switch audits off for that same change. Files, not the directory: given
  # a directory zizmor skips whatever a .gitignore lists, and --strict-collection
  # fails on a file it cannot parse instead of skipping it with a warning.
  zizmor --format plain --no-online-audits --no-config --strict-collection "$WF"/*.y*ml > /tmp/_zz.txt 2>&1
  zz_rc=$?
  # 0 is clean and 10-14 are findings by severity; anything else means zizmor
  # did not finish, and an audit that did not run must not read as a pass.
  if [ "$zz_rc" -ne 0 ] && { [ "$zz_rc" -lt 10 ] || [ "$zz_rc" -gt 14 ]; }; then
    bad "zizmor did not complete (exit ${zz_rc}):"; sed -n '1,20s/^/        /p' /tmp/_zz.txt
  fi

  if grep -qE '^error\[' /tmp/_zz.txt; then
    bad "error-level findings:"; grep -E '^error\[' /tmp/_zz.txt | sed 's/^/        /'
  else
    ok "no error-level findings"
  fi

  if grep -qE '^warning\[' /tmp/_zz.txt; then
    case "${BLOCK_SEVERITY:-CRITICAL}" in
      *HIGH*) bad "warning-level findings:" ;;
      *)      echo "  warn  warning-level findings (not blocking at this bar):" ;;
    esac
    grep -E '^warning\[' /tmp/_zz.txt | sed 's/^/        /'
  else
    ok "no warning-level findings"
  fi

  rm -f /tmp/_zz.txt
else
  bad "zizmor not installed"
fi

printf '\n'
if [ "$FAIL" -eq 0 ]; then echo "VALIDATION PASSED"; exit 0; else echo "VALIDATION FAILED"; exit 1; fi
