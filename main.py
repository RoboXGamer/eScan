# /// script
# requires-python = ">=3.10"
# dependencies = [
#   "PyQt6",
#   "requests",
#   "zeroconf",
#   "Pillow",
#   "PyMuPDF",
# ]
# ///
"""Minimal, fast eSCL/AirScan scanner for network printers.

No WIA/TWAIN, no HP Smart. Talks directly to the scanner's HTTP eSCL API.
"""

import sys
import time
import threading
import io
import ipaddress
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import urlparse, quote

import requests
from zeroconf import ServiceBrowser, Zeroconf

__version__ = "0.1.0-alpha.1"

from PyQt6.QtCore import Qt, QObject, QSize, QRectF, QTimer, pyqtSignal
from PyQt6.QtGui import QPixmap, QShortcut, QKeySequence, QPainter, QColor, QPen, QPolygonF
from PyQt6.QtWidgets import (
    QApplication, QWidget, QVBoxLayout, QHBoxLayout, QListWidget,
    QListWidgetItem, QLineEdit, QPushButton, QLabel, QTextEdit, QFileDialog,
    QMessageBox, QComboBox, QFrame, QProgressBar, QDialog, QSizePolicy,
)


# --------------------------------------------------------------------------- #
# eSCL settings
# --------------------------------------------------------------------------- #

# eSCL units are 1/300 inch. A4 = 8.27 x 11.69 in -> 2481 x 3508.
# ContentRegionUnits is required by the HP Ink Tank 410, otherwise it returns 409.
# IMPORTANT: keep this compact (no indentation/newlines inside tags). The HP
# parser returns 409 for the pretty-printed version.
def build_settings(dpi: int = 300, color: str = "RGB24",
                   width: int = 2481, height: int = 3508, jpeg: bool = False,
                   document_format: str | None = None, format_ext: bool = False) -> str:
    mime = document_format or ("image/jpeg" if jpeg else None)
    format_xml = f"<pwg:DocumentFormat>{mime}</pwg:DocumentFormat>" if mime else ""
    if mime and format_ext:
        format_xml += f"<scan:DocumentFormatExt>{mime}</scan:DocumentFormatExt>"
    return (f'<?xml version="1.0" encoding="UTF-8"?>'
            f'<scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">'
            f'<pwg:Version>2.0</pwg:Version><scan:Intent>Document</scan:Intent>'
            f'<pwg:ScanRegions><pwg:ScanRegion>'
            f'<pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>'
            f'<pwg:XOffset>0</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>'
            f'<pwg:Width>{width}</pwg:Width><pwg:Height>{height}</pwg:Height>'
            f'</pwg:ScanRegion></pwg:ScanRegions><pwg:InputSource>Platen</pwg:InputSource>'
            f'<scan:ColorMode>{color}</scan:ColorMode>{format_xml}'
            f'<scan:XResolution>{dpi}</scan:XResolution><scan:YResolution>{dpi}</scan:YResolution>'
            f'</scan:ScanSettings>')


SCAN_SETTINGS = build_settings()


def host_of(url: str) -> str:
    return (urlparse(url).hostname or "").lower()


def normalize_base(url: str) -> str:
    return url.strip().rstrip("/")


def parse_capabilities(data: bytes) -> dict:
    """Read platen capabilities without assuming XML namespace prefixes."""
    root = ET.fromstring(data)
    def local(node):
        return node.tag.rsplit('}', 1)[-1]
    def first(node, name):
        return next((n for n in node.iter() if local(n) == name), None)
    platen = first(root, "PlatenInputCaps")
    if platen is None:
        raise ValueError("This scanner does not report flatbed capabilities")
    def number(name):
        node = first(platen, name)
        return int(node.text) if node is not None and node.text else None
    width, height = number("MaxWidth"), number("MaxHeight")
    if not width or not height:
        raise ValueError("Scanner did not report its scan area")
    profiles = []
    for profile in (n for n in platen.iter() if local(n) == "SettingProfile"):
        modes = {n.text for n in profile.iter() if local(n) == "ColorMode" and n.text}
        dpis = set()
        for res in (n for n in profile.iter() if local(n) == "DiscreteResolution"):
            x, y = first(res, "XResolution"), first(res, "YResolution")
            if x is not None and y is not None and x.text == y.text and x.text:
                dpis.add(int(x.text))
        # Some scanners advertise ranges instead of discrete resolutions.
        for rng in (n for n in profile.iter() if local(n) == "ResolutionRange"):
            lo, hi = first(rng, "Min"), first(rng, "Max")
            if lo is not None and hi is not None and lo.text and hi.text:
                dpis.update(d for d in (75, 100, 150, 200, 300, 600, 1200) if int(lo.text) <= d <= int(hi.text))
        if modes and dpis:
            profiles.append((modes, sorted(dpis)))
    if not profiles:
        raise ValueError("Scanner did not report usable color modes and resolutions")
    formats = {n.text.strip() for n in platen.iter() if local(n) in ("DocumentFormat", "DocumentFormatExt") and n.text}
    return {"width": width, "height": height, "profiles": profiles, "formats": formats,
            "format_ext": any(local(n) == "DocumentFormatExt" for n in platen.iter())}


def baseline_jpeg(data: bytes) -> bool:
    """Only reveal sequential JPEGs: progressive JPEG scans refine the whole image."""
    if not data.startswith(b"\xff\xd8"):
        return False
    pos = 2
    while pos + 4 <= len(data):
        if data[pos] != 0xff:
            return False
        while pos < len(data) and data[pos] == 0xff:
            pos += 1
        if pos >= len(data):
            return False
        marker = data[pos]
        pos += 1
        if marker in (0xc0, 0xc1):
            return True
        if marker in (0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf, 0xda, 0xd9):
            return False
        if marker in (0x01, 0xd8) or 0xd0 <= marker <= 0xd7:
            continue
        if pos + 2 > len(data):
            return False
        size = int.from_bytes(data[pos:pos + 2], "big")
        if size < 2 or pos + size > len(data):
            return False
        pos += size
    return False


