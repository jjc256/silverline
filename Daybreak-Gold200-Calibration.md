# Daybreak calibration against Gold 200

This records the experimental Daybreak v2 fit. Silverline 0.2.5 restores the original Daybreak color after a blue cast was reported on iPhone photos.
Compared the shipped Daybreak v1 render with Daybreak v2 using raw Sony A7C II captures and real Kodak Gold 200 negatives from the same scenes. Fit on the barn and sunflowers. Withheld gladiolus from the fit and evaluated both actual Silverline renders on the same 18 marked regions.

| Scene | Role | Regions | Mean color error before | Mean color error after |
|---|---|---:|---:|---:|
| Barn | Fit | 697 | 0.6408 | 0.2097 |
| Sunflowers | Fit | 17 | 1.4130 | 1.1908 |
| Gladiolus | Held out | 18 | 1.0436 | 0.4773 |

The held-out mean error decreased by **54.3%**, and the median fell from **0.9400 to 0.3791**. Mean absolute linear-luminance change on the held-out regions was approximately **0.0005** on a 0–1 scale.

## What this measures

The reference uses the three separate LED RAW scans and subtracts sensor black level. It normalizes each channel with the clear border of that frame, then computes positive proxy values as one minus normalized transmittance. The metric is Euclidean distance in the two log channel ratios log(R/G) and log(B/G). It is not perceptual ΔE or a measurement against a lab print. The fit targets this specific scan and inversion. It reduces chroma in parts of these scenes, so improved agreement does not imply more saturation. The dataset does not establish an iPhone input profile or performance beyond one held-out scene.

The barn uses homography-registered region medians. Because the flower scenes were handheld and have different viewpoints, their scored regions were matched manually by subject. The fit balances the two training scenes by sample count, uses robust loss and regularizes toward the identity. The positive-scan adjustment preserves luminance and leaves the simulated negative alone.

## Investigation after the iPhone report

The archived matrix has singular values of 0.528 and 0.128 in the fitted log-ratio coordinates. Every input chromaticity vector shrinks in that metric, before luminance matching or gamut compression. This also shrinks the warm bias that Daybreak deliberately applies before the matrix. On a neutral midtone of the built-in Literal chart, the median encoded sRGB triplet changed from (154, 151, 148) to (152, 152, 150).

| Scene | Mean change in log(B/G) | Median chroma before | Median chroma after |
|---|---:|---:|---:|
| Barn | +0.155 | 0.432 | 0.169 |
| Sunflowers | +0.775 | 1.412 | 0.615 |
| Gladiolus | −0.294 | 0.792 | 0.314 |

On sunflowers the mean log-ratio change corresponds to a 2.17× increase in the geometric mean of linear B/G. The held-out scene moves in the opposite direction. The fit pulls colors toward gray and removes some of Daybreak’s warm balance. The chart reproduces the loss of warmth with a known input and therefore isolates it from RAW decoding. The archived tests do not include the iPhone DNGs on which the cast was reported.

As a control, `audit.py` fits a single rotation in orthonormal log-RGB opponent coordinates on the barn and sunflowers. That fit preserves chroma in those coordinates. On the same 15 colored held-out regions, average hue error against the scan proxy is 57.82° for the baseline, 56.30° for the archived render, and 71.92° for the offline rotation. The historical 54.3% reduction in combined error therefore came with only a small improvement in hue agreement. The rotation is a diagnostic and has not been added to the renderer.

The reference proxy treats the three LED transmittance deficits as output RGB. Those values measure dye absorption under the scanner lights. Their channel ratios depend on the dye spectra, scanner LEDs, exposure normalization, and the nonlinear conversion from optical density to a transmittance deficit. The dataset also supplies clear-base flats that the original fit did not use to correct light falloff. These are plausible contributors to the target mismatch. Their individual effects have not been isolated.

