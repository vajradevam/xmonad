#!/usr/bin/env bash
# Try XMonad.Tray (stalonetray support) on NixOS.
#
# Builds and boots a throwaway NixOS VM that uses this xmonad fork through
# its flake's NixOS module (services.xserver.windowManager.xmonad.flake),
# with xmobar, stalonetray, demo tray icons and a fullscreen test key.
# Nothing on the host system is changed.
#
# Usage:
#   util/try-tray-nixos.sh                 # build + boot the VM
#   util/try-tray-nixos.sh --build-only    # just build it
#   util/try-tray-nixos.sh --snippet       # print config for your own NixOS
#   util/try-tray-nixos.sh --source github:vajradevam/xmonad/stalonetray
#
# Options:
#   --source REF   xmonad flake to test (default: this checkout, including
#                  uncommitted changes)
#   --dir DIR      where to write the test flake (default: ./tray-nixos-test)
#   --build-only   build the VM but do not start it
#   --snippet      print the NixOS config to use on a real system and exit
#
# Inside the VM (logs in automatically; user "tester", password "test"):
#   Alt+f        open a fullscreen xterm -> tray must hide; close it -> tray returns
#   Alt+y        add another tray icon   -> tray grows, stays pinned to xmobar
#   Alt+Shift+Return  terminal, Alt+q restart xmonad (tray must survive)
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source_ref="path:$repo"
dir="$PWD/tray-nixos-test"
run=1
snippet=0

while [ $# -gt 0 ]; do
    case "$1" in
        --source)     source_ref="$2"; shift 2 ;;
        --dir)        dir="$2"; shift 2 ;;
        --build-only) run=0; shift ;;
        --snippet)    snippet=1; shift ;;
        -h|--help)    sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

if [ "$snippet" = 1 ]; then
    case "$source_ref" in
        path:*) shown_ref="github:vajradevam/xmonad/<branch-with-XMonad.Tray>" ;;
        *)      shown_ref="$source_ref" ;;
    esac
    cat <<EOF
# --- flake.nix of your system ------------------------------------------
inputs.xmonad.url = "$shown_ref";

# in nixpkgs.lib.nixosSystem { modules = [ ... ]; }
xmonad.nixosModule
({ pkgs, ... }: {
  services.xserver.windowManager.xmonad = {
    enable = true;
    enableContribAndExtras = true;   # ewmh / ewmhFullscreen / StatusBar
    flake.enable = true;             # build xmonad from the fork
    config = ./xmonad.hs;            # must use XMonad.Tray.withStaloneTray
  };
  # xmonad starts stalonetray itself, so it has to be on PATH
  environment.systemPackages = [ pkgs.stalonetray pkgs.xmobar ];
})

# --- xmonad.hs -----------------------------------------------------------
# import XMonad.Tray
# main = xmonad . ewmhFullscreen . ewmh . xmobarProp
#      . withStaloneTray def { trayOffset = 4 }
#      \$ myConfig
#
# Then: sudo nixos-rebuild switch --flake .#<host>, and log out/in.
# Remove any trayer/stalonetray lines from your startup scripts.
EOF
    exit 0
fi

command -v nix >/dev/null || { echo "nix not found" >&2; exit 1; }
nix=(nix --extra-experimental-features "nix-command flakes")
system="$(nix eval --impure --raw --expr builtins.currentSystem 2>/dev/null || echo x86_64-linux)"

mkdir -p "$dir"
cd "$dir"
echo ">> writing test flake to $dir (xmonad source: $source_ref)"

cat > flake.nix <<EOF
{
  description = "Throwaway NixOS VM for testing XMonad.Tray";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    xmonad.url = "$source_ref";
    xmonad.inputs.nixpkgs.follows = "nixpkgs";
  };
  outputs = { nixpkgs, xmonad, ... }: {
    nixosConfigurations.tray-vm = nixpkgs.lib.nixosSystem {
      system = "$system";
      modules = [ xmonad.nixosModule ./configuration.nix ];
    };
  };
}
EOF

