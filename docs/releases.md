# Releases and the beta channel

> [!WARNING]
> **Shelfarr 2.0 Beta is an early beta / test release, not a finished release.** It is
> under active development: expect bugs, rough edges and breaking changes between builds.
> Back up `/rails/storage` before every upgrade. If you want the stable release, stay on
> Shelfarr 1.x (`main` and `ghcr.io/pedro-revez-silva/shelfarr:latest`).

Shelfarr 1.x and Shelfarr 2.0 are released side by side, from different branches, to
different image packages and under different Git tags. Nothing published for one can
reach a server running the other.

| | Shelfarr 1.x | Shelfarr 2.0 |
|---|---|---|
| Branch | `main` | `v2` |
| Shelfarr image | `ghcr.io/pedro-revez-silva/shelfarr` | `ghcr.io/pedro-revez-silva/shelfarr-v2` |
| Audible companion image | `ghcr.io/pedro-revez-silva/shelfarr-libation` | `ghcr.io/pedro-revez-silva/shelfarr-v2-libation` |
| Git tags | `vYYYY.MM.DD.N` | `v2-YYYY.MM.DD.N-beta`, later `v2-YYYY.MM.DD.N` |
| GitHub release | marked latest | never marked latest |
| Update checks | GitHub's latest release | `v2-` tags only |

A server running `ghcr.io/pedro-revez-silva/shelfarr:latest` keeps receiving Shelfarr
1.x builds and is never moved to 2.0. Moving to 2.0 is a deliberate change of image name
(see [Moving from Shelfarr 1.x to 2.0](#moving-from-shelfarr-1x-to-20)).

The rest of this page describes Shelfarr 2.0. Its channel is decided by the source being
released, in `config/release_channel.yml` on `v2`:

```yaml
channel: beta
series: "2.0"
branch: v2
```

The release workflow reads that file at the commit it releases. A missing file, an
unknown key or channel, a malformed series, a series before 2.0, or a branch that is not
`v` followed by the series' major number (`v2` for 2.0) stops the workflow before
anything is built, tagged or published. The workflow also stops if the packages or
branch it was configured with differ from the ones the file names.

## What each channel publishes

| | Stable (`channel: stable`) | Beta (`channel: beta`) |
|---|---|---|
| Build number | `YYYY.MM.DD.N` | `YYYY.MM.DD.N-beta` |
| Git tag | `v2-YYYY.MM.DD.N` | `v2-YYYY.MM.DD.N-beta` |
| Shelfarr image tags (`shelfarr-v2`) | `YYYY.MM.DD.N` and `latest` | `YYYY.MM.DD.N-beta` and `beta` |
| Audible companion image tags (`shelfarr-v2-libation`) | `YYYY.MM.DD.N` and `latest` | `YYYY.MM.DD.N-beta` and `beta` |
| GitHub release | normal release, not marked latest | prerelease, not marked latest |
| Shown in Shelfarr as | Shelfarr 2.0 | Shelfarr 2.0 Beta |

Build numbers are shared by both 2.0 channels on one date, so a stable and a beta build
of the same day never get the same number. Shelfarr 1.x tags are not counted: the
`v2-` prefix keeps the two numberings apart. A beta build never moves `latest` on the
2.0 packages. No 2.0 release is ever marked as GitHub's latest release, so Shelfarr 1.x
servers, which ask GitHub for its latest release, are never offered one.

A 2.0 server checks for updates by listing `v2-` tags only and reading each tag's
release. A stable 2.0 server is offered stable 2.0 builds only; a beta 2.0 server is
offered the newest beta or stable 2.0 build. A Shelfarr 1.x release is never offered to a
2.0 server, however new it is. Release numbers for the Android app, its catalog and its
consumer API versions are unchanged and separate from these.

## Cutting a 2.0 release

GitHub runs scheduled workflows from the default branch only, so while `main` is the
default branch the weekly schedule releases Shelfarr 1.x. Shelfarr 2.0 releases are
started by hand, using the workflow from `v2`:

```sh
gh workflow run docker.yml --ref v2
```

or **Actions → Weekly Release → Run workflow**, with **Use workflow from** set to `v2`.
The run releases the newest commit on `v2` and skips the release when nothing changed
since the previous `v2-` tag.

## First publication of the 2.0 packages

GitHub creates a new container package as private, even for a public repository. Before
it promotes the paired images or creates a release, the workflow pulls both candidate
images from GHCR anonymously and stops if either one is not public:

1. Run the workflow from `v2`. The first run pushes the `candidate-<commit>` images,
   which creates `ghcr.io/pedro-revez-silva/shelfarr-v2` and
   `ghcr.io/pedro-revez-silva/shelfarr-v2-libation`, and then stops at
   **Verify both candidates are anonymously pullable**. Nothing is tagged `beta` or
   `latest` and no GitHub release or Git tag is created.
2. For each of the two packages, open its **Package settings** on GitHub, change its
   visibility to **Public**, and under **Manage Actions access** give this repository the
   **Write** role.
3. Re-run the workflow. It verifies both packages again, then promotes the images and
   publishes the release.

Later releases pass the check without any change. If a package is made private again,
the workflow stops at the same step before publishing anything.

## Moving from Shelfarr 1.x to 2.0

1. Back up first. Stop Shelfarr and copy its `/rails/storage` volume (the database and
   settings), and note the 1.x image tag you are running now. Shelfarr 2.0 adds database
   changes that Shelfarr 1.x cannot undo.
2. Change both image names in your Compose file: `ghcr.io/pedro-revez-silva/shelfarr`
   becomes `ghcr.io/pedro-revez-silva/shelfarr-v2`, and
   `ghcr.io/pedro-revez-silva/shelfarr-libation` becomes
   `ghcr.io/pedro-revez-silva/shelfarr-v2-libation`. The Compose example on `v2` already
   uses them.
3. Set `SHELFARR_VERSION=beta` (or a fixed `YYYY.MM.DD.N-beta` build) so that Shelfarr
   and its Audible companion move together, then `docker compose pull && docker compose up -d`.
4. Admin → Overview shows the release you are on and offers newer 2.0 builds.

Image tags are the build number without the Git tag's `v2-` prefix: release
`v2-2026.12.09.1-beta` is image tag `2026.12.09.1-beta`.

## Going back to Shelfarr 1.x

Changing the image back is not enough after 2.0 has run, because its database changes
stay. To roll back:

1. Stop Shelfarr.
2. Restore the `/rails/storage` backup you made before installing 2.0.
3. Set both images back to `ghcr.io/pedro-revez-silva/shelfarr` and
   `ghcr.io/pedro-revez-silva/shelfarr-libation`, with `SHELFARR_VERSION` set to the 1.x
   build you were running (or `latest`), and start Shelfarr again.

Anything changed while 2.0 was running (requests, reading places, settings) is lost with
the restore. Going from a 2.0 beta build back to an earlier 2.0 build works the same way:
restore the backup made before the newer build, then start the earlier one.

## Promoting 2.0 to stable

Promotion is a reviewed change to `config/release_channel.yml` on `v2`, setting
`channel: stable`, together with the Compose example's `${SHELFARR_VERSION:-beta}`
fallback becoming `${SHELFARR_VERSION:-latest}`. The next release run publishes
`v2-YYYY.MM.DD.N`, moves `latest` on `shelfarr-v2` and `shelfarr-v2-libation`, and
creates a normal GitHub release that is still not marked latest, so Shelfarr 1.x
servers are not moved. Changing it back to `beta` returns later releases to the beta
channel without touching what was already published.