For another fit, use the per-frame clear border to normalize exposure, the supplied clear-base frames to correct falloff, and compare simulated and real negatives in optical density under the dataset’s LED bands. Calibrate the print or scan conversion separately against a color-managed Gold 200 positive with a known neutral reference. Use the held-out scene to check density predictions. Before applying a new positive transform in the app, also compare neutral balance, hue error, and chroma on actual iPhone DNGs with daylight and indoor lighting.

## Reproduce

Download and extract the 555 MB archive and use Python with NumPy, SciPy, OpenCV, and rawpy. Put the extracted dataset in a scratch directory named by the first argument to the Python scripts. Build the macOS renderer using `Tools/render/build.sh`. Render each Sony RAW with the `daybreak` stock in two resource copies: one with the `scanChroma` entry removed and one with the fitted values. Save each printed run-directory path as `run13.txt`, `run17.txt`, and `run18.txt` for the baseline and `after13.txt`, `after17.txt`, and `after18.txt` for the candidate.

Run `Tools/calibrate/gold200/prep.py SCRATCH`, then `fit.py SCRATCH` to align the barn, then `eval.py SCRATCH --verify` to fit and score the rendered outputs. Run `audit.py SCRATCH` afterward to reproduce the matrix, chroma, and hue diagnostics.

