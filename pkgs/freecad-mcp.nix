# Called with python3.pkgs.callPackage. scripts/update-freecad-mcp.sh bumps
# version, rev and hash and builds this file, so it must stay self-contained.
{
  lib,
  buildPythonPackage,
  fetchFromGitHub,
  hatchling,
  mcp,
  validators,
}:

buildPythonPackage {
  pname = "freecad-mcp";
  version = "0.1.33";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "neka-nat";
    repo = "freecad-mcp";
    rev = "72ec8af8c2dd44455532c2aed643e93ff9cb7512";
    hash = "sha256-WdQmclRIo+WxQqwe8oonG09Q6fFpVkm7Xy8WBgGGXCc=";
  };

  build-system = [ hatchling ];

  dependencies = [
    mcp
    validators
  ];

  # Upstream pins security floors (certifi, anyio, pyjwt) newer than nixpkgs
  # often ships; nixpkgs patches those itself, so take its versions.
  # no-link: upstream raises the floors on purpose and nixpkgs lags by design.
  pythonRelaxDeps = true;

  pythonImportsCheck = [ "freecad_mcp" ];

  meta = {
    description = "MCP server for driving FreeCAD from AI clients";
    homepage = "https://github.com/neka-nat/freecad-mcp";
    license = lib.licenses.mit;
    mainProgram = "freecad-mcp";
  };
}
