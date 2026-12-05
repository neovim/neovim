#!/usr/bin/env bash
# Check that a tag may be released (RELEASING.md). The release workflow runs it first; run it
# yourself before pushing a tag to see the same answer.
#
#   scripts/check-release-tag.sh TAG [--local]
#
# Checks:
#   1. TAG is vX.Y.Z and equals "v" + the wgvim version in CMakeLists.txt at the tagged
#      commit, which has no pre-release part (WGVIM_VERSION_PRERELEASE "").
#   2. The tagged commit is on master (origin/master).
#   3. CHANGELOG.md at the tagged commit has a "## X.Y.Z" section (the release notes).
#   4. The tag is annotated and signed with a release key: one of the OpenPGP public keys in
#      scripts/release-keys/*.asc. The signature is checked here, against those keys only.
#   5. GitHub has the same tag and reports its signature as verified (skipped with --local, for
#      a tag not pushed yet). That alone would not do: GitHub reports "verified" for any key
#      that is registered to the tagger's account, whatever it was made for.
#
# Needs git and gpg, and gh (GitHub CLI, authenticated, or $GH_TOKEN) for check 5.

set -euo pipefail

TAG="${1:?usage: check-release-tag.sh TAG [--local]}"
LOCAL=0
[ "${2:-}" = "--local" ] && LOCAL=1
REPO="${GITHUB_REPOSITORY:-wgvisots/wgvim}"
fail() { echo "check-release-tag: FAIL: $*" >&2; exit 1; }
ok() { echo "check-release-tag: ok: $*"; }

[[ "$TAG" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || fail "$TAG is not vX.Y.Z"
WANT="${TAG#v}"
COMMIT="$(git rev-parse --verify "$TAG^{commit}" 2>/dev/null)" || fail "no tag $TAG here"

# 1. The version at the tagged commit.
CML="$(git show "$COMMIT:CMakeLists.txt")"
get() { sed -n "s/^set(WGVIM_VERSION_$1 \"\{0,1\}\([^\")]*\)\"\{0,1\})$/\1/p" <<<"$CML"; }
HAVE="$(get MAJOR).$(get MINOR).$(get PATCH)"
PRE="$(get PRERELEASE)"
[ -z "$PRE" ] || fail "the version at $TAG is $HAVE$PRE: a release commit has WGVIM_VERSION_PRERELEASE \"\""
[ "$HAVE" = "$WANT" ] || fail "tag $TAG, but CMakeLists.txt at that commit says $HAVE"
ok "version $HAVE at ${COMMIT:0:12}"

# 2. On master.
git rev-parse --verify -q origin/master >/dev/null || git fetch -q origin master
git merge-base --is-ancestor "$COMMIT" origin/master \
  || fail "${COMMIT:0:12} is not on origin/master (tag the merge commit of the release PR)"
ok "the tagged commit is on master"

# 3. Release notes.
git show "$COMMIT:CHANGELOG.md" 2>/dev/null | grep -qE "^## $(sed 's/\./\\./g' <<<"$WANT")( |$)" \
  || fail "CHANGELOG.md at $TAG has no \"## $WANT\" section"
ok "CHANGELOG.md has a $WANT section"

# 4. Annotated, and signed with a release key.
[ "$(git cat-file -t "$TAG")" = tag ] || fail "$TAG is a lightweight tag: use git tag -s"
KEYDIR="$(cd "$(dirname "$0")" && pwd)/release-keys"
shopt -s nullglob
KEYS=("$KEYDIR"/*.asc)
shopt -u nullglob
[ "${#KEYS[@]}" -gt 0 ] \
  || fail "there is no release key in scripts/release-keys/ (RELEASING.md, \"One-time setup\"): add yours with: gpg --armor --export KEYID > scripts/release-keys/NAME.asc"
command -v gpg >/dev/null 2>&1 || fail "gpg is needed to check the signature of $TAG"
RING="$(mktemp -d)"
trap 'rm -rf "$RING"' EXIT
chmod 700 "$RING"
GNUPGHOME="$RING" gpg --batch --quiet --import "${KEYS[@]}" >/dev/null 2>&1 \
  || fail "could not read the keys in scripts/release-keys/"
# The keyring holds the release keys and nothing else, so a valid signature is one of theirs.
RAW="$(GNUPGHOME="$RING" git -c gpg.program=gpg verify-tag --raw "$TAG" 2>&1 || true)"
SIGNER="$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $NF; exit }' <<<"$RAW")"
BAD="$(grep -m1 -E '^\[GNUPG:\] (BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG) ' <<<"$RAW" || true)"
if [ -z "$SIGNER" ] || [ -n "$BAD" ]; then
  fail "$TAG is not signed with a release key from scripts/release-keys/ (${BAD:-no valid OpenPGP signature})"
fi
ok "signed with release key $SIGNER"

# 5. The same tag on GitHub, verified there too.
if [ "$LOCAL" = 1 ]; then
  ok "GitHub not asked (--local)"
  exit 0
fi
OBJ="$(gh api "repos/$REPO/git/ref/tags/$TAG" --jq '.object.type + " " + .object.sha')" \
  || fail "tag $TAG not found on GitHub ($REPO)"
[ "${OBJ%% *}" = tag ] || fail "on GitHub, $TAG is not an annotated tag"
[ "${OBJ#* }" = "$(git rev-parse --verify "$TAG^{tag}")" ] \
  || fail "on GitHub, $TAG is a different tag object than the one checked here"
read -r VERIFIED REASON TAGGER < <(gh api "repos/$REPO/git/tags/${OBJ#* }" \
  --jq '[(.verification.verified|tostring), .verification.reason, .tagger.name] | join(" ")')
[ "$VERIFIED" = true ] || fail "GitHub does not verify the signature of $TAG (reason: $REASON)"
ok "tagged by $TAGGER, verified by GitHub"
