# Silverline

Silverline is an on-device iPhone camera and virtual film darkroom built in Swift 6, SwiftUI, AVFoundation, Core Image and Metal. It targets iOS 18.2 and later. This personal project was inspired by [AaronFilm](https://apps.apple.com/us/app/aaronfilm/id6834455803). See the [project page with photographs](https://jiming-chen.github.io/projects/silverline/).

## Run on iPhone

1. Open `FilmCamera.xcodeproj` in Xcode and select the **Silverline** scheme.
2. For a physical iPhone, select a development team under **Signing & Capabilities** and set a unique bundle identifier if needed.
3. Run the app and grant camera access. Tap an optical zoom stop or pinch the finder. The app switches physical rear lenses at the device-reported optical thresholds. Between stops, it saves the original sensor capture and records a central crop for development. Use the flip-camera button for selfies, which are Bayer RAW on iPhone 17 Pro (3420×4560) and mirrored like the finder, or either volume button to trigger the shutter while the camera is ready. Tap the subject to meter for it when a bright light is in frame. The camera prefers Bayer RAW and asks before using an available fallback.
4. Open **Light table**, tap the frame, choose a **Film stock**, and tap **Develop frame**. To try another stock on the same original, choose it and tap **Redevelop**. Use **Select frames** in the light-table menu to develop a group with one stock. Open **Development settings** to choose literal or equivalent sampling.
5. If a scan is too dark or flat, open **Scan adjustments**, adjust **Brightness** or **Contrast**, and redevelop the same capture. **Balance indoor exposure** applies a bounded correction based on center-frame luminance.
6. Tap **Save to Photos** on a developed frame to add the positive scan to Photos. Saved developments are marked in the Light Table until a newer development is completed. Each development is saved and shared under its own filename and carries its own image ID, so services such as Google Photos can tell developments of one photo apart; developments made before this was added get the filename only. The capture date is unchanged. Use **Check previous Photos saves** in the Light Table menu to match existing Photos originals to current developments. To remove a frame and its originals and scans from Silverline, tap **Delete frame** or long-press a tile.
7. Turn a photo or video 90° with the rotate buttons on the frame, from a tile's context menu, or for several frames with **Select frames**. This edits the orientation of the original, the preview and every developed file, without developing or encoding again; image data isn't changed. A frame whose files are in Google Drive is downloaded first, and rotated files are backed up again. Frames can't be rotated while they are queued or developing.
8. Tap a photo to view it full-screen. Pinch or double-tap to zoom, and pan to explore. Select **Inspect** in the full-screen positive to locate a grain microscope sample, or use the **Microscope** button to start in the center.

A simulator cannot test Bayer capture. Use **Add test frame** from the camera fallback screen or the light-table menu. The synthetic scene contains a 21-step wedge, white and colored emitters, and a slanted edge.

## Run on a Mac

The same app builds for Apple silicon Macs with Mac Catalyst and opens on the Light Table, without the camera. Sign in to the same Google account and the frames from your iPhone appear, download when you open or develop them, and upload again once developed. DNGs can also be imported directly, and **Save a copy** or **Save copies** writes developed files to a folder.

```sh
DEVELOPMENT_TEAM=<team id> SILVERLINE_BUNDLE_ID=<the iPhone app's bundle ID> Tools/mac/install.sh
```

This installs `/Applications/Silverline.app`. With a free Apple account the signature lasts 7 days; run it again to renew it. The library stays in the app's container.

## What the engine does

The decoder uses Apple's system RAW demosaic and camera color calibration. It retains the decoder’s per-image color and luminance noise reduction defaults, while disabling sharpening, gamut mapping, and local tone mapping and renders extended linear sRGB using the DNG's as-shot white balance. The 3:2 frame defaults to Large (up to 12 MP) when device memory allows, or Fine (up to 6 MP) on smaller-memory devices. **Development settings → Scan size** also offers Standard (up to 3 MP). On supported iPhones choose ProRAW in the capture-format menu for up to 48 MP DNGs in auto exposure. The actual captured resolution is reported because iOS may choose a lower resolution based on the scene. The default 3:2 Full scan is up to 43.35 MP, using bounded overlapping GPU strips; a paused Full run restarts from the beginning. ProRAW is a computational, demosaiced input. Its reversible tone mapping and sharpening are disabled. Its RAW noise reduction defaults are retained. Scan adjustments → RAW noise reduction uses a single slider from off, through the decoder’s automatic strengths at its midpoint, to maximum chromatic and luminance reduction before film rendering. The same slider controls Core Image noise reduction for Bayer video frames before stabilization and film rendering. The DNG baseline exposure is retained to normalize scene values, and automatic scene balance meters the same midtone target as Bayer RAW. Resolution is capped by the source size. Processed HEIC is inverse-transfer linearized for the simulation and stays labeled as a processed input. The reported clipping proxy counts linear RGB values at or above 1. It measures scene highlights and can include unclipped values. Reports also count out-of-gamut and nonfinite pixels separately.

The Metal pipeline reconstructs a nonnegative surrogate spectrum at 16 evenly spaced wavelengths from 380 to 720 nm. The basis reproduces linear sRGB's CIE XYZ values under the tabulated observer. An RGB camera can admit multiple spectra with the same color. The reconstructed spectrum is one plausible representative. Stock-specific spectral sensitivity, dye absorption and base density are used where manufacturer data are available. See [film stock profiles](Film-Stock-Profiles.md).

Wavelength-dependent emulsion scattering and a separable base return model apply Fresnel reflection and round-trip attenuation. A yellow-filter term absorbs short wavelengths ahead of the red and green emulsion layers. Red, green and blue emulsion systems each contain faster, larger and slower, smaller crystals. Argent and Reportage use two panchromatic silver populations. Activation uses a thresholded Poisson probability and long virtual shutter times use a stock-dependent reciprocity loss.

Crystal positions deposit mass across a 2×2 subcell grid. Cloud footprints depend on crystal area and physical scale, and collection crosses cell boundaries. A broader inhibitor kernel uses neighboring and interlayer exposure to model local development inhibition. Crowded clouds saturate with an additional exhaustion term. The scanner integrates dye absorption and clear-base transmission across the same 16 wavelengths, then applies a fixed stock-specific print curve. The positive scan calibrates color separation from the modeled response around neutral gray. The negative retains the spectral dye crossover.

Literal evaluates the full stock population. Equivalent uses at most 64 crystals per cell and scales the stochastic residual. The microscope can show fast or slow populations along with their size and activation. The cloud model is coarse subcell integration, and the dye and inhibitor coefficients are original approximations.

A captured frame stores the original and a stock snapshot in Application Support. An interrupted run returns as paused. Exposure and dye checkpoints are stored atomically at stage boundaries. Finished scan files use 8-bit sRGB. Reports include settings, seed, stage timing, thermal states and error information, with no location field or image attachment. Originals remain available separately. Capture and development run locally.

## Metering and multiple exposure

- **Matrix** weighs the frame and checks bright regions and saturated colors for highlight headroom. **Center-weighted** emphasizes the central circle. **Spot** meters near the point you tap and displays estimated preview luma.
- Tap the lock or hold the viewfinder to toggle exposure lock. You can recompose with the locked exposure.
- On supported Bayer RAW lenses, choose **HDR** in auto exposure. One shutter press saves a single Light Table frame with three original DNGs. Development aligns the shorter and longer exposures to the middle exposure, normalizes them in linear light, rejects inconsistent measurements caused by motion, and compresses the recovered highlights into the range the film can print. All three DNGs are available to export.
- In the Light Table menu, choose **Select frames**, select two original photos with the same orientation, and tap **Multiple exposure**. By default each shot contributes half its scene-linear exposure. **Create frame** copies both sources into a single frame you can develop with any stock.

## Bayer video

Switch the capture control to **Video** and tap the red button to record. Silverline reads the sensor's 12-bit Bayer frames directly (4224×3024 on iPhone 17 Pro), averages each 2×2 quad into one RGB pixel, and records 2112×1188 at 24 fps as 10-bit log HEVC at about 60 Mb/s (the log encoding spans 16 stops; sensor dynamic range has not been measured), with sound when microphone access is allowed. The selfie camera records the same way, as upright 1188×2112 frames that are mirrored when developed. The viewfinder shows the same frames with boosted color and contrast rather than the flat log image; the film stock is applied when you develop. In auto exposure the shutter is no slower than 1/48 s, to limit motion blur that stabilizing can't remove. It lengthens toward 1/24 s only when the scene would need more than ISO 3200. Exposure and white balance stay locked for the take. You can zoom while recording by pinching or using the zoom stops. The take stays on the lens it started with, so it can't zoom out past that lens, and zooming in crops the picture. The full frame is still recorded; the zoom is saved in `video.json` and applied when you develop. The saved intermediate is binned, chroma-subsampled log video, with sensor calibration saved beside it as `video.json`: the black and white levels, the camera-to-XYZ matrix, the gain and the rotation. Recording stops after 10 minutes or when storage runs low, and it won't start with less than 1.5 GB free.

A recording develops later through the same film engine, at Equivalent quality with a 1920-pixel long side. Decoding, emulsion development and HEVC writing overlap, with up to three independent frames in development on higher-memory devices. Frames enter the writer in their original order. Each frame gets fresh grain, and the automatic exposure balance measured on the first frame applies to the whole clip. **Stabilize video** is enabled by default in the Light Table to smooth camera shake using image registration and, for new captures, synchronized gyroscope readings. The gyroscope sets the camera's rotation, and each frame is warped in perspective, so the edges hold as steady as the center. The warp also undoes the turn between the sensor's first row and its last. That readout time, and how far frames trail the gyroscope, are measured in each take and reported with the development. The trail starts from half the shutter time less about 4.5 ms, so in bright light frames lead the gyroscope instead. The image adds only a steadied shift for what the gyroscope can't see, so a subject moving close to the lens doesn't drag the picture. The camera path is smoothed over about a second wherever the crop leaves room, which steadies walking sway and lets a phone held still come to rest; steady takes are cropped by at most 1.13×, shaky ones by up to 1.21×. The analysis uses one centered crop for the whole take and preserves clip timing. Older recordings use image registration alone. **Preview first frame** develops only the first frame, so you can judge the look without waiting for the whole clip. The preview updates when you change the stock or adjustments. It matches the film's first frame, except that it leaves out stabilization and its crop, which need every frame. The output is `film.mov` (HEVC with the original sound) plus scan and negative images of the first frame.

The packed layout was measured from real frames. The packing is MIPI-style: in each 3 bytes, the high bytes of two samples are followed by a byte holding their low nibbles. The decoder uses the buffer’s camera-to-XYZ matrix and GainFactor; the as-shot white balance factors are retained as metadata. ProRes RAW itself cannot be recorded to internal storage.

## Storage and Photos

Redeveloping a frame replaces its previous development. Silverline keeps only the latest finished development, plus one in progress so it can resume.

Use **Free up space** in the Light Table menu to remove files that are backed up to Google Drive. Silverline compares each file with its Drive checksum first, and nothing changes in Drive.

- **Developments:** a removed development keeps a thumbnail, its stock and its settings. Download the full files from the frame, or redevelop.
- **Originals:** Bayer DNG, ProRAW, imported DNG and HEIC originals can be removed on their own. Download the original from the frame to develop it again.
- **Frames with several files:** for HDR brackets, multiple exposures and Bayer videos, use **Remove download** instead.
- **Photos:** saving developments or originals to Photos makes personal copies. It has no effect on backups or on what can be removed.
- **Importing:** **Import RAW from Photos** adds RAW photos as new frames. A photo saved from a Silverline original that is no longer on the iPhone returns to its own frame.

## Google Drive backup

Open the Light Table menu and select **Google Drive backup**, then **Sign in with Google**. Silverline asks only for the `drive.file` scope, so it can see the files it creates and nothing else in your Drive. From then on the Light Table stays backed up on its own: new and changed frames upload on their own, up to 40 at a time. Files over 5 MB go through a background URL session, so iOS keeps sending them when the app leaves the screen, the iPhone locks, or iOS closes the app, then wakes Silverline to record those frames and queue more. Swiping the app closed in the app switcher stops them until it is opened again. iOS also gets a background task to continue overnight on Wi-Fi and power. An interrupted file continues from the last byte Drive received, and dropped connections and rate limits are retried. The Google Drive screen keeps the iPhone awake while frames upload. Cellular uploads are off by default. Each tile shows its status (backed up, waiting, uploading, failed, or in Drive only), and a status line under the Light Table title summarizes the library.

The first backup creates a **Silverline Backups** folder. Each file of a frame (original, sidecars, latest development) is stored once under its SHA-256, so a redeveloped frame uploads only the files that changed and unchanged frames are skipped. Microscope buffers (`exposure.bin`, `dye.bin`) are regenerated by redeveloping and are not uploaded. Drive's own checksum must match before a frame's version record is written, so an interrupted or corrupted upload never appears as a backup. File hashes are cached by size and modification date, so a sync pass rereads only files that changed. After a reinstall, a frame whose record and file sizes match its Drive version is accepted without rereading its files.

**Remove download** (on a backed-up tile's context menu, or for selected frames) keeps only the frame record and a thumbnail, about 160 KB. The frame stays in the Light Table and downloads, verified, when you open it. Frames that are in Drive but not on this iPhone, for example after reinstalling, appear the same way. Deleting is never synced on its own: deleting a backed-up frame offers **Delete everywhere**, which removes it and its Drive versions, or **Remove download only**. **Optimize iPhone Storage**, off by default, removes downloads of the least recently opened backed-up frames when free space drops below 5 GB, skipping frames opened in the last three days and frames marked **Keep on iPhone**. Drive keeps only the current version of each frame: once a redeveloped frame's new version is uploaded and verified, its older version records are deleted. After each sync pass Silverline deletes Drive files that no version refers to once they are a week old, since a newer one may belong to a frame another device is still uploading; it skips this whenever any version record cannot be read.

**Several devices** can share one Drive. Each version records which installation made it. When a frame is unchanged on one device since it last synced and another device has made a newer version, the first takes that version, downloading only the files that differ, instead of uploading its older one. If a frame changed on both, the one backed up last becomes current. Deleting everywhere removes a frame from Drive and from devices that keep it only there; on a Mac an unchanged download goes to the Trash, while an iPhone that still has the files keeps them and backs them up again. Update Silverline on every device before sharing a Drive: versions before 0.2.73 don't follow these rules.

**Browse backups** restores any backed-up frame as a separate copy in the Light Table. Archived or missing originals keep their metadata and available files; a scan-only backup cannot recreate a missing RAW.

Sign-in needs a Google OAuth iOS client for the app's bundle ID. Put its values in `FilmCamera/GoogleDrive.local.xcconfig` (not committed; see `FilmCamera/GoogleDrive.xcconfig`). Without it the app builds and Drive sign-in reports that it is not configured. `Tests/GoogleDriveBackupCheck.swift` runs backup, incremental skip, restore, the digest cache, remove from iPhone and download, Drive-only placeholders, keeping only current versions, cleanup, delete everywhere, missing-file detection and corrupt-upload rejection against an in-memory Drive, using a local copy of a Silverline library.

`Tests/DriveTransferCheck.swift` runs the real upload client against `Tests/drive_server.py`, a local stand-in for Drive that drops connections, reports busy and expires sessions. Build it like the other checks, with `FrameBackup.swift`, `GoogleDriveAPI.swift` and `DriveTransfers.swift`, and pass it the port the server prints.

**Portable backups via Files**, at the bottom of the same sheet, still writes and restores `.slframe` archives in any Files location, including those made by earlier versions.

The portable format contains the `SLFRAME1` magic, an eight-byte big-endian JSON header length, a JSON table of relative paths, sizes and SHA-256 digests, and the concatenated file bytes. `Tests/FrameBackupCheck.swift` exercises it using a local copy of an existing Silverline library.

## Film stocks

Start with **Kodak Gold 200** for general photos, then redevelop the same capture with another stock to compare.

- **Kodak Gold 200** warms up sunny snapshots and everyday daylight.
- **Kodak Portra 400** for portraits, window light, and overcast days.
- **Kodak Ektar 100** for vivid colors, landscapes, and fine grain.
- **CineStill 800T** for tungsten-lit scenes and warm halation around bright lights.
- **Kodak Vision3 250D** for daylight cinematography with a gentler contrast curve.
- **Ilford HP5 Plus** for general-purpose black-and-white photography.
- **Ilford Delta 3200** for black-and-white low-light photography.
- **Neutral** for direct RAW rendering without the film emulsion simulation.

All stocks, manual controls, DNG import, batch development, and exports are available in the local app.

## Verification

With an iOS simulator booted and your full Xcode selected, run from this directory.

```sh
xcodebuild -project FilmCamera.xcodeproj -scheme Silverline -sdk iphonesimulator \
  -configuration Debug -derivedDataPath /tmp/silverline-build CODE_SIGNING_ALLOWED=NO build
python3 Tests/simulator_smoke.py /tmp/silverline-build/Build/Products/Debug-iphonesimulator/Silverline.app
```

The Bayer video check packs a synthetic sensor frame and encodes it through the video kernel. It checks the log round trip, highlight clipping, rotation, stabilization, audio preservation, and rejection of incomplete inputs, verifies that sequential and concurrent scheduling produce identical pixels, then develops a short film:

```sh
xcrun --sdk macosx swiftc -swift-version 6 -O -parse-as-library -o /tmp/BayerVideoCheck \
  FilmCamera/FilmCore/Model.swift FilmCamera/FilmCore/Developer.swift FilmCamera/DNG/SceneDecoder.swift \
  FilmCamera/Video/BayerVideo.swift FilmCamera/LightTable/Library.swift Tests/BayerVideoCheck.swift
/tmp/BayerVideoCheck FilmCamera/Resources
```

`Tests/PhotosArchiveCheck.swift` builds the same way. It checks that originals and developments are removed only after saving, stay removed across relaunches, block development until restored, and restore byte for byte. `Tests/MultipleExposureCheck.swift` also covers the development cleanup.

To test on the device, launch a Debug build with `--video-selftest` and `SILVERLINE_TEST_RUN=<id>`. The app captures a Bayer DNG reference, records 3 seconds into a fixture library and develops the video, optionally limited by `SILVERLINE_VIDEO_MAX_FRAMES`. It writes `video-selftest.json` with each step's result and saves the still as `reference.dng`.

For an on-device scheduling benchmark, put `Original.mov` and `video.json` in `Library/Application Support/Fixture-<id>/benchmark-input` and launch a Release-optimized build with `SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG`, `--benchmark-video`, and `SILVERLINE_TEST_RUN=<id>`. Optionally supply `SILVERLINE_BENCHMARK_FRAMES` and comma-separated `SILVERLINE_BENCHMARK_MODES` (0 sequential, 1 pipelined, 2 or 3 concurrent renders). `benchmark.json` records timing, thermal state, dimensions and whether SHA-256 pixel digests match. The first pass warms up the GPU. On an iPhone 17 Pro, two repeated 24-frame 1080p tests averaged 5.70 seconds sequentially, 4.46 seconds pipelined, 3.68 seconds with two concurrent renders, and 3.38 seconds with three. The developed pixels matched across all modes. A separate 60-frame comparison matched pixels at 7.68 seconds (two concurrent renders) and 7.05 seconds (three). The full 194-frame source clip developed in 23.70 seconds with three concurrent renders, including stabilization and audio. All completed runs remained at Fair thermal state.

The smoke test runs real Metal development against the synthetic scene and checks the spectral band count, emulsion populations and workload. It checks neutral gray color and exposure, image and data exports, fixed-seed repeatability, halo direction under wavelength reversal, literal black-and-white development and recovery from a simulated interrupted manifest with a valid exposure checkpoint. Each test run uses a fixture library separate from the app's regular library.

### macOS renderer

The command-line renderer runs the same Metal kernels and DNG decoder. It takes a DNG or a synthetic chart, a new output directory, and a stock ID (see `FilmCamera/Resources/Stocks.json`). Add `--literal` to evaluate the full crystal count. Add `--proraw` for the ProRAW decoding and full-size development path.

```sh
Tools/render/build.sh /tmp/silverline-render
/tmp/silverline-render FilmCamera/Resources --chart /tmp/silverline-chart nightshift
```

### Numerical calibration

```sh
Tools/calibrate/build.sh /tmp/silverline-measure
/tmp/silverline-measure FilmCamera/Resources
/tmp/silverline-render FilmCamera/Resources --chart /tmp/silverline-chart-measured nightshift
```

The renderer prints its run directory. Pass that directory as the second argument to `/tmp/silverline-measure FilmCamera/Resources` to compare CPU and Metal optical exposures at selected chart pixels. Run `python3 Tools/calibrate/scan_metrics.py RUN_DIRECTORY` for 21-step brightness, RMS scan grain, and reflected-light measurements. `python3 Tools/calibrate/dng_reference.py --self-test` checks a separate Bayer sensor normalizer and bilinear reference for small uncompressed strip DNGs.

The public CIE observer supplies the colorimetry reference. The run metrics verify the implemented model's behavior on synthetic input. The original stock coefficients still need fitting to measured negatives and scans.

### References

- International Commission on Illumination, *Colour-matching functions of CIE 1931 standard colorimetric observer* (2019), DOI 10.25039/CIE.DS.xvudnb9b. The interpolated observer and fitted spectral tables are distributed under CC BY-SA 4.0. `Tools/calibrate/fit_spectral_basis.py` reproduces the adaptation from the official CSV. [CIE dataset](https://www.cie.co.at/datatable/cie-1931-colour-matching-functions-2-degree-observer) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)
- Kodak's film reference and processing guides describe multilayer emulsions, backing, dye formation, and sensitometry. Silverline uses original coefficient sets. [Film reference guide](https://www.kodak.com/content/products-brochures/Film/kodak-essential-reference-guide-for-filmmakers.pdf) · [Processing guide](https://www.kodak.com/content/products-brochures/Film/Processing-KODAK-Motion-Picture-Films-Module-7.pdf)
- Newson, Faraj, Galerne, and Delon describe a stochastic grain model over the image plane. [Realistic Film Grain Rendering](https://edit.ipol.im/pub/art/2017/192/)

## Remaining work

Calibrate stock sensitometry, dye spectra, grain RMS and spatial spectrum, halation, and MTF against measurements from real film. The current RGB reconstruction cannot distinguish metamers. Apple Core Image still decodes compressed iPhone Bayer and ProRAW captures. The independent reference decoder supports the uncompressed Bayer subset and does not handle gain maps, compressed DNG, or camera color conversion. A complete CPU development and scan renderer, 3-D emulsion transport, chemical diffusion and density measurements, and thermal and memory benchmarks across physical devices remain open. Stage checkpoints preserve completed exposure and development. An interrupted stage restarts at its first tile.
