# Kindle library in this fork

Open `http://YOUR-SERVER:5056/kindle` on the Kindle and sign in with a Shelfarr account. The page uses plain HTML, large download buttons, and no JavaScript. For regular users, it shows only acquired ebooks associated with requests from the signed-in account, newest first; books requested only by others or uploaded without a request are hidden. Administrators see all acquired ebooks, including books requested by other users and uploads without a request, and can download any of them. Admins also get links to the full Requests and Library pages and to each book's library management page, where existing cleanup controls live. These administrative links and broader Kindle access are not available to regular users. For books stored as folders, it selects a supported ebook file inside the folder instead of sending the ZIP used by the main Library page. It directly downloads `.azw`, `.azw3`, `.prc`, `.mobi`, and `.txt` files. For `.epub`, `.pdf`, `.fb2`, `.djvu`, `.docx`, `.rtf`, `.html`, and `.odt` files, it converts a temporary copy to MOBI with Calibre and sends that file. Conversion may take up to two minutes; the source and output are limited to 256 MiB each. The library original is unchanged. DRM-protected files cannot be converted. Kindle model and firmware determine which formats can actually be opened.

MOBI downloads (both converted and pre-existing) are named `Title-Author.mobi` using Shelfarr metadata, regardless of the original library filename. Missing authors are omitted. Unsafe filename characters are replaced and names are limited to 120 UTF-8 bytes. Original library filenames remain unchanged.

The Kindle catalog shows one recommended copy for each title and author. It prefers an existing MOBI file, then other Kindle files and rich ebook sources, with plain text and PDF lower in the order. The same title by a different author remains a separate entry. A book with no supported file remains visible without a download button.

For converted books, Shelfarr embeds the catalog cover in the MOBI when it can fetch a JPEG or PNG cover image. If the image cannot be fetched, Calibre uses any cover already embedded in the source ebook. Existing `.mobi` downloads are copied into a temporary file and, when their MOBI/EXTH metadata contains an `EBOK` CDEType marker, the marker is changed to `PDOC` to let the Kindle use the embedded cover. MOBI files without an editable marker are sent unchanged. Other direct Kindle-format downloads keep their existing file metadata and cover. Converted MOBIs use Calibre `--share-not-sync` so they are also marked as personal documents. This may cause these books to appear under **Personal documents** rather than **Books** and prevents Whispersync reading-position synchronization. The source library files are never modified.

## Publish your fork to GHCR

Push this branch to your fork's `main` branch. The [Publish fork images workflow](../.github/workflows/docker.yml) builds `linux/amd64` and `linux/arm64` images and publishes:

- `ghcr.io/OWNER/shelfarr:latest`
- `ghcr.io/OWNER/shelfarr-libation:latest`

It also publishes commit tags beginning `sha-`; pushing a `v*` Git tag publishes matching image tags. You can run it manually under **Actions → Publish fork images**. The workflow uses GitHub's built-in `GITHUB_TOKEN`; no personal access token is needed for the build. If the packages are private, your server needs a GitHub token with `read:packages` for `docker login ghcr.io`.

On the server, copy `docker-compose.example.yml` to `docker-compose.yml`, update its volume paths, and replace both `ghcr.io/pedro-revez-silva/...` image names with `ghcr.io/OWNER/...` (using your GitHub owner in lowercase). Then run `docker compose pull` and `docker compose up -d`. Keep the app's existing storage volume when upgrading so its database and secret remain available.
