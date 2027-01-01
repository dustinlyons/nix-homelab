# WORKAROUND(ATL-1209, OBL-26424): nixpkgs names this package "gam", but its Python metadata
# says "gam7", so the metadata check in nixpkgs fails the build. Remove this file
# once nixpkgs changes the pname.
_final: prev: {
  gam = prev.gam.overridePythonAttrs (_old: { pname = "gam7"; });
}
