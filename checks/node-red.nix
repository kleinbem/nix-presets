# NixOS VM test for containers/node-red.nix: the container boots, the editor
# asks for the login from the bind-mounted hash, state lands in hostDataDir
# owned by the container's user, and without a hash the port stays closed.
#   nix build .#checks.x86_64-linux.node-red
{ pkgs, module }:
let
  base = "http://10.85.99.10:1880";
  # TEST-ONLY password and its bcrypt hash, protect nothing.
  password = "node-red-test-pw";
  hash = "$2b$05$UVMzJwXx19/Dq2ULracf0.DmpBry1xUWq009gFhaQfScETxIPu6qG";

  mkNode =
    extra:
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
          ];
        };

        my.containers.node-red = {
          enable = true;
          ip = "10.85.99.10/24";
        }
        // extra;
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "node-red";

  nodes = {
    machine = {
      imports = [
        (mkNode {
          adminUser = "tester";
          adminPasswordHashFile = "/etc/node-red-test/admin-hash";
        })
      ];
      # Root-only, like a sops-nix secret.
      environment.etc."node-red-test/admin-hash" = {
        text = hash;
        mode = "0400";
      };
    };
    closed = mkNode { };
  };

  testScript = ''
    import json
    from datetime import timedelta

    start_all()

    machine.wait_for_unit("container@node-red.service")
    try:
        machine.wait_until_succeeds("curl -sf ${base}/ -o /dev/null", timeout=timedelta(minutes=5))
    finally:
        print(machine.execute("nixos-container run node-red -- systemctl status --no-pager node-red.service")[1])

    with subtest("the editor API needs the login"):
        code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' ${base}/flows").strip()
        assert code == "401", f"/flows without a token answered {code}"
        login = "client_id=node-red-admin&grant_type=password&scope=*&username=tester"
        machine.fail(f"curl -sf ${base}/auth/token -d '{login}&password=wrong'")
        token = json.loads(
            machine.succeed(f"curl -sf ${base}/auth/token -d '{login}&password=${password}'")
        )["access_token"]
        machine.succeed(f"curl -sf -H 'Authorization: Bearer {token}' ${base}/flows")

    with subtest("state is on the host, owned by the container's user"):
        machine.succeed("test -n \"$(ls -A /var/lib/node-red)\"")
        owner = machine.succeed("stat -c %u /var/lib/node-red").strip()
        uid = machine.succeed("nixos-container run node-red -- id -u node-red").strip()
        assert owner == uid, f"state owned by {owner}, node-red is {uid}"

    with subtest("without a hash the port stays closed"):
        closed.wait_for_unit("container@node-red.service")
        # Listening inside (no curl in there: bash opens the socket) ...
        closed.wait_until_succeeds(
            "nixos-container run node-red -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/1880'",
            timeout=timedelta(minutes=5),
        )
        # ... but not reachable from the host.
        closed.fail("curl -sf --max-time 5 ${base}/ -o /dev/null")
  '';
}
