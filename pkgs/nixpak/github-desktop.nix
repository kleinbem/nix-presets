{ pkgs, nixpak, ... }:

let
  utils = import ../../nixpak/utils.nix { inherit pkgs nixpak; };
  # Links and OAuth login: GitHub Desktop execs xdg-open; route via portal.
  sandboxedXdgUtils = pkgs.callPackage ../../nixpak/xdg-utils.nix { };

  # github-desktop doesn't accept commandLineArgs in .override; wrap it so
  # Chromium safeStorage doesn't need the whole login keyring.
  githubDesktop = pkgs.symlinkJoin {
    inherit (pkgs.github-desktop) pname version meta;
    name = "github-desktop-${pkgs.github-desktop.version}";
    paths = [ pkgs.github-desktop ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/github-desktop \
        --add-flags "--password-store=basic"
    '';
  };
  mkVariant =
    withSshAgent:
    utils.mkSandboxed {
      package = githubDesktop;
      name = "github-desktop";
      configDir = "GitHub Desktop";
      displayName = "GitHub Desktop";
      extraPackages = [
        sandboxedXdgUtils
        pkgs.git
        pkgs.openssh
      ];
      presets = [
        "wayland"
        "gpu"
        "network"
      ];
      extraPerms =
        { sloth, ... }:
        {
          dbus.policies = {
            "org.freedesktop.Notifications" = "talk";
            # File chooser (add local repo) and OpenURI (OAuth login, links)
            "org.freedesktop.portal.*" = "talk";
          };
          bubblewrap = {
            bind = {
              rw = [
                # Code repositories
                (sloth.concat' sloth.homeDir "/Develop")
              ]
              # SSH agent socket only (not all of $XDG_RUNTIME_DIR), omitted when unset
              ++ pkgs.lib.optional withSshAgent (sloth.env "SSH_AUTH_SOCK");
              ro = [
                # Git & SSH config (read-only so the sandbox can't rewrite keys/hooks)
                (sloth.concat' sloth.homeDir "/.gitconfig")
                (sloth.concat' sloth.homeDir "/.config/git")
                (sloth.concat' sloth.homeDir "/.ssh")
              ];
            };
            env = {
              BROWSER = "xdg-open";
            }
            // pkgs.lib.optionalAttrs withSshAgent {
              SSH_AUTH_SOCK = sloth.env "SSH_AUTH_SOCK";
            };
          };
        };
    };

  sandboxWithSsh = mkVariant true;
  sandboxWithoutSsh = mkVariant false;
  dispatcher = pkgs.writeShellScript "github-desktop-dispatch" ''
    if [ -n "''${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ]; then
      exec ${sandboxWithSsh}/bin/github-desktop "$@"
    else
      exec ${sandboxWithoutSsh}/bin/github-desktop "$@"
    fi
  '';
in
pkgs.runCommand "github-desktop-sandboxed" { } ''
  mkdir -p $out/bin
  ln -s ${dispatcher} $out/bin/github-desktop
  if [ -d ${sandboxWithoutSsh}/share ]; then
    mkdir -p $out/share
    if [ -e ${sandboxWithoutSsh}/share/icons ]; then
      ln -s ${sandboxWithoutSsh}/share/icons $out/share/icons
    fi
    if [ -d ${sandboxWithoutSsh}/share/applications ]; then
      mkdir -p $out/share/applications
      for f in ${sandboxWithoutSsh}/share/applications/*.desktop; do
        target="$out/share/applications/$(basename "$f")"
        cp -L "$f" "$target"
        chmod u+w "$target"
        sed -i "s|^Exec=.*|Exec=$out/bin/github-desktop %u|" "$target"
      done
    fi
  fi
''
