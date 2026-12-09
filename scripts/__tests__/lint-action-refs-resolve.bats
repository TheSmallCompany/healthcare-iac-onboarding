#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Tests for scripts/lint-action-refs-resolve.sh — every third-party `uses:`
# ref in this repo's workflows, composite actions and consumer templates must
# EXIST on GitHub as a tag, a branch or a commit.
#
# Why this exists (iac#2742): templates/consumer-pipeline/build-and-promote.yml
# pinned aws-actions/amazon-ecr-login@v3 three times. That tag has never
# existed (latest is v2.1.7). Every gate passed — lint-action-pins.sh enforces
# a minimum-version FLOOR and v3 >= v2, so a nonexistent tag ABOVE the floor
# sails through. A floor and an existence check answer different questions;
# this repo only had one.
#
# The public onboarding repo's `resolve-pins` job (its #5) is the shape
# reproduced here:
#   - tag -> branch via `gh api`; a 40-hex SHA via commits/
#   - on credentialed failure, retry ANONYMOUSLY with curl — an org with an IP
#     allow list refuses credentialed reads from GitHub-hosted runners even
#     for PUBLIC repos (measured 2026-09-11 on aquasecurity: authenticated
#     403, anonymous 200). Without the fallback a valid pin reports as
#     unresolvable.
#   - an anonymous 429 is UNDETERMINED, not a verdict about the ref.
#
# Invariants:
#   1. A ref that resolves credentialed is OK; none of it touches curl.
#   2. A ref that fails credentialed but resolves anonymously is OK, with an
#      "anon" note so the IP-allow-list shape is visible in the log.
#   3. A ref that misses credentialed AND anonymously FAILS, naming ref, file
#      and line — exit 1. GitHub answers 404 on git/ref/* and 422 on commits/*
#      for a nonexistent ref (measured 2026-09-15, credentialed AND anonymous);
#      both are "not found", and the verdict reports the codes actually seen.
#   4. An anonymous 429 is UNDETERMINED — exit 2, never reported as a FAIL.
#   5. Zero checkable `uses:` refs is exit 2, never a vacuous pass.
#   6. Local (./…), docker:// and first-party TheSmallCompany/* refs are
#      skipped and never sent to the API.
#   7. Nested action paths and reusable workflows resolve against the FIRST
#      TWO path segments (owner/repo); the rest is a path inside the repo.
#   8. Branch refs resolve via refs/heads; 40-hex SHAs via commits/. An
#      ABBREVIATED SHA is never asked of commits/ (it prefix-matches, and
#      GitHub Actions rejects abbreviated SHAs at dispatch) — it FAILS unless
#      a tag or branch by that name exists.
#   9. Refs are extracted STRUCTURALLY (yq): a next-line scalar, a flow
#      mapping and a trailing comment that itself says `uses:` are all read
#      correctly. A file that is not valid YAML is skipped only if it carries
#      no `uses:` line at all; otherwise it is exit 2.
#  10. gh, curl or yq missing is exit 2 (UNDETERMINED); unknown argument 1.
#
# All external CLIs (gh, curl) are PATH-mocked — no test touches the network.
# The curl mock is FAITHFUL on the two behaviours the lint leans on: it prints
# the status code only when asked via `-w '%{http_code}'` with the body sent to
# /dev/null (otherwise it prints a body, as real curl does), and it answers 422
# — not 404 — on commits/* for an unknown ref. Both were mutation-tested: with
# a laxer mock, deleting `-w` from the script or dropping the `422` arm left
# every test green while the lint silently regressed.
# ──────────────────────────────────────────────────────────────────────────────
# precheck-tree: templates/
# precheck-tree: .github/workflows/
# precheck-tree: .github/actions/

setup() {
  unset GITHUB_ACTIONS GITHUB_OUTPUT GITHUB_STEP_SUMMARY GH_TOKEN || true
  TEST_TMPDIR="$(mktemp -d)"
  SCRIPTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  SCRIPT="$SCRIPTS_DIR/lint-action-refs-resolve.sh"

  MOCK_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$MOCK_BIN"
  # The git mock answers `ls-remote` itself and hands every other git command
  # to the real binary, so diff-mode fixtures are real repositories.
  REAL_GIT="$(type -P git)"
  export REAL_GIT
  export ORIGINAL_PATH="$PATH"
  export PATH="$MOCK_BIN:$PATH"

  # Mock control files — every test starts with nothing resolving anywhere.
  export MOCK_GH_OK="$TEST_TMPDIR/gh-ok"
  export MOCK_GH_LOG="$TEST_TMPDIR/gh-log"
  export MOCK_CURL_OK="$TEST_TMPDIR/curl-ok"
  export MOCK_CURL_LOG="$TEST_TMPDIR/curl-log"
  : > "$MOCK_GH_OK"
  : > "$MOCK_GH_LOG"
  : > "$MOCK_CURL_OK"
  : > "$MOCK_CURL_LOG"
  export MOCK_GIT_REFS="$TEST_TMPDIR/git-refs"
  export MOCK_GIT_LOG="$TEST_TMPDIR/git-log"
  : > "$MOCK_GIT_REFS"
  : > "$MOCK_GIT_LOG"
  unset MOCK_GH_MODE MOCK_CURL_CODE MOCK_CURL_RATELIMIT_MATCH MOCK_GIT_MODE MOCK_GIT_LOOSE

  write_mock_gh
  write_mock_curl
  write_mock_git
}

teardown() {
  export PATH="$ORIGINAL_PATH"
  rm -rf "$TEST_TMPDIR"
}

# ── Mocks ────────────────────────────────────────────────────────────────────

