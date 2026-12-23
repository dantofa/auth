#!/usr/bin/env bash
# Smoke-test the devbox plugin (devbox/plugin.json) as a downstream project gets it:
# a synthetic consumer includes the dantofa platform plugin and this one, with this
# plugin's `github:dantofa/auth` flake ref rewritten to this checkout, so the test
# exercises the current code rather than master. Then devbox/smoke.sh asserts what
# the init_hook materialized. No cluster: `just verify` covers real behavior; this
# validates only the packaging. Used by .github/workflows/devbox.yml.
#
#   devbox/smoke-harness.sh [flake-ref]
#
# flake-ref defaults to git+file://<this checkout>, which sees committed and
# modified tracked files but not untracked ones; pass path:<checkout> to include
# those (and everything else in the directory) before a first commit. With
# git+file on a clean checkout, smoke.sh also checks the packaged revision is HEAD.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ref="${1:-git+file://${repo}}"

expected=""
if [[ "$ref" == git+file://* && -z "$(git -C "$repo" status --porcelain --untracked-files=no)" ]]; then
  expected="$(git -C "$repo" rev-parse HEAD)"
fi

harness="$(mktemp -d)"
trap 'rm -rf "${harness:?}"' EXIT
sed "s#github:dantofa/auth#${ref}#g" "${repo}/devbox/plugin.json" > "${harness}/auth-plugin.json"
# The platform plugin as a new consumer gets it (master), since the auth plugin
# relies on its toolchain and shares .just/ and .claude/skills/ with it.
cat > "${harness}/devbox.json" <<'EOF'
{
  "include": ["github:dantofa/platform?dir=devbox", "path:./auth-plugin.json"]
}
EOF
# The consumer's own recipe, deliberately with NO trailing newline: both plugins
# must add their imports without splicing onto that last line.
printf 'app-build:\n  @echo building' > "${harness}/justfile"

cd "$harness"
devbox install
devbox run -- bash "${repo}/devbox/smoke.sh" "$repo" "$expected"
