---
type: Architecture Concept
title: ActivityWatch privacy boundaries
description: How to keep work browsing and local activity data private.
when: Read before changing browser extension enrollment or ActivityWatch access.
resource: modules/aspects/activity-tracking.nix
tags: [privacy, activitywatch, firefox]
---

# ActivityWatch privacy boundaries

Install `aw-watcher-web` only in the [personal Firefox profile](../../modules/aspects/gui/browser.nix).
Firefox profiles on the same host share a bucket ID. Enrolling a work profile
through a global policy would mix the two histories irreversibly.

Keep window titles and idle events on the local machine. When changing
[phone imports](../../modules/aspects/activity-tracking.nix), limit tailnet
access to the import endpoint.
