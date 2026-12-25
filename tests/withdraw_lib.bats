#!/usr/bin/env bats
#
# scripts/withdraw/lib.sh's previous_release picks the release that a rollback
# or a withdrawal goes back to: its scan goes back on the Docker Hub page and
# latest moves to its image. gh is a stand-in here: it lists the releases and
# tells whether a tag is in the history of the run's commit.

LIB="${BATS_TEST_DIRNAME}/../scripts/withdraw/lib.sh"

setup() {
  # Bats before 1.4, which CI runs, has no BATS_TEST_TMPDIR.
  : "${BATS_TEST_TMPDIR:=$(mktemp -d)}"
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${BIN}"
  # gh release list ...                    -> the tags in RELEASES
  # gh api repos/<repo>/compare/<tag>...<sha> -> ahead when ON_MASTER lists the tag
  cat > "${BIN}/gh" <<'EOF'
#!/bin/sh
case "$1" in
  release) [ -z "${GH_FAIL:-}" ] || exit 1; cat "${RELEASES}" ;;
  api) [ -z "${API_FAIL:-}" ] || exit 1
       t=${2#*/compare/}; t=${t%%...*}
       if grep -qxF "$t" "${ON_MASTER}"; then echo ahead; else echo diverged; fi ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "${BIN}/gh"
  export PATH="${BIN}:${PATH}"
  export RELEASES="${BATS_TEST_TMPDIR}/releases" ON_MASTER="${BATS_TEST_TMPDIR}/on-master"
  export REPO=owner/repo VERSION=1.4.0 GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
}

previous() {
  run bash -c '. "$1"; previous_release 2>/dev/null' _ "${LIB}"
}

@test "the highest other version on the default branch, without its v" {
  printf '%s\n' v1.4.0 v1.2.0 v1.10.0 v1.3.1 > "${RELEASES}"
  cp "${RELEASES}" "${ON_MASTER}"
  previous
  [ "$status" -eq 0 ]
  [ "$output" = 1.10.0 ]
}

@test "a release whose tag is not in the default branch's history is left out, with a warning" {
  printf '%s\n' v9.9.9 v1.3.1 > "${RELEASES}"
  printf '%s\n' v1.3.1 > "${ON_MASTER}"
  previous
  [ "$status" -eq 0 ]
  [ "$output" = 1.3.1 ]
  run bash -c '. "$1"; previous_release 2>&1 >/dev/null' _ "${LIB}"
  [[ "$output" == *"::warning::release v9.9.9 is left out"* ]]
}

@test "a tag not in the vX.Y.Z form is never chosen" {
  printf '%s\n' "v2.0.0\$(id)" v2.0.0-rc1 cert-manager-webhook-freemyip-2.0.0 v1.3.1 > "${RELEASES}"
  cp "${RELEASES}" "${ON_MASTER}"
  previous
  [ "$status" -eq 0 ]
  [ "$output" = 1.3.1 ]
}

@test "no other release is an empty answer, a failed listing or comparison a failure" {
  printf '%s\n' v1.4.0 > "${RELEASES}"
  : > "${ON_MASTER}"
  previous
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '%s\n' v1.3.1 > "${RELEASES}"
  export API_FAIL=1
  previous
  [ "$status" -ne 0 ]
  unset API_FAIL
  export GH_FAIL=1
  previous
  [ "$status" -ne 0 ]
}