cat > configuration.nix <<'EOF'
{ pkgs, ... }: {
  system.stateVersion = "25.05";
  networking.hostName = "tray-vm";

  services.xserver.enable = true;
  services.xserver.windowManager.xmonad = {
    enable = true;
    enableContribAndExtras = true;
    flake.enable = true;          # xmonad from the fork under test
    config = ./xmonad.hs;
  };
  services.displayManager.defaultSession = "none+xmonad";
  services.displayManager.autoLogin = { enable = true; user = "tester"; };

  users.users.tester = {
    isNormalUser = true;
    password = "test";
    extraGroups = [ "wheel" ];
  };

  environment.systemPackages = with pkgs; [
    stalonetray xmobar xterm yad adwaita-icon-theme
  ];
  environment.etc."xmobarrc".source = ./xmobarrc;
  environment.etc."tray-test-help".text = ''
    XMonad.Tray test VM
    - The tray (2 icons) sits at the right end of xmobar, left of the clock.
    - Alt+f : fullscreen xterm -> tray hides.  Ctrl-D in it -> tray returns.
    - Alt+y : add an icon -> tray grows and stays pinned to the bar.
    - Alt+q : restart xmonad -> same tray, still pinned, not tiled.
    - Alt+Shift+Return : another terminal.
  '';
  fonts.packages = [ pkgs.dejavu_fonts ];

  virtualisation.vmVariant.virtualisation = {
    memorySize = 2048;
    cores = 2;
    resolution = { x = 1280; y = 800; };
  };
}
EOF

cat > xmonad.hs <<'EOF'
import XMonad
import XMonad.Tray
import XMonad.Hooks.EwmhDesktops (ewmh, ewmhFullscreen)
import XMonad.Hooks.StatusBar (withEasySB, statusBarProp, defToggleStrutsKey)
import XMonad.Hooks.StatusBar.PP (xmobarPP)
import XMonad.Util.EZConfig (additionalKeysP)
import XMonad.Util.SpawnOnce (spawnOnce)

main :: IO ()
main = xmonad
     . ewmhFullscreen . ewmh
     . withEasySB (statusBarProp "xmobar /etc/xmobarrc" (pure xmobarPP)) defToggleStrutsKey
     . withStaloneTray def { trayOffset = 4, trayBackground = "#282828", trayIconSize = 18 }
     $ def
         { terminal    = "xterm"
         , startupHook = do
             spawnOnce "yad --notification --image=dialog-information --text='demo icon 1'"
             spawnOnce "yad --notification --image=dialog-warning --text='demo icon 2'"
             spawnOnce "xterm -e sh -c 'cat /etc/tray-test-help; exec sh'"
         }
       `additionalKeysP`
         [ ("M-f", spawn "xterm -fullscreen -T fullscreen-test -e sh -c 'echo fullscreen: tray should be hidden. Ctrl-D closes; exec sh'")
         , ("M-y", spawn "yad --notification --image=emblem-favorite --text='extra icon'")
         ]
EOF

cat > xmobarrc <<'EOF'
Config { font = "DejaVu Sans Mono 11"
       , bgColor = "#282828", fgColor = "#ebdbb2"
       , position = TopH 26
       , lowerOnStart = True
       , commands = [ Run XMonadLog, Run Date "%H:%M:%S" "date" 10 ]
       , sepChar = "%", alignSep = "}{"
       , template = " %XMonadLog% }{ %date%                          "
       }
EOF

echo ">> building the VM (first build compiles xmonad + xmonad-contrib; takes a while)"
"${nix[@]}" build ".#nixosConfigurations.tray-vm.config.system.build.vm" -L

echo ">> built: $dir/result/bin/run-tray-vm-vm"
if [ "$run" = 1 ]; then
    echo ">> starting the VM (close its window to stop it)"
    rm -f tray-vm.qcow2
    exec ./result/bin/run-tray-vm-vm
fi
