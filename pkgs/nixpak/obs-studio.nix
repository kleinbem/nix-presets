{ pkgs, nixpak, ... }:

let
  utils = import ../../nixpak/utils.nix { inherit pkgs nixpak; };
  sandboxedXdgUtils = pkgs.callPackage ../../nixpak/xdg-utils.nix { };

  # OBS defaults recording output to $HOME (ephemeral tmpfs in NixPak).
  # Seed a fresh profile to write into the persistent ~/Videos bind without
  # touching existing profiles.
  obsStudio = pkgs.symlinkJoin {
    inherit (pkgs.obs-studio) pname version meta;
    name = "obs-studio-${pkgs.obs-studio.version}";
    paths = [ pkgs.obs-studio ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/obs \
        --run '
          profiles_dir="$HOME/.config/obs-studio/basic/profiles"
          if [ ! -e "$profiles_dir" ]; then
            ${pkgs.coreutils}/bin/mkdir -p "$profiles_dir/Untitled" "$HOME/Videos"
            printf "[SimpleOutput]\nFilePath=%s/Videos\n\n[AdvOut]\nRecFilePath=%s/Videos\n" "$HOME" "$HOME" \
              > "$profiles_dir/Untitled/basic.ini"
          fi
        '
    '';
  };
in
utils.mkSandboxed {
  package = obsStudio;
  name = "obs-studio";
  executableName = "obs";
  extraBinNames = [ "obs" ];
  configDir = "obs-studio";
  displayName = "OBS Studio";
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
      # Wayland screen/window capture and camera go through PipeWire + portals
      # (com.obsproject.Studio architecture), so no X11 or /dev/video* binds.
      dbus.policies = {
        "org.freedesktop.Notifications" = "talk";
        # ScreenCast, Camera, FileChooser, OpenURI
        "org.freedesktop.portal.*" = "talk";
        "org.kde.StatusNotifierWatcher" = "talk"; # tray icon
        "org.freedesktop.ScreenSaver" = "talk"; # inhibit idle while recording
      };
      bubblewrap.bind = {
        rw = [
          # Default recording output directory
          (sloth.mkdir (sloth.concat' sloth.homeDir "/Videos"))
        ];
        ro = [
          # Overlays, images, and audio assets
          (sloth.concat' sloth.homeDir "/Pictures")
          (sloth.concat' sloth.homeDir "/Music")
        ];
      };
    };
}
