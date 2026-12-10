lib:
lib.generators.toPlist { escape = true; } {
  CFBundleExecutable = "home-manager-default-browser";
  CFBundleIdentifier = "org.nix-community.home.default-browser";
  CFBundleName = "Home Manager Default Browser";
  CFBundlePackageType = "APPL";
  LSUIElement = true;
}
