# Kindle library in this fork

Open `http://YOUR-SERVER:5056/kindle` on the Kindle and sign in with a Shelfarr account. The page uses plain HTML, large download buttons, and no JavaScript. It directly downloads locally acquired `.azw`, `.azw3`, `.prc`, `.mobi`, and `.txt` ebooks. For `.epub`, `.pdf`, `.fb2`, `.djvu`, `.docx`, `.rtf`, `.html`, and `.odt` ebooks, it converts a temporary copy to MOBI with Calibre and sends that file. Conversion may take up to two minutes; the source and output are limited to 256 MiB each. The library original is unchanged. DRM-protected files cannot be converted. Directory-backed books are not converted. Kindle model and firmware determine which formats can actually be opened.

The Kindle catalog shows one recommended copy for each title and author. It prefers an existing MOBI file, then other Kindle files and rich ebook sources, with plain text and PDF lower in the order. The same title by a different author remains a separate entry.

## Publish your fork to GHCR

Push this branch to your fork's `main` branch. The [Publish fork images workflow](../.github/workflows/docker.yml) builds `linux/amd64` and `linux/arm64` images and publishes:

- `ghcr.io/OWNER/shelfarr:latest`
- `ghcr.io/OWNER/shelfarr-libation:latest`

It also publishes commit tags beginning `sha-`; pushing a `v*` Git tag publishes matching image tags. You can run it manually under **Actions → Publish fork images**. The workflow uses GitHub's built-in `GITHUB_TOKEN`; no personal access token is needed for the build. If the packages are private, your server needs a GitHub token with `read:packages` for `docker login ghcr.io`.

On the server, copy `docker-compose.example.yml` to `docker-compose.yml`, update its volume paths, and replace both `ghcr.io/pedro-revez-silva/...` image names with `ghcr.io/OWNER/...` (using your GitHub owner in lowercase). Then run `docker compose pull` and `docker compose up -d`. Keep the app's existing storage volume when upgrading so its database and secret remain available.
