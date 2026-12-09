#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# lint-action-refs-resolve.sh — every third-party `uses:` ref in this repo's
# workflows, composite actions and consumer templates must EXIST on GitHub as
# a tag, a branch or a full-SHA commit.
#
# Why this exists (iac#2742):
#
# templates/consumer-pipeline/build-and-promote.yml pinned
# aws-actions/amazon-ecr-login@v3 three times. That tag has never existed —
# the latest release is v2.1.7. Every gate passed. lint-action-pins.sh
# enforces a minimum-version FLOOR, and v3 >= v2, so a nonexistent tag ABOVE
# the floor sails through. A floor ("is this pin recent enough?") and an
# existence check ("does this pin name anything at all?") answer different
# questions; this repo only had one. The public onboarding repo has had a
# `resolve-pins` job since its #5 — this script reproduces its shape here.
#
# A nonexistent pin in a TEMPLATE is copied into every consumer's repo and
# fails there, in a repo this one cannot see. A nonexistent pin in a LIVE
# workflow fails at dispatch — louder, but at the worst possible moment (the
# incident, the deploy, the rotation). Hence the scope is both, which is wider
# than the public repo's (templates only).
#
# HOW REFS ARE FOUND
#
# Structurally, with yq: every mapping anywhere in the document that carries a
# `uses` key, whatever its placement — step-level, job-level (a reusable
# workflow call), the value on the next line, a flow mapping
# `{ name: x, uses: y }`, quoted or not. NOT a line regex. A regex misses the
# next-line scalar and the flow mapping outright, and a greedy `.*uses:` takes
# the LAST `uses:` on the line, so a trailing comment such as
# `# every job uses: actions/checkout@v7 first` replaces the real pin with the
# one in the comment (the prose-in-comments class of PR #1080). All three were
# demonstrated against the founding @v3 defect: valid GitHub Actions YAML that
# fails at dispatch, exit 0 from the regex version.
#
# A file that is not valid YAML is skipped with a note ONLY if it carries no
# `uses:` line at all (kustomization-bump.example is a Go-templated
# non-YAML placeholder). One that is not valid YAML but does say `uses:` is
# UNDETERMINED — the lint will not guess at refs it cannot parse.
#
# HOW A REF IS RESOLVED
#
#   1. Credentialed, via `gh api`: tag -> branch, using the SINGULAR endpoint
#      `git/ref/tags/<name>`, which is an exact match. The plural
#      `git/refs/tags/<name>` does PREFIX matching and answers 200 for @v3
#      whenever ANY tag starts with "v3" — precisely the false pass this lint
#      exists to prevent. A full 40-hex ref is looked up via `commits/<sha>`
#      ONLY. `commits/<name>` is never asked for anything else: for a name it
#      answers 422 (nothing gained — tag and branch were already tried), and
#      for an ABBREVIATED sha it prefix-matches and answers 200 for a pin that
#      GitHub Actions rejects at dispatch ("You must use a commit's full SHA
#      value, and not an abbreviated value"). So a 4–39 hex ref that is
#      neither a tag nor a branch FAILS, and the message says why.
#   2. On credentialed failure, a tag or branch is looked up ANONYMOUSLY over
#      git: one `git ls-remote --refs https://github.com/<owner>/<repo>.git
#      refs/tags/<rev> refs/heads/<rev>` (iac#3415). An org with an IP allow
#      list refuses credentialed reads from GitHub-hosted runners even for
#      PUBLIC repos — measured 2026-09-11 on aquasecurity: authenticated 403,
#      anonymous 200 — so these pins used to land on the anonymous REST
#      budget: 60 requests an hour per runner IP, shared with every other
#      GitHub customer on that IP. When it ran out, PRs that changed no pin
#      failed UNDETERMINED (#3412, #3499, #3622). Git reads do not count
#      against the REST limits. git exits 0 when it could list the repository;
#      a ref is found only if a listed name EQUALS refs/tags/<rev> or
#      refs/heads/<rev> (tag first), and neither is a FAIL. It runs from / with
#      GIT_CONFIG_GLOBAL=/dev/null, GIT_CONFIG_NOSYSTEM=1, an empty credential
#      helper and prompts off, so the checkout's token in its local git config
#      is never sent (that would be refused like `gh` is). A full 40-hex SHA
#      skips git: ls-remote lists ref tips, not commits.
#   3. When git cannot answer (non-zero exit: refused, missing repository,
#      transport, git not installed), retry ANONYMOUSLY over REST with curl.
#      `gh` does not expose the status code of its failure, so EVERY
#      credentialed failure falls through; the anonymous answer decides.
#      curl runs WITHOUT -f and WITH -w '%{http_code}' -o /dev/null: with -f
#      the status is lost on 4xx, and without -w nothing is printed at all.
#   4. Anonymous 404 (git/ref/*) or 422 (commits/*) on every candidate is the
#      verdict: FAIL. GitHub answers 404 for a missing tag or branch and 422
#      for a missing commit (measured 2026-09-15, credentialed AND anonymous);
#      the verdict reports the codes actually seen. Anonymous 429 — or 403,
#      GitHub's primary-rate-limit status for anonymous callers, or a
#      transport failure — is UNDETERMINED. It says nothing about the ref and
#      must not be reported as if it did.
#
# Each distinct owner/repo@ref is resolved ONCE and the verdict is applied to
# every file:line that pins it: actions/checkout@v7 appears ~80 times in this
# repo, and the anonymous budget is 60 requests per hour per IP.
#
# SKIPPED (never sent to the API):
#   - local actions (./…) — resolved from the checkout, not pinned
#   - docker:// — a registry image, not a GitHub ref
#   - first-party TheSmallCompany/* — owned here, so a broken one is fixed
#     here, not discovered through the API; and a repo-scoped GITHUB_TOKEN
#     cannot read a private sibling (404 both ways would be a false FAIL)
#
# Nested action paths (owner/repo/path/to/action@ref) and reusable workflows
# (owner/repo/.github/workflows/x.yml@ref) resolve against the FIRST TWO path
# segments; the remainder is a path inside that repo.
#
# DIFF MODE (--changed-since <ref>, iac#3415)
#
# A PR looks up only the pins it ADDS: every owner/repo@rev in the working
# tree that no in-scope file at <ref> already pins. A pin on the base branch
# was verified when it was added, and the daily sweep
# (.github/workflows/action-refs-sweep.yml, this lint without the flag)
# re-checks all of them, so a pin deleted upstream is still caught. Pins are
# compared as owner/repo@rev, so moving a file or adding another use of a base
# pin looks nothing up. Every file is still parsed, so a file with `uses:`
# that is not valid YAML, and a tree with nothing to check, still exit 2.
#
# A missing origin/<branch> is fetched first (CI's checkout is the merge
# commit at depth 1; a shallow repository gets a depth-1 fetch). EVERY pin is
# checked instead, with a note saying why, when <ref> cannot be resolved, the
# root is not a git repository, git is not installed, or this lint itself
# differs from <ref>: diff mode never skips a check it cannot justify.
#
# Usage:
#   ./scripts/lint-action-refs-resolve.sh
#   ./scripts/lint-action-refs-resolve.sh --root DIR
#   ./scripts/lint-action-refs-resolve.sh --changed-since origin/main
#
# GH_TOKEN should be set (in CI: ${{ github.token }}) so the credentialed path
# has its 1,000 requests/hour (per repository, shared by every workflow in
# it). Without it every lookup falls to the anonymous paths.
#
# Exit codes:
#   0  every third-party ref resolves (in diff mode: every NEW one)
#   1  at least one ref does not exist (FAIL) — outranks UNDETERMINED
#   2  UNDETERMINED — rate-limited, gh/curl/yq missing, no scan root, a file
#      with `uses:` that is not valid YAML, or zero checkable `uses:` refs (a
#      lint that finds nothing to check must refuse to pass vacuously — the
#      same rule as lint-action-pins.sh)
#
# Tested by scripts/__tests__/lint-action-refs-resolve.bats.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