# `gh api <path>` succeeds (exit 0, JSON on stdout) iff <path> is listed, one
# per line, in $MOCK_GH_OK. MOCK_GH_MODE=refuse makes EVERY call fail the way
# an IP-allow-listed org refuses a credentialed read (HTTP 403);
# MOCK_GH_MODE=allow makes every call succeed (for scanning the real tree
# without a network). Every path asked for is appended to $MOCK_GH_LOG so
# tests can assert what was queried.
write_mock_gh() {
  cat > "$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
path=""
for a in "$@"; do
  case "$a" in
    repos/*) path="$a" ;;
  esac
done
echo "$path" >> "${MOCK_GH_LOG:-/dev/null}"
if [ "${MOCK_GH_MODE:-}" = "refuse" ]; then
  echo 'gh: Although you appear to have the correct authorization credentials, the organization has an IP allow list enabled, and your IP address is not permitted to access this resource. (HTTP 403)' >&2
  exit 1
fi
if [ "${MOCK_GH_MODE:-}" = "allow" ]; then
  echo '{"ref":"mock"}'
  exit 0
fi
if [ -s "${MOCK_GH_OK:-/nonexistent}" ] && grep -qxF -- "$path" "$MOCK_GH_OK"; then
  echo '{"ref":"mock"}'
  exit 0
fi
echo "gh: Not Found (HTTP 404)" >&2
exit 1
EOF
  chmod +x "$MOCK_BIN/gh"
}

# Faithful to the two curl behaviours the lint depends on:
#   - The status code is printed ONLY when requested with `-w '%{http_code}'`
#     AND the body is discarded with `-o /dev/null`. Otherwise the BODY is
#     printed, exactly as real curl does — which the lint's 3-digit normaliser
#     turns into 000/UNDETERMINED, so a script that drops `-w` fails here.
#   - A ref GitHub does not have is 404 on git/ref/* but 422 on commits/*
#     (measured 2026-09-15 against api.github.com, credentialed and anonymous).
# The URL is the first https:// argument; its path (after the host) is 200 iff
# listed in $MOCK_CURL_OK. MOCK_CURL_CODE overrides every answer (429 = the
# anonymous rate limit); MOCK_CURL_RATELIMIT_MATCH answers 429 only for URLs
# containing that substring. Every path is appended to $MOCK_CURL_LOG.
write_mock_curl() {
  cat > "$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
url=""
want_code=0
discard_body=0
prev=""
for a in "$@"; do
  case "$a" in
    https://*) url="$a" ;;
  esac
  if [ "$prev" = "-w" ] && [[ "$a" == *'%{http_code}'* ]]; then want_code=1; fi
  if [ "$prev" = "-o" ] && [ "$a" = "/dev/null" ]; then discard_body=1; fi
  prev="$a"
done
path="${url#https://api.github.com/}"
echo "$path" >> "${MOCK_CURL_LOG:-/dev/null}"
code=""
if [ -n "${MOCK_CURL_RATELIMIT_MATCH:-}" ] && [[ "$url" == *"${MOCK_CURL_RATELIMIT_MATCH}"* ]]; then
  code=429
elif [ -n "${MOCK_CURL_CODE:-}" ]; then
  code="$MOCK_CURL_CODE"
elif [ -s "${MOCK_CURL_OK:-/nonexistent}" ] && grep -qxF -- "$path" "$MOCK_CURL_OK"; then
  code=200
else
  case "$path" in
    */commits/*) code=422 ;;
    *) code=404 ;;
  esac
fi
if [ "$want_code" -eq 1 ] && [ "$discard_body" -eq 1 ]; then
  printf '%s' "$code"
else
  printf '{"message":"mock body","path":"%s","status":"%s"}\n' "$path" "$code"
fi
exit 0
EOF
  chmod +x "$MOCK_BIN/curl"
}

# `git ls-remote` (iac#3415). MOCK_GIT_MODE:
#   unset   git cannot answer: exit 128, as an anonymous read of a missing or
#           refused repository does with prompts disabled. This keeps every
#           test written before the git lookup on the REST fallback.
#   answer  exit 0, printing "<sha>\t<ref>" for each pattern argument listed
#           in $MOCK_GIT_REFS as "<owner/repo> <ref>". MOCK_GIT_LOOSE=1 prints
#           EVERY ref listed for the repository, whatever was asked, so the
#           lint must compare names exactly rather than trust git's matching.
# Each call appends the repository, the working directory, the config
# isolation variables and the arguments to $MOCK_GIT_LOG.
write_mock_git() {
  cat > "$MOCK_BIN/git" <<'EOF'
#!/usr/bin/env bash
is_ls_remote=0
for a in "$@"; do
  [ "$a" = "ls-remote" ] && is_ls_remote=1
done
if [ "$is_ls_remote" -eq 0 ]; then
  exec "$REAL_GIT" "$@"
fi
url=""
pats=""
for a in "$@"; do
  case "$a" in
    https://*) url="$a" ;;
    refs/*) pats="$pats $a" ;;
  esac
done
repo="${url#https://github.com/}"
repo="${repo%.git}"
printf 'repo=%s pwd=%s global=%s nosystem=%s prompt=%s args=%s\n' "$repo" "$PWD" \
  "${GIT_CONFIG_GLOBAL:-}" "${GIT_CONFIG_NOSYSTEM:-}" "${GIT_TERMINAL_PROMPT:-}" "$*" >> "$MOCK_GIT_LOG"
if [ "${MOCK_GIT_MODE:-}" != "answer" ]; then
  echo "fatal: could not read Username for 'https://github.com': terminal prompts disabled" >&2
  exit 128
fi
while read -r r ref; do
  [ "$r" = "$repo" ] || continue
  if [ "${MOCK_GIT_LOOSE:-}" = "1" ]; then
    printf '%s\t%s\n' "0123456789abcdef0123456789abcdef01234567" "$ref"
    continue
  fi
  for p in $pats; do
    if [ "$ref" = "$p" ]; then
      printf '%s\t%s\n' "0123456789abcdef0123456789abcdef01234567" "$ref"
    fi
  done
done < "$MOCK_GIT_REFS"
exit 0
EOF
  chmod +x "$MOCK_BIN/git"
}

gh_ok() { printf '%s\n' "$@" >> "$MOCK_GH_OK"; }

# git_ok <owner/repo> <full ref name>…
git_ok() {
  local repo="$1"
  shift
  local r
  for r in "$@"; do
    printf '%s %s\n' "$repo" "$r" >> "$MOCK_GIT_REFS"
  done
}

# Commit everything under $TEST_TMPDIR as the base and point origin/main at
# it, so `--changed-since origin/main` compares the working tree with it.
make_base() {
  git -C "$TEST_TMPDIR" init -q -b main
  git -C "$TEST_TMPDIR" add -A
  git -C "$TEST_TMPDIR" -c user.name=t -c user.email=t@example.invalid commit -q -m base
  git -C "$TEST_TMPDIR" update-ref refs/remotes/origin/main HEAD
}
curl_ok() { printf '%s\n' "$@" >> "$MOCK_CURL_OK"; }

# A PATH holding the mocks plus symlinks to ONLY the coreutils the lint needs,
# so "gh is not installed" can be simulated regardless of what the host has.
make_toolbox() {
  TOOLBOX="$TEST_TMPDIR/toolbox"
  mkdir -p "$TOOLBOX"
  local t p
  for t in bash env grep sed sort uniq awk cat mktemp rm mkdir dirname basename tr cut head wc find yq; do
    # `type -P` returns the on-disk binary even where the host shell aliases
    # the name (this machine aliases grep -> ugrep).
    p="$(type -P "$t" 2> /dev/null)" || continue
    ln -s "$p" "$TOOLBOX/$t"
  done
}

# ── Fixtures ─────────────────────────────────────────────────────────────────

# $1 = path relative to $TEST_TMPDIR; remaining args = `uses:` refs, one step
# each. The header is 7 lines, so the first ref lands on line 8, then 9, 10…
write_uses_file() {
  local rel="$1"
  shift
  mkdir -p "$TEST_TMPDIR/$(dirname "$rel")"
  {
    printf 'name: fixture\non:\n  push:\njobs:\n  go:\n    runs-on: ubuntu-latest\n    steps:\n'
    local r
    for r in "$@"; do
      printf '      - uses: %s\n' "$r"
    done
  } > "$TEST_TMPDIR/$rel"
}

# $1 = path relative to $TEST_TMPDIR; the step block is read from stdin and
# appended verbatim under the same 7-line header, so stdin line 1 is line 8.
write_raw_workflow() {
  local rel="$1"
  mkdir -p "$TEST_TMPDIR/$(dirname "$rel")"
  {
    printf 'name: fixture\non:\n  push:\njobs:\n  go:\n    runs-on: ubuntu-latest\n    steps:\n'
    cat
  } > "$TEST_TMPDIR/$rel"
}

WF="workflows/ci.yml"
TPL="templates/consumer-pipeline/build-and-promote.yml"
SHA40="d75b94d5ad426cb8546e6628b6f5f19b84e5cce1"

# ── Harness self-checks (the mock contract the tests below rely on) ──────────

@test "mock curl prints a BODY, not a status, unless -w %{http_code} and -o /dev/null are both given" {
  run curl -sS https://api.github.com/repos/x/y/git/ref/tags/v1
  [ "$status" -eq 0 ]
  [[ "$output" == "{"* ]]
  run curl -sS -o /dev/null -w '%{http_code}' https://api.github.com/repos/x/y/git/ref/tags/v1
  [ "$output" = "404" ]
}

@test "mock curl answers 422 on commits/* and 404 on git/ref/* for an unknown ref — GitHub's real shape" {
  run curl -sS -o /dev/null -w '%{http_code}' "https://api.github.com/repos/x/y/commits/$SHA40"
  [ "$output" = "422" ]
  run curl -sS -o /dev/null -w '%{http_code}' https://api.github.com/repos/x/y/git/ref/heads/main
  [ "$output" = "404" ]
}

# ── Resolution outcomes ──────────────────────────────────────────────────────

@test "every ref resolving credentialed passes without touching curl" {
  write_uses_file ".github/$WF" "actions/checkout@v7" "actions/setup-node@v6"
  gh_ok "repos/actions/checkout/git/ref/tags/v7" "repos/actions/setup-node/git/ref/tags/v6"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"actions/checkout@v7"* ]]
  [ ! -s "$MOCK_CURL_LOG" ]
}

@test "the real defect — amazon-ecr-login@v3 has never existed — FAILS naming ref, file and line" {
  # Three pins, exactly as build-and-promote.yml carried them. Nothing resolves
  # credentialed OR anonymously: tag and branch both 404.
  write_uses_file "$TPL" "actions/checkout@v7" "aws-actions/amazon-ecr-login@v3" "aws-actions/amazon-ecr-login@v3" "aws-actions/amazon-ecr-login@v3"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"aws-actions/amazon-ecr-login@v3"* ]]
  [[ "$output" == *"::error file=$TPL,line=9::"* ]]
  [[ "$output" == *"::error file=$TPL,line=10::"* ]]
  [[ "$output" == *"::error file=$TPL,line=11::"* ]]
  # The verdict reports what the anonymous lookups actually answered.
  [[ "$output" == *"tag 404, branch 404"* ]]
  # Tag then branch were tried, in that order — and NOT commits/v3: that
  # endpoint prefix-matches SHAs and answers 422 for a name, adding nothing.
  run grep -c 'repos/aws-actions/amazon-ecr-login/' "$MOCK_GH_LOG"
  [ "$output" -eq 2 ]
  run sed -n '2,3p' "$MOCK_GH_LOG"
  [ "${lines[0]}" = "repos/aws-actions/amazon-ecr-login/git/ref/tags/v3" ]
  [ "${lines[1]}" = "repos/aws-actions/amazon-ecr-login/git/ref/heads/v3" ]
  run grep -c 'commits/' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
  # …and the anonymous fallback was exercised before the verdict.
  run grep -c 'repos/aws-actions/amazon-ecr-login/' "$MOCK_CURL_LOG"
  [ "$output" -eq 2 ]
}

@test "a 40-hex SHA GitHub has no commit for (anonymous 422) is a FAIL — exit 1, never UNDETERMINED" {
  # GitHub answers 422, not 404, on commits/<sha> for an unknown SHA. The
  # default mock reproduces that; if the lint stopped treating 422 as
  # "not found", this founding-defect shape would degrade to a warning.
  write_uses_file ".github/$WF" "anthropics/claude-code-action@$SHA40"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::"* ]]
  [[ "$output" == *"commit 422"* ]]
  [[ "$output" != *"UNDETERMINED"* ]]
}

@test "IP-allow-list shape (credentialed 403, anonymous 200) is OK with an anon note" {
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse
  curl_ok "repos/aquasecurity/trivy-action/git/ref/tags/v0.36.0"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"aquasecurity/trivy-action@v0.36.0"* ]]
  [[ "$output" == *"anon"* ]]
  [[ "$output" != *"::error"* ]]
}

@test "anonymous 429 is UNDETERMINED (exit 2) and NOT reported as a FAIL" {
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse
  export MOCK_CURL_CODE=429
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"UNDETERMINED"* ]]
  [[ "$output" == *"429"* ]]
  [[ "$output" != *"::error file="* ]]
  [[ "$output" != *"does not resolve"* ]]
}

@test "anonymous 403 (GitHub's anonymous rate-limit status) is UNDETERMINED (exit 2), NOT a FAIL" {
  # The healthcare-iac-onboarding failure of 2026-12-08: credentialed lookup
  # refused by aquasecurity's IP allow list, anonymous REST budget spent, the
  # old inline step read the 403 as "ref does not resolve" for a tag that
  # exists. git is left unable to answer (the mock's default) so REST decides.
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse
  export MOCK_CURL_CODE=403
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"UNDETERMINED"* ]]
  [[ "$output" == *"403"* ]]
  [[ "$output" != *"::error file="* ]]
  [[ "$output" != *"does not resolve"* ]]
}

@test "a FAIL outranks an UNDETERMINED in the same run (exit 1, both reported)" {
  # One ref 404s both ways (a verdict); another is rate-limited (no verdict).
  # The run must exit 1 — a proven-broken pin is never masked by a maybe.
  write_uses_file ".github/$WF" "aws-actions/amazon-ecr-login@v3" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_CURL_RATELIMIT_MATCH=aquasecurity
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"amazon-ecr-login@v3"* ]]
  [[ "$output" == *"UNDETERMINED"* ]]
}

@test "zero checkable uses: refs is exit 2, never a vacuous pass" {
  mkdir -p "$TEST_TMPDIR/.github/workflows"
  printf 'name: x\non:\n  push:\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n' > "$TEST_TMPDIR/.github/workflows/ci.yml"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"vacuous"* ]]
  [ ! -s "$MOCK_GH_LOG" ]
}

@test "none of the scan roots existing is exit 2" {
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"nothing to scan"* ]]
}

# ── Skips ────────────────────────────────────────────────────────────────────

@test "a local ./ action ref is skipped and never queried" {
  write_uses_file ".github/$WF" "./.github/actions/assume-workloads-role" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped"* ]]
  run grep -c 'assume-workloads-role' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "a docker:// ref is skipped — it is not a GitHub ref" {
  write_uses_file ".github/$WF" "docker://alpine:3.20" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'alpine' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
  run grep -c 'alpine' "$MOCK_CURL_LOG"
  [ "$output" -eq 0 ]
}

@test "a first-party TheSmallCompany/* ref is skipped" {
  write_uses_file ".github/$WF" "TheSmallCompany/healthcare-iac-onboarding/.github/actions/healthcare-iac-status@main" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'TheSmallCompany' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "only skipped refs in scope is still exit 2 — skips are not checks" {
  write_uses_file ".github/$WF" "./.github/actions/assume-workloads-role" "docker://alpine:3.20"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"vacuous"* ]]
}

# ── Ref shapes ───────────────────────────────────────────────────────────────

@test "a nested action path resolves against the first two segments (owner/repo)" {
  write_uses_file ".github/$WF" "github/codeql-action/upload-sarif@v4"
  gh_ok "repos/github/codeql-action/git/ref/tags/v4"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'repos/github/codeql-action/git/ref/tags/v4' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
  run grep -c 'upload-sarif' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "a reusable-workflow ref resolves against the first two segments (owner/repo)" {
  write_uses_file ".github/$WF" "octo-org/shared-ci/.github/workflows/build.yml@v2"
  gh_ok "repos/octo-org/shared-ci/git/ref/tags/v2"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'repos/octo-org/shared-ci/git/ref/tags/v2' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
  run grep -c 'workflows' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "a job-level uses: (reusable workflow call) is extracted, not just step-level" {
  mkdir -p "$TEST_TMPDIR/.github/workflows"
  printf 'name: x\non:\n  push:\njobs:\n  shared:\n    uses: octo-org/shared-ci/.github/workflows/build.yml@v2\n' > "$TEST_TMPDIR/.github/workflows/ci.yml"
  gh_ok "repos/octo-org/shared-ci/git/ref/tags/v2"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'repos/octo-org/shared-ci/git/ref/tags/v2' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "a branch ref (@master) resolves via refs/heads after the tag lookup misses" {
  write_uses_file ".github/$WF" "mikefarah/yq@master"
  gh_ok "repos/mikefarah/yq/git/ref/heads/master"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"branch"* ]]
  run cat "$MOCK_GH_LOG"
  [ "${lines[0]}" = "repos/mikefarah/yq/git/ref/tags/master" ]
  [ "${lines[1]}" = "repos/mikefarah/yq/git/ref/heads/master" ]
}

@test "a 40-hex SHA resolves via commits/ directly — no tag or branch lookup" {
  write_uses_file ".github/$WF" "anthropics/claude-code-action@$SHA40"
  gh_ok "repos/anthropics/claude-code-action/commits/$SHA40"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"commit"* ]]
  run cat "$MOCK_GH_LOG"
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "repos/anthropics/claude-code-action/commits/$SHA40" ]
}

@test "an ABBREVIATED commit SHA FAILS — Actions requires the full 40-hex SHA, and commits/ is never asked" {
  # commits/f548e57 prefix-matches on the real API (verified: gh api exit 0,
  # anonymous 200), so a lint that asks it says "exists" for a pin GitHub
  # Actions rejects at dispatch. The mock grants that prefix match to prove
  # the lint does not rely on it.
  write_uses_file ".github/$WF" "actions/checkout@f548e57"
  gh_ok "repos/actions/checkout/commits/f548e57"
  curl_ok "repos/actions/checkout/commits/f548e57"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::"* ]]
  [[ "$output" == *"actions/checkout@f548e57"* ]]
  [[ "$output" == *"40-hex"* ]]
  run grep -c 'commits/f548e57' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
  run grep -c 'commits/f548e57' "$MOCK_CURL_LOG"
  [ "$output" -eq 0 ]
  # Tag and branch WERE tried first: a hex-looking name can be a real tag.
  run grep -c 'repos/actions/checkout/git/ref/tags/f548e57' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "a hex-looking name that IS a tag (date tag 20240101) resolves as a tag, not as a short SHA" {
  write_uses_file ".github/$WF" "some-org/date-tagged-action@20240101"
  gh_ok "repos/some-org/date-tagged-action/git/ref/tags/20240101"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(tag)"* ]]
}

@test "a quoted uses: value is unquoted before resolution" {
  mkdir -p "$TEST_TMPDIR/.github/workflows"
  printf 'name: x\non:\n  push:\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: "actions/checkout@v7"\n' > "$TEST_TMPDIR/.github/workflows/ci.yml"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
}

@test "a ref with no @ cannot be resolved and FAILS" {
  write_uses_file ".github/$WF" "actions/checkout"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::"* ]]
  [[ "$output" == *"@"* ]]
}

# ── Structural extraction (yq, not a line regex) ─────────────────────────────
# Each fixture also carries a valid actions/checkout@v7 so the zero-refs guard
# cannot mask a missed extraction: a miss here shows as exit 0, the defect.

@test "a next-line scalar (uses: then the ref on the following line) is extracted and FAILS" {
  write_raw_workflow ".github/$WF" <<'EOF'
      - uses: actions/checkout@v7
      - name: Login to ECR
        uses:
          aws-actions/amazon-ecr-login@v3
EOF
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"aws-actions/amazon-ecr-login@v3"* ]]
  [[ "$output" == *"::error file=.github/$WF,line=11::"* ]]
}

@test "a trailing comment that itself says uses: does not hijack the ref — the real pin is the one checked" {
  write_raw_workflow ".github/$WF" <<'EOF'
      - uses: aws-actions/amazon-ecr-login@v3 # every job uses: actions/checkout@v7 first
EOF
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::"* ]]
  run grep -c 'repos/aws-actions/amazon-ecr-login/git/ref/tags/v3' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "a flow-mapping step ({ name: …, uses: … }) is extracted and FAILS" {
  write_raw_workflow ".github/$WF" <<'EOF'
      - uses: actions/checkout@v7
      - { name: Login, uses: aws-actions/amazon-ecr-login@v3 }
EOF
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=9::"* ]]
}

@test "a trailing comment mentioning an OLD ref does not produce a false FAIL on the valid pin" {
  write_raw_workflow ".github/$WF" <<'EOF'
      - uses: actions/checkout@v7 # was uses: actions/checkout@v0
EOF
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c '' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
  run grep -c 'v0' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "a file that is not valid YAML and carries no uses: line is skipped with a note (kustomization-bump.example shape)" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  mkdir -p "$TEST_TMPDIR/templates/consumer-pipeline"
  printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nnamespace: {{ .CustomerCode }}-app\n' > "$TEST_TMPDIR/templates/consumer-pipeline/kustomization-bump.example"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped templates/consumer-pipeline/kustomization-bump.example"* ]]
}

@test "a file that is not valid YAML but DOES carry a uses: line is exit 2 — the lint will not guess at refs" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  mkdir -p "$TEST_TMPDIR/templates/consumer-pipeline"
  printf 'namespace: {{ .CustomerCode }}-app\nsteps:\n  - uses: aws-actions/amazon-ecr-login@v3\n' > "$TEST_TMPDIR/templates/consumer-pipeline/broken.example"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"::error file=templates/consumer-pipeline/broken.example::"* ]]
  [[ "$output" == *"not valid YAML"* ]]
}

# ── Anonymous git lookup (iac#3415) ──────────────────────────────────────────
#
# An org with an IP allow list refuses credentialed reads from GitHub-hosted
# runners, so its pins used to land on the anonymous REST budget: 60 requests
# an hour per IP, shared with every tenant on that runner. `git ls-remote`
# reads the same tags and branches over git, which those limits do not count.

@test "IP-allow-list shape resolved by anonymous git: OK with a git note, and the REST budget untouched" {
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse MOCK_GIT_MODE=answer
  git_ok aquasecurity/trivy-action refs/tags/v0.36.0
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"aquasecurity/trivy-action@v0.36.0 (tag, anonymous git"* ]]
  [ ! -s "$MOCK_CURL_LOG" ]
}

@test "anonymous git answering with neither tag nor branch is a FAIL, without spending the REST budget" {
  write_uses_file ".github/$WF" "aws-actions/amazon-ecr-login@v3"
  export MOCK_GIT_MODE=answer
  git_ok aws-actions/amazon-ecr-login refs/tags/v2.1.7
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::aws-actions/amazon-ecr-login@v3 does not resolve"* ]]
  [[ "$output" == *"git ls-remote listed neither refs/tags/v3 nor refs/heads/v3"* ]]
  [ ! -s "$MOCK_CURL_LOG" ]
}

@test "git names are compared exactly: a listed v3.1 tag does not make v3 exist" {
  write_uses_file ".github/$WF" "aws-actions/amazon-ecr-login@v3"
  export MOCK_GIT_MODE=answer MOCK_GIT_LOOSE=1
  git_ok aws-actions/amazon-ecr-login refs/tags/v3.1 refs/heads/v3-dev refs/tags/x/refs/tags/v3
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not resolve"* ]]
}

@test "a branch found by git resolves as a branch; a tag and branch of one name resolve as the tag" {
  write_uses_file ".github/$WF" "some-org/thing@master" "other-org/dual@v1"
  export MOCK_GIT_MODE=answer
  git_ok some-org/thing refs/heads/master
  git_ok other-org/dual refs/heads/v1 refs/tags/v1
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"some-org/thing@master (branch, anonymous git"* ]]
  [[ "$output" == *"other-org/dual@v1 (tag, anonymous git"* ]]
}

@test "git unable to answer falls back to anonymous REST, as before" {
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse
  curl_ok "repos/aquasecurity/trivy-action/git/ref/tags/v0.36.0"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'repo=aquasecurity/trivy-action ' "$MOCK_GIT_LOG"
  [ "$output" -eq 1 ]
  run grep -c 'repos/aquasecurity/trivy-action/' "$MOCK_CURL_LOG"
  [ "$output" -eq 1 ]
}

@test "a full 40-hex SHA is never asked of git (ls-remote lists ref tips, not commits)" {
  write_uses_file ".github/$WF" "anthropics/claude-code-action@$SHA40"
  export MOCK_GIT_MODE=answer
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [ ! -s "$MOCK_GIT_LOG" ]
  [[ "$output" == *"commit 422"* ]]
}

@test "git runs anonymously: outside any repository, with no user or system config and no prompts" {
  # In CI, actions/checkout leaves the job's token in the checkout's git
  # config. Sent to an IP-allow-listed org it is refused like `gh` is, so the
  # lookup must not run where that config applies.
  write_uses_file ".github/$WF" "aquasecurity/trivy-action@v0.36.0"
  export MOCK_GH_MODE=refuse MOCK_GIT_MODE=answer
  git_ok aquasecurity/trivy-action refs/tags/v0.36.0
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run cat "$MOCK_GIT_LOG"
  [[ "$output" == *"pwd=/ "* ]]
  [[ "$output" == *"global=/dev/null "* ]]
  [[ "$output" == *"nosystem=1 "* ]]
  [[ "$output" == *"prompt=0 "* ]]
  [[ "$output" == *"credential.helper="* ]]
  [[ "$output" == *"ls-remote --refs https://github.com/aquasecurity/trivy-action.git refs/tags/v0.36.0 refs/heads/v0.36.0"* ]]
}

# ── Diff mode: --changed-since (iac#3415) ────────────────────────────────────
#
# A pin already on the base branch was verified when it was added, and the
# daily sweep (action-refs-sweep.yml) re-checks it. A PR looks up only the
# pins it adds, compared as owner/repo@ref.

@test "diff mode: a pin unchanged from the base is not looked up, and 0 new pins is a stated pass" {
  write_uses_file ".github/$WF" "actions/checkout@v7" "aquasecurity/trivy-action@v0.36.0"
  make_base
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 0 ]
  [ ! -s "$MOCK_GH_LOG" ]
  [ ! -s "$MOCK_CURL_LOG" ]
  [ ! -s "$MOCK_GIT_LOG" ]
  [[ "$output" == *"0 new third-party pin(s) vs origin/main"* ]]
  [[ "$output" == *"2 unchanged pin(s) not re-checked"* ]]
  [[ "$output" == *"action-refs-sweep.yml"* ]]
}

@test "diff mode: a pin the PR adds IS looked up, and a bad one FAILS" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_base
  write_uses_file ".github/$WF" "actions/checkout@v7" "aws-actions/amazon-ecr-login@v3"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=9::aws-actions/amazon-ecr-login@v3 does not resolve"* ]]
  run grep -c 'actions/checkout' "$MOCK_GH_LOG"
  [ "$output" -eq 0 ]
}

@test "diff mode: a version bump of an existing action is a new pin" {
  write_uses_file ".github/$WF" "actions/checkout@v6"
  make_base
  write_uses_file ".github/$WF" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 0 ]
  [[ "$output" == *"✓ actions/checkout@v7 (tag)"* ]]
  [[ "$output" == *"1 new third-party pin(s) vs origin/main"* ]]
}

@test "diff mode: moving pins to a new file, or adding another use of a base pin, looks nothing up" {
  # Compared as owner/repo@rev on BOTH sides: codeql-action/analyze@v4 is the
  # same pin as the base's codeql-action/init@v4.
  write_uses_file ".github/$WF" "actions/checkout@v7" "github/codeql-action/init@v4"
  make_base
  rm "$TEST_TMPDIR/.github/$WF"
  write_uses_file ".github/workflows/renamed.yml" "actions/checkout@v7" "actions/checkout@v7"
  write_uses_file "$TPL" "actions/checkout/sub/path@v7" "github/codeql-action/analyze@v4"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 0 ]
  [ ! -s "$MOCK_GH_LOG" ]
}

@test "diff mode: a base that cannot be resolved checks EVERY pin, and says so" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_base
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since no-such-branch
  [ "$status" -eq 0 ]
  [[ "$output" == *"checking every pin"* ]]
  run grep -c 'repos/actions/checkout/git/ref/tags/v7' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "diff mode: a root that is not a git repository checks EVERY pin, and says so" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 0 ]
  [[ "$output" == *"checking every pin"* ]]
  run grep -c 'repos/actions/checkout/git/ref/tags/v7' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "diff mode: a missing origin/<branch> is fetched before it is compared" {
  # CI's checkout is the PR's merge commit at depth 1: origin/main is not
  # there until the lint fetches it.
  local upstream="$TEST_TMPDIR/upstream" work="$TEST_TMPDIR/work"
  mkdir -p "$upstream/.github/workflows"
  printf 'name: f\non:\n  push:\njobs:\n  go:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v7\n' > "$upstream/.github/workflows/ci.yml"
  git -C "$upstream" init -q -b main
  git -C "$upstream" add -A
  git -C "$upstream" -c user.name=t -c user.email=t@example.invalid commit -q -m base
  git clone -q "$upstream" "$work"
  git -C "$work" update-ref -d refs/remotes/origin/main
  run "$SCRIPT" --root "$work" --changed-since origin/main
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 new third-party pin(s) vs origin/main"* ]]
  [ ! -s "$MOCK_GH_LOG" ]
}

@test "diff mode: a change to this lint itself checks EVERY pin" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  mkdir -p "$TEST_TMPDIR/scripts"
  echo 'old' > "$TEST_TMPDIR/scripts/lint-action-refs-resolve.sh"
  make_base
  echo 'new' > "$TEST_TMPDIR/scripts/lint-action-refs-resolve.sh"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 0 ]
  [[ "$output" == *"this lint changed"* ]]
  run grep -c 'repos/actions/checkout/git/ref/tags/v7' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "diff mode: zero checkable pins in the tree is still exit 2, never a vacuous pass" {
  mkdir -p "$TEST_TMPDIR/.github/workflows"
  printf 'name: x\non:\n  push:\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n' > "$TEST_TMPDIR/.github/workflows/ci.yml"
  make_base
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 2 ]
  [[ "$output" == *"vacuous"* ]]
}

@test "diff mode: a file with uses: that is not valid YAML is still exit 2" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_base
  printf 'jobs:\n  a:\n    steps:\n      - uses: actions/checkout@v7\n    : : bad\n' > "$TEST_TMPDIR/.github/workflows/broken.yml"
  run "$SCRIPT" --root "$TEST_TMPDIR" --changed-since origin/main
  [ "$status" -eq 2 ]
}

@test "--changed-since with no value is a usage error (exit 1)" {
  run "$SCRIPT" --changed-since
  [ "$status" -eq 1 ]
}

# ── Scope and de-duplication ─────────────────────────────────────────────────

@test "workflows, composite actions and templates are ALL scanned" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  write_uses_file ".github/actions/assume-role/action.yml" "aws-actions/configure-aws-credentials@v6"
  write_uses_file "$TPL" "aws-actions/amazon-ecr-login@v2"
  write_uses_file "templates/consumer-pipeline/kyverno.example" "sigstore/cosign-installer@v3"
  gh_ok "repos/actions/checkout/git/ref/tags/v7" "repos/aws-actions/configure-aws-credentials/git/ref/tags/v6" "repos/aws-actions/amazon-ecr-login/git/ref/tags/v2" "repos/sigstore/cosign-installer/git/ref/tags/v3"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c '' "$MOCK_GH_LOG"
  [ "$output" -eq 4 ]
}

@test "the same ref pinned in many places is resolved ONCE (rate-limit budget)" {
  write_uses_file ".github/$WF" "actions/checkout@v7" "actions/checkout@v7"
  write_uses_file ".github/workflows/deploy.yml" "actions/checkout@v7"
  write_uses_file "$TPL" "actions/checkout@v7"
  gh_ok "repos/actions/checkout/git/ref/tags/v7"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  run grep -c 'repos/actions/checkout/git/ref/tags/v7' "$MOCK_GH_LOG"
  [ "$output" -eq 1 ]
}

@test "a de-duplicated FAIL is still reported at EVERY file:line it occurs" {
  write_uses_file ".github/$WF" "aws-actions/amazon-ecr-login@v3"
  write_uses_file "$TPL" "aws-actions/amazon-ecr-login@v3"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error file=.github/$WF,line=8::"* ]]
  [[ "$output" == *"::error file=$TPL,line=8::"* ]]
}

# ── The real tree ────────────────────────────────────────────────────────────

@test "REAL TREE: the REAL repo's in-scope files all parse and extract — with every lookup mocked 200, exit 0 (no network)" {
  # Not a resolution test (gh is mocked to grant everything); an EXTRACTION
  # test against the live files: every workflow, composite action and
  # template parses as YAML, the one templated non-YAML file is skipped by
  # note, and the distinct-ref count is in the range the tree actually has.
  export MOCK_GH_MODE=allow
  run "$SCRIPT" --root "$SCRIPTS_DIR/.."
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped templates/consumer-pipeline/kustomization-bump.example"* ]]
  [[ "$output" == *"TheSmallCompany/healthcare-iac-onboarding"*"first-party"* ]]
  [ ! -s "$MOCK_CURL_LOG" ]
  run sort -u "$MOCK_GH_LOG"
  # This repository pins ~7 distinct third-party refs (healthcare-iac: 20–60).
  [ "${#lines[@]}" -ge 5 ]
  [ "${#lines[@]}" -le 20 ]
}

# ── healthcare-iac-onboarding wiring ─────────────────────────────────────────
# This copy replaces the three healthcare-iac wiring tests (pr-checks.yml in
# diff mode, the daily action-refs-sweep.yml). This repository has no daily
# sweep, so it runs the FULL check: diff mode would leave unchanged pins
# unchecked forever. With ~7 distinct refs the full check costs little budget.

@test "lint-templates.yml runs this lint once, with GH_TOKEN, in full mode" {
  local wf="$SCRIPTS_DIR/../.github/workflows/lint-templates.yml"
  run yq '[.jobs[].steps[]? | select((.run // "") | test("lint-action-refs-resolve\\.sh"))] | length' "$wf"
  [ "$output" -eq 1 ]
  run yq '.jobs[].steps[]? | select((.run // "") | test("lint-action-refs-resolve\\.sh")) | .env.GH_TOKEN' "$wf"
  [[ "$output" == *"github.token"* ]]
  run yq '.jobs[].steps[]? | select((.run // "") | test("lint-action-refs-resolve\\.sh")) | .run' "$wf"
  [[ "$output" != *"--changed-since"* ]]
}

@test "lint-templates.yml triggers on every tree this lint scans, and on the lint itself" {
  # A pin added to a workflow or composite action must reach the lint, not
  # only a pin added to templates/.
  local wf="$SCRIPTS_DIR/../.github/workflows/lint-templates.yml"
  local event path
  for event in pull_request push; do
    for path in 'templates/**' '.github/workflows/**' '.github/actions/**' 'scripts/**'; do
      run yq ".on.${event}.paths[]" "$wf"
      [[ "$output" == *"$path"* ]] || { echo "on.${event}.paths lacks ${path}"; return 1; }
    done
  done
}

@test "lint-templates.yml and test-actions.yml install the pinned yq before anything uses it" {
  # The runner's yq moves with the image; v4.54.2 accepts invalid YAML that
  # the pinned v4.54.1 rejects, which turned this suite red on 2026-12-08.
  local wf name first_install first_user
  for name in lint-templates test-actions; do
    wf="$SCRIPTS_DIR/../.github/workflows/${name}.yml"
    run yq '.jobs[].steps[] | select((.run // "") | test("install-yq\\.sh")) | .run' "$wf"
    [[ "$output" == *"install-yq.sh"* ]] || { echo "${name}.yml has no install-yq.sh step"; return 1; }
  done
  # In lint-templates.yml the install precedes the lint within resolve-pins.
  wf="$SCRIPTS_DIR/../.github/workflows/lint-templates.yml"
  first_install="$(yq '.jobs["resolve-pins"].steps | to_entries | map(select((.value.run // "") | test("install-yq"))) | .[0].key' "$wf")"
  first_user="$(yq '.jobs["resolve-pins"].steps | to_entries | map(select((.value.run // "") | test("lint-action-refs-resolve"))) | .[0].key' "$wf")"
  [ "$first_install" -lt "$first_user" ]
}

# ── Prerequisites and CLI ────────────────────────────────────────────────────

@test "gh missing is exit 2 (UNDETERMINED), not a pass and not a FAIL" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_toolbox
  rm -f "$MOCK_BIN/gh"
  export PATH="$MOCK_BIN:$TOOLBOX"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"gh"* ]]
  [[ "$output" == *"UNDETERMINED"* ]]
}

@test "curl missing is exit 2 (UNDETERMINED) — the anonymous fallback is load-bearing" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_toolbox
  rm -f "$MOCK_BIN/curl"
  export PATH="$MOCK_BIN:$TOOLBOX"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"curl"* ]]
}

@test "yq missing is exit 2 (UNDETERMINED) — refs are extracted structurally, never by regex" {
  write_uses_file ".github/$WF" "actions/checkout@v7"
  make_toolbox
  rm -f "$TOOLBOX/yq"
  export PATH="$MOCK_BIN:$TOOLBOX"
  run "$SCRIPT" --root "$TEST_TMPDIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"yq"* ]]
}

@test "--help exits 0 and explains the anonymous fallback" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"anonymous"* ]]
}

@test "unknown argument exits 1" {
  run "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown argument"* ]]
}
