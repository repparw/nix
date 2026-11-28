# Generated Home Manager files

Start with the [effective option](effective-values.md). To verify the generated
contents, build the source of the relevant Home Manager file. Choose a target
host whose outputs your builder can realize.

For example, verify that Pi's generated OpenCode instructions include the
shared communication section heading.

```sh
rules=$(nix build '.#nixosConfigurations.pi.config.home-manager.users.repparw.xdg.configFile."opencode/AGENTS.md".source' --no-link --no-update-lock-file --print-out-paths) &&
  grep -Fx '## Communication' "$rules"
```

Expect the matching section heading. If the claim concerns where the file
will appear, inspect its target in the generated home-files tree. Verifying
installation in a user's home requires a separate check after activation.
