# Film stock profiles

Silverline 0.2.40 uses published film characteristics to inform its spectral emulsion models. Daybreak and Neutral retain their existing profiles. Since version 0.2.41, film stocks are displayed under their reference film names; the first column below records the previous names.

| Silverline stock | Reference | Source data |
| --- | --- | --- |
| Velvet 400 | [Kodak Portra 400](https://business.kodakmoments.com/sites/default/files/files/products/e4050_portra_400.pdf) | Spectral sensitivity and minimum base density |
| Summit 100 | [Kodak Ektar 100](https://business.kodakmoments.com/sites/default/files/files/resources/e4046_ektar_100.pdf) | Spectral sensitivity and minimum base density |
| Nightshift 800 | [CineStill 800T](https://cinestillfilm.com/collections/best-selling-products/products/800tungsten-c41-36exp-35mm-high-speed-color-negative-135) | [Vision3 500T](https://www.kodak.com/content/products-brochures/Film/VISION3_5219_7219_Technical-data.pdf) spectral sensitivity and dye curves as an emulsion proxy, tungsten balance and reduced anti-halation |
| Cinema 250D | [Kodak Vision3 250D](https://www.kodak.com/content/products-brochures/motion-picture/KODAK-VISION3-250D-5207-7207-technical-information.pdf) | Spectral sensitivity and dye curves, daylight balance, anti-halation |
| Argent 400 | [Ilford HP5 Plus](https://www.ilfordphoto.com/amfile/file/download/file/1903/product/691/) | Approximate panchromatic spectral sensitivity |
| Reportage 3200 | [Ilford Delta 3200](https://www.ilfordphoto.com/wp/wp-content/uploads/2025/07/DP3200_F25.pdf) | Approximate panchromatic sensitivity at EI 3200 (nominal ISO 1000) |

The stock tables use 16 wavelength bands from 380 to 720 nm. `Tools/calibrate/film_profiles.py` reproduces the published spectral tables from sampled Kodak PDF vector graphs and coarse graph readings for the motion-picture and Ilford curves. Relative spectral sensitivities are normalized independently for each emulsion layer. The scanner model converts negative densities into a positive; its print contrast, grain populations and optical transport parameters remain approximate. The results have no new paired film/digital validation for these stocks. CineStill's processing and removed anti-halation layer can differ from Kodak's published ECN-2 emulsion response.

Existing frames keep their stock identifiers, including Cinema 250D's former `phase` identifier. Redeveloping uses the current profiles.
