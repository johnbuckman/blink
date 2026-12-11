# blink render for Linux

`bin/blink render FILE... [options]` turns 3D models (STL, 3MF, STEP, OBJ) into pictures and
turntable videos, with the same options as on the Mac (`bin/blink --help`). It runs on the
CPU (no GPU or display needed) and is a static executable: it runs on any x86_64 Linux.

- Keep `bin/` and `share/blink/` together: blink finds its lighting panoramas and font in
  `../share/blink` next to the executable (or set `BLINK_RESOURCES`).
- `bin/blink-step` reads STEP files (OpenCASCADE). Converted models are cached in
  `~/.cache/com.decentespresso.blink/step`.
- JPG, PNG and BMP are written directly; AVIF, TIFF, GIF and `--spin` videos need `ffmpeg`
  on the PATH (or `BLINK_FFMPEG`).
- The Fast, Shaded and Studio looks imitate the Mac's SceneKit looks with rays; Photo is the
  Mac's path tracer, run on the CPU (it stops adding samples after `--timeout` seconds).

Built on a Mac with `tools/linux/build.sh` in the Blink source (see that script).
