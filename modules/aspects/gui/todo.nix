{
  ...
}:
{
  den.aspects.gui.provides.todo = {
    homeManager =
      {
        lib,
        osConfig,
        pkgs,
        ...
      }:
      let
        caldavList = "https://leo.it.tab.digital/remote.php/dav/calendars/ubritos%40gmail.com/personal";
        # Reuse the Nextcloud app password provisioned by ../cli/rclone.nix.
        passwordFile = osConfig.sops.secrets.rcloneNextcloud.path;

        todoExtension = pkgs.runCommandLocal "todo" { } ''
          mkdir -p "$out"
          cp ${
            pkgs.writeText "vicinae-todo-package.json" (
              builtins.toJSON {
                "$schema" =
                  "https://raw.githubusercontent.com/vicinaehq/vicinae/refs/heads/main/extra/schemas/extension.json";
                name = "todo";
                title = "Todo";
                description = "Create tasks in the personal Nextcloud list";
                categories = [ "Productivity" ];
                license = "MIT";
                author = "repparw";
                # Vicinae supplies this API at runtime.
                dependencies."@vicinae/api" = "0.16.8";
                commands = [
                  {
                    name = "add";
                    title = "Add Todo";
                    description = "Create a todo item";
                    mode = "no-view";
                    arguments = [
                      {
                        name = "task";
                        placeholder = "Task";
                        type = "text";
                        required = true;
                      }
                      {
                        name = "due";
                        placeholder = "Due, e.g. tomorrow 9am";
                        type = "text";
                        required = false;
                      }
                    ];
                  }
                ];
              }
            )
          } "$out/package.json"
          cp ${pkgs.writeText "vicinae-todo-add.js" ''
            "use strict";

            const { showHUD, showToast, Toast } = require("@vicinae/api");
            const { closeMainWindow } = require("@raycast/api");
            const { execFile } = require("node:child_process");
            const { promisify } = require("node:util");

            const execFileAsync = promisify(execFile);
            const todo = "${lib.getExe t}";

            function getArguments(props) {
              const args = props?.arguments ?? {};
              return {
                task: String(args.task ?? "").trim(),
                due: String(args.due ?? "").trim(),
              };
            }

            async function main(props) {
              const { task, due } = getArguments(props);

              if (!task) {
                await showToast({
                  style: Toast.Style.Failure,
                  title: "Task required",
                  message: "Enter a task to create.",
                });
                return;
              }

              const toast = await showToast({
                style: Toast.Style.Animated,
                title: "Creating task...",
              });
              try {
                await execFileAsync(todo, due ? [task, due] : [task], { timeout: 35_000 });
              } catch (error) {
                const message =
                  error?.stderr?.trim() ||
                  error?.stdout?.trim() ||
                  error?.message ||
                  String(error);

                toast.title = "Failed to create task";
                toast.message = message;
                toast.style = Toast.Style.Failure;
                return;
              }

              if (typeof showHUD === "function") {
                await toast.hide();
                await showHUD("Task created");
              } else {
                toast.title = "Task created";
                toast.message = due ? task + " - " + due : task;
                toast.style = Toast.Style.Success;
                await new Promise((resolve) => setTimeout(resolve, 1500));
                await closeMainWindow();
              }
            }

            module.exports = { default: main };
          ''} "$out/add.js"
        '';

        python = pkgs.python3.withPackages (ps: [
          ps.icalendar
          ps.pycurl
        ]);
        t = pkgs.writeShellApplication {
          name = "t";
          runtimeInputs = [ pkgs.coreutils ];
          text = ''
            exec ${lib.getExe python} -I ${./todo.py} ${
              lib.escapeShellArgs [
                caldavList
                passwordFile
              ]
            } "$@"
          '';
        };
      in
      {
        home.packages = [ t ];

        programs.vicinae.extensions = [ todoExtension ];
      };
  };
}
