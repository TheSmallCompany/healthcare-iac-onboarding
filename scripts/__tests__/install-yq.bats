#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Tests for scripts/install-yq.sh (iac#4638).
#
# The invariant: CI runs ONE yq, the version in .yq.version, and only a binary
# whose sha256 matches .yq.sha256. Until iac#4638 every workflow downloaded
# releases/latest; yq v4.54.2 (2026-11-06) accepts invalid YAML such as
# ': : :' that v4.54.1 and libyaml reject, so every lint that relies on yq to
# refuse a broken workflow passed it, on every PR at once, with no PR of ours.
#
# Each case builds a throwaway root with the two pin files, a fake `yq` binary
# served by a mock `curl` on PATH, and installs into a throwaway --dest.
# ──────────────────────────────────────────────────────────────────────────────
# precheck-tree: .yq.version
# precheck-tree: .yq.sha256

setup() {
  unset GITHUB_ACTIONS CI GITHUB_STEP_SUMMARY RUNNER_TEMP YQ_INSTALL_DEST
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/install-yq.sh"
  TMP="$(mktemp -d)"
  ROOT="$TMP/root"
  DEST="$TMP/dest"
  BIN="$TMP/bin"
  SERVE="$TMP/serve"
  mkdir -p "$ROOT" "$DEST" "$BIN" "$SERVE"
  printf '4.54.1\n' > "$ROOT/.yq.version"

  # The "release asset": a fake yq that reports the pinned version.
  fake_yq "$SERVE/yq_linux_amd64" "v4.54.1"
  pin_sha yq_linux_amd64 "$(sha "$SERVE/yq_linux_amd64")"

  # Mock curl: logs its URL, writes the served asset named by the URL's last
  # path segment to the -o target, or fails like curl -f on a missing one.
  cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s\n' "$url" >> "$MOCK_LOG"
asset="${url##*/}"
[[ -f "$MOCK_SERVE/$asset" ]] || { echo "curl: (22) 404 $url" >&2; exit 22; }
cp "$MOCK_SERVE/$asset" "$out"
EOF
  chmod +x "$BIN/curl"
  export MOCK_LOG="$TMP/curl.log" MOCK_SERVE="$SERVE"
  : > "$MOCK_LOG"
  export PATH="$BIN:$PATH"
}

teardown() {
  rm -rf "$TMP"
}

# fake_yq PATH VERSION: an executable that prints yq's --version line.
fake_yq() {
  printf '#!/usr/bin/env bash\necho "yq (https://github.com/mikefarah/yq/) version %s"\n' "$2" > "$1"
  chmod +x "$1"
}

sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# pin_sha ASSET HASH: append one sha256sum-format line to .yq.sha256.
pin_sha() {
  printf '%s  %s\n' "$2" "$1" >> "$ROOT/.yq.sha256"
}

run_install() {
  run "$BASH" "$SCRIPT" --root "$ROOT" --dest "$DEST" --os linux --arch amd64 "$@"
}

@test "installs the pinned version from its exact release URL and verifies it" {
  run_install
  [ "$status" -eq 0 ]
  [ -x "$DEST/yq" ]
  run cat "$MOCK_LOG"
  [ "$output" = "https://github.com/mikefarah/yq/releases/download/v4.54.1/yq_linux_amd64" ]
  run "$DEST/yq" --version
  [[ "$output" == *"version v4.54.1"* ]]
}

@test "never downloads from releases/latest" {
  run_install
  [ "$status" -eq 0 ]
  run grep -c 'latest' "$MOCK_LOG"
  [ "$output" = "0" ]
}

@test "a checksum mismatch is exit 1 and installs nothing" {
  printf 'tampered' >> "$SERVE/yq_linux_amd64"
  run_install
  [ "$status" -eq 1 ]
  [[ "$output" == *"sha256 mismatch"* ]]
  [ ! -e "$DEST/yq" ]
}

@test "a binary that reports another version is exit 1" {
  fake_yq "$SERVE/yq_linux_amd64" "v4.54.2"
  : > "$ROOT/.yq.sha256"
  pin_sha yq_linux_amd64 "$(sha "$SERVE/yq_linux_amd64")"
  run_install
  [ "$status" -eq 1 ]
  [[ "$output" == *"reports"*"v4.54.2"*"expected v4.54.1"* ]]
}

@test "already installed with the pinned checksum: no download, exit 0" {
  cp "$SERVE/yq_linux_amd64" "$DEST/yq"
  run_install
  [ "$status" -eq 0 ]
  [[ "$output" == *"already installed"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "an installed yq with another checksum is replaced" {
  fake_yq "$DEST/yq" "v4.54.2"
  run_install
  [ "$status" -eq 0 ]
  [ -s "$MOCK_LOG" ]
  run "$DEST/yq" --version
  [[ "$output" == *"version v4.54.1"* ]]
}

@test "a missing .yq.version is exit 2" {
  rm "$ROOT/.yq.version"
  run_install
  [ "$status" -eq 2 ]
  [[ "$output" == *".yq.version"* ]]
}

@test "a .yq.version that is not exactly X.Y.Z is exit 2" {
  local bad
  for bad in 'v4.54.1' 'latest' '4.54' '4.54.1-rc1' ' 4.54.1' $'4.54.1\n4.54.2'; do
    printf '%s\n' "$bad" > "$ROOT/.yq.version"
    run_install
    [ "$status" -eq 2 ]
  done
}

@test "no pinned checksum for the platform's asset is exit 2" {
  run "$BASH" "$SCRIPT" --root "$ROOT" --dest "$DEST" --os linux --arch arm64
  [ "$status" -eq 2 ]
  [[ "$output" == *"no pinned sha256 for yq_linux_arm64"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "a failed download is exit 2" {
  rm "$SERVE/yq_linux_amd64"
  run_install
  [ "$status" -eq 2 ]
  [ ! -e "$DEST/yq" ]
}

@test "an unsupported architecture is exit 2" {
  run "$BASH" "$SCRIPT" --root "$ROOT" --dest "$DEST" --os linux --arch mips
  [ "$status" -eq 2 ]
}

@test "an unknown argument is exit 1" {
  run "$BASH" "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown argument: --bogus"* ]]
}

@test "--help exits 0 and installs nothing" {
  run "$BASH" "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage"* ]]
  [ ! -s "$MOCK_LOG" ]
}

@test "REAL TREE: the repository's pin files are read and the amd64 asset is pinned" {
  run "$BASH" "$SCRIPT" --root "$REPO_ROOT" --print-pin --os linux --arch amd64
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^yq_linux_amd64\ v[0-9]+\.[0-9]+\.[0-9]+\ [0-9a-f]{64}$ ]]
}
