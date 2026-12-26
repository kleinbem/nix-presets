# nix-presets Justfile
#
# Reusable NixOS / home-manager modules consumed by hosts in nix-config.
# Containers, desktop bundles, code-editor presets, MCP servers, …

[group("Main")]
default:
    @just --list

[group("Linter")]
check:
    @echo "🧩 Verifying presets flake..."
    @nix flake check . --impure

[group("Linter")]
fmt:
    @nix fmt

# --- Discovery ---

# List every nixosModule the flake exposes (alphabetical).
[group("Discovery")]
list-presets:
    @echo "📋 Available nixosModules:"
    @if out=$(nix eval .#nixosModules --apply 'builtins.attrNames' --json 2>/dev/null) && printf '%s\n' "$out" | jq -r '.[]' 2>/dev/null; then \
        true; \
    else \
        nix flake show . 2>/dev/null | sed -n '/nixosModules/,/^[a-z]/p'; \
    fi

# List home-manager modules.
[group("Discovery")]
list-hm-modules:
    @echo "🏠 Available homeManagerModules:"
    @if out=$(nix eval .#homeManagerModules --apply 'builtins.attrNames' --json 2>/dev/null) && printf '%s\n' "$out" | jq -r '.[]' 2>/dev/null; then \
        true; \
    else \
        nix flake show .; \
    fi

# --- Build helpers ---

# Build a single preset's NixOS test (when defined under checks).
[group("Build")]
build-check name:
    @nix build .#checks.x86_64-linux.{{name}}
