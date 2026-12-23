# auth.just -- recipes for Zitadel and the ZitadelClient API on a dantofa platform
# cluster, under one namespace: `just auth <action>`.
#
#   just auth deploy        # install the auth component (dctl component install) and wait
#   just auth verify        # gate: Flux revision, database backups, endpoints, ZitadelClient
#   just auth credentials   # print the console URL and the initial admin login
#
# This repo imports it from its root. Downstream projects get it from this repo's
# devbox plugin (devbox/plugin.json), which copies it to .just/auth.just and makes
# the project's justfile import it; the component bundle it installs (component.yaml
# next to the flux/ tree) stays in the devbox profile, pinned by devbox.lock. Recipes
# other than `auth` are prefixed auth- so they cannot collide with the project's own.
# It needs the platform's toolchain (dctl, kubectl, jq, curl), which the platform
# plugin provides.
#
# Config is read from the environment:
#   DCTL, KUBECONFIG  as for cluster.just
#   AUTH_INSTANCE, AUTH_ORG, AUTH_ADMIN_DOMAIN  first-install names (component.yaml.in
#                     settings; dctl reads them, and keeps installed values without them)
#   AUTH_REPO_URL     this repo only: the git URL its bundle names (default: https://github.com/dantofa/auth)
#   EXPECTED_SHA      commit `auth verify` expects Flux to have applied
#   FLUX_TIMEOUT      Flux waits in `auth deploy` (default: 30m) and `auth verify` (default: 20m)
#   TF_TIMEOUT        ZitadelClient waits in `auth verify` (default: 600s)
#   CURL_FLAGS        extra curl flags, e.g. -k without the local CA exported

# True in this repo, where the manifest template sits next to this module; false in
# a downstream copy (.just/auth.just), which installs the profile's bundle.
auth_local := path_exists(source_directory() / "component.yaml.in")

# Dispatcher: `just auth <action>` -> `just auth-<action>`. Also warns when this
# copy has drifted from the devbox profile's (`devbox update` in an open shell, where
# devbox skips the init_hook); a no-op in this repo and outside devbox.
# Zitadel on this cluster: `just auth deploy`, `just auth verify`, `just auth credentials`
auth action *args:
  @if [ -n "${DEVBOX_PACKAGES_DIR:-}" ] && [ -f "$DEVBOX_PACKAGES_DIR/dantofa-auth/auth.just" ] && ! cmp -s "$DEVBOX_PACKAGES_DIR/dantofa-auth/auth.just" {{quote(source_file())}}; then echo "warning: {{source_file()}} is out of date with the auth plugin pin (devbox update in an open shell?); refresh it with: bash \"\$DEVBOX_PACKAGES_DIR/dantofa-auth/auth-sync.sh\"" >&2; fi
  {{quote(just_executable())}} --justfile {{quote(justfile())}} auth-{{action}} {{args}}