Data attribution: DhaliwalX, *Kodak Gold 200 film scans and matching digital captures*, CC BY-SA 4.0. The fitted coefficients and reference-dependent measurements are shared under the same license. [Dataset](https://github.com/DhaliwalX/gold200-dataset) · [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)

Archive SHA-256: `07b2ab7e81cb2e4397cde501cff4ec18652a67210829a24fa149d40e5b773684`

## Negative-density fit and independent positive conversion

The second experiment uses the measured Gold 200 negatives. It subtracts Sony RAW black levels, smooths the clear-base exposures to estimate illumination falloff, normalizes each frame using its own clear border, and computes optical density as `−log10(T/Tclear)`. The simulation uses the dataset’s estimated LED peaks at 625, 522, and 455 nm as narrow-band samples. We fitted one positive gain per simulated dye (cyan 0.516, magenta 0.698, yellow 0.714), with equal weight for the barn and sunflower scenes. The gladiolus frame contributed no training data or parameters.

| Scene | Density patches | Baseline RMSE (D) | Fitted RMSE (D) |
|---|---:|---:|---:|
| Barn | 697 | 0.4629 | 0.1536 |
| Sunflowers | 17 | 0.2677 | 0.1683 |
| Gladiolus, held out | 18 | 0.3080 | 0.3453 |

The held-out fitted score is from a separate Metal render using the frozen gains. The patch-level model predicted 0.3454 D. The fit improves the two training scenes and worsens held-out density error by 12%. Scene exposure and the actual LED band shapes remain uncertain. The patch samples also differ in precision because the photographs are handheld.

The separate positive stage fitted an OKLab lightness power and a hue rotation against the author’s tagged sRGB Graded Print renders of the real negatives. This leaves gray achromatic and keeps chroma before enforcing display gamut. The exponent was 0.860 and the rotation reached the prespecified −15° limit. Those targets represent the author’s print settings. [Gold 200 dataset](https://github.com/DhaliwalX/gold200-dataset) · [Author's positive renders and methodology](https://discuss.pixls.us/t/fotufilm-an-open-source-film-simulation-engine/60539/32)

| Scene | Positive patches | Mean OKLab distance, shipped Daybreak | Dye gains only | Dye gains and positive conversion |
|---|---:|---:|---:|---:|
| Barn | 697 | 0.1225 | 0.1424 | 0.1284 |
| Sunflowers | 12 | 0.0919 | 0.1270 | 0.1085 |
| Gladiolus, held out | 18 | 0.1458 | 0.2252 | 0.1990 |

I replayed three original Apple iPhone 17 Pro DNGs from Silverline through the Literal macOS renderer and evaluated the offline positive conversion against the current app rendering. For mid-lightness pixels with baseline OKLab chroma above 0.04, median chroma retention was 70%, 55%, and 62%. For near-neutral mid-lightness pixels, median OKLab b shifted by −0.0066, −0.0066, and −0.0092. Negative b movement is toward blue. These are relative-to-Daybreak measurements on camera files, with no calibrated neutral target in the sample and no iOS GPU run. The candidate failed the held-out and iPhone comparisons and was left out of the app.

### Reproduce the second experiment

1. Prepare the historical scratch directory described above and create a `density` subdirectory. Run `fit.py SCRATCH SCRATCH/density` to save the barn registration.
2. Use `render_density.py RESOURCES SCRATCH/density/led-resources --led` to generate an alternate Metal resource directory. Render all three Sony inputs in Literal mode with those resources. Save the printed run directories to `density/led13.txt`, `density/led17.txt`, and `density/led18.txt`. Run `density.py SCRATCH` to fit the dye gains and write `density/density-fit.json`.
3. Run `render_density.py RESOURCES SCRATCH/density/gain-resources --fit SCRATCH/density/density-fit.json`. Render each Sony input in Literal with stock and fitted resources, saving the run paths to `density/baseNN.txt` and `density/gainNN.txt`. To verify the held-out density directly on the GPU, generate a third resource directory using both `--led` and `--fit`, render scene 18, save the run path as `density/ledgain18.txt`, and rerun `density.py SCRATCH`.
4. Use the three linked real-film Graded Print images as `density/positive13.jpg`, `density/positive17.jpg`, and `density/positive18.jpg`. For each iPhone DNG, render in Literal with both stock and fitted resources, writing run paths to `density/iphone/base-ID.txt` and `density/iphone/gain-ID.txt`. Run `positive.py SCRATCH` for the independent fitted conversion, held-out score, and iPhone comparisons.

## Shared negative and print calibration

The density experiment originally inserted the dye gains in the GPU kernel. The CPU still generated the print's neutral ramp and color crossover correction using the old dye spectra. A neutral therefore produced channel densities different from the ramp's reference, and the print treated those differences as scene color. The largest gain reduction was in the cyan dye response. The resulting loss in red-channel density landed below the original red print anchors, producing a cool, darker positive. This happened before the independent OKLab conversion.

The engine now supports an optional `dyeDensityGains` stock profile in the shared spectral absorption table. The GPU uses the table to render transmission. The CPU uses the same table to regenerate the neutral ramp and color correction. Missing profiles use unit gains, including the shipped Daybreak. The calibration experiment uses the original frozen gains and still excludes gladiolus from both fits.

The chart's neutral midtone was (154, 152, 148) in encoded sRGB for shipped Daybreak, (77, 107, 108) for the GPU-only gain, and (154, 152, 148) with the shared spectral profile. Across the same three iPhone 17 Pro DNGs the shared-profile render had zero median neutral OKLab b shift and retained 100.0%, 99.6%, and 100.0% of median chroma. These are Literal rerenders on the Mac. The optional separately refitted positive conversion still retained 98.9–100% chroma, but its lightness power of 1.311 worsened the held-out positive.

| Gladiolus, held out | Shipped Daybreak | GPU-only fit | Shared spectral profile |
|---|---:|---:|---:|
| Negative density RMSE (D) | 0.3080 | 0.3453 | 0.3453 |
| Mean OKLab positive error before the independent fit | 0.14578 | 0.22520 | 0.14578 |
| Mean OKLab positive error after the independent fit | — | 0.19899 | 0.19913 |

The two fitted held-out LED diagnostic TIFFs match byte-for-byte in decoded pixel values. Sharing the profile fixes the conversion mismatch and preserves the density fit's predictions. The fitted density itself still generalizes worse than the baseline, so the Gold 200 gains and the independent positive adjustment remain experimental.

To reproduce the shared-profile render, use `render_density.py RESOURCES SCRATCH/density/shared-resources --shared-fit SCRATCH/density/density-fit.json` with a newly built renderer. Write run paths to `density/sharedNN.txt` and `density/iphone/shared-ID.txt`, then run `positive.py SCRATCH --candidate shared`. Add `--led` with a separate resource destination and render scene 18 to confirm its LED density matches the previous fitted prediction.

## Density-dependent dye response

The gain-only fit reduced all three dyes by a fixed factor. On the nine Gladiolus patches in the lower half of the baseline's simulated density range, Daybreak already underestimated the measured density by 0.286 D on average. The original gain fit made that bias −0.360 D. In the upper half, the same gains moved the mean error from +0.088 D to −0.229 D. A single gain per dye could not recover short exposures while compressing the higher end.

The revised model applies a shared exponent to the post-crossover dye amounts and keeps the separate per-dye gains. Zero dye still contributes zero density. With an exponent of 0.592, low dye amounts contribute more than the gain-only model, and high amounts compress. CPU print calibration and Metal use the same exponent and gains (0.547, 0.696, 0.676). The curvature is an empirical correction. Unknown film-versus-Sony exposure and imperfect correspondence may also explain some of the original discrepancy.

Both models were fitted only on barn and sunflowers. In the two train-one, predict-the-other checks on those scenes, the curved response beat the fixed-gain model in both directions (0.153 vs. 0.183 D on sunflowers, 0.207 vs. 0.209 D on barn). Gladiolus was already known from earlier experiments. Its patches did not contribute any coefficients, and these comparisons provide no fresh blind scene.

| Negative density RMSE (D) | Shipped Daybreak | Gain only | Curved response |
|---|---:|---:|---:|
| Barn | 0.4629 | 0.1536 | 0.1350 |
| Sunflowers | 0.2677 | 0.1683 | 0.1400 |
| Gladiolus | 0.3080 | 0.3453 | 0.2977 |

Gladiolus scores for both fitted versions are the Metal LED diagnostic rerenders. The fitted patch model predicted 0.2973 D, and the low-density subset's mean error improved to −0.251 D. The blue LED density still has the largest negative residual. The standard shared-profile positive was marginally closer to the published Gladiolus reference (0.14449 vs. 0.14578 mean OKLab distance). The optional independent tone-and-hue fit worsened that score to 0.19844 and was excluded from the candidate.

On the same three iPhone 17 Pro DNGs rerendered in Literal mode on the Mac, colored patches retained 100.31%, 100.00%, and 100.45% of median chroma using the standard shared-profile positive. The median change in near-neutral OKLab b ranged from −0.000018 to +0.000359. The iPhone results describe relative color stability on these files. The bundled Daybreak profile still uses unit gains and a unit exponent.

To reproduce, run `density.py SCRATCH --power` and pass `density/density-power-fit.json` to `render_density.py --shared-fit`. Rebuild the macOS renderer first. Save the LED diagnostic for Gladiolus to `density/ledpower18.txt`, the positives to `density/powerNN.txt` and `density/iphone/power-ID.txt`, then rerun `density.py SCRATCH --power` and run `positive.py SCRATCH --candidate power`.

## Print-curve continuity and blue hue

Daybreak’s current scanner-to-positive conversion uses per-channel piecewise linear tone curves. A smooth monotone interpolation between the same density and print anchors narrows the hue spread across three blue sky samples in the iPhone courtyard DNG, from about 33° to 7° in OKLab. The RAW decode, dye development, and warm print balance were held constant. One of two iPhone RAW portraits showed a stronger red component with the smooth curve, even after recomputing the scanner crossover correction from that curve.

The experimental renderer path is available through `rendering.smoothPrintCurve: true` in a scratch copy of the Daybreak stock. Silverline 0.2.15 enables the smoother curve for Daybreak 200 v5. The portrait and sky measurements above record the tradeoff.
