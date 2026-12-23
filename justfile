# Cluster-ops recipes (`just cluster ...`) from the dantofa platform devbox plugin.
import '.just/cluster.just'

# The auth recipes (`just auth deploy|verify|credentials`): the same module downstream
# projects get from this repo's devbox plugin (devbox/plugin.json). Deploy installs
# this checkout as the auth component (component.yaml.in).
import 'auth.just'

# Zitadel is served at auth.${base_domain}. A PR preview (.github/workflows/preview.yaml)
# gets its own cluster and base domain, so nothing here is PR-specific.

# Local kind cluster lifecycle: `just local create|destroy [flags]`.
local action *args:
  just --justfile {{justfile()}} local-{{action}} {{args}}

# Ends with the CA exported to ${LOCAL_CA_FILE:-.local.pem}; point CURL_CA_BUNDLE
# at it (or pass CURL_FLAGS=-k) before `just auth verify`. `cluster-local-ca` waits up to
# ${CA_TIMEOUT:-15m} for cert-manager to mint the CA after bootstrap. `*args` pass
# through to the platform bootstrap (e.g. --grafana-cloud).
# Create a kind cluster, bootstrap the platform, and deploy Zitadel
local-create *args: (cluster-local-create args) cluster-local-ca auth-deploy auth-credentials

# Delete the local kind cluster and its kubeconfig
local-destroy *args: (cluster-local-delete args)

# DOKS cluster lifecycle: `just doks create|destroy [flags]`. Acts on ${DOKS_CLUSTER:-doks}.
doks action *args:
  just --justfile {{justfile()}} doks-{{action}} {{args}}

# Billed infrastructure. Needs DIGITALOCEAN_ACCESS_TOKEN; serves Zitadel at
# auth.${DOKS_BASE_DOMAIN:-doks.dantofa.dev}. auth deploy pins the cluster to the
# checked-out commit, so commit and push it first. `*args` pass through to the platform
# bootstrap (--dolb, --tls-issuer, --env, --grafana-cloud); cluster-creation flags
# (--region, --ha, node pool sizing) need `just cluster doks create` by hand.
# Create a DOKS cluster, bootstrap the platform, connect, and deploy Zitadel
doks-create *args: cluster-doks-create (cluster-doks-bootstrap args) cluster-doks-connect auth-deploy

# Delete the DOKS cluster (billed infrastructure; drains DNS first)
doks-destroy *args: (cluster-doks-delete args)