ROOT="."
CHANGED_SINCE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="$2"
      shift 2
      ;;
    --changed-since)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "::error::--changed-since needs a git ref (e.g. origin/main)" >&2
        exit 1
      fi
      CHANGED_SINCE="$2"
      shift 2
      ;;
    --help | -h)
      # The header, up to the first line that is not a comment.
      awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
      exit 0
      ;;
    *)
      echo "::error::Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# All three CLIs are load-bearing: yq finds the refs, gh is the credentialed
# path, curl the anonymous fallback that rescues IP-allow-listed orgs. Missing
# any one is UNDETERMINED — the lint cannot form a verdict, and "could not
# check" must not read as pass.
for tool in gh curl yq; do
  if ! command -v "$tool" > /dev/null 2>&1; then
    echo "::error::lint-action-refs-resolve: '${tool}' is not installed — cannot parse the workflows and query the GitHub API, so every ref is UNDETERMINED." >&2
    exit 2
  fi
done

# Every place a third-party action can be pinned. A missing root is fine — a
# repo may have templates and no composite actions, or the reverse — but ALL
# of them missing means the lint is pointed at nothing, which is an error.
SCAN_ROOTS=()
for d in "${ROOT}/templates" "${ROOT}/.github/workflows" "${ROOT}/.github/actions"; do
  [ -d "$d" ] && SCAN_ROOTS+=("$d")
