#!/usr/bin/env bats
#
# scripts/validate.sh reads the workflows as text. These tests feed it small
# fixture workflows written the ways YAML allows, and check that the rules on
# environments, the release approval and secrets still see what GitHub would
# run. Only the rule under test is asserted; actionlint and zizmor are not
# installed in the test container, so their sections fail on their own here.

VALIDATE="${BATS_TEST_DIRNAME}/../scripts/validate.sh"

setup() {
  # Bats before 1.4, which CI runs, has no BATS_TEST_TMPDIR.
  : "${BATS_TEST_TMPDIR:=$(mktemp -d)}"
  ROOT="${BATS_TEST_TMPDIR}/repo"
  WF="${ROOT}/.github/workflows"
  mkdir -p "${WF}" "${BATS_TEST_TMPDIR}/tools"
  export VALIDATE_ROOT="${ROOT}"
  export TOOLS_DIR="${BATS_TEST_TMPDIR}/tools"
}

# workflow <file> <steps...>: a minimal dispatch-only workflow with one job, build.
workflow() {
  local file="$1"; shift
  {
    printf 'name: "%s"\non:\n  workflow_dispatch:\npermissions:\n  contents: read\nconcurrency:\n  group: x\njobs:\n  build:\n    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n    steps:\n' "${file}"
    printf '%s\n' "$@"
  } > "${WF}/${file}"
}

run_gate() {
  run bash "${VALIDATE}"
}

# release <file> <publish job's needs: value> [<publish job's if: value>] [<approval job line>]:
# a workflow whose job "publish" reads the release environment, and whose job
# release_approval is the approval.
release() {
  {
    printf 'name: r\non:\n  workflow_dispatch:\npermissions:\n  contents: read\nconcurrency:\n  group: r\njobs:\n'
    printf '  release_approval:\n    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n    environment: release-approval\n'
    [ -z "${4:-}" ] || printf '    %s\n' "$4"
    printf '    steps:\n      - run: echo approved\n'
    printf '  release_approval_x:\n    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n    steps:\n      - run: echo not an approval\n'
    printf '  publish:\n    needs: %s\n' "$2"
    [ -z "${3:-}" ] || printf '    if: %s\n' "$3"
    printf '    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n    environment: release\n    steps:\n      - run: echo publish\n'
  } > "${WF}/$1"
}

@test "a job reads the release environment only after the approval succeeded" {
  release plain.yaml '[release_approval]'
  release wrapped.yaml '[release_approval]' "\${{ !cancelled() && needs.release_approval.result == 'success' }}"
  release bare.yaml '[release_approval, release_approval_x]' "always() && needs.release_approval.result == 'success'"
  run_gate
  grep -qF "ok    plain.yaml:publish (release) behind release-approval" <<< "${output}"
  grep -qF "ok    wrapped.yaml:publish (release) behind release-approval" <<< "${output}"
  grep -qF "ok    bare.yaml:publish (release) behind release-approval" <<< "${output}"
}

@test "a job named like the approval, or one that runs whatever the approval did, is no way through" {
  release prefix.yaml '[release_approval_x]'
  release always.yaml '[release_approval]' 'always()'
  release either.yaml '[release_approval]' "always() || needs.release_approval.result == 'success'"
  release comment.yaml '[release_approval]' "always() # && needs.release_approval.result == 'success'"
  release string.yaml '[release_approval]' "\${{ always() }} && needs.release_approval.result == 'success'"
  release lenient.yaml '[release_approval]' '' 'continue-on-error: true'
  run_gate
  for f in prefix always either comment string lenient; do
    grep -qF "FAIL  ${f}.yaml:publish reads the release environment without passing release-approval" <<< "${output}"
  done
  grep -qF "FAIL  lenient.yaml:release_approval is the approval with continue-on-error" <<< "${output}"
}

@test "an environment, a job or a key the rules cannot read is refused" {
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    environment: "release"\n    runs-on: ubuntu-latest\n' > "${WF}/quoted.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    environment:\n      name: release\n    runs-on: ubuntu-latest\n' > "${WF}/map.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    environment: Release\n    runs-on: ubuntu-latest\n' > "${WF}/case.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  "a":\n    runs-on: ubuntu-latest\n' > "${WF}/qjob.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n     environment: release\n     runs-on: ubuntu-latest\n' > "${WF}/indent.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a: {runs-on: ubuntu-latest, environment: release}\n' > "${WF}/flow.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\nenv:\n  E: &e release\njobs:\n  a:\n    environment: *e\n    runs-on: ubuntu-latest\n' > "${WF}/alias.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    "environment": release\n    runs-on: ubuntu-latest\n' > "${WF}/qkey.yaml"
  run_gate
  grep -qE "FAIL  quoted\.yaml:[0-9]+ an environment not named plainly in lowercase" <<< "${output}"
  grep -qE "FAIL  map\.yaml:[0-9]+ an environment not named plainly in lowercase" <<< "${output}"
  grep -qE "FAIL  case\.yaml:[0-9]+ an environment not named plainly in lowercase" <<< "${output}"
  grep -qE "FAIL  qjob\.yaml:[0-9]+ a job not written as" <<< "${output}"
  grep -qE "FAIL  indent\.yaml:[0-9]+ expected 4 spaces of indentation here, not 5" <<< "${output}"
  grep -qE "FAIL  flow\.yaml:[0-9]+ a job not written as" <<< "${output}"
  grep -qE "FAIL  alias\.yaml:[0-9]+ a YAML anchor, alias, tag or merge key" <<< "${output}"
  grep -qE "FAIL  qkey\.yaml:[0-9]+ a job key not written as" <<< "${output}"
}

