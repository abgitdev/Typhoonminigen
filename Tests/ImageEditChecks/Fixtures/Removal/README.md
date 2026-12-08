# Rendered removal verification fixtures

These are synthetic test renders, not photographs or Gallery exports. Color
images are lossless 512 × 512 PNG copies made with CoreGraphics high-quality
resampling. Masks use nearest-neighbour resampling.

- `teapot-source.png`: 1024-square Klein 4B Better render, seed 73, a red ceramic
  teapot on a plain gray tabletop.
- `teapot-empty.png` / `teapot-named.png`: the production Remove final previews
  with empty text / “the red ceramic teapot”, respectively. Both visibly remove
  the teapot. Same source, selection and edit seed 73; one render each.
- `teapot-selection.png`: verifier input reconstructed from the rectangle
  [0.26, 0.40, 0.86, 0.81] using `ImageEditSession.stroke` coordinates and inside
  feathering. The verifier uses the original selection before expansion.
- `cat-source.png`: 1024-square Region test render of a sleeping ginger cat
  on a gray cushion beside a plant. Used only for identity rejection.
- `cat-selection.png`: production `ImageObjectSelection.select` on the original
  image at (0.28, 0.72); no rectangle fallback was needed.
- `teapot-silhouette.png`: production object selection at (0.50, 0.60), used to
  construct a partial removal by pasting back the bottom 75% of foreground
  pixels from the original. The test builds this candidate in memory.

`selection-provenance.json` records selector locations and original pixel
bounds. RealRemovalVerificationChecks also checks identity rejection and that
Replace, Material and Add keep their previous behavior.