done

if [ "${#SCAN_ROOTS[@]}" -eq 0 ]; then
  echo "::error::lint-action-refs-resolve: none of templates/, .github/workflows/ or .github/actions/ exist under '${ROOT}' — nothing to scan." >&2
  exit 2
fi

API="https://api.github.com"

# Every mapping in the document that has a `uses` key -> "<line>\t<value>".
# `line` is the line of the VALUE, so a next-line scalar is annotated where
# the ref actually sits.
YQ_USES='.. | select(tag == "!!map" and has("uses")) | [(.uses | line), ((.uses // "") | tostring)] | @tsv'

# Candidate API paths for a ref, one per line, in lookup order.
candidates() {
  local owner_repo="$1" rev="$2"
  if [[ "$rev" =~ ^[0-9a-fA-F]{40}$ ]]; then
    printf 'repos/%s/commits/%s\n' "$owner_repo" "$rev"
    return
  fi
  # Tag, then branch — and NOT commits/<name>: it answers 422 for a name, and
  # prefix-matches an abbreviated sha into a false "exists" (see header).
  printf 'repos/%s/git/ref/tags/%s\n' "$owner_repo" "$rev"
  printf 'repos/%s/git/ref/heads/%s\n' "$owner_repo" "$rev"
}

kind_of() {
  case "$1" in
    */git/ref/tags/*) echo tag ;;
    */git/ref/heads/*) echo branch ;;
    *) echo commit ;;
  esac
}

# Credentialed lookup. Prints the kind on success; returns 1 when every
# candidate failed — for ANY reason, since gh does not expose the status and
# a credentialed 403 must fall through to the anonymous path like a 404 does.
resolve_credentialed() {
  local path
  while IFS= read -r path; do
    if gh api --silent "$path" < /dev/null > /dev/null 2>&1; then
      kind_of "$path"
      return 0
    fi
  done < <(candidates "$1" "$2")
  return 1
}

# Anonymous lookup over git (iac#3415). Prints "ok:<kind>" or
# "notfound:<detail>"; returns 1 when git could not answer (not installed, a
# full SHA, or a non-zero exit: refused, missing repository, transport), so
# the REST fallback decides. Runs from / with no user or system config, an
# empty credential helper and prompts off: the checkout's token lives in its
# local git config, and sent to an IP-allow-listed org it is refused.
resolve_git() {
  local owner_repo="$1" rev="$2" out
  [[ "$rev" =~ ^[0-9a-fA-F]{40}$ ]] && return 1
  command -v git > /dev/null 2>&1 || return 1
  if ! out="$(
    cd / || exit 1
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_ASKPASS SSH_ASKPASS
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
      GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=20 \
      git -c credential.helper= ls-remote --refs "https://github.com/${owner_repo}.git" \
      "refs/tags/${rev}" "refs/heads/${rev}" < /dev/null 2> /dev/null
  )"; then
    return 1
  fi
  # Exact names only: git matches patterns against the tail of a ref name, so
  # its answer is a candidate list, not a verdict. Tag first, as on REST.
  if lists_ref "$out" "refs/tags/${rev}"; then
    echo "ok:tag"
  elif lists_ref "$out" "refs/heads/${rev}"; then
    echo "ok:branch"
  else
    echo "notfound:git ls-remote listed neither refs/tags/${rev} nor refs/heads/${rev}"
  fi
}

# lists_ref <ls-remote output> <full ref name>: is that exact name listed?
lists_ref() {
  WANT="$2" awk -F'\t' '$2 == ENVIRON["WANT"] { found = 1 } END { exit !found }' <<< "$1"
}

# Anonymous lookup. Prints "ok:<kind>", "notfound:<codes seen>", or
# "undetermined:<code>". No -f: with -f curl exits non-zero on 4xx and the
# http_code is lost.
resolve_anonymous() {
  local path code detail=""
  while IFS= read -r path; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "${API}/${path}" < /dev/null 2> /dev/null)" || code="000"
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
    case "$code" in
      200)
        echo "ok:$(kind_of "$path")"
        return 0
        ;;
      404 | 422)
        # 404 for a missing tag/branch, 422 for a missing commit — both are
        # "GitHub has no such ref". Recorded so the verdict can say what was
        # actually answered.
        detail="${detail:+${detail}, }$(kind_of "$path") ${code}"
        ;;
      *)
        # Rate limit (429, or 403 for anonymous callers) or transport failure.
        # A limit hit on this call will hit the next one as well — stop now
        # rather than spend the remaining budget confirming it.
        echo "undetermined:${code}"
        return 0
        ;;
    esac
  done < <(candidates "$1" "$2")
  echo "notfound:${detail}"
}

# owner/repo@rev -> ok:<kind> | ok:<kind>:git | ok:<kind>:anon | fail:<detail> | undetermined:<code>
declare -A VERDICT=()

SEEN_USES=0
CHECKED=0
SKIPPED=0
FAILURES=0
UNDETERMINED=0
UNPARSEABLE=0

skip() {
  SKIPPED=$((SKIPPED + 1))
  echo "- skipped ${1} (${2}:${3}) — ${4}"
}

# Sets PIN_KEY to owner/repo@rev for a ref of the form owner/repo[/path]@rev
# and returns 0; returns 1 for anything else. The one definition of "the same
# pin", used for the working tree and the diff-mode base alike.
pin_key() {
  local ref="$1" action rev owner after_owner
  [[ "$ref" == *@* ]] || return 1
  action="${ref%@*}"
  rev="${ref##*@}"
  [[ "$action" == */* ]] || return 1
  # owner/repo is the first two path segments; anything after is a path
  # INSIDE that repo (a nested action, or a reusable workflow file).
  owner="${action%%/*}"
  after_owner="${action#*/}"
  PIN_KEY="${owner}/${after_owner%%/*}@${rev}"
}

