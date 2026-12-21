{ pkgs, wayland }:
pkgs.stdenv.mkDerivation {
  pname = "wayland-appkit";
  version = "0.1";
  dontUnpack = true;
  nativeBuildInputs = [
    pkgs.pkg-config
    pkgs.wayland-scanner
  ];
  buildInputs = [
    wayland
    pkgs.wayland-protocols
    pkgs.libxkbcommon
  ];
  buildPhase = ''
    xml="$(pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml"
    wayland-scanner client-header "$xml" xdg-shell.h
    wayland-scanner private-code "$xml" xdg-shell.c
    $CC -fobjc-arc -fblocks -Wall -I. xdg-shell.c ${./appkit.m} -o wayland-appkit \
      -framework Cocoa -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
      $(pkg-config --cflags --libs wayland-client xkbcommon)
  '';
  installPhase = ''
    mkdir -p $out/bin
    cp wayland-appkit $out/bin/
  '';
  meta.mainProgram = "wayland-appkit";
}
