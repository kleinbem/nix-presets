{
  pkgs,
  config,
  lib,
  my,
  ...
}:

let
  # jj-toolbox — generic jj enhancements, not tied to this fleet's repos,
  # cwd-scoped like any built-in jj command. `jj util exec` is jj's own
  # documented way to chain multiple commands behind one alias.
  jjToolboxBin = config.modules.vcs.jjToolboxBin;
  jjToolboxTool = name: [
    "util"
    "exec"
    "--"
    "${jjToolboxBin}/jj-${name}"
  ];
in

{
  options.modules.vcs.jjToolboxBin = lib.mkOption {
    type = lib.types.str;
    default = "${config.home.homeDirectory}/Develop/github.com/kleinbem/jj-toolbox/bin";
    description = "Directory containing jj-toolbox helper executables referenced by Jujutsu aliases.";
  };

  config = {
    warnings =
      lib.optional
        (
          (config.programs.jujutsu.settings.signing.behavior or "none") != "none"
          && !(config.programs.jujutsu.settings.signing ? key)
        )
        "vcs preset enables Jujutsu SSH commit signing, so importers must set programs.jujutsu.settings.signing.key (or override signing.behavior = \"none\").";

    home.packages = [
      pkgs.git-credential-oauth
    ];

    programs = {
      delta = {
        enable = true;
      };

      lazygit = {
        enable = true;
        settings = {
          gui.theme = {
            lightTheme = false;
            activeBorderColor = [
              "green"
              "bold"
            ];
            inactiveBorderColor = [ "white" ];
            selectedLineBgColor = [ "reverse" ];
          };
        };
      };

      jujutsu = {
        enable = true;
        settings = {
          user = {
            inherit (my.git) name email;
          };
          signing = {
            # Signs every own commit as it's written, so `sign-unsigned` is only
            # a backstop. Needs the no-touch FIDO key to stay touchless.
            # Importers must set `programs.jujutsu.settings.signing.key` (e.g. a
            # .pub file path) or override `signing.behavior = "none"`.
            behavior = "own";
            backend = "ssh";
          };
          aliases = {
            ahead = jjToolboxTool "ahead";
            save = jjToolboxTool "save";
            sweep-merged = jjToolboxTool "sweep-merged";
            check-signatures = jjToolboxTool "check-signatures";
            push = jjToolboxTool "push";
            pull = jjToolboxTool "pull";
            abandon-merged = jjToolboxTool "abandon-merged";
            sign-unsigned = jjToolboxTool "sign-unsigned";
            ws-new = jjToolboxTool "ws-new";
            ws-list = jjToolboxTool "ws-list";
            ws-gc = jjToolboxTool "ws-gc";
          };
        };
      };

      git = {
        enable = true;
        lfs.enable = true;

        # Global Default Settings (Fallback)
        settings = {
          user = {
            inherit (my.git) name email;
          };
          alias = {
            st = "status";
            co = "checkout";
            sw = "switch";
            br = "branch";
            gl = "log --graph --pretty=format:'%C(yellow)%h%C(reset) %C(bold magenta)%G?%C(reset) -%C(red)%d%C(reset) %s %C(dim green)(%cr) %C(bold blue)<%an>%C(reset)'";
          };
          commit.gpgsign = true;
          gpg = {
            format = "ssh";
            ssh = {
              # Strip trailing newlines from IDE-provided SSH_ASKPASS; they break
              # FIDO2 PIN input. Don't unset SSH_AUTH_SOCK: user.signingKey is a
              # .pub file (users/martin/home.nix), so ssh-keygen signs via the agent.
              program = "${pkgs.writeShellScript "git-ssh-sign" ''
                if [ -n "$SSH_ASKPASS" ] && [ "$SSH_ASKPASS" != "ide-askpass-wrapper" ]; then
                  export REAL_ASKPASS="$SSH_ASKPASS"
                  export SSH_ASKPASS="${pkgs.writeShellScript "ide-askpass-wrapper" ''
                    "$REAL_ASKPASS" "$@" | tr -d '\n'
                  ''}"
                fi
                ssh-keygen -Y sign "$@"
              ''}";
              allowedSignersFile = "${config.home.homeDirectory}/.ssh/allowed_signers";
            };
          };

          # Painless HTTPS Logins (Browser Pop-up instead of keys/passwords)
          # Replaces raw SSH pushing for standard repositories
          credential.helper = [
            "oauth"
            "cache --timeout 3600"
          ];

          # Route github.com SSH remotes over HTTPS so raw git network ops
          # (fetch, ls-remote, push from IDEs/agents) use the oauth helper
          # instead of demanding a FIDO2 touch on id_ed25519_sk. The just
          # recipes already push via HTTPS+gh; this makes ad-hoc git match.
          url."https://github.com/".insteadOf = "git@github.com:";
        };

        # ==========================================
        # Conditional Profiles (Directory-based Handoff)
        # ==========================================
        includes = [
          {
            condition = "gitdir:~/Develop/github.com/";
            contents = {
              user.email = my.git.email; # Modify if you use a distinct github.com email
            };
          }
          {
            condition = "gitdir:~/Develop/gitlab.com/";
            contents = {
              # Automatically swap identity for GitLab projects
              user.email = my.git.email; # Example: "martin.gitlab@domain.com";
            };
          }
          {
            condition = "gitdir:~/Develop/bitbucket.org/";
            contents = {
              # Automatically swap identity for Bitbucket projects
              user.email = my.git.email;
            };
          }
          {
            condition = "gitdir:~/Develop/amazon.com/";
            contents = {
              # Identity for Amazon / AWS CodeCommit / CodeCatalyst
              user.email = my.git.email;
            };
          }
          {
            condition = "gitdir:~/Develop/google.com/";
            contents = {
              # Identity for Google / GCP Cloud Source Repositories
              user.email = my.git.email;
            };
          }
          {
            condition = "gitdir:~/Develop/microsoft.com/";
            contents = {
              # Identity for Microsoft / Azure DevOps / GitHub Enterprise
              user.email = my.git.email;
            };
          }
        ];
      };
    };
  };
}
