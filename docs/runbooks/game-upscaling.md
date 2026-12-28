---
type: Troubleshooting
title: Override GE-Proton upscaling for one game
description: Confirm or disable the FSR upgrade without changing every game.
when: Read when a game regresses after an upscaler change.
resource: modules/aspects/gaming.nix
tags: [gaming, proton, alpha]
---

# Override GE-Proton upscaling for one game

To disable the upgrade for one Steam game, set its launch options to
`PROTON_FSR4_UPGRADE=0 %command%`. For a Heroic game, add `PROTON_FSR4_UPGRADE`
with the value `0` to that game's environment settings. To diagnose, temporarily
set `PROTON_FSR4_INDICATOR=1` for the game, and remove the setting after you
check the active upscaler. After you activate a changed launcher package,
restart the launcher.
