# Architecture

High-level preset architecture and Switchboard boundaries for `nix-presets`.

## System Overview

```mermaid
flowchart LR
  Containers["containers/ (my.containers.<name>)"] --> Flake["flake.nix (nixosModules & homeManagerModules)"]
  Desktop["desktop.nix, dx.nix, terminal.nix, vcs.nix, mcp.nix, opencode.nix"] --> Flake
  Helpers["lib/, code-common/, nixpak/, atlas/, overlays/, pkgs/"] --> Containers & Desktop
  Flake --> Hosts["nix-config/hosts/<host>/"]
```

## Layout & Key Entry Points

| Path | Role | Key Entry Points |
|---|---|---|
| `flake.nix` | Registers and exports every NixOS and Home-Manager preset module, overlay, and check. | `flake.nix` |
| `containers/` | Reusable NixOS container presets (`my.containers.<name>`) built over `nix-gantry` helpers in `lib/`. | `containers/`, `lib/` |
| `nixosModules/`, `code-common/`, `nixpak/`, `atlas/` | Shared host/editor/sandbox/Atlas preset building blocks (including modular `nixosModules/backup-engine/{default,options,dump}.nix`). | `nixosModules/backup-engine/default.nix`, `code-common/`, `nixpak/`, `atlas/` |
| `desktop.nix`, `dx.nix`, `terminal.nix`, `vcs.nix`, `mcp.nix`, `opencode.nix`, `herdr.nix`, `attic-push.nix` | Cross-cutting desktop and developer presets. | `desktop.nix`, `vcs.nix`, `terminal.nix` |
| `checks/`, `scripts/` | Evaluation checks and maintenance scripts. | `checks/`, `scripts/` |

## Invariants

1. **Switchboard opt-out default:** Every preset lives under `my.*` with `enable = false` by default.
2. **Reusable across hosts:** Only modules shared by multiple hosts or portable across machines belong in `nix-presets`; single-host specifics stay in `nix-config`.
3. **Flake registration:** Every new preset must be exported in `flake.nix` so consumer hosts can import it.
