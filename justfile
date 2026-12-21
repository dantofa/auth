# Cluster-ops recipes (`just cluster ...`) from the dantofa platform devbox plugin.
import '.just/cluster.just'

# Zitadel is served at auth.${base_domain}. A PR preview (.github/workflows/preview.yaml)
# gets its own cluster and base domain, so nothing here is PR-specific.

# Apply the flux/auth reconcile root. Written here rather than with
# `dctl flux kustomization create`, which cannot set substitutions; otherwise the
# same shape (wait, cluster-vars substitution, ordered after the
# platform layers it needs: the ingress controller, the Bitwarden
# ClusterSecretStore, the CNPG backup-destination generator, the tofu-controller
# policies that admit Terraform objects in the auth namespace, and kro, which serves
# the ZitadelClient API).
# $AUTH_INSTANCE and $AUTH_ORG, when set, override the instance and first org's
# names (the manifests default both to dantofa), and $AUTH_ADMIN_DOMAIN the domain
# of the first admin's login name (default dantofa.dev); they only take effect on a
# fresh install.
_reconcile-root source_kind:
  #!/usr/bin/env bash
  set -euo pipefail
  # Flux substitutes into re-serialized YAML, where the names land as plain
  # scalars, so they are limited to characters that stay a valid plain string.
  extra=""
  for var in AUTH_INSTANCE AUTH_ORG; do
    value=${!var:-}
    [[ -n "$value" ]] || continue
    if [[ ! "$value" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*$ ]]; then
      echo "_reconcile-root: $var may only contain letters, digits, spaces, . _ - (got '$value')" >&2
      exit 1
    fi
    extra+=$'\n'"      ${var,,}: \"$value\""
  done
  if [[ -n "${AUTH_ADMIN_DOMAIN:-}" ]]; then
    if [[ ! "$AUTH_ADMIN_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
      echo "_reconcile-root: AUTH_ADMIN_DOMAIN must be a lowercase domain name (got '$AUTH_ADMIN_DOMAIN')" >&2
      exit 1
    fi
    extra+=$'\n'"      auth_admin_domain: \"$AUTH_ADMIN_DOMAIN\""
  fi
  [[ -z "$extra" ]] || extra=$'\n'"    substitute:${extra}"
  kubectl apply -f - <<EOF
  apiVersion: kustomize.toolkit.fluxcd.io/v1
  kind: Kustomization
  metadata:
    name: auth
    namespace: flux-system
  spec:
    interval: 10m
    retryInterval: 1m
    # Above the HelmRelease's 15m: a cold install waits on CNPG and the init jobs.
    timeout: 20m
    path: ./flux/auth
    prune: true
    wait: true
    dependsOn:
      - name: ingress
      - name: eso-config
      - name: cnpg-backup-destination
      - name: tofu-controller-policies
      - name: kro
    sourceRef:
      kind: {{source_kind}}
      name: auth
    postBuild:${extra}
      substituteFrom:
        - kind: ConfigMap
          name: cluster-vars
  EOF

deploy arg:
  just --justfile {{justfile()}} deploy-{{arg}}

# Publishes this repo to the in-cluster registry as the `auth` artifact (push also
# registers the matching OCIRepository) and layers the flux/auth reconcile root on top.
# Deploy Zitadel to the local kind cluster at auth.${BASE_DOMAIN}
deploy-local: && zitadel-credentials
  #!/usr/bin/env bash
  set -euo pipefail
  export KUBECONFIG="${KUBECONFIG:-.kubeconfig}"
  # shellcheck disable=SC2206
  dctl=(${DCTL:-nix run github:dantofa/platform#default --})
  "${dctl[@]}" local cluster push --name auth
  just _reconcile-root OCIRepository

# The login is read from the deployed HelmRelease (ExternalDomain, the first org
# and admin user), so it reflects what was installed rather than this checkout's
# defaults. A username with its own @domain is the login name as-is; Zitadel only
# suffixes one without, with the org domain: the org name with spaces as hyphens,
# characters other than letters, digits and hyphens dropped, lowercased, under
# ExternalDomain.
# The password is the initial one from the zitadel-admin Secret: Zitadel forces a
# change on first login and never writes the new one back. Waits (up to 5m) only
# for those two objects, not for Zitadel to be ready; `just verify` does that.
# Print the Zitadel console URL and the initial admin login
[private]
zitadel-credentials:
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
zitadel-verify-client:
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
  echo "zitadel-verify-client: OK"

# With no --url, dctl points the source at this repository: under GitHub Actions the
# PR's head branch (not the merge ref), locally `origin` and the checked-out branch
# (push it first).
# Deploy Zitadel to the DOKS cluster in $KUBECONFIG
deploy-doks:
  #!/usr/bin/env bash
  set -euo pipefail
  # shellcheck disable=SC2206
  dctl=(${DCTL:-nix run github:dantofa/platform#default --})
  "${dctl[@]}" flux source create auth --type git
  just _reconcile-root GitRepository

# Deployment gate, the same locally and in CI:
#   1. Flux applied the expected commit ($EXPECTED_SHA, else the preview workflow's
#      $PR_HEAD_SHA, when set) and is healthy
#   2. the database is up, archiving WAL, and has a completed base backup
#   3. Zitadel answers at the public URL: ready, OIDC issuer, login UI
#   4. a ZitadelClient in another namespace gets working credentials, an off-domain
#      redirect is refused, and deletion destroys the client (zitadel-verify-client)
# The URL is read from the deployed Ingress rather than rebuilt here, so the gate
# tests the hostname the manifests produced, and the issuer check catches an
# Ingress host that disagrees with Zitadel's ExternalDomain.
# Curl retries cover a fresh hostname whose DNS record the tunnel just created.
# Locally, export the CA first (`just cluster local ca`) or pass CURL_FLAGS=-k.
# Gate on the auth deployment: Flux revision, database backups, public endpoints, ZitadelClients
verify:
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
  expected="${EXPECTED_SHA:-${PR_HEAD_SHA:-}}"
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
  just zitadel-verify-client
  echo "verify: $host OK"

# Local kind cluster lifecycle: `just local create|destroy [flags]`.
local action *args:
  just --justfile {{justfile()}} local-{{action}} {{args}}

# Ends with the CA exported to ${LOCAL_CA_FILE:-.local.pem}; point CURL_CA_BUNDLE
# at it (or pass CURL_FLAGS=-k) before `just verify`. `cluster-local-ca` waits up to
# ${CA_TIMEOUT:-15m} for cert-manager to mint the CA after bootstrap. `*args` pass
# through to the platform bootstrap (e.g. --grafana-cloud).
# Create a kind cluster, bootstrap the platform, and deploy Zitadel
local-create *args: (cluster-local-create args) cluster-local-ca deploy-local

# Delete the local kind cluster and its kubeconfig
local-destroy *args: (cluster-local-delete args)

# DOKS cluster lifecycle: `just doks create|destroy [flags]`. Acts on ${DOKS_CLUSTER:-doks}.
doks action *args:
  just --justfile {{justfile()}} doks-{{action}} {{args}}

# Billed infrastructure. Needs DIGITALOCEAN_ACCESS_TOKEN; serves Zitadel at
# auth.${DOKS_BASE_DOMAIN:-doks.dantofa.dev}. deploy-doks tracks origin and the
# checked-out branch, so push it first. `*args` pass through to the platform
# bootstrap (--dolb, --tls-issuer, --env, --grafana-cloud); cluster-creation flags
# (--region, --ha, node pool sizing) need `just cluster doks create` by hand.
# Create a DOKS cluster, bootstrap the platform, connect, and deploy Zitadel
doks-create *args: cluster-doks-create (cluster-doks-bootstrap args) cluster-doks-connect deploy-doks

# Delete the DOKS cluster (billed infrastructure; drains DNS first)
doks-destroy *args: (cluster-doks-delete args)
