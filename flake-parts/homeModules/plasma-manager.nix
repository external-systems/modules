{lib, ...}: {
  # ------ Home-manager Modules ------ #
  flake.homeModules.plasma-manager = {
    pkgs,
    config,
    osConfig ? null,
    ...
  }: let
    cfg = config.homeSpec.programs.plasma-manager;
    # The machine's data filesystems: one per device, by its shortest mount
    # point (btrfs subvolumes share a device), without /boot.
    dataMounts = fileSystems: let
      data = lib.filterAttrs (_: fs: lib.elem fs.fsType ["btrfs" "ext4" "f2fs" "xfs"]) fileSystems;
      shortest = mounts: lib.head (lib.sort (a: b: lib.stringLength a < lib.stringLength b) mounts);
    in
      lib.sort lib.lessThan (map shortest (lib.attrValues (lib.groupBy (mount: toString data.${mount}.device) (lib.attrNames data))));
  in {
    options.homeSpec.programs.plasma-manager = {
      enable = lib.mkEnableOption "default plasma-manager configuration";
      diskMonitor = {
        enable = lib.mkEnableOption ''
          one bar per data filesystem in every disk usage monitor
          (org.kde.plasma.systemmonitor.diskusage) on a panel, instead of
          KDE's sum over all disks. That sum has no value, and shows 0%, on
          a machine with an LVM or LUKS partition
        '';
        mounts = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = lib.optionals (osConfig != null) (dataMounts osConfig.fileSystems);
          defaultText = lib.literalMD "one mount point per btrfs, ext4, f2fs or xfs device in the machine's `fileSystems` (which disko fills in)";
          example = ["/" "/mnt/data"];
          description = "Mount points of the filesystems to show. One that is not mounted at login is left out.";
        };
        colors = lib.mkOption {
          type = lib.types.nonEmptyListOf lib.types.str;
          default = ["170,0,255" "61,174,233" "233,120,61" "0,200,120"];
          example = ["61,174,233"];
          description = "The bars' colours as red,green,blue, in the order of `mounts`; they repeat when there are more bars.";
        };
      };
    };
    config = lib.mkIf cfg.enable {
      home.packages = with pkgs; [
        bibata-cursors
        bibata-cursors-translucent
        papirus-icon-theme
        tela-circle-icon-theme
        colloid-icon-theme
        klassy
        darkly
      ];

      programs.plasma = {
        enable = true;
        workspace = {
          lookAndFeel = "org.kde.breezedark.desktop";
          cursor.theme = "Bibata-Modern-Ice";
        };
        hotkeys.commands."launch-kalk" = {
          name = "Launch Kalk";
          key = "Meta+Alt+K";
          command = "kalk";
        };
        # KDE keys its disk sensors by filesystem UUID, which exists only once
        # a disk is formatted, so it is looked up at login: nothing to set per
        # machine or after a reinstall. Runs after plasma-manager's panel
        # script (priority 2), and at every login: a running monitor reloads
        # its settings when they are written. Plasma's script engine is an old
        # JavaScript (no flatMap).
        startup.startupScript.disk-monitor = lib.mkIf (cfg.diskMonitor.enable && cfg.diskMonitor.mounts != []) {
          priority = 3;
          runAlways = true;
          text = ''
            disks=""
            add() {
              uuid=$(${lib.getExe' pkgs.util-linux "findmnt"} --noheadings --first-only --output UUID --mountpoint "$1")
              if [ -n "$uuid" ]; then
                disks="$disks{uuid: \"$uuid\", label: \"$2\", color: \"$3\"},"
              fi
            }
            ${lib.concatImapStringsSep "\n" (i: mount:
                lib.escapeShellArgs [
                  "add"
                  mount
                  (
                    if mount == "/"
                    then "System"
                    else mount
                  )
                  (lib.elemAt cfg.diskMonitor.colors (lib.mod (i - 1) (lib.length cfg.diskMonitor.colors)))
                ])
              cfg.diskMonitor.mounts}
            if [ -n "$disks" ]; then
              qdbus org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript "
                const disks = [$disks];
                const sensor = (disk, name) => 'disk/' + disk.uuid + '/' + name;
                const used = disks.map((disk) => sensor(disk, 'usedPercent'));
                panels().forEach((panel) => panel.widgets('org.kde.plasma.systemmonitor.diskusage').forEach((widget) => {
                  widget.currentConfigGroup = ['Sensors'];
                  widget.writeConfig('highPrioritySensorIds', JSON.stringify(used));
                  widget.writeConfig('totalSensors', JSON.stringify([used[0]]));
                  widget.writeConfig('lowPrioritySensorIds', JSON.stringify(disks.map((disk) => sensor(disk, 'used')).concat(disks.map((disk) => sensor(disk, 'total')))));
                  widget.currentConfigGroup = ['SensorLabels'];
                  disks.forEach((disk) => widget.writeConfig(sensor(disk, 'usedPercent'), disk.label));
                  widget.currentConfigGroup = ['SensorColors'];
                  disks.forEach((disk) => widget.writeConfig(sensor(disk, 'usedPercent'), disk.color));
                }));
              "
            fi
          '';
        };
      };
    };
  };
}
