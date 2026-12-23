#!/usr/bin/env bash
# Copy the auth plugin's files from the devbox profile into the project, and make
# the project's justfile import the module. The plugin's init_hook runs this on
# every `devbox shell`; run it by hand after `devbox update` inside an already-open
# shell, where devbox skips the init_hook (`just auth` warns when the copy drifts).
#
#   .just/auth.just                         the `just auth ...` recipes
#   .claude/skills/dantofa-auth/SKILL.md    the agent skill
#
# These are build output (gitignored, overwritten every time), not scaffolds. Only
# these paths are touched: the platform plugin owns the rest of .just/. The component
# bundle (component.yaml and flux/) is not copied: dctl installs it straight from
# the profile.
set -euo pipefail

src="${DEVBOX_PACKAGES_DIR:?run inside a devbox shell of a project using the auth plugin}/dantofa-auth"

mkdir -p .just .claude/skills/dantofa-auth
install -m 0644 "$src/auth.just" .just/auth.just
install -m 0644 "$src/SKILL.md" .claude/skills/dantofa-auth/SKILL.md

# The justfile import, as the platform's ensure-justfile.sh does for cluster.just:
# reuse whichever justfile just would pick up, match on the import PATH so a
# hand-written variant is left alone, and never splice onto a last line that has
# no newline.
import_path=".just/auth.just"
line="import '${import_path}'"
comment="# Zitadel recipes (\`just auth ...\`) from the dantofa auth devbox plugin."

jf=""
for candidate in justfile Justfile .justfile .Justfile; do
  if [ -f "$candidate" ]; then
    jf="$candidate"
    break
  fi
done

if [ -z "$jf" ]; then
  printf '%s\n%s\n' "$comment" "$line" > justfile
  echo "dantofa-auth: created justfile importing ${import_path}"
  exit 0
fi

if command grep -qF "$import_path" "$jf"; then
  exit 0
fi

sep=""
if [ -s "$jf" ]; then
  if [ "$(tail -c 1 "$jf" | wc -l)" -eq 0 ]; then
    printf '\n' >> "$jf"
  fi
  sep=$'\n'
fi
printf '%s%s\n%s\n' "$sep" "$comment" "$line" >> "$jf"
echo "dantofa-auth: added ${import_path} import to ${jf}"
