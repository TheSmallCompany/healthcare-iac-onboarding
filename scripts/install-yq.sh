#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# install-yq.sh — install the ONE yq CI runs: the version in .yq.version,
# verified against the sha256 pinned in .yq.sha256 (iac#4638).
#
# WHY
#
# Until iac#4638 every yq install in CI (29 steps in 16 workflows, deploy-dev,
# deploy-staging and deploy-prod among them) downloaded releases/latest. yq
# v4.54.2 shipped at 2026-11-06T02:41Z and accepts invalid YAML that v4.54.1
# and libyaml reject (': : :' parses to empty keys and exits 0). From that
# moment every lint that relies on yq to refuse a broken workflow passed it,
# and four of their tests went red on every PR, with no change of ours.
#
# The version is now a pin, like .pulumi.version and .runner-image. The
# checksum is pinned in the repository, not read from the release at install
# time: a checksum fetched from the same release only proves the download is
# whole, not that it is the binary that was reviewed. Move the pin with
# scripts/bump-yq.sh, in a PR whose CI run on the new yq is its test.
#
# Lint: scripts/lint-cli-download-pins.sh (every yq install goes through here).
#
# Usage:
#   scripts/install-yq.sh                      # install into /usr/local/bin
#   scripts/install-yq.sh --dest DIR           # install into DIR
#   scripts/install-yq.sh --root DIR           # read the pin files from DIR
#   scripts/install-yq.sh --os linux --arch amd64   # override the platform
#   scripts/install-yq.sh --print-pin          # print "<asset> v<ver> <sha>"
#
# When DEST already holds a yq with the pinned checksum, nothing is downloaded.
# When DEST is not writable, the copy runs through sudo.
#
# Exit codes:
#   0  the pinned yq is installed (or already was) and reports its version
#   1  the download's sha256 differs from the pin, the installed binary reports
#      another version, or an unknown argument
#   2  a pin file is missing or malformed, no checksum is pinned for this
#      platform, an unsupported platform, a failed download or a missing tool
#      (fail closed: nothing is installed)
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SELF="install-yq"
BASE_URL="https://github.com/mikefarah/yq/releases/download"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="/usr/local/bin"
OS=""
ARCH=""
PRINT_PIN=false

usage() {
  sed -n '/^# Usage:/,/^# Exit codes:/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | sed '$d'
}

die() {
  local code="$1"
  shift
  echo "❌ $SELF: $*" >&2
  exit "$code"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root)
      [[ $# -ge 2 ]] || die 1 "--root needs a directory"
      ROOT="$2"
      shift 2
      ;;
    --dest)
      [[ $# -ge 2 ]] || die 1 "--dest needs a directory"
      DEST="$2"
      shift 2
      ;;
    --os)
      [[ $# -ge 2 ]] || die 1 "--os needs a value"
      OS="$2"
      shift 2
      ;;
    --arch)
      [[ $# -ge 2 ]] || die 1 "--arch needs a value"
      ARCH="$2"
      shift 2
      ;;
    --print-pin)
      PRINT_PIN=true
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum > /dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die 2 "neither sha256sum nor shasum is installed"
  fi
}

# ── The platform ─────────────────────────────────────────────────────────────
if [[ -z "$OS" ]]; then
  case "$(uname -s)" in
    Linux) OS=linux ;;
    Darwin) OS=darwin ;;
    *) die 2 "unsupported operating system: $(uname -s)" ;;
  esac
fi
if [[ -z "$ARCH" ]]; then
  case "$(uname -m)" in
    x86_64 | amd64) ARCH=amd64 ;;
    aarch64 | arm64) ARCH=arm64 ;;
    *) die 2 "unsupported architecture: $(uname -m)" ;;
  esac
fi
case "$OS" in linux | darwin) ;; *) die 2 "unsupported --os: $OS" ;; esac
case "$ARCH" in amd64 | arm64) ;; *) die 2 "unsupported --arch: $ARCH" ;; esac
ASSET="yq_${OS}_${ARCH}"

# ── The pin ──────────────────────────────────────────────────────────────────
VERSION_FILE="$ROOT/.yq.version"
SHA_FILE="$ROOT/.yq.sha256"
[[ -f "$VERSION_FILE" ]] || die 2 "$VERSION_FILE is missing (the yq pin, iac#4638)"
[[ -f "$SHA_FILE" ]] || die 2 "$SHA_FILE is missing (the yq checksums, iac#4638)"

# Exactly one line holding X.Y.Z; the trailing newline is optional.
VERSION_RAW="$(cat "$VERSION_FILE")"
[[ "$VERSION_RAW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die 2 "$VERSION_FILE must hold exactly one X.Y.Z version line, got: $(printf '%q' "$VERSION_RAW")"
TAG="v$VERSION_RAW"

WANT="$(awk -v a="$ASSET" '$2 == a && NF == 2 {print $1}' "$SHA_FILE")"
[[ -n "$WANT" ]] || die 2 "no pinned sha256 for $ASSET in $SHA_FILE (add it with scripts/bump-yq.sh)"
[[ "$(printf '%s\n' "$WANT" | wc -l | tr -d ' ')" == "1" ]] || die 2 "$SHA_FILE pins $ASSET more than once"
[[ "$WANT" =~ ^[0-9a-f]{64}$ ]] || die 2 "$SHA_FILE: the sha256 for $ASSET is not 64 lowercase hex characters"

if [[ "$PRINT_PIN" == true ]]; then
  echo "$ASSET $TAG $WANT"
  exit 0
fi

# ── Install ──────────────────────────────────────────────────────────────────
TARGET="$DEST/yq"

check_version() {
  local reported
  reported="$("$TARGET" --version 2>&1 || true)"
  if [[ "$reported" != *"version $TAG" ]]; then
    die 1 "$TARGET reports '$reported', expected $TAG"
  fi
  echo "✅ $SELF: $reported ($ASSET, sha256 $WANT)"
}

if [[ -f "$TARGET" && "$(sha256_of "$TARGET")" == "$WANT" ]]; then
  echo "ℹ️  $SELF: $TAG already installed at $TARGET"
  check_version
  exit 0
fi

command -v curl > /dev/null 2>&1 || die 2 "curl is not installed"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
URL="$BASE_URL/$TAG/$ASSET"
curl -fsSL --retry 3 --retry-delay 2 -o "$WORK/yq" "$URL" || die 2 "download failed: $URL"

GOT="$(sha256_of "$WORK/yq")"
if [[ "$GOT" != "$WANT" ]]; then
  die 1 "sha256 mismatch for $URL: got $GOT, pinned $WANT. Nothing was installed."
fi

chmod 0755 "$WORK/yq"
mkdir -p "$DEST" 2> /dev/null || true
if [[ -w "$DEST" ]]; then
  cp "$WORK/yq" "$TARGET"
else
  sudo install -m 0755 "$WORK/yq" "$TARGET"
fi
check_version
