# Silverline film-stock benchmark

The results below describe the earlier stock presets. Version 0.2.40 introduced [manufacturer-based stock profiles](Film-Stock-Profiles.md), which require a new paired-image benchmark.

## Paired sources

| Source | What I verified | Benchmark status |
|---|---|---|
| [DhaliwalX Gold 200 dataset](https://github.com/DhaliwalX/gold200-dataset) and [positive references](https://discuss.pixls.us/t/fotufilm-an-open-source-film-simulation-engine/60539/32) | Three pairs of Sony A7C II scene RAWs and Kodak Gold 200 negatives, plus clear-base frames and sRGB positives rendered through Fotufilm Graded Print. | Scored below. |
| [Luminous Landscape studio shootout](https://luminous-landscape.com/measuring-megabytes/) | Original scene RAWs and Velvia drum scans were distributed together on a DVD. The public comparison images were normalized channel by channel for a resolution test. | Original files unavailable through the linked store. Silverline has no declared Velvia equivalent. |
| [CML Valvula tests](https://www.cinematography.net/Valvula/valvula.html) and [CML skin test](https://www.cinematography.net/Skin/skin.html) | The Valvula shoot included Kodak Vision3 500T and 250D and digital RED RAW acquisition. The public frame exports are graded DPX. The skin comparison used Alexa ProRes and Vision3 500T. | Published comparisons. Remjet-backed Vision3 500T and its processing also differ from Nightshift's intended remjet-free look. |
| [Cinea chart project](https://cinea.studio/) and [Jamie Windsor’s CineStill 800T comparison](https://jamiewindsor.com/presets4) | Real-film comparisons covering Portra 400, Ektar 100, CineStill 800T and other films. Windsor identifies the film and digital cameras and the shared lens. Cinea describes 140-patch charts photographed on film and digital. | I found rendered examples and profile downloads, with no paired original RAW downloads to score. |
| [DeMystify film chart pack](https://www.demystify-color.com/product-page/photography-stock-color-charts-mega-pack) and [digital RAW chart pack](https://www.demystify-color.com/shop) | Commercial film and digital chart collections. The photo pack describes scanned Portra 400. The RAW pack lists Alexa and RED. | File access would be needed to verify matching charts, lighting, and exposure. |
| [FilmSet methodology](https://www.ijcai.org/proceedings/2023/0129.pdf#page=3) and [BlueNeg methodology](https://openaccess.thecvf.com/content/ICCV2025/papers/Liu_BlueNeg_A_35mm_Negative_Film_Dataset_for_Restoring_Channel-Heterogeneous_Deterioration_ICCV_2025_paper.pdf#page=3) | FilmSet applies Capture One styles to digital originals. BlueNeg supplies RAW negative scans with previews and film labels. | FilmSet targets software renders. BlueNeg documents film scans without same-scene camera RAW captures. |

Gold 200 was the only source I could obtain and verify for a baseline RAW-to-real-film score. Portra 400 for Velvet, Ektar 100 for Summit, and CineStill 800T for Nightshift are potential benchmarks based on their intended looks. Argent and Reportage model generic black-and-white behavior, and Phase is an experimental reversal of the model's wavelength bands. Silverline's stock descriptions give those three no one-to-one real-film targets.

## Gold 200 results

Mean Euclidean OKLab distance to the author's Graded Print positives. Lower is closer for these renderings. Each scene has equal weight in the last column.

| Render | Barn (697 regions) | Sunflowers (12) | Gladiolus (18) | Mean |
|---|---:|---:|---:|---:|
| Daybreak 200 | 0.1225 | 0.0919 | 0.1458 | 0.1201 |
| Velvet 400 | 0.1265 | 0.1029 | **0.1374** | 0.1223 |
| Summit 100 | 0.1133 | **0.0708** | 0.1740 | 0.1194 |
| Nightshift 640 | 0.1128 | 0.0846 | 0.1511 | **0.1162** |
| Argent 400 | 0.1296 | 0.1271 | 0.1686 | 0.1417 |
| Reportage 1600 | 0.1306 | 0.1140 | 0.1806 | 0.1417 |
| Phase 640 | 0.1419 | 0.1857 | 0.1526 | 0.1600 |
| Silverline RAW preview | **0.1085** | 0.0954 | 0.1504 | 0.1181 |

The best stock changed with the scene. Nightshift ranked first on the three-scene mean, and Daybreak beat the RAW preview in two scenes. Daybreak's mean lightness error was 0.1100 and its mean chromatic distance was 0.0375. The RAW preview scored 0.1079 and 0.0367 on the same components. The overall error is strongly influenced by differences in lightness. The modest differences between the leading presets provide little evidence of a specific Gold 200 match. The black-and-white stocks were scored against color positives as controls. The scores describe tone and color in regional averages. Grain, sharpness, and halation require different measurements.

## Reproduce

Use the [Gold 200 calibration setup](Daybreak-Gold200-Calibration.md) to prepare the dataset, film arrays, barn coordinates, and author positives. Build the macOS renderer with Tools/render/build.sh. Render Sony originals 13, 17, and 18 in Literal mode using FilmCamera/Resources and these stock IDs: daybreak, velvet, summit, nightshift, argent, reportage, phase. Store each printed run directory in SCRATCH/density/stock-benchmark/FRAME-STOCK.txt.

Run Tools/calibrate/gold200/benchmark.py SCRATCH in the calibration Python environment. It writes density/stock-benchmark/results.json with separate lightness and chromatic errors. Registration, common patch selection, and OKLab conversion reuse the earlier positive experiment. The RAW control is the renderer's color-managed linear.jpg preview, decoded to linear sRGB for scoring. All stock renders used defaults without matching, white-balance correction, or exposure fitting.
