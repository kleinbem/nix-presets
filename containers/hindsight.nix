{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.containers.hindsight;
  inherit (self.lib) mkContainer;
  tlsOpts = import ../lib/tls-options.nix { inherit lib; };

  secretsPath = "/run/secrets/hindsight.env";
  embedPort = 8081;
  inboundTls = cfg.tls.enable && cfg.tls.serverPort > 0;

  # Qwen3-Embedding-0.6B (Apache-2.0, multilingual, 1024 dims), pinned by revision.
  defaultEmbeddingModel = pkgs.fetchurl {
    name = "Qwen3-Embedding-0.6B-Q8_0.gguf";
    url = "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf";
    hash = "sha256-BlB8e0JohGnE5ymLCh4W3v8GyvKRzwpbJ4wwgknD5Dk=";
  };
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.hindsight = {
    enable = lib.mkEnableOption "Hindsight agent memory server (API, worker and MCP) with PostgreSQL + pgvector";
    ip = lib.mkOption {
      type = lib.types.str;
      description = "Container IP on the bridge.";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/images/hindsight";
      description = "Host directory holding the PostgreSQL data and Hindsight's state.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8888;
      description = "HTTP port of the API; MCP is served at /mcp/<bank>/.";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "4G";
    };
    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Hindsight server package; null uses the container's pkgs.hindsight-api-slim.";
    };
    secretsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Host path to an env file: HINDSIGHT_API_TENANT_API_KEY (required while
        requireApiKey is on) and any LLM provider key (HINDSIGHT_API_LLM_API_KEY).
      '';
    };
    requireApiKey = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Require HINDSIGHT_API_TENANT_API_KEY as a bearer token on the API and MCP endpoints.";
    };
    llm = {
      provider = lib.mkOption {
        type = lib.types.str;
        default = "openai";
        description = "HINDSIGHT_API_LLM_PROVIDER; `openai` with baseUrl covers any OpenAI-compatible server.";
      };
      baseUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "http://10.0.0.20:9337/v1";
      };
      keyless = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "The LLM server at baseUrl takes no key (the Orin mesh, for example): pass a placeholder so the provider starts.";
      };
      model = lib.mkOption {
        type = lib.types.str;
        example = "Qwen3-4B-Q4_K_M";
      };
    };
    embeddings = {
      model = lib.mkOption {
        # The container sees /nix/store, not arbitrary host paths.
        type = lib.types.pathInStore;
        default = defaultEmbeddingModel;
        defaultText = lib.literalMD "Qwen3-Embedding-0.6B Q8_0 GGUF";
        description = "GGUF embedding model (a store path, e.g. a fetchurl) served by an in-container llama-server.";
      };
      threads = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
      };
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        HINDSIGHT_API_LLM_OPENAI_COMPATIBLE_ENFORCE_SCHEMA = "true";
      };
      description = "Extra HINDSIGHT_API_* settings; they override the preset's.";
    };
  }
  // tlsOpts;

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "hindsight";
        inherit cfg;
        inherit (cfg) secretsFile;
        # Siblings, not nested: StateDirectory= chowns its whole tree to hindsight.
        subDirs = [
          "postgresql"
          "state"
        ];
        # A function so packages come from the container's pkgs, which carries
        # the held-packages overlay mkContainer adds.
        innerConfig =
          { pkgs, config, ... }:
          {
            users.users.hindsight = {
              isSystemUser = true;
              group = "hindsight";
              home = "/var/lib/hindsight";
            };
            users.groups.hindsight = { };

            services.postgresql = {
              enable = true;
              # Major pinned: an unpinned default changes under a nixpkgs bump
              # and Postgres then refuses to start on the existing datadir.
              package = pkgs.postgresql_17;
              extensions = ps: [ ps.pgvector ];
              ensureDatabases = [ "hindsight" ];
              ensureUsers = [
                {
                  name = "hindsight";
                  ensureDBOwnership = true;
                }
              ];
            };

            systemd.services = {
              # pgvector isn't a trusted extension, so the database owner can't
              # create it; Hindsight skips extensions that already exist.
              hindsight-db-extensions = {
                after = [ "postgresql-setup.service" ];
                requires = [ "postgresql-setup.service" ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  User = "postgres";
                  ExecStart = ''${lib.getExe' config.services.postgresql.package "psql"} -d hindsight -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS vector" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm"'';
                };
              };

              hindsight-embeddings = {
                wantedBy = [ "multi-user.target" ];
                # Keep retrying: recall and retain both need embeddings.
                unitConfig.StartLimitIntervalSec = 0;
                serviceConfig = {
                  DynamicUser = true;
                  Restart = "on-failure";
                  RestartSec = 10;
                  # Qwen3-Embedding needs last-token pooling; a whole input must fit in one ubatch.
                  ExecStart = lib.escapeShellArgs [
                    (lib.getExe' pkgs.llama-cpp "llama-server")
                    "--model"
                    cfg.embeddings.model
                    "--embedding"
                    "--pooling"
                    "last"
                    "--ctx-size"
                    "8192"
                    "--batch-size"
                    "8192"
                    "--ubatch-size"
                    "8192"
                    "--threads"
                    (toString cfg.embeddings.threads)
                    "--host"
                    "127.0.0.1"
                    "--port"
                    (toString embedPort)
                  ];
                };
              };

              hindsight = {
                wantedBy = [ "multi-user.target" ];
                after = [
                  "hindsight-db-extensions.service"
                  "hindsight-embeddings.service"
                ];
                requires = [
                  "hindsight-db-extensions.service"
                  "hindsight-embeddings.service"
                ];
                environment = {
                  HOME = "/var/lib/hindsight";
                  HINDSIGHT_API_HOST = if inboundTls then "127.0.0.1" else "0.0.0.0";
                  HINDSIGHT_API_PORT = toString cfg.port;
                  HINDSIGHT_API_DATABASE_URL = "postgresql://hindsight@/hindsight?host=/run/postgresql";
                  HINDSIGHT_API_LLM_PROVIDER = cfg.llm.provider;
                  HINDSIGHT_API_LLM_MODEL = cfg.llm.model;
                  HINDSIGHT_API_EMBEDDINGS_PROVIDER = "openai";
                  HINDSIGHT_API_EMBEDDINGS_OPENAI_BASE_URL = "http://127.0.0.1:${toString embedPort}/v1";
                  HINDSIGHT_API_EMBEDDINGS_OPENAI_MODEL = "qwen3-embedding";
                  # llama-server takes no key, the OpenAI client needs one.
                  HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY = "unused";
                  # No reranker model: rank with reciprocal rank fusion alone.
                  HINDSIGHT_API_RERANKER_PROVIDER = "rrf";
                }
                // lib.optionalAttrs (cfg.llm.baseUrl != null) {
                  HINDSIGHT_API_LLM_BASE_URL = cfg.llm.baseUrl;
                }
                // lib.optionalAttrs cfg.llm.keyless {
                  # Hindsight won't start the openai provider without a key, even for a keyless
                  # server. A real key in secretsFile wins: EnvironmentFile= overrides this.
                  # upstream: hindsightai/hindsight#1886 (closed wontfix; maintainer recommends a dummy key)
                  HINDSIGHT_API_LLM_API_KEY = "unused";
                }
                // lib.optionalAttrs cfg.requireApiKey {
                  HINDSIGHT_API_TENANT_EXTENSION = "hindsight_api.extensions.builtin.tenant:ApiKeyTenantExtension";
                }
                // cfg.environment;
                unitConfig.StartLimitIntervalSec = 0;
                serviceConfig = {
                  ExecStart = lib.getExe (if cfg.package != null then cfg.package else pkgs.hindsight-api-slim);
                  User = "hindsight";
                  Group = "hindsight";
                  StateDirectory = "hindsight";
                  EnvironmentFile = lib.optional (cfg.secretsFile != null) secretsPath;
                  Restart = "on-failure";
                  RestartSec = 10;
                };
              };
            };

            networking.firewall.allowedTCPPorts = lib.optional (!inboundTls) cfg.port;
          };

        bindMounts = {
          "/var/lib/postgresql" = {
            hostPath = "${cfg.hostDataDir}/postgresql";
            isReadOnly = false;
          };
          "/var/lib/hindsight" = {
            hostPath = "${cfg.hostDataDir}/state";
            isReadOnly = false;
          };
        };
      })
      {
        assertions = [
          {
            assertion = !cfg.requireApiKey || cfg.secretsFile != null;
            message = "my.containers.hindsight.requireApiKey needs secretsFile with HINDSIGHT_API_TENANT_API_KEY.";
          }
          {
            assertion = !cfg.llm.keyless || cfg.llm.baseUrl != null;
            message = "my.containers.hindsight.llm.keyless needs llm.baseUrl pointing at the keyless server.";
          }
          {
            assertion = cfg.port != embedPort;
            message = "my.containers.hindsight.port cannot be ${toString embedPort} (reserved for the in-container embedding server).";
          }
        ];
        my.backup.items = {
          hindsight-db = {
            tier = "secure";
            postgres = [ { machine = "hindsight"; } ];
          };
        };
      }
    ]
  );
}
