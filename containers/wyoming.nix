{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.wyoming;
  inherit (self.lib) mkContainer;
in
{
  options.my.containers.wyoming = {
    enable = lib.mkEnableOption "Wyoming voice container (Piper text-to-speech, faster-whisper speech-to-text)";
    ip = lib.mkOption { type = lib.types.str; };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/wyoming";
      description = ''
        Host dir for the downloaded voices and models. They download again
        when missing, so it isn't backed up.
      '';
    };
    piper = {
      enable = lib.mkEnableOption "Piper text-to-speech" // {
        default = true;
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 10200;
      };
      voice = lib.mkOption {
        type = lib.types.str;
        default = "en_US-lessac-medium";
        description = "Piper voice, downloaded on first start.";
      };
    };
    whisper = {
      enable = lib.mkEnableOption "faster-whisper speech-to-text" // {
        default = true;
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 10300;
      };
      model = lib.mkOption {
        type = lib.types.str;
        default = "base-int8";
        description = "faster-whisper model, downloaded on first start.";
      };
      language = lib.mkOption {
        type = lib.types.str;
        default = "en";
      };
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "2G";
    };
  };

  config = lib.mkIf cfg.enable (mkContainer {
    inherit config;
    name = "wyoming";
    inherit cfg;
    innerConfig = {
      services.wyoming = {
        piper.servers.piper = lib.mkIf cfg.piper.enable {
          enable = true;
          uri = "tcp://0.0.0.0:${toString cfg.piper.port}";
          inherit (cfg.piper) voice;
        };
        faster-whisper.servers.whisper = lib.mkIf cfg.whisper.enable {
          enable = true;
          uri = "tcp://0.0.0.0:${toString cfg.whisper.port}";
          inherit (cfg.whisper) model language;
        };
      };
      networking.firewall.allowedTCPPorts =
        lib.optional cfg.piper.enable cfg.piper.port ++ lib.optional cfg.whisper.enable cfg.whisper.port;
    };
    bindMounts = {
      # Both servers run as a DynamicUser, so their state is the private path.
      "/var/lib/private/wyoming" = {
        hostPath = cfg.hostDataDir;
        isReadOnly = false;
      };
    };
  });
}
