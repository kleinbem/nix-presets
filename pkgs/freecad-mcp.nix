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
  version = "0.1.35";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "neka-nat";
    repo = "freecad-mcp";
    rev = "771b7f10184c67bca6d1b1fad293408f0260dec7";
    hash = "sha256-A2iSA6ZX8TKNAX3M+8l+W3u3FtZxNnJGlhY5AxRx9us=";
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
