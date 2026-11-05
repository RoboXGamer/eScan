# /// script
# dependencies = ["PyQt6", "requests", "zeroconf", "Pillow", "PyMuPDF"]
# ///
"""Regression checks: uv run tests/test_scan.py"""
import io
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch
import xml.etree.ElementTree as ET

os.environ["QT_QPA_PLATFORM"] = "offscreen"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pymupdf as fitz
from PIL import Image
from PyQt6.QtWidgets import QApplication
import main


def jpeg(size=(300, 450)):
    data = io.BytesIO()
    Image.new("RGB", size, (255, 0, 0)).save(data, format="JPEG", quality=100, dpi=(75, 75))
    return data.getvalue()


class ScanTests(unittest.TestCase):
    def test_request_has_supported_source_and_correct_order(self):
        xml = main.build_settings(75, "Grayscale8", 1200, 1800, jpeg=True)
        root = ET.fromstring(xml)
        pwg = "http://www.pwg.org/schemas/2010/12/sm"
        scan = "http://schemas.hp.com/imaging/escl/2011/05/03"
        self.assertEqual(root.find(f"{{{pwg}}}InputSource").text, "Platen")
        self.assertEqual(root.find(f"{{{scan}}}ColorMode").text, "Grayscale8")
        self.assertEqual(root.find(f"{{{scan}}}XResolution").text, "75")
        self.assertEqual(root.find(f"{{{pwg}}}DocumentFormat").text, "image/jpeg")
        self.assertLess(xml.index("<scan:ColorMode>"), xml.index("<pwg:DocumentFormat>"))
        self.assertNotIn("\n", xml)

    def test_rejects_ignored_resolution(self):
        with self.assertRaisesRegex(ValueError, "did not apply"):
            main.validate_and_convert_scan(jpeg(), "RGB24", 300, 1200, 1800)

    def test_monochrome_output_and_pixel_preservation(self):
        color = jpeg()
        for mode, expected in (("Grayscale8", "L"), ("BlackAndWhite1", "1")):
            result = main.validate_and_convert_scan(color, mode, 75, 1200, 1800)
            with Image.open(io.BytesIO(result)) as image:
                self.assertEqual(image.mode, expected)
                self.assertEqual(image.size, (300, 450))
            self.assertEqual(list(main.iter_export_images([result], True))[0], result)
        self.assertEqual(list(main.iter_export_images([color], False))[0], color)

    def test_pdf_keeps_scan_area_and_original_pixels(self):
        pdf = main.merge_scan_pages([jpeg()], [(1200, 1800)])
        with fitz.open(stream=pdf, filetype="pdf") as document:
            page = document[0]
            self.assertAlmostEqual(page.rect.width, 288)
            self.assertAlmostEqual(page.rect.height, 432)
            self.assertEqual(page.get_images(full=True)[0][2:4], (300, 450))

    def test_black_and_white_requests_grayscale_for_conversion(self):
        app = QApplication.instance() or QApplication([])
        caps = {"width": 1200, "height": 1800, "profiles": [({"RGB24", "Grayscale8", "BlackAndWhite1"}, [75, 300])], "formats": {"image/jpeg"}}
        with patch.object(main, "DiscoveryListener"), patch.object(main.threading.Thread, "start"):
            window = main.ScannerApp()
            window.selected_url = "http://127.0.0.1:8080"
            window._on_capabilities(window.capability_generation, window.selected_url, caps, "")
            window.color_combo.setCurrentIndex(window.color_combo.findData("BlackAndWhite1"))
            with patch.object(main, "build_settings", wraps=main.build_settings) as build:
                window.start_scan()
            self.assertEqual(build.call_args.args[1], "Grayscale8")
            self.assertFalse(window.color_combo.isEnabled())
            window.close()


if __name__ == "__main__":
    unittest.main()
