# NixOS VM test for containers/hindsight.nix: the container boots, Postgres
# has pgvector, the local embedding server answers, the API refuses requests
# without the key, and retain + recall work end to end (mock LLM).
#   nix build .#checks.x86_64-linux.hindsight
{ pkgs, module }:
let
  apiKey = "test-api-key-1";
  base = "http://10.85.99.10:8888";
  auth = "-H 'Authorization: Bearer ${apiKey}'";
in
pkgs.testers.runNixOSTest {
  name = "hindsight";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ module ];

      options.my = {
        network.bridge = lib.mkOption { default = "br0"; };
        hardware.gpuRenderNode = lib.mkOption { default = null; };
      };

      config = {
        virtualisation = {
          memorySize = 4096;
          cores = 2;
        };

        networking = {
          bridges.br0.interfaces = [ ];
          interfaces.br0.ipv4.addresses = [
            {
              address = "10.85.99.1";
              prefixLength = 24;
            }
          ];
        };

        # TEST-ONLY secret, protects nothing.
        environment.etc."hindsight-test/env".text = ''
          HINDSIGHT_API_TENANT_API_KEY=${apiKey}
        '';

        my.containers.hindsight = {
          enable = true;
          ip = "10.85.99.10/24";
          secretsFile = "/etc/hindsight-test/env";
          # Same provider and keyless base URL as the deployment, so startup runs its key
          # check. Nothing listens there; the operations themselves use the mock.
          llm = {
            provider = "openai";
            baseUrl = "http://127.0.0.1:9/v1";
            model = "test-model";
            keyless = true;
          };
          environment = lib.genAttrs (map (op: "HINDSIGHT_API_${op}_LLM_PROVIDER") [
            "RETAIN"
            "REFLECT"
            "CONSOLIDATION"
            "MENTAL_MODEL_REFRESH"
          ]) (_: "mock");
        };
      };
    };

  testScript = ''
    import json
    from datetime import timedelta

    def inside(cmd):
        return machine.succeed(f"nixos-container run hindsight -- {cmd}")

    machine.wait_for_unit("container@hindsight.service")
    try:
        machine.wait_until_succeeds(
            "curl -sf ${base}/health", timeout=timedelta(minutes=10)
        )
    finally:
        print(machine.execute("nixos-container run hindsight -- systemctl status --no-pager hindsight.service hindsight-embeddings.service hindsight-db-extensions.service")[1])
        print(machine.execute("nixos-container run hindsight -- journalctl --no-pager -n 200 -u hindsight.service")[1])

    with subtest("pgvector is installed"):
        out = inside("runuser -u postgres -- psql -d hindsight -tAc \"SELECT extname FROM pg_extension\"")
        assert "vector" in out, out

    with subtest("embeddings are 1024-dimensional"):
        out = inside(
            "curl -sf http://127.0.0.1:8081/v1/embeddings -H 'Content-Type: application/json'"
            " -d '{\"input\":\"hello\",\"model\":\"qwen3-embedding\"}'"
        )
        assert len(json.loads(out)["data"][0]["embedding"]) == 1024

    with subtest("API and MCP need the key"):
        code = machine.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -X POST ${base}/v1/default/banks/test/memories"
            " -H 'Content-Type: application/json' -d '{\"items\":[{\"content\":\"x\"}]}'"
        ).strip()
        assert code in ("401", "403"), code
        code = machine.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -X POST ${base}/mcp/test/"
            " -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream'"
            " -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"0\"}}}'"
        ).strip()
        assert code in ("401", "403"), code

    with subtest("retain and recall"):
        machine.succeed(
            "curl -sf -X POST ${base}/v1/default/banks/test/memories ${auth}"
            " -H 'Content-Type: application/json'"
            " -d '{\"items\":[{\"content\":\"The fleet memory server runs on mac-mini.\"}]}'"
        )
        out = machine.succeed(
            "curl -sf -X POST ${base}/v1/default/banks/test/memories/recall ${auth}"
            " -H 'Content-Type: application/json' -d '{\"query\":\"Where does the memory server run?\"}'"
        )
        texts = [r["text"] for r in json.loads(out)["results"]]
        assert any("mac-mini" in t for t in texts), texts

    with subtest("MCP answers with the key"):
        machine.succeed(
            "curl -sf -X POST ${base}/mcp/test/ ${auth}"
            " -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream'"
            " -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"0\"}}}'"
        )

    with subtest("agents' mcp-proxy bridge lists the memory tools"):
        # Same transport and token handling as mcp.nix's hindsight-mcp wrapper.
        init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}'
        ready = '{"jsonrpc":"2.0","method":"notifications/initialized"}'
        tools = '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
        # Hold stdin open until the tools/list reply lands: closing it ends the session.
        machine.succeed(
            f"(printf '%s\\n%s\\n%s\\n' '{init}' '{ready}' '{tools}';"
            " for _ in $(seq 60); do grep -q '\"id\":2' /tmp/mcp.out && break; sleep 1; done)"
            " | API_ACCESS_TOKEN=${apiKey} timeout 90 ${pkgs.mcp-proxy}/bin/mcp-proxy"
            " --transport streamablehttp ${base}/mcp/test/ > /tmp/mcp.out 2> /tmp/mcp.err || true"
        )
        out = machine.succeed("cat /tmp/mcp.out")
        assert '"recall"' in out and '"retain"' in out, out + machine.succeed("tail -20 /tmp/mcp.err")

    with subtest("memories survive a container restart"):
        machine.succeed("systemctl restart container@hindsight.service")
        machine.wait_until_succeeds("curl -sf ${base}/health", timeout=timedelta(minutes=5))
        out = machine.succeed(
            "curl -sf -X POST ${base}/v1/default/banks/test/memories/recall ${auth}"
            " -H 'Content-Type: application/json' -d '{\"query\":\"Where does the memory server run?\"}'"
        )
        assert "mac-mini" in out, out

    with subtest("state is on the host bind mount"):
        machine.succeed("test -n \"$(ls -A /var/lib/images/hindsight/postgresql)\"")
  '';
}
