# NixOS VM test for containers/cloudflared.nix: with egress containment on
# (the default) the container can't open a connection to the host itself,
# while the host can still reach the container; with it off, it can.
# cloudflared itself needs Cloudflare's edge, so only the isolation is tested.
#   nix build .#checks.x86_64-linux.cloudflared
{ pkgs, module }:
let
  mkNode =
    restrictLan:
    { lib, ... }:
    {
      imports = [ module ];

      options.my = {
        network.bridge = lib.mkOption { default = "br0"; };
        hardware.gpuRenderNode = lib.mkOption { default = null; };
      };

      config = {
        networking = {
          bridges.br0.interfaces = [ ];
          interfaces.br0.ipv4.addresses = [
            {
              address = "10.85.99.1";
              prefixLength = 24;
            }
          ];
          nftables.enable = true;
        };
        # A host service the container must not reach.
        services.openssh.enable = true;

        # TEST-ONLY placeholder, protects nothing.
        environment.etc."cloudflared-test/credentials.json".text = "{}";

        my.containers.cloudflared = {
          enable = true;
          ip = "10.85.99.10/24";
          tunnel = "test";
          credentialsFile = "/etc/cloudflared-test/credentials.json";
          egress.restrictLan = restrictLan;
        };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "cloudflared";

  nodes = {
    contained = mkNode true;
    open = mkNode false;
  };

  testScript = ''
    def reach_host_ssh(node):
        return node.execute(
            "nixos-container run cloudflared -- timeout 5 bash -c 'exec 3<>/dev/tcp/10.85.99.1/22'"
        )[0]

    start_all()
    for node in (contained, open):
        node.wait_for_unit("container@cloudflared.service")
        node.wait_for_unit("sshd.service")

    with subtest("contained: the host's own services are out of reach"):
        assert reach_host_ssh(contained) != 0, "the container reached the host's sshd"
        # Replies to connections the host opens still get through.
        contained.succeed("ping -c 1 -W 5 10.85.99.10")

    with subtest("open: without containment the same connection works"):
        assert reach_host_ssh(open) == 0, "the control setup can't reach sshd either"
  '';
}