def decode_partial_jpeg(data: bytes, mode: str = "RGB24"):
    """Return a full-resolution preview and conservative decoded edge, or None."""
    if not baseline_jpeg(data):
        return None
    from PIL import Image, ImageChops, ImageFile
    previous = ImageFile.LOAD_TRUNCATED_IMAGES
    ImageFile.LOAD_TRUNCATED_IMAGES = True
    try:
        with Image.open(io.BytesIO(data)) as image:
            image = image.convert("RGB")
        # libjpeg fills missing rows with neutral gray; do not show them.
        background = Image.new("RGB", image.size, (128, 128, 128))
        difference = ImageChops.difference(image, background).convert("L").point(lambda p: 255 if p > 4 else 0)
        bounds = difference.getbbox()
        if not bounds or bounds[3] >= image.height:
            return None
        if mode == "BlackAndWhite1":
            image = image.convert("L").point(lambda pixel: 255 if pixel >= 128 else 0, mode="1")
        elif mode == "Grayscale8":
            image = image.convert("L")
        output = io.BytesIO()
        image.save(output, format="PNG")
        return output.getvalue(), bounds[3] / image.height
    except (OSError, ValueError):
        return None
    finally:
        ImageFile.LOAD_TRUNCATED_IMAGES = previous


def validate_and_convert_scan(data: bytes, mode: str, dpi: int, width: int, height: int) -> bytes:
    """Reject wrong-sized raster scans and guarantee the selected monochrome output."""
    from PIL import Image
    if data.startswith(b"%PDF-"):
        if mode == "RGB24":
            return data
        import pymupdf as fitz
        with fitz.open(stream=data, filetype="pdf") as document:
            pixmap = document[0].get_pixmap(dpi=dpi, alpha=False)
            image = Image.open(io.BytesIO(pixmap.tobytes("png")))
            image.load()
    else:
        with Image.open(io.BytesIO(data)) as source:
            source.load()
            image = source.copy()
        expected = (width * dpi / 300, height * dpi / 300)
        for actual, wanted in zip(image.size, expected):
            if abs(actual - wanted) > max(3, wanted * 0.03):
                raise ValueError(
                    f"Scanner returned {image.width} × {image.height} pixels; "
                    f"the selected area at {dpi} dpi should be approximately "
                    f"{round(expected[0])} × {round(expected[1])}. "
                    "The scanner did not apply the requested settings."
                )
        if mode == "RGB24" and image.mode in ("1", "L"):
            raise ValueError("The scanner returned a grayscale image for a color scan.")
        if mode == "RGB24" or (mode == "Grayscale8" and image.mode == "L"):
            return data
    if mode == "BlackAndWhite1":
        image = image.convert("L").point(lambda value: 255 if value >= 128 else 0, mode="1")
    elif mode == "Grayscale8":
        image = image.convert("L")
    else:
        return data
    output = io.BytesIO()
    image.save(output, format="PNG", dpi=(dpi, dpi))
    return output.getvalue()


def merge_scan_pages(pages: list[bytes], page_sizes: list[tuple[int, int]] | None = None) -> bytes:
    """Combine scanned PDFs and images in order into one PDF."""
    try:
        import pymupdf as fitz
    except ImportError:
        import fitz
    result = fitz.open()
    try:
        for index, data in enumerate(pages):
            if data.startswith(b"%PDF-"):
                with fitz.open(stream=data, filetype="pdf") as source:
                    result.insert_pdf(source)
            else:
                if data.startswith(b"\x89PNG\r\n\x1a\n"):
                    kind = "png"
                elif data.startswith(b"\xff\xd8\xff"):
                    kind = "jpeg"
                else:
                    raise ValueError("This image format cannot be added to a PDF")
                if page_sizes and index < len(page_sizes):
                    width, height = page_sizes[index]
                    page = result.new_page(width=width * 72 / 300, height=height * 72 / 300)
                    page.insert_image(page.rect, stream=data)
                else:
                    with fitz.open(stream=data, filetype=kind) as image:
                        pdf_bytes = image.convert_to_pdf()
                    with fitz.open(stream=pdf_bytes, filetype="pdf") as source:
                        result.insert_pdf(source)
        return result.tobytes(garbage=3, deflate=True)
    finally:
        result.close()


def iter_export_images(pages: list[bytes], png: bool):
    """Export source raster pixels directly; rasterize PDF pages at 300 dpi."""
    from PIL import Image
    import pymupdf as fitz
    for data in pages:
        if data.startswith(b"%PDF-"):
            with fitz.open(stream=data, filetype="pdf") as document:
                for page in document:
                    yield page.get_pixmap(dpi=300, alpha=False).tobytes("png" if png else "jpg")
            continue
        is_png = data.startswith(b"\x89PNG\r\n\x1a\n")
        is_jpeg = data.startswith(b"\xff\xd8\xff")
        if (png and is_png) or (not png and is_jpeg):
            yield data
            continue
        with Image.open(io.BytesIO(data)) as image:
            image.load()
            dpi = image.info.get("dpi")
            if not png and image.mode not in ("RGB", "L"):
                image = image.convert("L" if image.mode == "1" else "RGB")
            output = io.BytesIO()
            options = {"dpi": dpi} if dpi else {}
            if not png:
                options["quality"] = 95
            image.save(output, format="PNG" if png else "JPEG", **options)
            yield output.getvalue()


# --------------------------------------------------------------------------- #
# Discovery
# --------------------------------------------------------------------------- #

class ScannerSignals(QObject):
    printer_found = pyqtSignal(str, str)   # name, url
    status = pyqtSignal(str)
    image = pyqtSignal(bytes)
    error = pyqtSignal(str)
    scan_done = pyqtSignal()
    partial_image = pyqtSignal(bytes, float)
    capabilities = pyqtSignal(int, str, object, str)


