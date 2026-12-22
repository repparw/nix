{ ... }:
{
  den.aspects.audio = {
    nixos =
      { config, ... }:
      {
        sops.secrets.btDevice = {
          sopsFile = ../../secrets/bluetooth.sops.yaml;
          owner = config.users.users.repparw.name;
          mode = "0400";
        };

        hardware.bluetooth.enable = true;

        # Required by home-manager's dconf module for the blueman settings below.
        programs.dconf.enable = true;

        services = {
          blueman.enable = true;
          pipewire = {
            enable = true;
            wireplumber.extraConfig = {
              disableAutoswitch = {
                "wireplumber.settings" = {
                  "bluetooth.autoswitch-to-headset-profile" = false;
                };
              };

              disableHwVolume = {
                "monitor.bluez.properties" = {
                  "bluez5.enable-hw-volume" = false;
                };
              };

              avantreeStable = {
                "monitor.bluez.rules" = [
                  {
                    matches = [
                      { "device.name" = "bluez_card.00_1D_43_A0_14_D8"; }
                    ];
                    actions.update-props = {
                      "bluez5.roles" = [
                        "a2dp_sink"
                        "a2dp_source"
                      ];
                    };
                  }
                ];
              };

              bluetoothDefault = {
                "monitor.bluez.rules" = [
                  {
                    matches = [
                      {
                        "device.api" = "bluez5";
                        "media.class" = "Audio/Sink";
                      }
                    ];
                    actions.update-props = {
                      "priority.driver" = 2000;
                      "priority.session" = 2000;
                    };
                  }
                ];

                "wireplumber.settings" = {
                  "node.restore-default-targets" = false;
                };
              };

              disableHdmi = {
                "monitor.alsa.rules" = [
                  {
                    matches = [ { "device.name" = "alsa_card.pci-0000_2d_00.1"; } ];
                    actions.update-props = {
                      "device.disabled" = true;
                    };
                  }
                ];
              };

              disableEmeetMic = {
                "monitor.alsa.rules" = [
                  {
                    matches = [ { "device.name" = "~alsa_card.usb-EMEET_*"; } ];
                    actions.update-props = {
                      "device.disabled" = true;
                    };
                  }
                  {
                    matches = [ { "node.name" = "~alsa_input.usb-EMEET_*"; } ];
                    actions.update-props = {
                      "node.disabled" = true;
                    };
                  }
                ];
              };
            };
          };
        };
      };

    homeManager =
      { lib, pkgs, ... }:
      let
        sonyDeviceCenter = pkgs.callPackage ../_packages/sony-device-center.nix { };
        xm4MicAmbient = pkgs.writers.writePython3Bin "xm4-mic-ambient" {
          flakeIgnore = [ "E501" ];
        } (builtins.readFile ../scripts/xm4-mic-ambient.py);
      in
      {
        dconf.settings."org/blueman/general" = {
          plugin-list = [
            "!ConnectionNotifier"
            "!AutoConnect"
          ];
        };

        home.packages = with pkgs; [
          pwvucontrol
          sonyDeviceCenter

          (writeShellApplication {
            name = "bttoggle";
            runtimeInputs = [
              bluez
              coreutils
            ];
            text = builtins.readFile ../scripts/bttoggle.sh;
          })
        ];

        systemd.user.services = {
          sonyd = {
            Unit = {
              Description = "Sony headphone RFCOMM daemon (sonyd)";
              After = [ "bluetooth.target" ];
            };
            Service = {
              ExecStart = "${sonyDeviceCenter}/bin/sonyd";
              Restart = "on-failure";
              RestartSec = 3;
            };
            Install = {
              WantedBy = [ "default.target" ];
            };
          };

          xm4-mic-ambient = {
            Unit = {
              Description = "Auto-toggle WH-1000XM4 Ambient Sound on dedicated mic activity";
              After = [
                "pipewire-pulse.service"
                "sonyd.service"
              ];
              Wants = [ "sonyd.service" ];
            };
            Service = {
              ExecStart = "${xm4MicAmbient}/bin/xm4-mic-ambient";
              Environment = [
                "PATH=${
                  lib.makeBinPath [
                    pkgs.pulseaudio
                    sonyDeviceCenter
                  ]
                }"
                "LC_ALL=C"
                "MIC_SOURCE="
                "AMBIENT_LEVEL=15"
                "ACTIVATE_DELAY_SECS=2.0"
                "RESTORE_DELAY_SECS=3.0"
                "IGNORE_APPS="
              ];
              Restart = "on-failure";
              RestartSec = 2;
            };
            Install = {
              WantedBy = [ "default.target" ];
            };
          };
        };
      };
  };
}