# ── Diff mode (iac#3415) ─────────────────────────────────────────────────────
# owner/repo@rev pinned anywhere in scope at the base -> 1
declare -A BASE_PINS=()
# owner/repo@rev in the working tree that the base already pins -> 1
declare -A UNCHANGED=()
DIFF_BASE=""

check_every_pin_because() {
  echo "- diff mode vs ${CHANGED_SINCE} is off: $1 — checking every pin"
}

# Sets DIFF_BASE to the commit of $CHANGED_SINCE and fills BASE_PINS, or says
# why every pin is checked instead. Never skips a check it cannot justify.
load_diff_base() {
  local sha="" depth=() status=0 path out line ref
  if ! command -v git > /dev/null 2>&1; then
    check_every_pin_because "git is not installed"
    return
  fi
  if ! git -C "$ROOT" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    check_every_pin_because "'${ROOT}' is not in a git repository"
    return
  fi
  if ! sha="$(git -C "$ROOT" rev-parse --verify --quiet "${CHANGED_SINCE}^{commit}")"; then
    if [[ "$CHANGED_SINCE" == origin/?* ]]; then
      # A depth-1 fetch into a complete clone would make it shallow.
      if [ "$(git -C "$ROOT" rev-parse --is-shallow-repository 2> /dev/null)" = "true" ]; then
        depth=(--depth=1)
      fi
      git -C "$ROOT" fetch --quiet --no-tags ${depth[@]+"${depth[@]}"} origin \
        "+refs/heads/${CHANGED_SINCE#origin/}:refs/remotes/${CHANGED_SINCE}" < /dev/null > /dev/null 2>&1 || true
      sha="$(git -C "$ROOT" rev-parse --verify --quiet "${CHANGED_SINCE}^{commit}")" || sha=""
    fi
    if [ -z "$sha" ]; then
      check_every_pin_because "'${CHANGED_SINCE}' does not resolve to a commit (and could not be fetched)"
      return
    fi
  fi
  # A change to this lint can change what any pin's verdict is.
  git -C "$ROOT" diff --quiet "$sha" -- scripts/lint-action-refs-resolve.sh > /dev/null 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    check_every_pin_because "this lint changed since ${CHANGED_SINCE}"
    return
  fi
  # A base file that does not parse adds no pins, so its pins count as new
  # and are looked up: the safe direction.
  while IFS= read -r -d '' path; do
    case "$path" in
      *.yml | *.yaml | *.example) ;;
      *) continue ;;
    esac
    out="$(git -C "$ROOT" show "${sha}:./${path}" 2> /dev/null | yq "$YQ_USES" - 2> /dev/null)" || continue
    while IFS=$'\t' read -r line ref; do
      [ -n "$line" ] || continue
      if pin_key "$ref"; then
        BASE_PINS[$PIN_KEY]=1
      fi
    done <<< "$out"
  done < <(git -C "$ROOT" ls-tree -r -z --name-only "$sha" -- templates .github/workflows .github/actions 2> /dev/null)
  DIFF_BASE="$sha"
  echo "- diff mode: looking up only pins not already in ${CHANGED_SINCE} (${sha:0:12}, ${#BASE_PINS[@]} distinct pin(s) there)"
}

