# /// script
# requires-python = ">=3.10"
# dependencies = ["PyQt6", "requests", "zeroconf", "Pillow", "PyMuPDF"]
# ///
"""Executable entry point and optional packaging diagnostic."""
import io
import os
import sys
import traceback


def self_test():
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
    from unittest.mock import patch
    import pymupdf as fitz
    import requests
    from PIL import Image
    from PyQt6.QtCore import QEventLoop, QTimer
    from PyQt6.QtWidgets import QApplication
    import main

    app = QApplication.instance() or QApplication([])
    with patch.object(main, "DiscoveryListener"), patch.object(main.QMessageBox, "warning"):
        window = main.ScannerApp()
        window.show()
        app.processEvents()
        sample = io.BytesIO()
        Image.new("RGB", (300, 450), "red").save(sample, format="JPEG")
        raw = sample.getvalue()
        assert main.validate_and_convert_scan(raw, "RGB24", 75, 1200, 1800) == raw
        binary = main.validate_and_convert_scan(raw, "BlackAndWhite1", 75, 1200, 1800)
        with Image.open(io.BytesIO(binary)) as image:
            assert image.mode == "1" and image.size == (300, 450)
        pdf = main.merge_scan_pages([binary], [(1200, 1800)])
        with fitz.open(stream=pdf, filetype="pdf") as document:
            assert len(document) == 1 and document[0].get_images()[0][2:4] == (300, 450)
        window._on_image(raw)
        assert window.preview.pixmap is not None

        scanner = os.environ.get("ESCAN_TEST_SCANNER")
        if scanner:
            response = requests.get(scanner + "/eSCL/ScannerCapabilities", timeout=8)
            response.raise_for_status()
            window.selected_name = "Test scanner"
            window.selected_url = scanner
            window._on_capabilities(window.capability_generation, scanner, main.parse_capabilities(response.content), "")
            if window.dpi_combo.findData(75) >= 0:
                window.dpi_combo.setCurrentIndex(window.dpi_combo.findData(75))
            loop = QEventLoop()
            window.signals.scan_done.connect(loop.quit)
            QTimer.singleShot(120000, loop.quit)
            window.start_scan(add_page=True)
            loop.exec()
            assert len(window.pages) == 2 and not window.scanning, "Live scan failed: " + "; ".join(window.log_lines[-5:])
        window.close()


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        try:
            self_test()
        except Exception:
            log = os.environ.get("ESCAN_SELF_TEST_LOG")
            if log:
                with open(log, "w", encoding="utf-8") as output:
                    traceback.print_exc(file=output)
            sys.exit(1)
    else:
        from main import main
        main()
