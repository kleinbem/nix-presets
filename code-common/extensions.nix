{ pkgs }:

# Unified Extension Catalog for all VS Code-family editors.
# Uses nix-community/nix-vscode-extensions overlay.
# Extensions are sourced from OpenVSX (preferred for Antigravity/Windsurf)
# and VS Code Marketplace (for VS Code/Cursor exclusives).

let
  mkt = pkgs.vscode-marketplace;
in
{
  # Shared across ALL editors (Antigravity, Cursor, Windsurf, VS Code)
  common = [
    # --- NixOS Essentials ---
    mkt.mkhl.direnv
    mkt.jnoortheen.nix-ide
    mkt.tamasfe.even-better-toml

    # --- Coding & Git ---
    mkt.visualjj.visualjj
    mkt.ms-python.python

    # --- Productivity ---
    mkt.usernamehw.errorlens
    mkt.gruntfuggly.todo-tree
    mkt.shd101wyy.markdown-preview-enhanced
    mkt.yzhang.markdown-all-in-one

    # --- Infrastructure ---
    mkt.hashicorp.terraform
  ];

  # AI-specific extensions (may not be on OpenVSX — fall back to marketplace)
  ai = [
    mkt.github.copilot
    mkt.rooveterinaryinc.roo-cline
    pkgs.vscode-extensions.anthropic.claude-code
  ];

  # VS Code & Antigravity specific (copilot-chat needs a pin for compat;
  # waderyan.gitblame only ships 14.0.0 which requires a newer VS Code engine
  # than Cursor and Windsurf support; no-link: waiting on Cursor/Windsurf VS Code rebase)
  vscodeExtra = [
    mkt.github.copilot-chat
    mkt.waderyan.gitblame
  ];

  # Cursor-specific overrides
  cursorExtra = [
    mkt.github.copilot-chat
  ];
}