class DiscoveryListener:
    def __init__(self, signals: ScannerSignals):
        self.signals = signals
        self.zc = Zeroconf()
        self.browsers = []
        self.printers: dict[str, str] = {}
        self.lock = threading.Lock()
        for svc in ("_uscan._tcp.local.", "_uscans._tcp.local."):
            self.browsers.append(ServiceBrowser(self.zc, svc, self))

    @staticmethod
    def _display_name(service_name: str) -> str:
        for suffix in ("._uscan._tcp.local.", "._uscans._tcp.local."):
            if service_name.endswith(suffix):
                return service_name[: -len(suffix)]
        return service_name

    def remove_service(self, zc, type_, name):
        pass

    def update_service(self, zc, type_, name):
        self.add_service(zc, type_, name)

    def add_service(self, zc, type_, name):
        info = zc.get_service_info(type_, name)
        if not info:
            return

        display = self._display_name(name)
        # mDNS has already resolved the service: use its returned address
        # instead of asking Windows DNS to resolve the .local name again.
        addresses = info.parsed_scoped_addresses()
        usable = []
        for address in addresses:
            try:
                ip = ipaddress.ip_address(address.split("%", 1)[0])
            except ValueError:
                continue
            if ip.version == 6 and ip.is_link_local and "%" not in address:
                continue
            usable.append((ip.version, address))
        if usable:
            _, address = min(usable, key=lambda item: item[0])
            host = f"[{quote(address, safe=':')}]" if ":" in address else address
        else:
            host = info.server.rstrip(".")
        port = info.port
        if "uscans" in type_ or port == 443:
            url = f"https://{host}:{port}"
        else:
            url = f"http://{host}:{port}"

        with self.lock:
            existing = self.printers.get(display)
            # Keep the plain-HTTP endpoint if we already have it.
            if existing and existing.startswith("http://") and url.startswith("https://"):
                return
            self.printers[display] = url
        self.signals.printer_found.emit(display, url)

    def close(self):
        for b in self.browsers:
            b.cancel()
        self.zc.close()


# --------------------------------------------------------------------------- #
# Small widgets
# --------------------------------------------------------------------------- #

class ScanCanvas(QWidget):
    """Page outline and indeterminate scan line; reveal only received content."""
    def __init__(self):
        super().__init__()
        self.pixmap = None
        self.ratio = 2481 / 3508
        self.busy = False
        self.reveal = 1.0
        self.phase = 0
        self.partial_pixmap = None
        self.partial_edge = 0.0
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.tick)
        self.status_label = QLabel(self)
        self.status_label.setObjectName("floatingStatus")
        self.status_label.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        self.status_timer = QTimer(self)
        self.status_timer.setSingleShot(True)
        self.status_timer.timeout.connect(self.status_label.hide)

    def set_status(self, text, state):
        self.status_timer.stop()
        self.status_label.setText(text)
        self.status_label.setToolTip(text)
        self.status_label.adjustSize()
        self._position_status()
        self.status_label.show()
        self.status_label.raise_()
        if state == "ready":
            self.status_timer.start(5000)

    def _position_status(self):
        self.status_label.move(max(0, (self.width() - self.status_label.width()) // 2),
                               max(0, self.height() - self.status_label.height() - 12))

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._position_status()

    def tick(self):
        if self.busy:
            self.phase = (self.phase + 0.012) % 1.0
        elif self.reveal < 1:
            self.reveal = min(1.0, self.reveal + 0.035)
            if self.reveal == 1:
                self.timer.stop()
        self.update()

    def start_scan(self, ratio):
        self.ratio = ratio
        self.busy = True
        self.phase = 0
        self.partial_pixmap = None
        self.partial_edge = 0.0
        self.timer.start(16)
        self.update()

    def finish_scan(self, pixmap):
        self.pixmap = pixmap
        start_edge = self.partial_edge if self.busy and self.partial_pixmap is not None else 0
        self.busy = False
        self.reveal = start_edge
        self.timer.start(16)
        self.update()

    def cancel_scan(self):
        self.busy = False
        self.reveal = 1
        self.timer.stop()
        self.update()

    def show_partial(self, pixmap, edge):
        if self.busy and edge >= self.partial_edge:
            self.partial_pixmap = pixmap
            self.partial_edge = edge
            self.update()

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform)
        ratio = self.ratio if self.busy or self.pixmap is None else self.pixmap.width() / self.pixmap.height()
        w = min(max(1, self.width() - 16), max(1, self.height() - 16) * ratio)
        h = w / ratio
        rect = QRectF((self.width() - w) / 2, (self.height() - h) / 2, w, h)
        if self.busy and self.partial_pixmap is not None:
            painter.save()
            painter.setClipRect(QRectF(rect.x(), rect.y(), rect.width(), rect.height() * self.partial_edge))
            painter.drawPixmap(rect, self.partial_pixmap, QRectF(self.partial_pixmap.rect()))
            painter.restore()
        elif not self.busy and self.pixmap is not None:
            painter.save()
            painter.setClipRect(QRectF(rect.x(), rect.y(), rect.width(), rect.height() * self.reveal))
            painter.drawPixmap(rect, self.pixmap, QRectF(self.pixmap.rect()))
            painter.restore()
        if self.busy or self.reveal < 1 or self.pixmap is None:
            painter.setPen(QPen(QColor("#8caeff"), 1.5))
            painter.drawRect(rect)
        if self.busy or self.reveal < 1:
            progress = (self.partial_edge if self.partial_pixmap is not None else self.phase) if self.busy else self.reveal
            y = rect.top() + rect.height() * progress
            painter.setPen(QPen(QColor("#8caeff"), 2))
            painter.drawLine(int(rect.left()), int(y), int(rect.right()), int(y))


class StyledCombo(QComboBox):
    def paintEvent(self, event):
        super().paintEvent(event)
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(QPen(QColor("#b6c8dd"), 1.8))
        x, y = self.width() - 21, self.height() / 2
        painter.drawLine(int(x - 5), int(y - 2), int(x), int(y + 3))
        painter.drawLine(int(x), int(y + 3), int(x + 5), int(y - 2))


class PrinterCard(QWidget):
    """Two-line card: printer name + endpoint."""

    def __init__(self, name: str, url: str):
        super().__init__()
        self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        self.setFixedHeight(58)

        layout = QVBoxLayout(self)
        layout.setContentsMargins(12, 7, 12, 7)
        layout.setSpacing(2)

        self.name = QLabel(name)
        self.name.setObjectName("cardTitle")
        self.url = QLabel(url)
        self.url.setObjectName("cardUrl")
        layout.addWidget(self.name)
        layout.addWidget(self.url)


# --------------------------------------------------------------------------- #
# Main window
# --------------------------------------------------------------------------- #