# `dctl component install` does the rest: it checks the platform version and layers
# component.yaml requires, delivers the source by the cluster's type (kind: the
# bundle's flux/ tree pushed as the `auth` artifact; DOKS: a GitRepository `auth`
# pinned to the bundle's commit), applies the `auth` root and waits for it.
# Downstream the bundle is the plugin's, in the devbox profile. Here it is rendered
# from component.yaml.in into a temporary directory, with flux/ linked to this
# checkout and the revision set to the PR head in the preview workflow ($PR_HEAD_SHA:
# the merge commit a PR checkout sits on is not fetchable by commit), else HEAD, or
# dirty-<HEAD> when flux/ or the template has local changes: kind takes that, DOKS
# refuses it, as it clones the commit and would not see them. DOKS also needs HEAD
# pushed.
# Install the auth component on the cluster in $KUBECONFIG and wait for it
[private]
auth-deploy:
  #!/usr/bin/env bash
  set -euo pipefail
  export KUBECONFIG="${KUBECONFIG:-.kubeconfig}"
  # shellcheck disable=SC2206
  dctl=(${DCTL:-nix run github:dantofa/platform#default --})
  if {{auth_local}}; then
    cd {{quote(source_directory())}}
    if [[ -n "${PR_HEAD_SHA:-}" ]]; then
      revision=$PR_HEAD_SHA
    else
      revision=$(git rev-parse HEAD 2>/dev/null || echo unknown)
      if [[ $revision == unknown || -n "$(git status --porcelain -- flux component.yaml.in)" ]]; then
        revision="dirty-${revision:0:7}"
      elif [[ -z "$(git branch -r --contains HEAD 2>/dev/null)" ]]; then
        echo "auth deploy: warning: HEAD ${revision:0:7} is on no remote branch; a DOKS cluster cannot fetch it until it is pushed" >&2
      fi
    fi
    bundle=$(mktemp -d)
    trap 'rm -rf "$bundle"' EXIT
    sed -e "s|@revision@|${revision}|" \
        -e "s|url: https://github.com/dantofa/auth\$|url: ${AUTH_REPO_URL:-https://github.com/dantofa/auth}|" \
        component.yaml.in > "$bundle/component.yaml"
    ln -s "$PWD/flux" "$bundle/flux"
  else
    bundle="${DEVBOX_PACKAGES_DIR:?run inside the devbox shell: the auth bundle is in its profile}/dantofa-auth"
  fi
  "${dctl[@]}" component install "$bundle" --wait --timeout "${FLUX_TIMEOUT:-30m}"

# The login is read from the deployed HelmRelease (ExternalDomain, the first org
# and admin user), so it reflects what was installed rather than this checkout's
# defaults. A username with its own @domain is the login name as-is; Zitadel only
# suffixes one without, with the org domain: the org name with spaces as hyphens,
# characters other than letters, digits and hyphens dropped, lowercased, under
# ExternalDomain.
# The password is the initial one from the zitadel-admin Secret: Zitadel forces a
# change on first login and never writes the new one back. Waits (up to 5m) only
# for those two objects, not for Zitadel to be ready; `just auth verify` does that.
# Print the Zitadel console URL and the initial admin login
[private]
auth-credentials:
  #!/usr/bin/env bash
  set -euo pipefail
  export KUBECONFIG="${KUBECONFIG:-.kubeconfig}"
  for _ in $(seq 1 60); do
    kubectl -n auth get helmrelease/zitadel secret/zitadel-admin >/dev/null 2>&1 && break
    sleep 5
  done
  config=$(kubectl -n auth get helmrelease zitadel -o json | jq -c '.spec.values.zitadel.configmapConfig')
  host=$(jq -r '.ExternalDomain' <<<"$config")
  org=$(jq -r '.FirstInstance.Org.Name' <<<"$config")
  user=$(jq -r '.FirstInstance.Org.Human.UserName' <<<"$config")
  if [[ "$user" != *@* ]]; then
    label=${org// /-}
    label=${label//[^A-Za-z0-9-]/}
    user+="@${label,,}.${host}"
  fi
  password=$(kubectl -n auth get secret zitadel-admin -o jsonpath='{.data.password}' | base64 -d)
  echo "Console:  https://${host}/ui/console"
  echo "Login:    ${user}"
  echo "Password: ${password}  (initial; changed on first login)"

# End-to-end check of the ZitadelClient API (flux/auth/client-api.yaml), used the
# way a downstream app uses it: in a throwaway tenant namespace, declare a client and
# wait for kro and tofu-controller to create it in Zitadel and deliver its Secret
# there; prove the secret authenticates at the public token endpoint; check that a
# client redirecting off the cluster's base domain is refused. Then delete both and
# check the client is destroyed and nothing is left behind in auth. Locally, export
# the CA first (`just cluster local ca`) or pass CURL_FLAGS=-k.
# Gate on the ZitadelClient API: delivery, client auth, redirect rule, destroy
[private]
auth-verify-client:
  #!/usr/bin/env bash
  set -euo pipefail
  export KUBECONFIG="${KUBECONFIG:-.kubeconfig}"
  timeout="${TF_TIMEOUT:-600s}"
  ns="zitadel-e2e-$(date +%s)"
  host=$(kubectl -n auth get ingress zitadel -o jsonpath='{.spec.rules[0].host}')
  base=${host#auth.}
  redirect="https://${ns}.${base}/callback"
  fail() { echo "CLIENT GATE FAILED: $*" >&2; exit 1; }
  # tf <instance> <jsonpath> -- reads the Terraform object kro made in auth for an instance
  tf() {
    kubectl -n auth get terraform -o jsonpath="{.items[*]$2}" \
      -l "kro.run/instance-namespace=${ns},kro.run/instance-name=$1"
  }
  # On failure: delete the namespace, whose instances' finalizers destroy what they
  # created. The state Secrets stay in auth, for cleaning up by hand if that fails too.
  cleanup() { kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT

  kubectl apply -f - <<EOF
  apiVersion: v1
  kind: Namespace
  metadata:
    name: ${ns}
    labels:
      dantofa.dev/tenant: ${ns}
  ---
  apiVersion: auth.dantofa.dev/v1alpha1
  kind: ZitadelClient
  metadata:
    name: web
    namespace: ${ns}
  spec:
    redirectURIs: ["${redirect}"]
    roles: {viewer: Viewer}
  ---
  apiVersion: auth.dantofa.dev/v1alpha1
  kind: ZitadelClient
  metadata:
    name: offsite
    namespace: ${ns}
  spec:
    redirectURIs: ["https://example.com/callback"]
  EOF

  # Poll rather than `kubectl wait`: a plan/apply error (reason *Failed) only
  # retries the same failure, so stop at the first one instead of the timeout.
  echo "Waiting for zitadelclient/web in ${ns} (timeout ${timeout})..."
  deadline=$((SECONDS + ${timeout%s}))
  ready() { kubectl -n "$ns" get zitadelclient web -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'; }
  until [[ "$(ready)" == True ]]; do
    if [[ "$(tf web '.status.conditions[?(@.type=="Ready")].reason')" == *Failed || $SECONDS -ge $deadline ]]; then
      kubectl -n "$ns" get zitadelclient web -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}' >&2 || true
      tf web '.status.conditions[?(@.type=="Ready")].message' >&2 || true
      fail "zitadelclient ${ns}/web did not become Ready"
    fi
    sleep 5
  done
  secret=$(kubectl -n "$ns" get zitadelclient web -o jsonpath='{.status.secretName}')
  out() { kubectl -n "$ns" get secret "$secret" -o jsonpath="{.data.$1}" | base64 -d; }
  client_id=$(out client_id)
  client_secret=$(out client_secret)
  [[ -n "$client_id" && -n "$client_secret" && "$(out issuer)" == "https://${host}" ]] ||
    fail "secret ${ns}/${secret} lacks client_id/client_secret/issuer"
  echo "ok: client ${client_id} delivered to ${ns}/${secret} by terraform/$(tf web .metadata.name) in auth"

  # Redeem a made-up authorization code: the token endpoint authenticates the
  # client before it looks at the code, so a valid secret gets past that
  # (invalid_request) and a wrong one is invalid_client. That proves the secret
  # without a browser login. (client_credentials can't be used: Zitadel reserves it
  # for machine users.)
  # token_error <secret> -- prints the token endpoint's OAuth error code
  token_error() {
    # shellcheck disable=SC2086
    curl -sS --retry 5 --retry-delay 5 ${CURL_FLAGS:-} \
      -u "${client_id}:$1" -d grant_type=authorization_code -d code=not-a-code \
      --data-urlencode "redirect_uri=${redirect}" \
      "https://${host}/oauth/v2/token" | jq -r '.error // "none"'
  }
  wrong=$(token_error not-the-secret)
  right=$(token_error "$client_secret")
  if [[ "$wrong" != invalid_client || "$right" == invalid_client ]]; then
    fail "token endpoint said '${right}' for the real secret, '${wrong}' for a wrong one"
  fi
  echo "ok: client secret authenticates (${right}; wrong secret: ${wrong})"

  # The off-domain client must fail at plan, on the module's redirect precondition.
  until [[ "$(tf offsite '.status.conditions[?(@.type=="Ready")].reason')" == *Failed ]]; do
    [[ $SECONDS -lt $deadline ]] || fail "zitadelclient ${ns}/offsite was not refused"
    sleep 5
  done
  message=$(tf offsite '.status.conditions[?(@.type=="Ready")].message')
  [[ "$message" == *"Redirect URIs must be https on ${base}"* ]] ||
    fail "zitadelclient ${ns}/offsite failed for another reason: ${message}"
  ! kubectl -n "$ns" get secret offsite-oidc >/dev/null 2>&1 ||
    fail "zitadelclient ${ns}/offsite got credentials"
  echo "ok: a redirect URI off ${base} is refused"

  # Deleting waits on kro, which deletes the copy and the Terraform object, whose
  # finalizer runs destroy first.
  tf_names=$(tf web .metadata.name; echo; tf offsite .metadata.name)
  kubectl -n "$ns" delete zitadelclient web offsite --timeout="$timeout"
  gone=$(token_error "$client_secret")
  [[ "$gone" == invalid_client ]] || fail "the client still authenticates after deletion (${gone})"
  for name in $tf_names; do
    ! kubectl -n auth get terraform "$name" >/dev/null 2>&1 || fail "terraform/${name} survived its instance"
    ! kubectl -n auth get secret "${name}-outputs" >/dev/null 2>&1 || fail "secret ${name}-outputs survived its instance"
    # tofu-controller keeps the (now empty) state Secret after destroy; drop it so
    # repeated runs do not pile up state in the namespace.
    kubectl -n auth delete secret "tfstate-default-${name}" --ignore-not-found >/dev/null
  done
  ! kubectl -n "$ns" get secret "$secret" >/dev/null 2>&1 || fail "secret ${ns}/${secret} survived its instance"
  echo "ok: deleting the instances destroyed the client and removed their objects"
  kubectl delete namespace "$ns" --wait=false >/dev/null
  trap - EXIT
  echo "auth-verify-client: OK"

# Deployment gate, the same locally, in CI and downstream:
#   1. Flux applied the expected commit and is healthy: $EXPECTED_SHA when set, else
#      the revision `auth deploy` installed (the root's dantofa.dev/component-revision),
#      which only a git source reports (a kind artifact is latest@sha256:...)
#   2. the database is up, archiving WAL, and has a completed base backup
#   3. Zitadel answers at the public URL: ready, OIDC issuer, login UI
#   4. a ZitadelClient in another namespace gets working credentials, an off-domain
#      redirect is refused, and deletion destroys the client (auth-verify-client)
# The URL is read from the deployed Ingress rather than rebuilt here, so the gate
# tests the hostname the manifests produced, and the issuer check catches an
# Ingress host that disagrees with Zitadel's ExternalDomain.
# Curl retries cover a fresh hostname whose DNS record the tunnel just created.
# Locally, export the CA first (`just cluster local ca`) or pass CURL_FLAGS=-k.
# Gate on the auth deployment: Flux revision, database backups, public endpoints, ZitadelClients
[private]
auth-verify:
  #!/usr/bin/env bash
  set -euo pipefail
  export KUBECONFIG="${KUBECONFIG:-.kubeconfig}"
  timeout="${FLUX_TIMEOUT:-20m}"
  step() { echo "--- $*"; }
  # What `flux reconcile --with-source` does, with kubectl alone (the platform
  # toolchain ships no flux CLI): request a reconcile through the annotation, wait
  # for the controller to report handling that exact request, then for Ready.
  # reconcile <resource>
  reconcile() {
    local token
    token=$(date +%s%N)
    kubectl -n flux-system annotate --overwrite "$1" "reconcile.fluxcd.io/requestedAt=${token}" >/dev/null
    kubectl -n flux-system wait "$1" --for=jsonpath='{.status.lastHandledReconcileAt}'="$token" --timeout="$timeout"
    kubectl -n flux-system wait "$1" --for=condition=Ready --timeout="$timeout"
  }

  step "Flux: reconcile the auth root from its source"
  source_kind=$(kubectl -n flux-system get kustomization auth -o jsonpath='{.spec.sourceRef.kind}')
  reconcile "${source_kind,,}.source.toolkit.fluxcd.io/auth"
  reconcile kustomization.kustomize.toolkit.fluxcd.io/auth
  expected="${EXPECTED_SHA:-}"
  if [[ -z "$expected" && "$source_kind" == GitRepository ]]; then
    expected=$(kubectl -n flux-system get kustomization auth \
      -o jsonpath='{.metadata.annotations.dantofa\.dev/component-revision}')
  fi
  applied=$(kubectl -n flux-system get kustomization auth -o jsonpath='{.status.lastAppliedRevision}')
  echo "applied revision: $applied"
  if [[ -n "$expected" && "$applied" != *"$expected" ]]; then
    echo "verify: expected commit $expected, Flux applied $applied" >&2
    exit 1
  fi

  step "Database: ready, archiving WAL, base backup completed"
  kubectl -n auth wait cluster.postgresql.cnpg.io/zitadel-db --for=condition=Ready --timeout="$timeout"
  kubectl -n auth wait cluster.postgresql.cnpg.io/zitadel-db --for=condition=ContinuousArchiving --timeout=10m
  for _ in $(seq 1 60); do
    phase=$(kubectl -n auth get backup -l cnpg.io/scheduled-backup=zitadel-db-daily \
      -o jsonpath='{.items[*].status.phase}')
    [[ " $phase " == *" completed "* ]] && break
    [[ " $phase " == *" failed "* ]] && { kubectl -n auth describe backup; exit 1; }
    sleep 10
  done
  [[ " $phase " == *" completed "* ]] || { echo "verify: no completed base backup (phases: ${phase:-none})" >&2; exit 1; }

  host=$(kubectl -n auth get ingress zitadel -o jsonpath='{.spec.rules[0].host}')
  [[ -n "$host" ]] || { echo "verify: ingress auth/zitadel has no host" >&2; exit 1; }
  issuer="https://${host}"
  # shellcheck disable=SC2206
  curl=(curl -fsS --retry 30 --retry-delay 10 --retry-all-errors ${CURL_FLAGS:-})
  step "Zitadel: $issuer"
  "${curl[@]}" -o /dev/null "$issuer/debug/ready"
  "${curl[@]}" "$issuer/.well-known/openid-configuration" \
    | jq -e --arg iss "$issuer" '.issuer == $iss' >/dev/null
  "${curl[@]}" -L -o /dev/null "$issuer/ui/v2/login/"
  step "ZitadelClient: a throwaway client in its own namespace"
  {{quote(just_executable())}} --justfile {{quote(justfile())}} auth-verify-client
  echo "verify: $host OK"

