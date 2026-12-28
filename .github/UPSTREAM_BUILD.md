# Building upstream releases on one Mac

The scheduled workflow resolves the latest stable qBittorrent tag. A manual
run can select another stable tag. Both the checkout and the macOS workflow
(.github/workflows/ci_macos.yaml) use the same resolved upstream commit.

## What follows upstream

On Linux, prepare_upstream.rb adapts the upstream ci job and serial_build.rb
expands its matrix, applying exclusions before inclusions. The generator emits
one composite action that calls the adapted build once per variant, on a
single hosted Mac using the upstream runner label. No release versions or
variant counts are pinned. The source version is checked before compilation.

The generator keeps upstream dependency choices, setup actions, build commands,
tests, deployment, packaging and upload action versions. It replaces the ad hoc
codesign command with notarize.sh and retains the surrounding bundle checks.
The signing script retains and signs the SQLite driver and removes the other
SQL plugins. Only the packaging step gets Apple credentials in its environment. The script
signs, notarizes, staples and validates the app before upstream creates the DMG.

The release wrapper owns checkout, serial scheduling, the six-hour job budget,
isolated install paths, signing and checkpoint names. Between variants it
resets the disposable checkout, Boost, libtorrent and a private CMake prefix.
Each variant gets its own generated action. Nested action inputs such as the
Qt version are resolved from that variant before upload, so post-job cleanup
can read them after the caller's matrix input leaves scope. Matching Qt and
compiler-cache setups can be shared. Every variant gets
a clean build directory. Its upload requires successful notarization and
a nonempty DMG with the expected GUI or nox name.

## Recovery and publication

An incomplete Mac job can be retried eight times, waiting 1, 2, 4, 8, 16, 32,
60 and 60 minutes. Explicit workflow cancellations, newer runs and failures
confined to discovery or publication do not trigger automatic retries.
The generated actions are retained for seven days.

Each variant uploads a separate checkpoint. A retry can reuse that run's
completed uploads. Daily runs can also resume from the most recent 30 matching
master runs of the release workflow. Cross-run reuse requires the same repo,
release-tooling commit, upstream tag, source commit and full matrix row.
Forced rebuilds only resume within their own run. Pull requests cannot supply
release checkpoints. An interrupted variant restarts from its beginning.

The Linux publish job requires every planned variant. It verifies the GitHub
archive digest and the single expected DMG in each archive before preparing
public filenames. The usual names are qbittorrent-VERSION_notarized.dmg,
_lt20_notarized.dmg and _lt21_notarized.dmg, with a qbittorrent-nox prefix
for headless builds. Additional Qt versions, patch variants and otherwise
ambiguous matrix entries get distinguishing suffixes.

## Compatibility and validation

Structural upstream changes such as a different job or matrix schema,
a dynamic runner expression, new checkout requirements or a redesign of
signing and packaging may require an adapter update. The workflow stops on
unsupported layouts to avoid publishing an incomplete or unsigned release.

Run the tests with ruby .github/tests/prepare_upstream_test.rb,
python3 .github/tests/prepare_release_assets_test.py and
python3 .github/tests/checkpoints_test.py. GitHub validation also exercises
two sequential dummy builds, including a real Qt setup and its cleanup,
and verifies both uploads without Apple secrets.
Fixtures are test inputs only. Production always reads the selected release.