if [ -n "$CHANGED_SINCE" ]; then
  load_diff_base
fi

FILES=()
while IFS= read -r f; do
  FILES+=("$f")
done < <(find "${SCAN_ROOTS[@]}" -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.example' \) 2> /dev/null | LC_ALL=C sort)

for file in ${FILES[@]+"${FILES[@]}"}; do
  rel_file="${file#"$ROOT"/}"

  if ! extracted="$(yq "$YQ_USES" "$file" < /dev/null 2> /dev/null)"; then
    if grep -qE '(^|[^[:alnum:]_.-])uses:' "$file"; then
      echo "::error file=${rel_file}::${rel_file} is not valid YAML, yet it contains a \`uses:\` line. The lint extracts refs structurally and will not guess at ones it cannot parse — UNDETERMINED. Fix the YAML, or keep \`uses:\` out of templated files that are not YAML until rendered."
      UNPARSEABLE=$((UNPARSEABLE + 1))
    else
      echo "- skipped ${rel_file} — not valid YAML (a templated placeholder file) and it carries no \`uses:\` line"
    fi
    continue
  fi
  [ -n "$extracted" ] || continue

  while IFS=$'\t' read -r line ref; do
    [ -n "$line" ] || continue
    SEEN_USES=$((SEEN_USES + 1))

    if [ -z "$ref" ]; then
      echo "::error file=${rel_file},line=${line}::\`uses:\` has no value — there is nothing to resolve. GitHub Actions requires owner/repo@<tag|branch|sha>."
      CHECKED=$((CHECKED + 1))
      FAILURES=$((FAILURES + 1))
      continue
    fi

    case "$ref" in
      ./* | ../*)
        skip "$ref" "$rel_file" "$line" "local action, resolved from the checkout"
        continue
        ;;
      docker://*)
        skip "$ref" "$rel_file" "$line" "docker:// image, not a GitHub ref"
        continue
        ;;
      TheSmallCompany/*)
        skip "$ref" "$rel_file" "$line" "first-party, owned and fixed here"
        continue
        ;;
    esac

    CHECKED=$((CHECKED + 1))

    if [[ "$ref" != *@* ]]; then
      echo "::error file=${rel_file},line=${line}::${ref} has no @ref — there is nothing to resolve. GitHub Actions requires owner/repo@<tag|branch|sha>."
      FAILURES=$((FAILURES + 1))
      continue
    fi

    if ! pin_key "$ref"; then
      echo "::error file=${rel_file},line=${line}::${ref} is not owner/repo@ref — GitHub cannot resolve an action without an owner."
      FAILURES=$((FAILURES + 1))
      continue
    fi
    key="$PIN_KEY"
    owner_repo="${key%@*}"
    rev="${key##*@}"

    # Diff mode: the base already pins it, so it was verified when it was
    # added, and the daily sweep re-checks it.
    if [ -n "$DIFF_BASE" ] && [ -n "${BASE_PINS[$key]+set}" ]; then
      UNCHANGED[$key]=1
      continue
    fi

    if [ -z "${VERDICT[$key]+set}" ]; then
      if kind="$(resolve_credentialed "$owner_repo" "$rev")"; then
        VERDICT[$key]="ok:${kind}"
        echo "✓ ${key} (${kind})"
      elif viagit="$(resolve_git "$owner_repo" "$rev")"; then
        case "$viagit" in
          ok:*)
            kind="${viagit#ok:}"
            VERDICT[$key]="ok:${kind}:git"
            echo "✓ ${key} (${kind}, anonymous git — the credentialed lookup failed, as it does for IP-allow-listed orgs)"
            ;;
          *)
            VERDICT[$key]="fail:${viagit#notfound:}"
            ;;
        esac
      else
        anon="$(resolve_anonymous "$owner_repo" "$rev")"
        case "$anon" in
          ok:*)
            kind="${anon#ok:}"
            VERDICT[$key]="ok:${kind}:anon"
            echo "✓ ${key} (${kind}, anon — credentialed read refused, anonymous 200; IP-allow-list shape)"
            ;;
          notfound:*)
            VERDICT[$key]="fail:${anon#notfound:}"
            ;;
          *)
            VERDICT[$key]="$anon"
            ;;
        esac
      fi
    fi

    # A resolution is logged once per distinct ref; a FAIL or UNDETERMINED is
    # annotated at EVERY file:line that pins it, so each one is actionable.
    case "${VERDICT[$key]}" in
      fail:*)
        seen="${VERDICT[$key]#fail:}"
        if [[ "$rev" =~ ^[0-9a-fA-F]{40}$ ]]; then
          echo "::error file=${rel_file},line=${line}::${ref} does not resolve — github.com/${owner_repo} has no commit ${rev} (credentialed lookup failed; anonymous lookup answered: ${seen}). A pin that names nothing fails at dispatch in every workflow that carries it — and in every consumer repo that copied it."
        elif [[ "$rev" =~ ^[0-9a-fA-F]{4,39}$ ]]; then
          echo "::error file=${rel_file},line=${line}::${ref} does not resolve — github.com/${owner_repo} has no tag or branch named '${rev}' (credentialed lookup failed; anonymous lookup answered: ${seen}), and '${rev}' looks like an ABBREVIATED commit SHA. GitHub Actions requires the full 40-hex SHA — an abbreviated one fails at dispatch even when the commit exists — so this lint never asks commits/ for it (that endpoint prefix-matches and would answer 'exists'). Pin the full 40-hex SHA."
        else
          echo "::error file=${rel_file},line=${line}::${ref} does not resolve — github.com/${owner_repo} has no tag or branch named '${rev}' (credentialed lookup failed; anonymous lookup answered: ${seen}). A pin that names nothing fails at dispatch in every workflow that carries it — and in every consumer repo that copied it. Check https://github.com/${owner_repo}/tags for the current release line."
        fi
        FAILURES=$((FAILURES + 1))
        ;;
      undetermined:*)
        code="${VERDICT[$key]#undetermined:}"
        echo "::warning file=${rel_file},line=${line}::${ref} UNDETERMINED — credentialed lookup failed and the anonymous lookup answered HTTP ${code} (rate limit or transport), which says nothing about whether '${rev}' exists. This is NOT a FAIL. Set GH_TOKEN so the credentialed path has budget, or re-run later."
        UNDETERMINED=$((UNDETERMINED + 1))
        ;;
    esac
  done <<< "$extracted"
done

# ── Never pass vacuously ─────────────────────────────────────────────────────
# Zero checkable refs means the files moved, were emptied, the glob stopped
# matching, or everything in scope is a skip. Any of those leaves this lint
# guarding nothing while reporting success — the defect class it exists to
# prevent (iac#2388 pattern, iac#2742 instance).
if [ "$CHECKED" -eq 0 ]; then
  echo "::error::lint-action-refs-resolve: found no checkable third-party \`uses:\` in ${SCAN_ROOTS[*]} (${SEEN_USES} seen, ${SKIPPED} skipped) — there is nothing to check. Refusing to pass vacuously: either the files moved (update this lint to follow them) or they are broken." >&2
  exit 2
fi

if [ "$FAILURES" -gt 0 ]; then
  echo "✗ ${FAILURES} \`uses:\` pin(s) name a ref that does not exist on GitHub (${#VERDICT[@]} distinct ref(s) looked up, ${UNDETERMINED} without a verdict, ${SKIPPED} skipped)"
  exit 1
fi

if [ "$UNDETERMINED" -gt 0 ] || [ "$UNPARSEABLE" -gt 0 ]; then
  echo "? ${UNDETERMINED} \`uses:\` pin(s) UNDETERMINED (rate limit or transport) and ${UNPARSEABLE} file(s) with \`uses:\` that are not valid YAML — no verdict could be formed. Not a pass: exit 2."
  exit 2
fi

if [ -n "$DIFF_BASE" ]; then
  echo "✓ ${#VERDICT[@]} new third-party pin(s) vs ${CHANGED_SINCE} resolve on GitHub; ${#UNCHANGED[@]} unchanged pin(s) not re-checked: verified when they were added, and .github/workflows/action-refs-sweep.yml re-checks every pin daily (${CHECKED} \`uses:\` seen, ${SKIPPED} skipped: local / docker:// / first-party)"
  exit 0
fi

echo "✓ ${#VERDICT[@]} distinct third-party ref(s) resolve on GitHub (${CHECKED} \`uses:\` checked, ${SKIPPED} skipped: local / docker:// / first-party)"
exit 0