@test "text blocks, a quoted key one level down and an empty permissions map pass the layout rule" {
  printf '%s\n' 'name: x' 'on:' '  workflow_dispatch:' 'jobs:' '  a:' '    permissions:' \
    '      contents: read' '      "id-token": write' '    runs-on: ubuntu-latest' '    steps:' \
    '      - uses: peter-evans/create-pull-request@c0f553fe549906ede9cf27b5156039d195d2ece0 # v8.1.0' \
    '        with:' '          body: |' '            - **From:** 1' '            * item &more' > "${WF}/ci.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    permissions: {}\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n' > "${WF}/empty.yaml"
  run_gate
  grep -qF "ok    every job in the plain layout" <<< "${output}"
}

@test "a secret read other than by name, or outside a job, is refused" {
  workflow index.yaml "      - run: echo \"\${{ secrets['DOCKERHUB_RELEASE_TOKEN'] }}\""
  workflow all.yaml "      - run: echo \"\${{ toJSON(secrets) }}\""
  workflow spaced.yaml "      - run: echo \"\${{ secrets .X }}\""
  printf 'name: x\non:\n  workflow_dispatch:\nenv:\n  T: %s\njobs:\n  a:\n    runs-on: ubuntu-latest\n' \
    "\${{ secrets.CVE_AUTOFIX_TOKEN }}" > "${WF}/top.yaml"
  workflow named.yaml "      - run: echo \"\${{ secrets.GITHUB_TOKEN }}\""
  run_gate
  grep -qE "FAIL  index\.yaml:[0-9]+ reads secrets other than as secrets.<NAME>" <<< "${output}"
  grep -qE "FAIL  all\.yaml:[0-9]+ reads secrets other than as secrets.<NAME>" <<< "${output}"
  grep -qE "FAIL  spaced\.yaml:[0-9]+ reads secrets other than as secrets.<NAME>" <<< "${output}"
  grep -qE "FAIL  top\.yaml:[0-9]+ reads a secret outside a job" <<< "${output}"
  [[ "${output}" != *"FAIL  named.yaml"* ]]
}

@test "a secret name in lowercase is still that secret" {
  workflow lower.yaml "      - run: echo \"\${{ secrets.dockerhub_release_token }}\""
  run_gate
  grep -qF "FAIL  lower.yaml:build uses Docker Hub credentials outside a gated environment" <<< "${output}"
  grep -qF "FAIL  lower.yaml:build reads a privileged secret without an environment" <<< "${output}"
}

@test "only the listed jobs reach an environment that holds the app's key" {
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  verdict:\n    environment: rules-gate\n    runs-on: ubuntu-latest\n  other:\n    environment: cve-autofix\n    runs-on: ubuntu-latest\n' > "${WF}/rules_gate.yaml"
  run_gate
  grep -qF "ok    rules_gate.yaml:verdict (rules-gate) listed" <<< "${output}"
  grep -qF "FAIL  rules_gate.yaml:other is in the cve-autofix environment and not listed" <<< "${output}"
}

@test "write-all and quoted write permissions count as write" {
  printf 'name: x\non:\n  workflow_dispatch:\npermissions: write-all\njobs:\n  a:\n    runs-on: ubuntu-latest\n' > "${WF}/top.yaml"
  printf 'name: x\non:\n  workflow_dispatch:\njobs:\n  a:\n    permissions: write-all\n    runs-on: ubuntu-latest\n  b:\n    permissions:\n      "packages": "write"\n    runs-on: ubuntu-latest\n' > "${WF}/job.yaml"
  run_gate
  grep -qF "FAIL  top.yaml: workflow-level write permission" <<< "${output}"
  grep -qF "FAIL  job.yaml:a asks for packages: write without passing release-approval" <<< "${output}"
  grep -qF "FAIL  job.yaml:b asks for packages: write without passing release-approval" <<< "${output}"
  grep -qE "FAIL  jobs that can start workflows: .*job\.yaml:a" <<< "${output}"
}
