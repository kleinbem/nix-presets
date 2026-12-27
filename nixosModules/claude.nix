{ presetInputs }:
args@{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.desktop.claude;
  consumerInputs = args.inputs or (config._module.args.inputs or { });
  claudeForLinux = consumerInputs.claude-for-linux or presetInputs.claude-for-linux;

  claude-heytcass =
    claudeForLinux.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop.overrideAttrs
      (oldAttrs: {
        nativeBuildInputs = (oldAttrs.nativeBuildInputs or [ ]) ++ [
          pkgs.asar
          pkgs.makeWrapper
        ];
        # Electron picks its key store from the desktop name; Hyprland and Sway would get a
        # plaintext fallback and lose the sign-in that GNOME stored in the login keyring.
        # no-link: intentional Chromium/Electron os_crypt desktop detection behavior.
        postFixup = (oldAttrs.postFixup or "") + ''
          wrapProgram $out/bin/claude-desktop --add-flags "--password-store=gnome-libsecret"
        '';
        postInstall = (oldAttrs.postInstall or "") + ''
          # Patch Google OAuth deep-link callback handling in app.asar to prevent silent eviction on Linux second-instance handoff
          # Upstream fix tracked in NixOS/nixpkgs#537215
          asar extract "$out/lib/claude-desktop/resources/app.asar" asar-unpacked
          mainChunk=$(grep -l "desktop_login_callback_evicted" asar-unpacked/.vite/build/index.chunk-*.js)

          # 1. Bypass coldStart eviction check in Google OAuth callback (matches across variable name rotations)
          sed -i -E 's/!\(([a-zA-Z0-9_$]+)!=null&&!i&&([a-zA-Z0-9_$]+)\(\1\.getURL\(\)\)\)/!(\1!=null\&\&\2(\1.getURL()))/g' "$mainChunk"

          # 2. Allow root and empty pathname in subscriber surface set alongside /login (and /gift/redeem in older versions)
          if grep -qF 'new Set(["/login","/gift/redeem"])' "$mainChunk"; then
            substituteInPlace "$mainChunk" \
              --replace-fail 'new Set(["/login","/gift/redeem"])' 'new Set(["/login","/gift/redeem","/",""])'
          else
            substituteInPlace "$mainChunk" \
              --replace-fail 'new Set(["/login"])' 'new Set(["/login","/",""])'
          fi

          # 3. Patch race-prone WeakSet check in EU() if present in this upstream version
          substituteInPlace "$mainChunk" \
            --replace-quiet 'function EU(e){let t=e.webContents;return!t||t.isDestroyed()||!ufr.has(t)}' 'function EU(e){let t=e.webContents;return!t||t.isDestroyed()}' || true
          rm -rf asar-unpacked/compile-cache
          asar pack asar-unpacked "$out/lib/claude-desktop/resources/app.asar"
          rm -rf asar-unpacked
        '';
      });
in
{
  options.my.desktop.claude = {
    enable = lib.mkEnableOption "Community Claude Desktop App (heytcass)";
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      claude-heytcass
    ];
  };
}
