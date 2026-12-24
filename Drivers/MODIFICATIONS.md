# Audiomeeter HAL driver modifications

SPDX-License-Identifier: GPL-3.0-only

Original implementation: BlackHole, Copyright (C) 2019 Existential Audio Inc.
Upstream: https://github.com/ExistentialAudio/BlackHole

Modified for Audiomeeter in 2026:

- Independently named stereo endpoints: Audiomeeter VAIO, AUX, B1 and B2, plus
  AUX2 and B3 for the app's expansion mode.
- VAIO/B1 and AUX/B2 full-duplex DAW transports with independent rings.
- Per-client application gain controls, safe client lifecycle and ring bounds.
- AUX2 and B3 are built with VM_ON_DEMAND: their device is unpublished by default
  and is added or removed at run time through a custom property on the plug-in
  object. The choice is kept in the host's storage.
- UID compatibility, separate plugin factory UUIDs and build/install scripts.

These are source-built derivatives, not official BlackHole binaries. BlackHole
names and trademarks identify provenance only; no logo or official installer is
included. Copyright notices and the upstream GPL notice are retained in
LICENSES/BlackHole-GPL-3.0.txt. The precise historical upstream checkout used
before this repository was created is not known; do not claim a verified original
commit or an endorsement by Existential Audio. The current complete modified
source is supplied with distribution source archives.
