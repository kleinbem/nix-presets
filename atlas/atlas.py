#!/usr/bin/env python3
import json
import os
import socket
import sys
import subprocess
import time
import argparse

# ATLAS - Unified Nix Workspace Toolkit
# V1.1.0 - Nix-Native Migration

# --- STYLING ---
BLUE, BOLD, NC = "\033[0;34m", "\033[1m", "\033[0m"
GREEN, YELLOW, RED = "\033[0;32m", "\033[0;33m", "\033[0;31m"
MAGENTA, CYAN = "\033[0;35m", "\033[0;36m"


def log(msg, color=BLUE):
    print(f"{color}{BOLD}[atlas]{NC} {msg}", file=sys.stderr)


DEFAULT_FLAKE_ROOT = os.environ.get(
    "ATLAS_FLAKE_ROOT", "/home/martin/Develop/github.com/kleinbem/nix"
)
DEFAULT_HOST = os.environ.get("ATLAS_HOST", "nixos-nvme")


# --- CORE ENGINE ---
class AtlasEngine:
    def __init__(
        self,
        flake_root: str = DEFAULT_FLAKE_ROOT,
        host: str = DEFAULT_HOST,
    ) -> None:
        self.flake_root = os.path.abspath(os.path.normpath(flake_root))
        self.host = host

    def is_local_host(self) -> bool:
        return self.host == socket.gethostname().split(".", 1)[0]

    def nix_eval(self, expr: str) -> dict:
        """Evaluates a Nix expression against the host config."""
        try:
            # Modern Flake evaluation syntax
            attr_path = f".#nixosConfigurations.{self.host}.config.{expr}"
            result = subprocess.run(
                ["nix", "eval", "--json", "--impure", attr_path],
                capture_output=True,
                text=True,
                check=True,
                cwd=self.flake_root,
            )
            return json.loads(result.stdout)
        except subprocess.CalledProcessError as e:
            log(f"Nix evaluation failed: {e.stderr}", RED)
            return {"error": e.stderr}
        except Exception as e:
            log(f"Evaluation error: {str(e)}", RED)
            return {"error": str(e)}

    def get_secret(self, key):
        """Fetches a secret. For the local host, checks decrypted paths first (avoiding YubiKey prompts), then falls back to SOPS."""
        if self.is_local_host():
            # 1. Check NixOS system-level sops path
            sys_path = f"/run/secrets/{key}"
            if os.path.exists(sys_path) and os.access(sys_path, os.R_OK):
                try:
                    with open(sys_path, "r") as f:
                        content = f.read().strip()
                        if content:
                            return content
                except Exception as e:
                    log(f"Could not read {sys_path}: {e}", YELLOW)

            # 2. Check Home Manager sops-nix path
            user_path = os.path.expanduser(f"~/.config/sops-nix/secrets/{key}")
            if os.path.exists(user_path) and os.access(user_path, os.R_OK):
                try:
                    with open(user_path, "r") as f:
                        content = f.read().strip()
                        if content:
                            return content
                except Exception as e:
                    log(f"Could not read {user_path}: {e}", YELLOW)

        # 3. Fall back to the sops CLI against kleinbem-secrets. Keys are spread
        # over several files, so try each candidate until one has the key.
        secrets_root = os.path.join(
            os.path.dirname(self.flake_root), "kleinbem-secrets"
        )
        for rel_path in (
            f"nix/per-host/{self.host}.yaml",
            "nix/shared.yaml",
            "infra/terraform.yaml",
        ):
            secrets_path = os.path.join(secrets_root, rel_path)
            if not os.path.exists(secrets_path):
                continue
            try:
                result = subprocess.run(
                    ["sops", "--decrypt", "--extract", f'["{key}"]', secrets_path],
                    capture_output=True,
                    text=True,
                    check=True,
                    timeout=5,
                )
                value = result.stdout.strip()
                if value:
                    return value
            except subprocess.CalledProcessError:
                continue  # key not in this file — try the next candidate
            except Exception as e:
                log(f"Failed to fetch secret {key}: {e}", RED)
                return None
        log(
            f"Failed to fetch secret {key}: not found in any kleinbem-secrets file", RED
        )
        return None


