{
  pkgs,
  wayland,
  headers,
  build,
}:
let
  epoxy = pkgs.libepoxy.overrideAttrs (old: {
    mesonFlags = old.mesonFlags ++ [
      "-Degl=yes"
      "-Dtests=false"
    ];
    doCheck = false;
    postPatch = old.postPatch + ''
      substituteInPlace src/dispatch_common.h --replace-fail "PLATFORM_HAS_EGL 0" "PLATFORM_HAS_EGL ENABLE_EGL"
      sed -i '/^#if defined(__APPLE__)$/a\#define EGL_LIB "libEGL.dylib"' src/dispatch_common.c
    '';
    propagatedBuildInputs = [
      (pkgs.runCommand "egl-headers" { } ''
        mkdir -p $out/include
        cp -R ${pkgs.libglvnd.src}/include/{EGL,KHR} $out/include/
      '')
    ];
  });
  gtk =
    (pkgs.gtk3.override {
      libepoxy = epoxy;
      waylandSupport = true;
      inherit wayland;
      x11Support = false;
      xineramaSupport = false;
      cupsSupport = false;
      trackerSupport = false;
    }).overrideAttrs
      (old: {
        env.NIX_CFLAGS_COMPILE = "-DWL_EGL_PLATFORM";
        buildInputs = old.buildInputs ++ [ headers ];
        postPatch = (old.postPatch or "") + ''
          sed -i '/^if os_darwin$/,/^endif$/ { /wayland_enabled = false/d; }' meson.build
          sed -i '/gio\/gdesktopappinfo.h/d' gdk/wayland/gdkapplaunchcontext-wayland.c
        '';
        mesonFlags = old.mesonFlags ++ [
          "-Dwayland_backend=true"
          "-Dquartz_backend=false"
        ];
      });
  layer = build {
    pname = "gtk-layer-shell-darwin";
    inherit (pkgs.gtk-layer-shell) version src;
    buildInputs = [
      wayland
      gtk
    ];
    nativeBuildInputs = with pkgs; [
      meson
      ninja
      pkg-config
      wayland-scanner
      gobject-introspection
    ];
    mesonFlags = [
      "-Ddocs=false"
      "-Dexamples=false"
      "-Dtests=false"
      "-Dvapi=false"
    ];
  };
in
{
  inherit layer gtk;
}
