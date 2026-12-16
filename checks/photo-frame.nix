# NixOS VM test for containers/photo-frame.nix: the container serves a cropped
# JPEG from the read-only photo folder to allowed clients only, the host is out
# of its reach, and the airlock lets it reach its own bridge but nothing outside.
#   nix build .#checks.x86_64-linux.photo-frame
{ pkgs, module }:
let
  photo = pkgs.runCommand "test-photo.jpg" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
    magick -size 640x480 gradient:red-blue $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "photo-frame";

  nodes.machine =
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
            # A second source on the bridge that isn't an allowed client.
            {
              address = "10.85.99.2";
              prefixLength = 24;
            }
          ];
          nftables.enable = true;
        };
        # A listener the container probes on both sides of the airlock.
        services.openssh.enable = true;
        environment.systemPackages = [ pkgs.file ];

        systemd.tmpfiles.rules = [ "C /srv/photos/test.jpg 0644 root root - ${photo}" ];

        my.containers.photo-frame = {
          enable = true;
          ip = "10.85.99.10/24";
          photoDir = "/srv/photos";
          allowedClients = [ "10.85.99.1" ];
        };
      };
    };

  testScript = ''
    def probe(addr):
        return machine.execute(
            f"nixos-container run photo-frame -- timeout 5 bash -c 'exec 3<>/dev/tcp/{addr}/22'"
        )[0]

    machine.wait_for_unit("container@photo-frame.service")
    machine.wait_for_unit("sshd.service")
    machine.wait_until_succeeds(
        "curl -sf --interface 10.85.99.1 http://10.85.99.10:8099/healthz", timeout=120
    )

    with subtest("serves a photo cropped to the requested size"):
        machine.succeed(
            "curl -sf --interface 10.85.99.1 -o /tmp/out.jpg 'http://10.85.99.10:8099/random.jpg?w=320&h=200'"
        )
        info = machine.succeed("file /tmp/out.jpg")
        assert "JPEG image data" in info and "320x200" in info, info

    with subtest("a client outside allowedClients is refused"):
        machine.fail("curl -sf -m 5 --interface 10.85.99.2 http://10.85.99.10:8099/healthz")

    lan = machine.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()

    with subtest("egress: the host is out of reach, its bridge address included"):
        assert probe("10.85.99.1") != 0, "the container reached the host's bridge address"
        assert probe(lan) != 0, f"the container reached the host's {lan}"

    with subtest("airlock: without the host table, its own bridge is reachable, the rest is not"):
        machine.succeed("nft delete table inet zt-photo-frame-egress")
        assert probe("10.85.99.1") == 0, "the control probe on the bridge failed"
        assert probe(lan) != 0, f"the container reached {lan} outside its /24"
  '';
}