STYLE = """
QWidget { background: #0d1a33; color: #f5f7fb; font-family: "Segoe UI"; font-size: 14px; }
QLabel { background: transparent; }
QFrame#header { background: #14233d; border-bottom: 1px solid #293a56; }
QFrame#sidebar { background: #16253f; border-left: 1px solid #293a56; }
QLabel#appTitle { font-size: 22px; font-weight: 700; color: #cff3a4; }
QLabel#sectionTitle { font-size: 14px; font-weight: 600; }
QLabel#muted, QLabel#cardUrl { color: #9daec4; font-size: 12px; }
QLabel#floatingStatus { color: #f5f7fb; background: #30425d; border: 1px solid #526580; border-radius: 12px; padding: 6px 12px; font-size: 12px; }
QPushButton#scannerSelector { padding: 5px 10px; }
QLabel#cardTitle { font-weight: 600; }
QListWidget { background: #101f38; border: 1px solid #34445d; border-radius: 8px; outline: none; }
QListWidget::item { border-radius: 8px; margin: 3px; }
QListWidget::item:selected { background: #304660; }
QLineEdit, QComboBox { background: #22324c; border: 1px solid #53617a; border-radius: 7px; padding: 9px 11px; min-height: 22px; }
QComboBox::drop-down { border: none; width: 28px; }
QComboBox::down-arrow { image: none; }
QComboBox:hover { border-color: #a7bad1; }
QComboBox:focus { border-color: #b7e88c; }
QComboBox QAbstractItemView { background: #22324c; border: 1px solid #53617a; selection-background-color: #405570; outline: none; padding: 4px; }
QComboBox QAbstractItemView::item { min-height: 34px; padding: 4px 10px; }
QPushButton { background: #22324c; border: 1px solid #53617a; border-radius: 8px; padding: 9px 14px; }
QPushButton:hover { background: #30435f; }
QPushButton:disabled { color: #758399; background: #1b2940; border-color: #34445a; }
QPushButton#primary { background: #cdf3a1; color: #102039; border: none; font-size: 16px; font-weight: 700; min-height: 30px; }
QPushButton#primary:hover { background: #dcffb5; }
QPushButton#primary:disabled { background: #526b54; color: #a2b3a3; }
QPushButton#segment { border-radius: 15px; }
QPushButton#segment:checked { background: #cdf3a1; color: #102039; font-weight: 600; border-color: #cdf3a1; }
QPushButton#ghost { background: transparent; border: none; color: #a5b4c8; padding: 4px; }
QProgressBar { background: #30415b; border: none; border-radius: 3px; max-height: 5px; }
QProgressBar::chunk { background: #cdf3a1; border-radius: 3px; }
QTextEdit { background: #101f38; border: 1px solid #34445d; }
"""

