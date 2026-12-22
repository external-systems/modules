{
  # inputs,
  # self,
  lib,
  ...
}: {
  # ------ NixOS Modules ------ #
  flake.nixosModules.sound = {
    config,
    pkgs,
    ...
  }: let
    cfg = config.hostSpec.hardware.sound;
  in {
    options.hostSpec.hardware.sound.enable = lib.mkEnableOption "default sound configuration";

    config = lib.mkIf cfg.enable {
      services.pipewire = {
        enable = true;
        pulse.enable = true;
        alsa.enable = true;
      };
      # JACK clients run through `pw-jack <program>`. The global
      # services.pipewire.jack.enable is deprecated in NixOS: it put the
      # JACK libraries on every process's LD_LIBRARY_PATH.
      environment.systemPackages = [pkgs.pipewire.jack];
    };
  };
}
