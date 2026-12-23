{
  description = "dantofa auth -- Zitadel and the ZitadelClient API on a dantofa platform cluster, packaged for the devbox plugin.";

  # Deliberately no dantofa/platform input: everything here is text, and the tools
  # the recipes run (dctl, kubectl, jq, curl) come from the platform plugin the
  # consumer already pins. An input would lock a second platform rev next to the
  # consumer's own, and devbox has no `follows` to merge the two. nixpkgs is only
  # used to build the text package; nothing from it lands in the profile.
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The commit the packaged flux/ tree comes from, written into component.yaml:
      # what dctl pins a DOKS source to and stamps on a kind artifact. A dirty tree has
      # no commit, so dctl installs it on kind only.
      revision = self.rev or "dirty-${self.dirtyShortRev or "unknown"}";
    in
    {
      packages = forAllSystems (pkgs: {
        # Everything the devbox plugin ships, under one dantofa-auth/ directory: the
        # devbox profile merges every plugin's packages into one tree, where the
        # platform already owns top-level names like SKILL.md and *-sync.sh. The
        # directory is also the component bundle (component.yaml next to flux/) that
        # `dctl component install --all` finds as $DEVBOX_PACKAGES_DIR/*/component.yaml.
        default = pkgs.runCommand "dantofa-auth" { } ''
          d=$out/dantofa-auth
          mkdir -p $d
          cp ${./auth.just} $d/auth.just
          cp ${./devbox/SKILL.md} $d/SKILL.md
          cp ${./devbox/auth-sync.sh} $d/auth-sync.sh
          cp -r ${./flux} $d/flux
          substitute ${./component.yaml.in} $d/component.yaml --replace-fail @revision@ ${revision}
        '';
      });
    };
}