class ScannerApp(QWidget):
    def __init__(self):
        super().__init__()
        self.setWindowTitle(f"eScan {__version__} — eSCL Scanner")
        self.resize(1080, 720)
        self.setMinimumSize(880, 600)

        self.signals = ScannerSignals()
        self.signals.printer_found.connect(self._on_printer_found)
        self.signals.status.connect(self._on_status)
        self.signals.image.connect(self._on_image)
        self.signals.error.connect(self._on_error)
        self.signals.scan_done.connect(self._on_scan_done)
        self.signals.partial_image.connect(self._on_partial_image)
        self.signals.capabilities.connect(self._on_capabilities)

        self.printers: dict[str, str] = {}
        self.selected_name: str | None = None
        self.selected_url: str | None = None
        self.last_scan: bytes | None = None
        self.pages: list[bytes] = []
        self.page_sizes: list[tuple[int, int]] = []
        self.scan_area = (2481, 3508)
        self.page_previews: list[QPixmap] = []
        self.page_index = 0
        self.scan_add_page = False
        self.scan_saved = True
        self.last_is_pdf = False
        self.preview_pixmap: QPixmap | None = None
        self.log_lines: list[str] = []
        self.scanning = False
        self.capability_generation = 0
        self.capabilities_loading = False
        self.capabilities = None
        self.capabilities_fallback = False
        self.pending_endpoint = None

        self._build_ui()
        self._log("Ready. Looking for scanners on your network…")
        self.discovery = DiscoveryListener(self.signals)
        self._refresh_button_state()

    # ---------------------------------------------------------------- UI --- #
    def _build_ui(self):
        root = QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)
        header = QFrame()
        header.setObjectName("header")
        bar = QHBoxLayout(header)
        bar.setContentsMargins(18, 5, 18, 5)
        title = QLabel("eScan")
        title.setObjectName("appTitle")
        bar.addWidget(title)
        bar.addSpacing(20)
        self.scanner_btn = QPushButton("Choose a scanner  ▾")
        self.scanner_btn.setObjectName("scannerSelector")
        self.scanner_btn.clicked.connect(self._show_scanners)
        bar.addWidget(self.scanner_btn)
        bar.addStretch()
        root.addWidget(header)

        body = QHBoxLayout()
        body.setContentsMargins(0, 0, 0, 0)
        body.setSpacing(0)
        preview_layout = QVBoxLayout()
        preview_layout.setContentsMargins(8, 6, 8, 6)
        self.preview = ScanCanvas()
        self.preview.setMinimumSize(0, 0)
        self.preview.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Ignored)
        preview_layout.addWidget(self.preview, 1)
        self.page_navigation = QWidget()
        page_nav = QHBoxLayout(self.page_navigation)
        page_nav.setContentsMargins(0, 0, 0, 0)
        page_nav.addStretch()
        self.previous_page_btn = QPushButton("‹")
        self.previous_page_btn.setAccessibleName("Previous page")
        self.previous_page_btn.clicked.connect(lambda: self._show_page(self.page_index - 1))
        self.page_label = QLabel()
        self.page_label.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.page_label.setMinimumWidth(90)
        self.next_page_btn = QPushButton("›")
        self.next_page_btn.setAccessibleName("Next page")
        self.next_page_btn.clicked.connect(lambda: self._show_page(self.page_index + 1))
        page_nav.addWidget(self.previous_page_btn)
        page_nav.addWidget(self.page_label)
        page_nav.addWidget(self.next_page_btn)
        page_nav.addStretch()
        self.page_navigation.hide()
        preview_layout.addWidget(self.page_navigation)
        self.status_label = self.preview.status_label
        self.preview.set_status("Looking for scanners…", "idle")
        body.addLayout(preview_layout, 1)

        sidebar = QFrame()
        sidebar.setObjectName("sidebar")
        sidebar.setFixedWidth(300)
        settings = QVBoxLayout(sidebar)
        settings.setContentsMargins(24, 28, 24, 24)
        settings.setSpacing(10)
        def field_label(text):
            label = QLabel(text)
            label.setObjectName("sectionTitle")
            return label
        settings.addWidget(field_label("Scan area"))
        self.area_combo = StyledCombo()
        self.area_combo.addItem("A4", (2481, 3508))
        self.area_combo.addItem("Letter", (2550, 3300))
        settings.addWidget(self.area_combo)
        settings.addSpacing(16)
        settings.addWidget(field_label("Output"))
        self.color_combo = StyledCombo()
        self.color_combo.addItem("Color", "RGB24")
        self.color_combo.addItem("Grayscale", "Grayscale8")
        self.color_combo.currentIndexChanged.connect(self._output_changed)
        settings.addWidget(self.color_combo)
        settings.addSpacing(16)
        settings.addWidget(field_label("Resolution"))
        self.dpi_combo = StyledCombo()
        for dpi in (75, 150, 200, 300, 600):
            self.dpi_combo.addItem(f"{dpi} dpi", dpi)
        self.dpi_combo.setCurrentIndex(3)
        settings.addWidget(self.dpi_combo)
        settings.addStretch()
        self.progress = QProgressBar()
        self.progress.setRange(0, 0)
        self.progress.setTextVisible(False)
        self.progress.hide()
        settings.addWidget(self.progress)
        self.new_document_btn = QPushButton("Start new document")
        self.new_document_btn.setObjectName("ghost")
        self.new_document_btn.setToolTip("Scan a new document")
        self.new_document_btn.clicked.connect(lambda: self.start_scan(add_page=False))
        settings.addWidget(self.new_document_btn)
        actions = QHBoxLayout()
        self.scan_btn = QPushButton("Scan")
        self.scan_btn.setObjectName("primary")
        self.scan_btn.clicked.connect(lambda: self.start_scan(add_page=False))
        self.save_btn = QPushButton("Save")
        self.save_btn.setObjectName("primary")
        self.save_btn.clicked.connect(self.save_scan)
        self.new_scan_btn = QPushButton("+")
        self.new_scan_btn.setFixedSize(50, 50)
        self.new_scan_btn.setToolTip("Add a page to this document")
        self.new_scan_btn.setAccessibleName("Add a page to this document")
        self.new_scan_btn.clicked.connect(lambda: self.start_scan(add_page=True))
        actions.addWidget(self.scan_btn, 1)
        actions.addWidget(self.save_btn, 1)
        actions.addWidget(self.new_scan_btn)
        settings.addLayout(actions)
        body.addWidget(sidebar)
        root.addLayout(body, 1)

        self.scanner_dialog = QDialog(self)
        self.scanner_dialog.setWindowTitle("Scanners")
        self.scanner_dialog.resize(480, 480)
        dialog = QVBoxLayout(self.scanner_dialog)
        dialog.setContentsMargins(20, 20, 20, 20)
        dialog.addWidget(field_label("Choose a scanner"))
        hint = QLabel("Scanners on your network")
        hint.setObjectName("muted")
        dialog.addWidget(hint)
        self.printer_list = QListWidget()
        self.printer_list.itemClicked.connect(self._on_printer_clicked)
        dialog.addWidget(self.printer_list, 1)
        manual = QHBoxLayout()
        self.manual_edit = QLineEdit()
        self.manual_edit.setPlaceholderText("Scanner address, e.g. http://192.168.1.10:8080")
        self.manual_edit.returnPressed.connect(self._add_manual)
        add = QPushButton("Add")
        add.clicked.connect(self._add_manual)
        manual.addWidget(self.manual_edit, 1)
        manual.addWidget(add)
        dialog.addLayout(manual)
        dialog_actions = QHBoxLayout()
        self.refresh_btn = QPushButton("Refresh")
        self.refresh_btn.clicked.connect(self._restart_discovery)
        dialog_actions.addWidget(self.refresh_btn)
        self.retry_settings_btn = QPushButton("Retry settings")
        self.retry_settings_btn.clicked.connect(self._retry_capabilities)
        dialog_actions.addWidget(self.retry_settings_btn)
        self.info_btn = QPushButton("Scanner info")
        self.info_btn.clicked.connect(self.show_info)
        dialog_actions.addWidget(self.info_btn)
        details = QPushButton("Details")
        details.clicked.connect(self.show_log)
        dialog_actions.addWidget(details)
        dialog.addLayout(dialog_actions)
        scan_shortcut = QShortcut(QKeySequence("Ctrl+Return"), self)
        scan_shortcut.activated.connect(lambda: self.start_scan(add_page=bool(self.pages)))
        save_shortcut = QShortcut(QKeySequence("Ctrl+S"), self)
        save_shortcut.activated.connect(self.save_scan)

    def _output_changed(self, index):
        if self.capabilities and self.color_combo.currentData():
            self._populate_resolutions(self.color_combo.currentData())

    def _current_mode(self):
        return self.color_combo.currentData()

    def _populate_resolutions(self, mode):
        previous = self.dpi_combo.currentData()
        values = sorted({dpi for modes, dpis in self.capabilities["profiles"] if mode in modes for dpi in dpis})
        self.dpi_combo.clear()
        for dpi in values:
            self.dpi_combo.addItem(f"{dpi} dpi", dpi)
        chosen = previous if previous in values else (300 if 300 in values else (values[0] if values else None))
        if chosen is not None:
            self.dpi_combo.setCurrentIndex(self.dpi_combo.findData(chosen))

    def _load_capabilities(self, name, url, generation):
        parsed = urlparse(url)
        endpoints = [url]
        if "hp" in name.lower() and parsed.scheme == "https" and parsed.port in (None, 443):
            hostname = parsed.hostname or ""
            host = f"[{hostname}]" if ":" in hostname else hostname
            endpoints.append(f"http://{host}:8080")
        last_error = ""
        for attempt in range(3):
            if generation != self.capability_generation:
                return
            for actual in endpoints:
                if generation != self.capability_generation:
                    return
                try:
                    response = requests.get(actual + "/eSCL/ScannerCapabilities", timeout=8, verify=False)
                    response.raise_for_status()
                    caps = parse_capabilities(response.content)
                    self.signals.capabilities.emit(generation, actual, caps, "")
                    return
                except requests.exceptions.HTTPError as exc:
                    last_error = str(exc)
                    if exc.response is None or exc.response.status_code not in (408, 429, 500, 502, 503, 504):
                        self.signals.capabilities.emit(generation, url, None, last_error)
                        return
                    break
                except requests.exceptions.RequestException as exc:
                    last_error = str(exc)
                except (ValueError, ET.ParseError) as exc:
                    self.signals.capabilities.emit(generation, url, None, str(exc))
                    return
            if attempt < 2:
                time.sleep(0.5 * (attempt + 1))
        self.signals.capabilities.emit(generation, url, None, last_error)

    def _on_capabilities(self, generation, actual, caps, error):
        if generation != self.capability_generation:
            return
        self.capabilities_loading = False
        self.selected_url = actual
        self.capabilities_fallback = caps is None
        if caps is None:
            self._log("Could not read scanner capabilities: " + error)
            caps = {"width": 2481, "height": 3508, "profiles": [({"RGB24", "Grayscale8"}, [300])]}
            self._set_status("Scanner settings unavailable; using basic A4 / 300 dpi defaults", "error")
        else:
            self._set_status("Scanner ready", "ready")
        self.capabilities = caps
        self.area_combo.clear()
        w, h = caps["width"], caps["height"]
        self.area_combo.addItem("Entire scan area", (w, h))
        for label, width, height in (("Letter (8.5 × 11 in)", 2550, 3300), ("A4 (210 × 297 mm)", 2481, 3508), ("4 × 6 in (10 × 15 cm)", 1200, 1800), ("5 × 7 in (13 × 18 cm)", 1500, 2100)):
            if width <= w and height <= h:
                self.area_combo.addItem(label, (width, height))
        modes = set().union(*(profile[0] for profile in caps["profiles"]))
        self.color_combo.blockSignals(True)
        self.color_combo.clear()
        for label, mode in (("Color", "RGB24"), ("Grayscale", "Grayscale8"), ("Black and white", "BlackAndWhite1")):
            if mode in modes:
                self.color_combo.addItem(label, mode)
        self.color_combo.blockSignals(False)
        if self.color_combo.count():
            self._populate_resolutions(self.color_combo.currentData())
        else:
            self.dpi_combo.clear()
            self._set_status("No supported output modes reported by this scanner", "error")
        self._refresh_button_state()

    def _show_scanners(self):
        self.scanner_dialog.exec()

    def _retry_capabilities(self):
        if self.selected_name and self.selected_url and not self.scanning:
            self._select_printer(self.selected_name, self.selected_url)

    # ---------------------------------------------------------- discovery --- #
    def _restart_discovery(self):
        try:
            self.discovery.close()
        except Exception:
            pass
        self.printers.clear()
        self.printer_list.clear()
        self.selected_name = None
        self.selected_url = None
        self.capability_generation += 1
        self.capabilities_loading = False
        self.capabilities = None
        self.capabilities_fallback = False
        self.pending_endpoint = None
        self.scanner_btn.setText("Choose a scanner  ▾")
        self._refresh_button_state()
        self.discovery = DiscoveryListener(self.signals)
        self._log("Refreshing discovery…")
        self._set_status("Looking for scanners…", "scanning")

    def _add_manual(self):
        text = self.manual_edit.text().strip()
        if not text:
            return
        if "://" not in text:
            text = "http://" + text
        url = normalize_base(text)
        host = host_of(url)
        # Don't add a second card for a printer already discovered.
        for existing_name, existing_url in self.printers.items():
            if host_of(existing_url) == host:
                self._select_printer(existing_name, existing_url)
                self.manual_edit.clear()
                return
        name = f"Manual — {host}"
        self.printers[name] = url
        self._rebuild_printer_list()
        self._select_printer(name, url)
        self.manual_edit.clear()
        self._log(f"Added manual printer {url}")

    def _on_printer_found(self, name: str, url: str):
        existing = self.printers.get(name)
        if existing and existing.startswith("http://") and url.startswith("https://"):
            return

        # Merge a manual entry with the same host into the discovered name.
        host = host_of(url)
        was_selected = self.selected_name == name
        for other_name, other_url in list(self.printers.items()):
            if other_name != name and host_of(other_url) == host:
                if other_url.startswith("http://") and url.startswith("https://"):
                    return
                del self.printers[other_name]
                if self.selected_name == other_name:
                    self.selected_name = name
                    self.scanner_btn.setText(name + "  ▾")
                    was_selected = True

        self.printers[name] = url
        self._rebuild_printer_list()
        self._log(f"Found {name} at {url}")
        if not self.selected_name:
            self._select_printer(name, url)
        elif was_selected and self.selected_url != normalize_base(url):
            # A later HTTP advertisement may replace an HTTPS endpoint whose
            # settings request is still in flight or already failed.
            should_retry = self.capabilities_loading or self.capabilities_fallback
            if should_retry:
                if self.scanning:
                    self.pending_endpoint = (name, url)
                else:
                    self._select_printer(name, url)
        self._refresh_button_state()

    def _rebuild_printer_list(self):
        self.printer_list.clear()
        for name in sorted(self.printers):
            url = self.printers[name]
            item = QListWidgetItem()
            item.setSizeHint(QSize(0, 62))
            item.setData(Qt.ItemDataRole.UserRole, (name, url))
            self.printer_list.addItem(item)
            self.printer_list.setItemWidget(item, PrinterCard(name, url))
            if name == self.selected_name:
                item.setSelected(True)
                self.printer_list.setCurrentItem(item)

    def _on_printer_clicked(self, item: QListWidgetItem):
        data = item.data(Qt.ItemDataRole.UserRole)
        if data:
            name, url = data
            already_selected = name == self.selected_name and (self.capabilities_loading or (self.capabilities and not self.capabilities_fallback))
            if not already_selected:
                self._select_printer(name, url)
            self.scanner_dialog.accept()

    def _select_printer(self, name: str, url: str):
        self.selected_name = name
        self.selected_url = normalize_base(url)
        self.capability_generation += 1
        self.capabilities_loading = True
        self.capabilities = None
        self.capabilities_fallback = False
        self._set_status("Loading scanner settings…", "idle")
        threading.Thread(target=self._load_capabilities, args=(name, self.selected_url, self.capability_generation), daemon=True).start()
        self.scanner_btn.setText(name + "  ▾")
        for i in range(self.printer_list.count()):
            item = self.printer_list.item(i)
            data = item.data(Qt.ItemDataRole.UserRole)
            item.setSelected(bool(data and data[0] == name))
        self._refresh_button_state()

    def _refresh_button_state(self):
        has_printer = bool(self.selected_url) and not self.capabilities_loading and bool(self.capabilities) and bool(self.color_combo.count()) and bool(self.dpi_combo.count())
        has_scan = bool(self.last_scan)
        self.scan_btn.setVisible(not has_scan)
        self.save_btn.setVisible(has_scan)
        self.new_scan_btn.setVisible(has_scan)
        self.new_document_btn.setVisible(has_scan)
        self.scan_btn.setEnabled(has_printer and not self.scanning)
        self.new_scan_btn.setEnabled(has_printer and not self.scanning)
        self.new_document_btn.setEnabled(has_printer and not self.scanning)
        self.save_btn.setEnabled(has_scan and not self.scanning)
        self.scanner_btn.setEnabled(not self.scanning)
        self.info_btn.setEnabled(has_printer)
        self.retry_settings_btn.setEnabled(bool(self.selected_url) and not self.scanning and not self.capabilities_loading)
        for control in (self.area_combo, self.color_combo, self.dpi_combo):
            control.setEnabled(has_printer and not self.scanning)
        self.page_navigation.setVisible(len(self.pages) > 1)
        self.page_label.setText(f"{self.page_index + 1} / {len(self.pages)}")
        self.previous_page_btn.setEnabled(not self.scanning and self.page_index > 0)
        self.next_page_btn.setEnabled(not self.scanning and self.page_index < len(self.pages) - 1)

    def _show_page(self, index):
        if self.scanning or not 0 <= index < len(self.page_previews):
            return
        self.page_index = index
        self.preview.pixmap = self.page_previews[index]
        self.preview.cancel_scan()
        self._refresh_button_state()

    # ------------------------------------------------------------- status --- #
    def _log(self, text: str):
        self.log_lines.append(text)

    def _set_status(self, text: str, state: str = "idle"):
        self.preview.set_status(text, state)

    def _on_status(self, text: str):
        self._log(text)
        self._set_status(text, "scanning")

    def _on_error(self, text: str):
        self._log("ERROR: " + text)
        self.progress.hide()
        self.preview.cancel_scan()
        self._set_status("Scan failed", "error")
        QMessageBox.warning(self, "Scan failed", text)

    # --------------------------------------------------------------- scan --- #
    def start_scan(self, add_page=False):
        if self.scanning or self.capabilities_loading or not self.capabilities or self.color_combo.currentData() is None or self.dpi_combo.currentData() is None:
            return
        if not self.selected_url:
            QMessageBox.information(self, "No printer", "Select a printer first.")
            return
        if self.pages and not add_page and not self.scan_saved:
            answer = QMessageBox.question(
                self, "Start a new document?",
                "The current document has not been saved. Starting a new one will replace it after the scan succeeds. Continue?",
                QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No,
                QMessageBox.StandardButton.No,
            )
            if answer != QMessageBox.StandardButton.Yes:
                return
        mode = self._current_mode()
        dpi = self.dpi_combo.currentData()
        width, height = self.area_combo.currentData()
        scanner_mode = mode
        if mode == "BlackAndWhite1" and any("Grayscale8" in modes and dpi in dpis for modes, dpis in self.capabilities["profiles"]):
            scanner_mode = "Grayscale8"
        formats = self.capabilities.get("formats", set())
        use_jpeg = "image/jpeg" in formats and scanner_mode != "BlackAndWhite1"
        if scanner_mode == "BlackAndWhite1" and formats and "application/pdf" not in formats:
            QMessageBox.warning(self, "Output unavailable", "This scanner does not report a compatible format for black-and-white scanning at this resolution.")
            return
        settings = build_settings(
            dpi, scanner_mode, width, height, jpeg=use_jpeg,
            document_format="application/pdf" if scanner_mode == "BlackAndWhite1" and "application/pdf" in formats else None,
            format_ext=self.capabilities.get("format_ext", False),
        )
        self.scanning = True
        self.scan_area = (width, height)
        self.scan_add_page = add_page and bool(self.pages)
        self._refresh_button_state()
        self.progress.show()
        self.preview.start_scan(width / height)
        self._set_status("Starting scan…", "scanning")
        self._log(f"Scanning at {dpi} dpi / {self.color_combo.currentText()} (scanner mode {scanner_mode})")
        threading.Thread(
            target=self._scan_worker,
            args=(self.selected_url, settings, mode, dpi, width, height),
            daemon=True,
        ).start()

    def _scan_worker(self, base: str, settings: str, mode: str, dpi: int, width: int, height: int):
        try:
            r = None
            for attempt in range(10):
                self.signals.status.emit("Starting scan…")
                r = requests.post(
                    base + "/eSCL/ScanJobs",
                    data=settings,
                    headers={"Content-Type": "text/xml"},
                    timeout=30,
                    verify=False,
                )
                if r.status_code in (200, 201):
                    break
                if r.status_code in (409, 503):
                    time.sleep(3)
                    continue
                break
            if r is None or r.status_code not in (200, 201):
                self.signals.error.emit(
                    f"Printer rejected the scan ({r.status_code}).\n{r.text[:300]}"
                )
                return

            job_url = r.headers.get("Location")
            if not job_url:
                self.signals.error.emit("Printer did not return a job URL.")
                return
            if not job_url.startswith("http"):
                job_url = base + job_url

            # HP eSCL returns 405 for GET on the job URL; fetch the document
            # directly and retry until the page is ready.
            self.signals.status.emit("Scanning…")
            img_url = job_url.rstrip("/") + "/NextDocument"
            last_transfer_error = ""
            for _ in range(90):
                try:
                    with requests.get(img_url, timeout=60, verify=False, stream=True) as ir:
                        if ir.status_code == 200:
                            self.signals.status.emit("Transferring scan…")
                            data = bytearray()
                            last_preview = 0.0
                            for chunk in ir.iter_content(chunk_size=8192):
                                data.extend(chunk)
                                now = time.monotonic()
                                if now - last_preview >= 0.6:
                                    last_preview = now
                                    partial = decode_partial_jpeg(bytes(data), mode=mode)
                                    if partial:
                                        self.signals.partial_image.emit(*partial)
                            if data:
                                self.signals.status.emit("Checking scan…")
                                result = validate_and_convert_scan(bytes(data), mode, dpi, width, height)
                                self.signals.image.emit(result)
                                return
                        elif ir.status_code not in (202, 404, 409, 503):
                            raise ValueError(f"Scanner returned HTTP {ir.status_code} while retrieving the page.")
                except requests.exceptions.RequestException as exc:
                    last_transfer_error = str(exc)
                time.sleep(1)
            self.signals.error.emit("Timed out waiting for the scanned page." + (f"\n{last_transfer_error}" if last_transfer_error else ""))
        except Exception as e:
            self.signals.error.emit(str(e))
        finally:
            self.signals.scan_done.emit()

    # -------------------------------------------------------------- image --- #
    def _on_partial_image(self, data: bytes, edge: float):
        pixmap = QPixmap()
        if self.scanning and pixmap.loadFromData(data):
            self.preview.show_partial(pixmap, edge)

    def _on_image(self, data: bytes):
        is_pdf = data[:5] == b"%PDF-"
        try:
            if is_pdf:
                try:
                    import pymupdf as fitz
                except ImportError:
                    import fitz
                doc = fitz.open(stream=data, filetype="pdf")
                page = doc[0]
                pix = page.get_pixmap(dpi=150)
                preview_bytes = pix.tobytes("png")
                doc.close()
            else:
                preview_bytes = data

            pix = QPixmap()
            if not pix.loadFromData(preview_bytes):
                raise ValueError("Unsupported or invalid image data")
            self.last_scan = data
            self.last_is_pdf = is_pdf
            if self.scan_add_page:
                self.pages.append(data)
                self.page_sizes.append(self.scan_area)
                self.page_previews.append(pix)
            else:
                self.pages = [data]
                self.page_sizes = [self.scan_area]
                self.page_previews = [pix]
            self.page_index = len(self.pages) - 1
            self.scan_saved = False
            self.preview_pixmap = pix
            self.preview.finish_scan(pix)
            self._refresh_button_state()
            count = len(self.pages)
            self._set_status(f"Page {count} ready — {'save your document or add another page' if count > 1 else 'save or add a page'}", "ready")
            self._log(f"Got scan: {len(data)} bytes ({'PDF' if self.last_is_pdf else 'image'})")
        except Exception as e:
            self.signals.error.emit(f"Could not render preview: {e}")

    def _resize_preview(self):
        self.preview.update()

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._resize_preview()

    def _on_scan_done(self):
        self.scanning = False
        self.progress.hide()
        if self.pending_endpoint:
            name, url = self.pending_endpoint
            self.pending_endpoint = None
            if self.selected_name == name:
                self._select_printer(name, url)
        self._refresh_button_state()

    def save_scan(self):
        if not self.last_scan:
            return
        path, selected_filter = QFileDialog.getSaveFileName(
            self, "Save document", "scan.pdf", "PDF document (*.pdf);;PNG images (*.png);;JPEG images (*.jpg *.jpeg)"
        )
        if not path:
            return
        try:
            target = Path(path)
            if selected_filter.startswith("PDF"):
                if target.suffix.lower() != ".pdf":
                    target = target.with_suffix(".pdf")
                if target != Path(path) and target.exists():
                    if QMessageBox.question(self, "Replace existing file?", f"{target.name} already exists. Replace it?", QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No, QMessageBox.StandardButton.No) != QMessageBox.StandardButton.Yes:
                        return
                data = self.pages[0] if len(self.pages) == 1 and self.pages[0].startswith(b"%PDF-") else merge_scan_pages(self.pages, self.page_sizes)
                target.write_bytes(data)
                message = f"Saved to {target}"
            else:
                import pymupdf as fitz
                is_png = selected_filter.startswith("PNG")
                suffix = ".png" if is_png else ".jpg"
                if target.suffix.lower() not in ((".png",) if is_png else (".jpg", ".jpeg")):
                    target = target.with_suffix(suffix)
                page_count = 0
                for data in self.pages:
                    if data.startswith(b"%PDF-"):
                        with fitz.open(stream=data, filetype="pdf") as doc:
                            page_count += len(doc)
                    else:
                        page_count += 1
                targets = [target] if page_count == 1 else [target.with_name(f"{target.stem}-{i + 1:03d}{target.suffix}") for i in range(page_count)]
                existing = [item for item in targets if item.exists()]
                if existing and (len(targets) > 1 or target != Path(path)):
                    answer = QMessageBox.question(
                        self, "Replace existing images?",
                        f"{len(existing)} image(s) already exist. Replace them?",
                        QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No,
                        QMessageBox.StandardButton.No,
                    )
                    if answer != QMessageBox.StandardButton.Yes:
                        return
                for image_bytes, output in zip(iter_export_images(self.pages, is_png), targets):
                    output.write_bytes(image_bytes)
                message = f"Saved {len(targets)} image(s) to {target.parent}"
            self.scan_saved = True
            self._log(message)
            self._set_status(message, "ready")
        except Exception as e:
            self._log("Save failed: " + str(e))
            self._set_status("Save failed", "error")
            QMessageBox.warning(self, "Save failed", str(e))

    # --------------------------------------------------------------- info --- #
    def show_info(self):
        if not self.selected_url:
            return
        try:
            r = requests.get(
                self.selected_url + "/eSCL/ScannerCapabilities",
                timeout=10,
                verify=False,
            )
            body = r.text
        except Exception as e:
            body = str(e)
        self._show_text_dialog("Printer info", body)

    def show_log(self):
        self._show_text_dialog("Details", "\n".join(self.log_lines))

    def _show_text_dialog(self, title: str, text: str):
        dlg = QDialog(self)
        dlg.setWindowTitle(title)
        dlg.resize(720, 520)
        layout = QVBoxLayout(dlg)
        box = QTextEdit()
        box.setReadOnly(True)
        box.setPlainText(text)
        layout.addWidget(box)
        close = QPushButton("Close")
        close.clicked.connect(dlg.accept)
        layout.addWidget(close, 0, Qt.AlignmentFlag.AlignRight)
        dlg.exec()

    # -------------------------------------------------------------- close --- #
    def closeEvent(self, event):
        try:
            self.discovery.close()
        except Exception:
            pass
        super().closeEvent(event)


def main():
    app = QApplication(sys.argv)
    app.setStyle("Fusion")
    app.setStyleSheet(STYLE)

    import urllib3
    urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

    w = ScannerApp()
    w.show()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
