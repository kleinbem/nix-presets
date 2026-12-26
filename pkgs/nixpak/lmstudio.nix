{
  pkgs,
  nixpak,
  extraBindRw ? [ ],
  ...
}:

let
  utils = import ../../nixpak/utils.nix { inherit pkgs nixpak; };
  sandboxedXdgUtils = pkgs.callPackage ../../nixpak/xdg-utils.nix { };

  # pkgs.lmstudio does not forward commandLineArgs; wrap the binary so
  # Chromium safeStorage avoids exposing the whole login keyring.
  lmstudio = pkgs.symlinkJoin {
    inherit (pkgs.lmstudio) pname version meta;
    name = "lmstudio-${pkgs.lmstudio.version}";
    paths = [ pkgs.lmstudio ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/lm-studio \
        --add-flags "--password-store=basic"
    '';
  };
in
utils.mkSandboxed {
  package = lmstudio;
  name = "lmstudio";
  extraBinNames = [ "lm-studio" ];
  configDir = "LM Studio";
  displayName = "LM Studio";
  extraPackages = [ sandboxedXdgUtils ];
  presets = [
    "wayland"
    "gpu"
    "audio"
    "network"
  ];
  extraPerms =
    { sloth, ... }:
    {
      dbus.policies = {
        "org.freedesktop.Notifications" = "talk";
        "org.freedesktop.portal.*" = "talk";
        "org.kde.StatusNotifierWatcher" = "talk"; # tray icon
      };
      bubblewrap.bind.rw = [
        # LM Studio runtime, hub metadata, and default model dir
        (sloth.mkdir (sloth.concat' sloth.homeDir "/.lmstudio"))
      ]
      ++ extraBindRw;
    };
}