# --- AUTH MODULE ---
class GitHubAuth:
    @staticmethod
    def get_short_lived_token(engine: AtlasEngine):
        """Exchanges App Identity for a 1-hour Installation Token."""
        try:
            import requests
            from authlib.jose import jwt

            app_id = engine.get_secret("github_app_id")
            install_id = engine.get_secret("github_app_installation_id")
            priv_key = engine.get_secret("github_app_private_key")

            if not all([app_id, install_id, priv_key]):
                log(
                    "GitHub App Identity not found in SOPS. Falling back to PAT...",
                    YELLOW,
                )
                return engine.get_secret("github_pat")

            now = int(time.time())
            payload = {"iat": now - 60, "exp": now + 600, "iss": app_id}
            token = jwt.encode({"alg": "RS256"}, payload, priv_key).decode("utf-8")

            url = f"https://api.github.com/app/installations/{install_id}/access_tokens"
            headers = {
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.github+json",
            }

            resp = requests.post(url, headers=headers, timeout=(5, 15))
            resp.raise_for_status()
            return resp.json()["token"]
        except ImportError:
            log(
                "Auth libraries not found. Run via 'nix run .#atlas' for the full environment.",
                RED,
            )
            return None


# --- COMMANDS ---
def cmd_status(engine: AtlasEngine):
    log(f"Mapping system fleet state for {engine.host}...")
    containers = engine.nix_eval("my.containers")
    local = engine.is_local_host()
    if not local:
        log(
            f"Target host '{engine.host}' is not this machine; showing configured inventory only (skipping local systemd).",
            YELLOW,
        )

    print(
        f"\n{BLUE}{BOLD}==================== SANCTUARY FLEET STATUS ({engine.host}) ===================={NC}"
    )
    print(f"{'Container':<18} | {'Status':<10} | {'Profile':<12} | {'Endpoint':<20}")
    print(f"{'-' * 18}-+-{'-' * 10}-+-{'-' * 12}-+-{'-' * 20}")

    if not isinstance(containers, dict) or "error" in containers:
        return

    for name, cfg in sorted(containers.items()):
        # Skip namespace-level scalar options such as standaloneRunner.
        if not isinstance(cfg, dict):
            continue

        if local:
            # Systemd Check
            unit = f"container@{name}.service"
            active = subprocess.run(
                ["systemctl", "is-active", unit], capture_output=True, text=True
            ).stdout.strip()
            color = GREEN if active == "active" else NC
            status = "RUNNING" if active == "active" else "Stopped"
            endpoint = f"https://{name}.local" if active == "active" else "---"
        else:
            color = YELLOW if cfg.get("enable", False) else NC
            status = "CONFIGURED" if cfg.get("enable", False) else "Disabled"
            endpoint = "---"

        # Logical Profile Mapping
        if name in ["ollama", "n8n", "agent-team"]:
            tag = f"{MAGENTA}AI/WORK{NC}"
        elif cfg.get("enable", False):
            tag = f"{BLUE}CORE{NC}"
        else:
            tag = f"{NC}WORKLOAD{NC}"

        print(
            f"{color}{name:<18}{NC} | {color}{status:<10}{NC} | {tag:<21} | {endpoint}"
        )
    print(
        f"{BLUE}{BOLD}================================================================${NC}\n"
    )


def cmd_mcp_launch(engine: AtlasEngine, server: str, command: list[str]) -> int:
    if not command:
        log("No command provided for MCP launch.", RED)
        return 2
    log(f"Securely launching MCP server: {server}")
    env = os.environ.copy()

    if server == "github":
        token = GitHubAuth.get_short_lived_token(engine)
        if token:
            env["GITHUB_PERSONAL_ACCESS_TOKEN"] = token
    elif server == "brave-search":
        key = engine.get_secret("brave_api_key")
        if key:
            env["BRAVE_API_KEY"] = key

    result = subprocess.run(command, env=env, check=False)
    if result.returncode < 0:
        return 128 + (-result.returncode)
    return result.returncode


def main() -> int:
    parser = argparse.ArgumentParser(
        prog="atlas", description="Sanctuary Workspace Toolkit"
    )
    parser.add_argument(
        "--flake-root",
        default=DEFAULT_FLAKE_ROOT,
        help="Path to the fleet Nix flake checkout (env: ATLAS_FLAKE_ROOT)",
    )
    parser.add_argument(
        "--host",
        default=DEFAULT_HOST,
        help="NixOS host configuration name to evaluate (env: ATLAS_HOST)",
    )
    subparsers = parser.add_subparsers(dest="command")

    subparsers.add_parser("status", help="Show system service status")

    mcp = subparsers.add_parser("mcp", help="MCP management")
    mcp_sub = mcp.add_subparsers(dest="sub")

    launch = mcp_sub.add_parser("launch", help="Securely launch an MCP server")
    launch.add_argument(
        "server", choices=["github", "brave-search", "filesystem", "atlas"]
    )
    launch.add_argument("exec", nargs=argparse.REMAINDER)

    args = parser.parse_args()
    engine = AtlasEngine(flake_root=args.flake_root, host=args.host)
    if args.command == "status":
        cmd_status(engine)
        return 0
    if args.command == "mcp" and args.sub == "launch":
        return cmd_mcp_launch(engine, args.server, args.exec)
    parser.print_help()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
