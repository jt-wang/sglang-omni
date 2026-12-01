# Voxt: microphone after an update

This branch checks a report against Voxt 2.x. The beta updater replaces `/Applications/Voxt.app`
while Voxt is running. The running Voxt then fails to record with `microphone: permission_denied:
VoxtNew may not use the microphone`, although System Settings shows the microphone allowed.
Restarting Voxt fixes it.

The check runs on GitHub Actions macOS runners
([`.github/workflows/voxt-mic-after-update.yaml`](.github/workflows/voxt-mic-after-update.yaml),
[`repro/mac-mic-after-update.sh`](repro/mac-mic-after-update.sh)):

- Two versions of Voxt are built with a microphone probe (`Voxt/mic_probe.go`, `-tags micprobe`),
  which starts the helper as the app does and records whenever the script asks it to.
- Both versions are signed with one self-signed identity and the same designated requirement, as
  one team's releases are.
- The old version gets the microphone on the disposable runner (`repro/tcc-grant.sh`), and
  BlackHole provides the input.
- While the old version runs, its bundle is swapped exactly as the updater does it
  (`Voxt/third_party/mygo/updater.go`, `swapBundle`). The script records before and after the
  swap, then after a restart. Two controls run alongside: the same swap with the old bundle kept
  on disk, and no update at all.

Each run uploads its evidence (probe answers, `codesign` of the running processes and the bundle,
the TCC log) as an artifact.

`Voxt/` is upstream sglang-omni's Voxt at `a0c53e2` (Apache-2.0, see `LICENSE` and `Voxt/NOTICE`),
without its tests, fixtures, documents and release tooling.
