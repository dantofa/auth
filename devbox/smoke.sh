#!/usr/bin/env bash
# Assertions for the devbox plugin smoke test (see devbox/smoke-harness.sh). Runs
# inside the synthetic consumer's devbox environment, CWD = the harness dir, after
# `devbox install` applied both plugins (packages + init_hook + env).
#
#   smoke.sh <auth checkout> [expected revision]
set -euo pipefail

src="${1:?usage: smoke.sh <auth checkout> [expected revision]}"
expected="${2:-}"
pkg="${DEVBOX_PACKAGES_DIR:?run inside the harness devbox environment}/dantofa-auth"
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "--- toolchain the recipes need, from the platform plugin ---"
for t in dctl kubectl jq curl just; do
  command -v "$t" >/dev/null || fail "missing on PATH: $t"
done
echo "  ok"

echo "--- files materialized by the init_hook, matching this checkout ---"
cmp -s .just/auth.just "${src}/auth.just" || fail ".just/auth.just differs from auth.just"
cmp -s .claude/skills/dantofa-auth/SKILL.md "${src}/devbox/SKILL.md" || fail "skill differs from devbox/SKILL.md"
head -3 .claude/skills/dantofa-auth/SKILL.md | grep -qx 'name: dantofa-auth' || fail "skill frontmatter lacks name: dantofa-auth"
test ! -e .just/auth || fail ".just/auth exists: the bundle belongs in the profile only"
echo "  ok"

echo "--- the component bundle in the profile, as dctl sees it ---"
# The packaged tree is what the flake ref sees: tracked files only for git+file.
for f in $(git -C "$src" ls-files flux); do
  cmp -s "${pkg}/${f}" "${src}/${f}" || fail "${pkg}/${f} missing or differs"
done
test -f "${pkg}/flux/auth/kustomization.yaml" || fail "flux tree malformed"
# component.yaml is the template with only the revision filled in, quoted.
revision="$(sed -n 's/^    revision: "\(.*\)"$/\1/p' "${pkg}/component.yaml")"
[[ "$revision" =~ ^([0-9a-f]{40}|dirty-.+)$ ]] || fail "revision '${revision}' is neither a commit nor dirty-*"
if [[ -n "$expected" ]]; then
  [[ "$revision" == "$expected" ]] || fail "packaged revision ${revision}, checkout HEAD ${expected}"
fi
diff <(sed "s|\"${revision}\"|\"@revision@\"|" "${pkg}/component.yaml") "${src}/component.yaml.in" >/dev/null \
  || fail "component.yaml differs from component.yaml.in beyond the revision"
# The discovery the platform's preview runs (install --all), without a cluster.
plan="$(dctl component install --all --dry-run)" || fail "dctl rejects the bundle: ${plan}"
jq -e --arg rev "$revision" --arg dir "$pkg" \
  '.install | length == 1 and .[0].component == "auth" and .[0].revision == $rev and .[0].dir == $dir' \
  <<<"$plan" >/dev/null || fail "install --all does not find exactly the auth bundle: ${plan}"
echo "  ok (revision ${revision})"

echo "--- alongside the platform plugin, which owns the rest of .just/ ---"
test -f .just/cluster.just || fail "platform's .just/cluster.just missing"
test -f .claude/skills/dantofa-platform/SKILL.md || fail "platform's skill missing"
# The profile is shared: ours stays under dantofa-auth/, the platform's on top.
test -f "${DEVBOX_PACKAGES_DIR}/SKILL.md" || fail "platform's SKILL.md gone from the profile"
cmp -s "${DEVBOX_PACKAGES_DIR}/SKILL.md" .claude/skills/dantofa-platform/SKILL.md || fail "platform skill clobbered"
echo "  ok"

echo "--- .gitignore entries, once each ---"
for p in '.just/' '.claude/skills/dantofa-auth/' '.claude/skills/dantofa-platform/'; do
  test "$(grep -cxF "$p" .gitignore)" -eq 1 || fail ".gitignore entry missing or duplicated: $p"
done
echo "  ok"

echo "--- consumer justfile imports both modules once, own recipe intact ---"
test "$(grep -cF ".just/auth.just" justfile)" -eq 1 || fail "auth import missing or duplicated"
test "$(grep -cF ".just/cluster.just" justfile)" -eq 1 || fail "cluster import missing or duplicated"
summary="$(just --summary | tr ' ' '\n')"
for r in app-build auth cluster; do
  grep -qx "$r" <<<"$summary" || fail "recipe $r not available"
done
echo "  ok"

echo "--- dispatch, and deploy installs the profile's bundle ---"
just --dry-run auth deploy 2>&1 | grep -q 'auth-deploy' || fail "auth deploy does not dispatch"
just --dry-run auth verify 2>&1 | grep -q 'auth-verify' || fail "auth verify does not dispatch"
test "$(just --evaluate auth_local)" = false || fail "auth_local is true in a downstream copy"
out="$(DCTL='echo' just auth deploy 2>/dev/null)"
test "$out" = "component install ${pkg} --wait --timeout 30m" || fail "auth deploy runs: ${out}"
echo "  ok"

echo "--- a stale copy warns, auth-sync refreshes it and only its own files ---"
echo '# stale rev' >> .just/auth.just
cp .just/cluster.just "${TMPDIR:-/tmp}/cluster.just.before"
out="$(just auth no-such-action 2>&1 || true)"
grep -qF "auth-sync.sh" <<<"$out" || { echo "$out"; fail "no drift warning for a stale .just/auth.just"; }
bash "${pkg}/auth-sync.sh"
cmp -s .just/auth.just "${pkg}/auth.just" || fail "auth-sync did not refresh .just/auth.just"
cmp -s .just/cluster.just "${TMPDIR:-/tmp}/cluster.just.before" || fail "auth-sync touched .just/cluster.just"
out="$(just auth no-such-action 2>&1 || true)"
! grep -qF "auth-sync.sh" <<<"$out" || fail "drift warning for an up-to-date copy"
test "$(grep -cF ".just/auth.just" justfile)" -eq 1 || fail "re-sync duplicated the import"
echo "  ok"

echo "--- auth-sync creates a justfile, and leaves a hand-written import alone ---"
probe="$(mktemp -d)"
( cd "$probe" && bash "${pkg}/auth-sync.sh" >/dev/null && bash "${pkg}/auth-sync.sh" >/dev/null )
test "$(grep -cxF "import '.just/auth.just'" "${probe}/justfile")" -eq 1 || fail "created justfile lacks the import, or duplicated it"
rm -rf "${probe:?}"
probe="$(mktemp -d)"
printf 'import? ".just/auth.just"\n' > "${probe}/justfile"
( cd "$probe" && bash "${pkg}/auth-sync.sh" >/dev/null )
test "$(cat "${probe}/justfile")" = 'import? ".just/auth.just"' || fail "a hand-written import was rewritten"
rm -rf "${probe:?}"
echo "  ok"

echo "DEVBOX PLUGIN SMOKE OK"
