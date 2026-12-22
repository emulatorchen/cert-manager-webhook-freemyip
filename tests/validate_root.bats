#!/usr/bin/env bats
#
# The rules gate runs master's scripts/validate.sh on a pull request's files by
# pointing VALIDATE_ROOT at them. If validate.sh ignored it and judged its own
# repository, every pull request would pass. Only the rule under test is
# asserted; actionlint and zizmor are not installed in the test container, so
# their sections fail on their own here.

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

# workflow <file> <top-level permissions>: a minimal dispatch-only workflow.
workflow() {
  printf 'name: "%s"\non:\n  workflow_dispatch:\npermissions:\n  contents: %s\nconcurrency:\n  group: x\njobs:\n  build:\n    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n    steps:\n      - run: echo hello\n' \
    "$1" "$2" > "${WF}/$1"
}

@test "the rules judge the tree VALIDATE_ROOT names, not this repository" {
  workflow fixture.yml write
  run bash "${VALIDATE}"
  grep -qE 'FAIL  fixture\.yml: workflow-level write permission' <<< "${output}"
  ! grep -q 'release\.yaml' <<< "${output}"
}

@test "a clean fixture passes the same rule" {
  workflow fixture.yml read
  run bash "${VALIDATE}"
  grep -qE 'ok    fixture\.yml: none' <<< "${output}"
}
