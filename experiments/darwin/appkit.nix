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
    cp ${./settings.h} settings.h
    cp ${./appkit.m} appkit.m
    xml="$(pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml"
    wayland-scanner client-header "$xml" xdg-shell.h
    wayland-scanner private-code "$xml" xdg-shell.c
    build_client() {
      $CC -fobjc-arc -fblocks -Wall -I. xdg-shell.c "$@" \
      -framework Cocoa -framework ApplicationServices -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
      $(pkg-config --cflags --libs wayland-client xkbcommon)
    }
    build_client appkit.m -o wayland-appkit
    build_client ${./settings-test.m} -UNDEBUG -o settings-test
    ./settings-test
  '';
  installPhase = ''
    mkdir -p $out/bin
    cp wayland-appkit $out/bin/
  '';
  meta.mainProgram = "wayland-appkit";
}
