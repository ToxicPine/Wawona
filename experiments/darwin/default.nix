# Native clients of an existing Wawona display. No kernel DRM or input devices.
{
  pkgs,
  wlrootsPatches ? [ ],
}:
let
  inherit (pkgs) lib stdenv;
  wayland = (pkgs.wayland.override { withDocumentation = false; }).overrideAttrs (old: {
    patches = [ ./wayland.patch ];
    env.NIX_CFLAGS_COMPILE = "-D_DARWIN_C_SOURCE";
    meta = old.meta // {
      badPlatforms = [ ];
    };
  });
  codes = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/torvalds/linux/v6.18/include/uapi/linux/input-event-codes.h";
    hash = "sha256-vryBXRAJwUchWz5kK+0HvqR8PGhPU/W5EmnxCM3ASkg=";
  };
  headers = pkgs.runCommand "darwin-wayland-headers" { nativeBuildInputs = [ pkgs.xz ]; } ''
    mkdir -p "$out/include/"{linux,libevdev}
    cp ${codes} "$out/include/linux/input-event-codes.h"
    ln -s input-event-codes.h "$out/include/linux/input.h"
    cp ${./libevdev.h} "$out/include/libevdev/libevdev.h"
    sed 's/#include <libudev.h>/struct udev; struct udev_device;/' ${pkgs.libinput.src}/src/libinput.h > "$out/include/libinput.h"
    tar -xf ${pkgs.libdrm.src} --strip-components=1
    cp include/drm/*.h xf86drm.h xf86drmMode.h "$out/include/"
  '';
  build =
    attrs:
    stdenv.mkDerivation (
      {
        strictDeps = true;
        depsBuildBuild = [ pkgs.pkg-config ];
        env.NIX_CFLAGS_COMPILE = "-D_DARWIN_C_SOURCE";
        nativeBuildInputs = with pkgs; [
          meson
          ninja
          pkg-config
          wayland-scanner
        ];
        meta.platforms = lib.platforms.darwin;
      }
      // attrs
    );
  wlroots = build {
    pname = "wlroots-darwin";
    inherit (pkgs.wlroots_0_20) version src;
    patches = wlrootsPatches ++ [ ./wlroots.patch ];
    buildInputs = with pkgs; [
      headers
      wayland-protocols
    ];
    propagatedBuildInputs = [
      wayland
      pkgs.pixman
      pkgs.libxkbcommon
    ];
    mesonFlags = [
      "-Dauto_features=disabled"
      "-Dexamples=false"
      "-Dwerror=false"
      "-Dbackends=[]"
      "-Drenderers=[]"
      "-Dallocators=[]"
    ];
  };
  grim = build {
    pname = "grim-darwin";
    inherit (pkgs.grim) version src;
    postPatch = ''
      substituteInPlace meson.build --replace-fail "cc.find_library('rt')" "declare_dependency()"
    '';
    buildInputs = with pkgs; [
      wayland
      wayland-protocols
      libpng
      pixman
    ];
    mesonFlags = [
      "-Dauto_features=disabled"
      "-Dwerror=false"
    ];
  };
in
{
  appkit = import ./appkit.nix { inherit pkgs wayland; };
  inherit
    wayland
    wlroots
    grim
    build
    headers
    ;
}
// import ./gtk.nix {
  inherit
    pkgs
    wayland
    headers
    build
    ;
}
