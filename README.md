# Blink

A tiny macOS file viewer that opens instantly. One window per file, zoom in / out / fit / actual size, and an "Edit in …" button that hands the file to the app you edit it in.

It's built for **annotating pictures and video stills for AI models to read**. Crop, then point at things with labelled arrows and boxes, on a picture or on a paused video frame. Each saved image carries a plain-words note in its metadata (EXIF, TIFF, IPTC and PNG description fields), saying what was marked, where each mark points, and exactly which file (and which video frame and timecode) it came from.

| Opens | How |
|---|---|
| jpg, png, tiff, avif, heic, gif, webp | ImageIO. Animated GIF / AVIF / APNG / HEICS play with their own frame timing; multi-page TIFFs show every page. |
| pdf | PDFKit, continuous scroll |
| csv / tsv | Grid with a header row and row numbers; quoted fields, `,` `;` or tab detected |
| eml / emlx | Headers, HTML or text body, inline images, attachments (click to open). Remote images are blocked until you click "Load Remote Images"; page scripts never run. |
| xlsx | Cell values in a grid with Excel's column letters and row numbers, one tab per sheet (read directly, no Excel needed) |
| rtf, doc, docx | AppKit's own importers: fonts, styles, tables and pictures on a white page |
| xls, pptx, numbers, pages, key | Apple's Quick Look renderer |
| gpx | Track, waypoints, distance, climb and time on OpenStreetMap tiles, or OpenTopoMap (contours, hillshade). Files with no extension are recognised by content. |
| mp4, mov, m4v | AVKit player. Anything a minute or longer reopens where you left off. |
| m4a, mp3, wav, aac, aiff, flac, caf, m4b, ogg, opus, mp2, ac3, eac3, amr, au, w64 | A waveform with a moving playhead. It opens showing the whole sound; ⌘+ / ⌘− zoom in and out around the playhead (⌘0 all of it, ⌘1 10 s), and zoomed in it scrolls as it plays (swipe to scroll when paused): click to jump, Space plays and pauses, ← → step when paused. Paused, drag across it to select a stretch and type a comment; ⌘K saves that stretch as an .m4a clip with the comment and its exact source (path, times, sample numbers) in its metadata, then plays on. (wma, dts and mka need codecs macOS doesn't have.) |
| md | Two columns: source on the left, GitHub-flavoured rendering (cmark-gfm) on the right. They scroll together and refresh when the file changes. |
| txt, tcl, adp, js and anything else | Plain text |

Keys: ⌘+ / ⌘= zoom in, ⌘− zoom out, ⌘0 fit, ⌘1 actual size, ⌘E edit, ⌘K crop, ⇧⌘A arrows, ⇧⌘B boxes, ⌘S save with arrows, ⌘Z undo, ⇧⌘P Preview, ⇧⌘R show in Finder (hold ⌘ to see the shortcuts on the buttons), ⌘Q close all windows (Blink keeps running in the menu bar; quit it from the menu-bar icon).

## Crop and arrows (pictures)

* **Crop:** drag on a picture to draw a rectangle. Drag its handles to resize it, drag inside it to move it, and press Esc to clear it. **Crop** (⌘K) saves just that part as `name-crop-1.avif` (then `-crop-2` …) next to the original, and opens it. Crops are always AVIF, whatever the original's format.
* **Arrows:** turn on **Arrow** (⇧⌘A), then drag to draw an arrow. It curves gently outwards and is slightly see-through. Its colour is picked to stand out from what's under it, and differs from the other arrows' colours. Type straight away to label it: the label is written along the arrow and follows its curve, in black or white with a halo in the arrow's colour. A long label gets smaller, down to a readable minimum, and then wraps onto more lines. Return finishes the label, and ⌘Z takes arrows and labels back off. **Save** (⌘S) writes `name-arrows-1.jpg`, and a crop includes any arrows.
* **Boxes:** turn on **Box** (⇧⌘B), then drag to draw a box. It works like an arrow (its own colour, see-through, ⌘Z), but its label goes over its top edge. Drag a corner to resize it, or its edge to move it.
* **Preview** (pictures and PDFs) hands the file to Preview, for anything Blink doesn't do.
* **3D models (STL, 3MF, STEP, OBJ):** drag to turn the model, scroll or pinch to zoom, Fit (⌘0) to go back to the opening view. Shows its size in mm. Binary and ASCII STL; 3MF from any slicer or CAD program, including Bambu Studio and PrusaSlicer files with several objects; STEP, turned into triangles by a small helper built from [OpenCASCADE](https://dev.opencascade.org) (`Contents/Helpers/blink-step`, about 1 to 3 s for a typical part, then cached in `~/Library/Caches/com.decentespresso.blink/step`, so it opens instantly next time). Nothing else needs installing; a build made without OpenCASCADE uses [FreeCAD](https://www.freecad.org) instead, if it is installed. OBJ (Wavefront) files open too, in their own colours: each material's colour and picture from the `.mtl` file (Kd and map_Kd, found next to the OBJ), the colours scanners store on each point, and smooth shading where the file gives normals. That's the **From the file** finish, chosen when a file has colours; the other finishes still work. Models only a unit or so across are measured as if the unit were a mm. STEP files from Fusion 360 and SolidWorks, and most OBJ files, are drawn with Y up and are turned upright (OBJ from OpenSCAD, slicers and CAD tools is read as Z up); **Options ▸ Y is up** switches any file. The controls at the bottom right pick:
  * **How it's lit:** **Fast** (plain shading), **Shaded** (soft shadow on the floor, ambient occlusion), **Studio** (three lights, crisper shadows) or **Photo**: ray traced on the GPU (Metal ray tracing, Apple silicon), with real soft shadows, light bouncing between surfaces and reflections. Photo sharpens over a second or two each time the model stops moving, and smooths away leftover grain as it goes. All the lit looks are lit by real photographed places (Poly Haven panoramas, CC0: see [CREDITS](Resources/CREDITS.md)).
  * **What it's made of:** grey, clay, white plastic, rubber, metal, anodised (in any colour), glass, resin (a translucent, SLA-print look) or any colour. Glass bends the light and resin glows with light passing through it in Photo; the other looks show them see-through.
  * **The backdrop:** dark, or light (a pale studio floor that fades away with no horizon line).
  * **Options:**
    * **View:** three-quarter, front, back, left, right or top, and **Flat (orthographic)** for a view without perspective, as in a drawing.
    * **Lighting:** Studio, Window (a loft with big windows), Overcast (soft open sky) or Sunset (low, warm sun, long shadows).
    * **Section:** cut the model in half across X, Y or Z to see inside. In Photo the cut faces show red.
    * **Edge lines:** thin lines on sharp edges, like a technical drawing (not in Photo).
    * **Glossy floor:** a soft reflection of the model in the floor.
    * **Depth of field (Photo):** sharp on the model, softly blurred in front and behind.
* **QuickTime** (videos) pauses Blink and hands the video to QuickTime Player. Videos open filling half the screen.
* **Changing arrows:** click an arrow to select it: handles appear on both ends. Drag an end anywhere, even past the edge of the picture, for an arrow that comes in from outside. Drag the arrow's body to move it whole. Typing edits the selected arrow's label, and Delete on an empty label removes the arrow.
* **Editable later:** a saved file remembers how it was made: the original's path, the part kept and each arrow, stored in an extended attribute. Reopen it while the original is still there, and the arrows and labels can be changed again; Save then updates that same file.
* **Video keys:** Space always plays and pauses, even while marking up. When paused, ← and → step 1 s, with ⇧ 0.1 s and with ⌥ 10 s; an unmarked still follows along.
* **Videos:** pausing puts up the current frame with Arrow chosen (Box and Crop work too), with the player controls hidden. Save writes the marked still next to the video (`clip-1m05.2s-arrows-1.jpg`), recording exactly which frame it is (time, frame number, frame rate and timecode), then puts the tools down and carries on playing.
* **After saving:** the new file's full path is copied to the clipboard, ready to paste into a chat or a terminal.
* **For AI readers:** every saved file says in plain words what was done, including the original's full path so the two can be compared. For example: "Made in Blink from the original picture /Users/me/Pictures/harbour-sunset.jpg (3000x2000 px): cropped to 1720x1265 px, taken from x 34, y 307 of the original. Arrow 1 (green) starts at (202, 126) and points at (783, 986), with the label "the boat" written along it." This text goes in the EXIF UserComment, TIFF ImageDescription, IPTC Caption and PNG Description fields.

## blink render: any file to a picture

`build.sh` also installs a `blink` command. `blink render` turns anything Blink can show into a picture, using the same viewers as its windows. That covers images, PDF pages, video frames, audio waveforms, STL models, GPX tracks on a map, Markdown, email, Word, Excel/CSV, text, and Office/iWork files (via Quick Look). It runs as its own short-lived process, so it never opens a window or takes focus.

```
blink render FILE... [-o OUT | -d DIR] [-w PX] [-h PX] [-f png|jpg|heic|avif|tiff|gif|bmp] [-q 0-1]
             [--scale 2] [--page N] [--time SECONDS] [--timeout 20]
             [--look fast|shaded|studio|photo] [--material M] [--backdrop dark|light] [--edges]
             [--lighting L] [--view V] [--ortho] [--views] [--dimensions] [--section x|y|z]
             [--transparent] [--floor glossy] [--dof] [--samples N] [--denoise on|off]
             [--spin [--seconds 6] [--fps 30]]

blink render part.stl --look photo --material clay --backdrop light -w 2000
blink render part.stl --spin --look studio -o part.mp4
blink render part.stl --views --look studio --backdrop light -w 2400
blink render part.stl --look photo --transparent --dimensions -o part.png
blink render report.pdf --page 3 -w 1200 -f jpg
blink render clip.mov --time 12.5 -o frame.png
blink render *.md -d previews -w 1000
```

* **Size:** pictures, video frames and PDF pages keep their shape: give one side, or both for the largest size that fits inside. Other files fill width × height (4:3 if only one side is given). The default is 1600 wide.
* **Output:** without `-o`, `FILE.ext` becomes `FILE.ext.png`, so the original is never overwritten. It prints each picture's path, and exits 1 if any file failed.
* **Other options:** `--page` picks a PDF page, `--time` a video frame (default: a tenth of the way in), and `--scale` how big text is drawn (2 = Retina).
* **3D models (STL, 3MF, STEP, OBJ):** `--up y|z` sets which axis is up; `--look fast|shaded|studio|photo`, `--material grey|clay|plastic|rubber|metal|anodised|glass|resin|#RRGGBB|file` (`file`: an OBJ's own colours and pictures, the default when it has them) (`--colour #RRGGBB` tints anodised), `--backdrop dark|light`, `--lighting studio|window|overcast|sunset`, `--view iso|front|back|left|right|top`, `--ortho`, `--section x|y|z`, `--floor glossy`, `--dof` (Photo), `--edges`, and `--samples N` for Photo (default 384) with `--denoise off` to see the raw grain.
  * `--views` makes a sheet of front, top, right (flat) and three-quarter views, each with its dimension lines, under the overall size.
  * `--dimensions` draws width, depth and height on the picture.
  * `--transparent` leaves just the model and its soft shadow on transparency (png, tiff, heic or avif), ready to drop onto a web page or slide. `--spin` makes a turntable video instead, the model turning once: mp4 (default), mov or gif, with `--seconds` (default 6) and `--fps` (default 30). For example `blink render part.stl --spin --look photo --material metal -o part.mp4`.
* `blink FILE` with no `render` just opens the files in Blink.

## Edit in …

The titlebar's Edit button (⌘E) opens the file in its editing app. The button is hidden when that app isn't installed. To change an app, edit the table in `Sources/Blink/Editor.swift`.

| Files | Edit in |
|---|---|
| Pictures | Photoshop |
| mp4, mov, m4v | Final Cut Pro |
| m4a, mp3, wav, aiff, flac | Audition |
| xlsx, xls, csv, tsv | Excel |
| rtf, doc, docx | Word |
| pptx · numbers · pages · key | PowerPoint · Numbers · Pages · Keynote |
| pdf | Illustrator |
| gpx | MapOut |
| md | MacDown |
| eml, txt, tcl, adp, js and other text | Sublime Text |

## Why it's fast

* AppKit with no nib, no NSDocument, no state restoration.
* The executable links only AppKit and ImageIO (and reads xlsx itself). PDFKit, WebKit, MapKit, AVKit and Quick Look live in `libBlinkViewers.dylib`, loaded the first time one of those files opens.
* It stays running. With no windows open it leaves the Dock and waits as a menu-bar icon (Open…, the last 20 files opened grouped by day, Open at Login, Quit), so later files open in ~0.2 s instead of a cold launch.

Measured on an M4 MacBook Air, macOS 26 (time from `open` to the window on screen):

| | Blink | Preview |
|---|---|---|
| Cold launch, jpg | ~0.6 s | ~1.0 s |
| Cold launch, pdf | ~0.6 s | ~1.2 s |
| Already running, jpg | ~0.23 s | ~0.64 s |

(A do-nothing AppKit app takes ~0.5 s through the same path, so cold launch is close to the floor.) `BLINK_TIMING=1` prints launch milestones to stderr.

## Build

```bash
tools/build-occt.sh                          # once: fetch and build OpenCASCADE 7.9 (static, ~15 min) for STEP
./build.sh                                   # build, sign (first Developer ID in the keychain), install
NOTARIZE=1 BLINK_NOTARY_PROFILE=<profile> ./build.sh   # also notarize + staple
swift tools/set-defaults.swift /Applications/Blink.app   # make Blink the default viewer
```

The STEP reader is `tools/blink-step.cpp`, linked statically against OpenCASCADE (LGPL-2.1 with the Open CASCADE exception). Its source and `tools/build-occt.sh` are here, so it can be rebuilt against any OpenCASCADE version.

Map tiles © OpenStreetMap contributors; topo style © OpenTopoMap (CC-BY-SA). Tiles are cached in `~/Library/Caches/Blink/Tiles`. Requests identify Blink in their User-Agent, per the OSM tile policy.

## License

GPL-3.0
