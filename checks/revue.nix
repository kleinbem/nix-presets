# NixOS VM test for containers/revue.nix: revue runs as its own user with the
# host's data folder as home, answers allowed clients only, keeps its database
# there, can write its providers' state from inside its sandbox, reads skills
# read-only, and can't reach its host.
#   nix build .#checks.x86_64-linux.revue
{ pkgs, module }:
let
  skills = pkgs.writeTextDir "nix-style/SKILL.md" "Prefer lib.mkIf over if-then-else in config.\n";
in
pkgs.testers.runNixOSTest {
  name = "revue";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ module ];

      options.my = {
        network.bridge = lib.mkOption { default = "br0"; };
        hardware.gpuRenderNode = lib.mkOption { default = null; };
      };

      config = {
        virtualisation.memorySize = 2048;
        networking = {
          bridges.br0.interfaces = [ ];
          interfaces.br0.ipv4.addresses = [
            {
              address = "10.85.99.1";
              prefixLength = 24;
            }
            # A second source on the bridge that isn't an allowed client.
            {
              address = "10.85.99.2";
              prefixLength = 24;
            }
          ];
          nftables.enable = true;
        };
        # A listener the container must not reach.
        services.openssh.enable = true;
        environment.systemPackages = [ pkgs.git ];
        # A secret readable only by revue's uid, like the GitHub App key.
        systemd.tmpfiles.rules = [ "f /srv/app.pem 0400 8383 8383 - not-a-real-key" ];

        my.containers.revue = {
          enable = true;
          ip = "10.85.99.10/24";
          hostDataDir = "/srv/revue";
          skillsDir = "${skills}";
          allowedClients = [ "10.85.99.1" ];
          settings.providers.cascade = [ "claude" ];
          secretFiles."/run/secrets/app.pem" = "/srv/app.pem";
          # Served from a local bare repo, see the mirror subtest.
          trustedRepos = [ "kleinbem/demo" ];
        };
      };
    };

  testScript = ''
    def run(cmd):
        return f"nixos-container run revue -- {cmd}"

    machine.wait_for_unit("container@revue.service")
    machine.wait_for_unit("sshd.service")
    machine.wait_until_succeeds(
        "curl -sf --interface 10.85.99.1 http://10.85.99.10:8383/health", timeout=180
    )

    with subtest("revue runs as its own user, its database in the host's folder"):
        user = machine.succeed(run("systemctl show -p User --value revue")).strip()
        assert user == "revue", user
        machine.wait_until_succeeds("test -f /srv/revue/.local/share/revue/revue.db", timeout=60)
        owner = machine.succeed("stat -c %u /srv/revue/.local/share/revue/revue.db").strip()
        assert owner == "8383", owner

    with subtest("a client outside allowedClients is refused"):
        machine.fail("curl -sf -m 5 --interface 10.85.99.2 http://10.85.99.10:8383/health")

    def in_daemon(cmd):
        # As revue, in the daemon's own mount namespace (its sandbox).
        return run(
            "bash -c 'nsenter -t $(systemctl show -p MainPID --value revue) -m -S 8383 -G 8383 "
            + cmd + "'"
        )

    with subtest("inside the daemon's sandbox: provider state writable, the rest of home not"):
        machine.succeed(in_daemon("touch /var/lib/revue/.gemini/probe"))
        machine.succeed(in_daemon("touch /var/lib/revue/.claude/probe"))
        machine.succeed(in_daemon("touch /var/lib/revue/.semgrep/probe"))
        machine.succeed(in_daemon("touch /var/lib/revue/.cache/probe"))
        # claude replaces files by writing a temp file and renaming it.
        machine.succeed(in_daemon('sh -c \"touch /var/lib/revue/.claude/a && mv /var/lib/revue/.claude/a /var/lib/revue/.claude/b\"'))
        machine.succeed(run("systemctl show -p Environment revue | grep -q CLAUDE_CONFIG_DIR=/var/lib/revue/.claude"))
        machine.fail(in_daemon("touch /var/lib/revue/probe"))
        machine.succeed(run("test -f /var/lib/revue-skills/nix-style/SKILL.md"))
        machine.fail(run("touch /var/lib/revue-skills/probe"))
        machine.succeed(run("test -x /run/current-system/sw/bin/revue-agy-login"))
        # A secret file readable by the daemon, read-only for it.
        machine.succeed(in_daemon("grep -q not-a-real-key /run/secrets/app.pem"))
        machine.fail(in_daemon("touch /run/secrets/app.pem"))
        # Its owner, but a read-only mount: not even chmod works.
        machine.fail(in_daemon("chmod u+w /run/secrets/app.pem"))

    with subtest("the mirror clones trusted repos, repairs a broken one, drops unlisted ones"):
        # A bare repo in revue's home stands in for GitHub.
        machine.succeed(
            "mkdir -p /tmp/w/.semgrep && echo 'rules: []' > /tmp/w/.semgrep/rule.yml"
            " && git -C /tmp/w init -q -b main && git -C /tmp/w add -A"
            " && git -C /tmp/w -c user.name=t -c user.email=t@t commit -qm init"
            " && git clone -q --bare /tmp/w /srv/revue/fake/demo.git"
            " && printf '[url \"file:///var/lib/revue/fake/\"]\\n\\tinsteadOf = https://github.com/kleinbem/\\n' > /srv/revue/.gitconfig"
            " && chown -R 8383:8383 /srv/revue/fake /srv/revue/.gitconfig"
        )
        machine.succeed(run("systemctl start revue-mirror"))
        machine.succeed("test -f /srv/revue/repos/kleinbem/demo/.semgrep/rule.yml")
        machine.succeed(
            "rm -rf /srv/revue/repos/kleinbem/demo/.git/objects"
            " && mkdir -p /srv/revue/repos/kleinbem/stale && chown -R 8383:8383 /srv/revue/repos"
        )
        machine.succeed(run("systemctl start revue-mirror"))
        machine.succeed("test -f /srv/revue/repos/kleinbem/demo/.semgrep/rule.yml")
        machine.succeed("git -c 'safe.directory=*' -C /srv/revue/repos/kleinbem/demo fsck --no-dangling")
        machine.fail("test -e /srv/revue/repos/kleinbem/stale")
        props = machine.succeed(run("systemctl show -p InaccessiblePaths revue-mirror"))
        assert "/var/lib/revue/.gemini" in props, props
        assert "/run/secrets" in props, props
        # The mask takes effect despite the file mount below it; control first.
        readkey = "systemd-run --wait --pipe --uid=8383 --gid=8383 {} cat /run/secrets/app.pem"
        machine.succeed(run(readkey.format("")))
        machine.fail(run(readkey.format("-p InaccessiblePaths=-/run/secrets")))
        env = machine.succeed(run("systemctl show -p Environment revue"))
        assert "REVUE_WORKSPACE_ROOT=/var/lib/revue/repos" in env, env

    with subtest("the host is out of reach, its bridge address included"):
        lan = machine.succeed("ip -4 -o addr show eth1 | awk 'NR==1 {print $4}' | cut -d/ -f1").strip()
        assert lan != "", "eth1 has no IPv4 address"
        for addr in ["10.85.99.1", lan]:
            rc = machine.execute(run(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{addr}/22'"))[0]
            assert rc != 0, f"the container reached the host's {addr}"

    with subtest("control: without the host's egress table the bridge address answers"):
        machine.succeed("nft delete table inet zt-revue-egress")
        machine.succeed(run("timeout 5 bash -c 'exec 3<>/dev/tcp/10.85.99.1/22'"))
  '';
}
