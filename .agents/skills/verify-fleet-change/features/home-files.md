# Home Manager files

Compare the instructions Home Manager would write for Codex and Gemini.

## Sub-features

- `xdg-rules` reads the generated Codex configuration.
- `home-rules` reads the generated Gemini file under the user's home.

## How to get to it (user POV)

Select the user's `xdg.configFile` or `home.file` entry in the host configuration.
Build its individual `source` to inspect the proposed file without activating
the profile.

## Driving it with Nix

Preconditions: Use `repparw` on `alpha` with a builder for that host's platform.
Check the [rules](../../../../modules/aspects/ai/rules.nix) for the intended
difference between the two files.

- **Read the XDG file.** Expect both the Tooling and Communication headings.
- **Read the home file.** Expect only the shared Tooling heading.

```bash
fleet_probe home-rules <<'SH'
user=.#nixosConfigurations.alpha.config.home-manager.users.repparw
codex=$(nix build --no-update-lock-file --no-link --print-out-paths \
  "$user"'.xdg.configFile."codex/AGENTS.md".source')
gemini=$(nix build --no-update-lock-file --no-link --print-out-paths \
  "$user"'.home.file.".gemini/GEMINI.md".source')
grep -H '^## ' "$codex" "$gemini"
SH
```

## Gotchas

This comparison covers one user on one host. For a shared change, discover
the users on each host and repeat for every affected profile. Some hosts have
no Home Manager users. Building `home.activationPackage` would pull in unrelated
packages. Reading the current home directory would show the installed version.
