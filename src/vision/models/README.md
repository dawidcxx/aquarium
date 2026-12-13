# Embedded vision models

These files are embedded into the aquarium binary with `@embedFile` and executed
through ncnn's C API.

- `ui.param`, `ui.bin` — `docling-project/ScreenParser` (Apache-2.0), a YOLO11 UI
  element detector. Exported with Ultralytics to ncnn at 1280x1280, fp16.
- `ocr_det.param`, `ocr_det.bin` — PP-OCRv3 text detector, from
  `FeiGeChuanShu/ncnn_paddleocr` (Apache-2.0).
- `ocr_rec.param`, `ocr_rec.bin` — PP-OCRv3 text recognizer, from the same
  project.
- `ocr_keys.txt` — PP-OCRv3 dictionary.
