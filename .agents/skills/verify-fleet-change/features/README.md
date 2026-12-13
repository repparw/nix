# Fleet verification map

Run [Launch and Doctor](../SKILL.md#launch) once in Bash. Run the selected
blocks in that shell. Each block starts an independent terminal with its own
transcript. Use the name after `fleet_probe` to find it in `$proof`.

- [Host options](host-options.md) compares effective values across the fleet.
- [Systemd units](systemd-units.md) inspects the service that systemd would load.
- [Home Manager files](home-files.md) checks the bytes generated for a user.
- [Fleet CLI](fleet-cli.md) compares a built command's help and registry.
- [Focused checks](focused-checks.md) tests script behavior with fixtures.

For each entry point you claim to have verified, retain its observed result.
If a prerequisite is missing, report the attempted command and the missing
prerequisite. Finish with [Cleanup](../SKILL.md#cleanup) even after failure.
