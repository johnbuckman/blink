# blink render for Linux

`bin/blink render FILE... [options]` turns files into pictures, with the same options and
much the same look as on the Mac (`bin/blink --help`): 3D models (STL, 3MF, STEP, OBJ, also
as turntable videos), pictures, PDF, video frames, audio waveforms, GPX tracks on a map,
Markdown, email, text, CSV and Excel, Word, and PowerPoint/Excel/iWork files. It is a
static executable (any x86_64 Linux) and needs no display or GPU.

Keep `bin/` and `share/blink/` together: blink finds its lighting panoramas and fonts in
`../share/blink` next to the executable (or set `BLINK_RESOURCES`).

## What each kind of file needs

| Files | Needs |
|---|---|
| 3D models | nothing (`bin/blink-step` reads STEP; conversions cached in `~/.cache/com.decentespresso.blink/step`) |
| JPEG, PNG, GIF, BMP | nothing |
| HEIC, WebP, TIFF, AVIF; video; audio | `ffmpeg` and `ffprobe` |
| PDF | `pdftocairo` and `pdfinfo` (poppler-utils) |
| Markdown, email, text, CSV, .xlsx | Chromium (`chromium`, `chromium-browser` or `google-chrome`) |
| GPX | `curl` and the network (OpenStreetMap tiles, cached a week in `~/.cache/com.decentespresso.blink/tiles`) |
| .docx, .doc, .rtf | LibreOffice and Chromium |
| .pptx, .ppt, .xls, .numbers, .key, .pages | LibreOffice and poppler |
| AVIF, TIFF, GIF output; `--spin` videos | `ffmpeg` |

Programs are found on the PATH, or set `BLINK_FFMPEG`, `BLINK_FFPROBE`, `BLINK_PDFTOCAIRO`,
`BLINK_PDFINFO`, `BLINK_CHROMIUM`, `BLINK_CURL` or `BLINK_SOFFICE` to a program's path.

LibreOffice is also looked for in `../libreoffice/program/soffice` next to `bin/` and in
`/opt/libreoffice*`. On an old system (Ubuntu 16.04, glibc 2.23) LibreOffice 7.6 works and
needs no root: unpack its .deb files with `dpkg-deb -x` and move `opt/libreoffice7.6` to
`../libreoffice`. (LibreOffice 24 and later need glibc 2.27.)

## Fonts

`share/blink/fonts` holds Inter, standing in for the Mac's system font; monospaced text
uses DejaVu Sans Mono (the same width as SF Mono). Blink adds that folder, and
LibreOffice's own fonts, to what fontconfig finds (its cache is kept in
`~/.cache/com.decentespresso.blink/fontconfig`; the first run after adding fonts is slow).
Two optional fonts can go in the same folder:

- `NotoSansCJK-Regular.ttc` and `NotoSansCJK-Bold.ttc` (https://github.com/notofonts/noto-cjk,
  `Sans/OTC`): Chinese, Japanese and Korean text. Without them it shows as boxes.
- `NotoColorEmoji.ttf` (https://github.com/googlefonts/noto-emoji, `2D/fonts`): colour emoji
  in web pages, email and Markdown.

## How it looks next to the Mac

- The Fast, Shaded and Studio looks imitate the Mac's SceneKit looks with rays; Photo is the
  Mac's path tracer, run on the CPU (it stops adding samples after `--timeout` seconds).
- Text, tables, Markdown and email are HTML pages built like the Mac's views and drawn by
  headless Chromium at `--scale` (2 by default, like a Retina screen).
- GPX maps use OpenStreetMap (the Mac's command line uses Apple Maps), with the credit
  OpenStreetMap asks for in the corner.
- Word files are converted to HTML by LibreOffice and laid out like the Mac's text view;
  other Office files show their first page (or `--page`) as LibreOffice prints it, where
  the Mac shows a Quick Look thumbnail.

`BLINK_VERBOSE=1` prints how long each stage took; `BLINK_KEEP=1` keeps the scratch files
(pages, conversions) in the temporary folder and says where.

Built on a Mac with `tools/linux/build.sh` in the Blink source (see that script).
