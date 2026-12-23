---
name: dantofa-auth
description: >-
  Single sign-on for apps on a dantofa platform cluster: Zitadel at
  auth.${base_domain} and the ZitadelClient API that gives an app its own OIDC
  client. Use when an app needs login, OIDC/OAuth client credentials, user roles,
  or an issuer URL, or when deploying or verifying auth on a cluster (`just auth
  ...`). Do not deploy another identity provider or create OIDC clients by hand.
---

# dantofa auth — downstream skill

This project uses the dantofa **auth** devbox plugin. It runs Zitadel on the cluster
and serves one API, **`ZitadelClient`**: an app declares one in its own namespace and
gets an OIDC client with its credentials in a Secret there. Read the
**dantofa-platform** skill for everything about clusters, Flux roots, `cluster-vars`
and ingress; this one only adds auth.

## What the plugin puts in the project

Generated on every `devbox shell` and pinned by `devbox.lock`, so never commit or
edit them (they are gitignored):

- `.just/auth.just` — the `just auth ...` recipes, imported by the justfile.
- `.claude/skills/dantofa-auth/SKILL.md` — this file.

Auth's **component bundle** stays in the devbox profile,
`$DEVBOX_PACKAGES_DIR/dantofa-auth/`: `component.yaml` next to the `flux/` tree, at the
dantofa/auth commit the lock pins. `dctl component install` reads it from there.

`devbox update` moves the auth pin together with the platform's. Inside an already
open shell `.just/auth.just` and this skill do not follow: re-enter the shell or run
`bash "$DEVBOX_PACKAGES_DIR/dantofa-auth/auth-sync.sh"` (`just auth` warns when they
have drifted). The bundle always comes from the current profile.

## Putting auth on a cluster

Auth is a dantofa **component** (see "Components" in the dantofa-platform skill): not
part of the platform's base stack, so a project that uses it installs it, after the
platform is bootstrapped.

```sh
just cluster local create && just cluster local ca   # platform (see dantofa-platform)
just auth deploy              # install auth on the cluster in $KUBECONFIG, and wait
just auth verify              # gate: Flux, database backups, endpoints, a test client
just auth credentials         # console URL + initial admin login (local use)
```

- `just auth deploy` is `dctl component install "$DEVBOX_PACKAGES_DIR/dantofa-auth"
  --wait`. `dctl component install --all --wait` (or `just cluster component install
  --all --wait`) does the same for every component in the profile, auth included, in
  dependency order.
- dctl chooses the delivery by cluster type: on kind it pushes the bundle as the
  `auth` artifact; on DOKS it points a GitRepository `auth` at
  https://github.com/dantofa/auth, pinned to the bundle's commit. Either way it
  applies the Flux Kustomization **`auth`** in `flux-system`, which is the name your
  own root waits on.
- It needs platform 2026.12.21 or later and the `ingress`, `eso-config`,
  `cnpg-backup-destination`, `tofu-controller-policies` and `kro` layers, and fails up
  front, by name, when the cluster lacks one. A cluster bootstrapped before
  2026.12.21 must be bootstrapped again.
- `$AUTH_INSTANCE`, `$AUTH_ORG` and `$AUTH_ADMIN_DOMAIN` (or `--set auth_org=...` on
  `dctl component install`) rename the instance, first org and admin login domain.
  They take effect on a fresh install only; a later install without them keeps the
  installed values.
- Locally, `verify` needs the CA from `just cluster local ca` in `CURL_CA_BUNDLE`, or
  `CURL_FLAGS=-k`.
- In a preview workflow, the platform's reusable `preview.yml` installs auth before
  your `deploy` (its `install_components` step); add `just auth verify` to your
  verify if you want auth gated too.
- `dctl component list` shows the installed revision. Never `dctl component uninstall
  auth --yes` on a cluster whose users matter: it deletes Zitadel and its database.
  Use `--suspend` to stop it reconciling.

## Giving an app an OIDC client

1. **Order your root after auth.** Your Flux root must `dependsOn` `auth`: the
   ZitadelClient kind only exists once it is Ready. Keep `wait: true` and your root
   also waits until the client exists and its Secret is written.

   ```yaml
   spec:
     dependsOn:
       - name: auth
     wait: true
   ```

2. **Declare the client** in the app's namespace, in your own `flux/` tree:

   ```yaml
   apiVersion: auth.dantofa.dev/v1alpha1
   kind: ZitadelClient
   metadata:
     name: web
     namespace: myapp
   spec:
     redirectURIs:
       - https://${base_domain}/myapp/callback      # or https://myapp.${base_domain}/...
     postLogoutRedirectURIs:                         # optional
       - https://${base_domain}/myapp/
     roles:                                          # optional: key -> display name,
       viewer: Viewer                                # asserted in tokens when set
       admin: Administrator
   ```

   - Redirect URIs must be **https on `${base_domain}` or a subdomain of it**, port and
     path allowed. Anything else (another domain, http, localhost) is refused: the
     client never becomes Ready and no Secret is written. Always write them with
     `${base_domain}` so one manifest works on every cluster.
   - The Zitadel project is named `<namespace>/<name>`. Renaming or deleting the
     object (Flux pruning included) destroys the client; a new one gets new
     credentials.

3. **Use the Secret `<name>-oidc`** (here `web-oidc`): keys `client_id`,
   `client_secret`, `issuer`, `project_id`.

   ```yaml
   envFrom:
     - secretRef:
         name: web-oidc
   ```

   Discover endpoints from `issuer` (`/.well-known/openid-configuration`); never
   hardcode the auth host. `kubectl get zitadelclient web -n myapp` shows
   `status.issuer` and `status.secretName`; when it is not Ready, the reason is on
   the Terraform object in `auth` labelled `kro.run/instance-namespace=myapp`,
   `kro.run/instance-name=web`.

Namespace editors/admins may also create ZitadelClients with kubectl.

## Do not

- Deploy another identity provider, or a second Zitadel.
- Create clients in the Zitadel console or with your own Terraform/API calls: they
  are untracked and outlive the app. Use ZitadelClient.
- Read anything in the `auth` namespace (the IAM admin token, Terraform state); your
  namespace only gets its own `<name>-oidc` Secret.
- Copy `client_secret` into git or a ConfigMap.

## Known limits

- **On kind, pods cannot reach the issuer yet.** `auth.local.dantofa.dev` does not
  resolve to the ingress from inside the cluster, so server-side code exchange and
  JWKS fetches from a pod fail locally; the browser side works. DOKS resolves the
  name publicly (not yet exercised end to end).
- No localhost redirect URIs: a dev server on your machine cannot use the cluster's
  client.
- One client per ZitadelClient (web, confidential: code flow with a client secret).
  Machine-to-machine and public (PKCE-only) clients are not offered yet.
