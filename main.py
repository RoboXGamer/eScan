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
from urllib.parse import urlparse

import requests
from zeroconf import ServiceBrowser, Zeroconf

from PyQt6.QtCore import Qt, QObject, QSize, pyqtSignal
from PyQt6.QtGui import QPixmap, QShortcut, QKeySequence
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
                   width: int = 2481, height: int = 3508) -> str:
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
<pwg:Version>2.0</pwg:Version>
<scan:Intent>Document</scan:Intent>
<pwg:ScanRegions><pwg:ScanRegion>
<pwg:XOffset>0</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>
<pwg:Width>{width}</pwg:Width><pwg:Height>{height}</pwg:Height>
<pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
</pwg:ScanRegion></pwg:ScanRegions>
<scan:InputSource>Platen</scan:InputSource>
<scan:ColorMode>{color}</scan:ColorMode>
<scan:XResolution>{dpi}</scan:XResolution><scan:YResolution>{dpi}</scan:YResolution>
</scan:ScanSettings>"""


SCAN_SETTINGS = build_settings()


def host_of(url: str) -> str:
    return (urlparse(url).hostname or "").lower()


def normalize_base(url: str) -> str:
    """Prefer plain HTTP eSCL. https:443 on these HP printers often fails TLS."""
    url = url.strip().rstrip("/")
    if not url:
        return url
    if url.startswith("https://"):
        rest = url[len("https://"):]
        host = rest.split("/", 1)[0]
        if host.endswith(":443"):
            host = host[:-4]
        # HP eSCL default port is 8080
        return f"http://{host}:8080"
    return url


# --------------------------------------------------------------------------- #
# Discovery
# --------------------------------------------------------------------------- #

class ScannerSignals(QObject):
    printer_found = pyqtSignal(str, str)   # name, url
    status = pyqtSignal(str)
    image = pyqtSignal(bytes)
    error = pyqtSignal(str)
    scan_done = pyqtSignal()


class DiscoveryListener:
    def __init__(self, signals: ScannerSignals):
        self.signals = signals
        self.zc = Zeroconf()
        self.browsers = []
        self.printers: dict[str, str] = {}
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
        pass

    def add_service(self, zc, type_, name):
        info = zc.get_service_info(type_, name)
        if not info:
            return

        display = self._display_name(name)
        host = info.server.rstrip(".")
        port = info.port
        if "uscans" in type_ or port == 443:
            url = f"https://{host}:{port}"
        else:
            url = f"http://{host}:{port}"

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
QWidget {
    background: #17171b;
    color: #e8e8ea;
    font-family: "Segoe UI", "Inter", sans-serif;
    font-size: 13px;
}
QLabel { background: transparent; }
QFrame#panel, QFrame#previewPanel {
    background: #1f1f26;
    border: 1px solid #2c2c35;
    border-radius: 12px;
}
QFrame#previewPanel {
    background: #101014;
}
QLabel#appTitle { font-size: 22px; font-weight: 700; }
QLabel#sectionTitle { font-size: 15px; font-weight: 600; }
QLabel#muted { color: #9a9aa3; }
QLabel#cardTitle { font-size: 13px; font-weight: 600; }
QLabel#cardUrl { font-size: 11px; color: #9a9aa3; }
QLabel#printerTitle { font-size: 18px; font-weight: 700; }
QLabel#pill {
    background: #26323d;
    color: #7cc7f5;
    border-radius: 10px;
    padding: 3px 10px;
    font-size: 11px;
    font-weight: 600;
}
QLabel#pill[state="scanning"] { background: #3a3020; color: #f5c76b; }
QLabel#pill[state="ready"] { background: #1e3a2a; color: #7ee2a8; }
QLabel#pill[state="error"] { background: #3a2020; color: #ff8f8f; }

QListWidget {
    background: transparent;
    border: none;
    outline: none;
}
QListWidget::item {
    background: #202027;
    border: 1px solid #2c2c35;
    border-radius: 10px;
    margin-bottom: 6px;
}
QListWidget::item:hover { background: #262630; }
QListWidget::item:selected {
    background: #0b3b57;
    border: 1px solid #0096d6;
}

QLineEdit, QComboBox {
    background: #202027;
    border: 1px solid #3a3a45;
    border-radius: 8px;
    padding: 8px 10px;
    selection-background-color: #0b3b57;
}
QComboBox::drop-down { border: none; width: 24px; }
QComboBox QAbstractItemView {
    background: #202027;
    border: 1px solid #3a3a45;
    selection-background-color: #0b3b57;
    outline: none;
}

QPushButton {
    background: #2a2a33;
    border: 1px solid #3a3a45;
    border-radius: 8px;
    padding: 9px 14px;
    color: #e8e8ea;
}
QPushButton:hover { background: #34343f; }
QPushButton:pressed { background: #1e1e24; }
QPushButton#primary {
    background: #0096d6;
    border: none;
    color: #ffffff;
    font-weight: 600;
}
QPushButton#primary:hover { background: #00a8ef; }
QPushButton#primary:disabled { background: #23414f; color: #7f9aa6; }
QPushButton#ghost {
    background: transparent;
    border: none;
    color: #9a9aa3;
    padding: 6px 8px;
}
QPushButton#ghost:hover { color: #e8e8ea; }

QProgressBar {
    background: #2a2a33;
    border: none;
    border-radius: 3px;
    max-height: 6px;
}
QProgressBar::chunk { background: #0096d6; border-radius: 3px; }
QTextEdit {
    background: #16161a;
    border: 1px solid #2c2c35;
    border-radius: 8px;
    font-family: "Cascadia Mono", "Consolas", monospace;
    font-size: 12px;
}
"""


class ScannerApp(QWidget):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("eScan — eSCL Scanner")
        self.resize(1080, 720)
        self.setMinimumSize(880, 600)

        self.signals = ScannerSignals()
        self.signals.printer_found.connect(self._on_printer_found)
        self.signals.status.connect(self._on_status)
        self.signals.image.connect(self._on_image)
        self.signals.error.connect(self._on_error)
        self.signals.scan_done.connect(self._on_scan_done)

        self.printers: dict[str, str] = {}
        self.selected_name: str | None = None
        self.selected_url: str | None = None
        self.last_scan: bytes | None = None
        self.last_is_pdf = False
        self.preview_pixmap: QPixmap | None = None
        self.log_lines: list[str] = []
        self.scanning = False

        self._build_ui()
        self._log("Ready. Looking for scanners on your network…")
        self.discovery = DiscoveryListener(self.signals)
        self._refresh_button_state()

    # ---------------------------------------------------------------- UI --- #
    def _build_ui(self):
        root = QHBoxLayout(self)
        root.setContentsMargins(16, 16, 16, 16)
        root.setSpacing(16)

        # Left: printer list
        left = QVBoxLayout()
        left.setSpacing(10)
        title = QLabel("Printers")
        title.setObjectName("sectionTitle")
        left.addWidget(title)

        hint = QLabel("Network scanners found automatically")
        hint.setObjectName("muted")
        left.addWidget(hint)

        self.printer_list = QListWidget()
        self.printer_list.setSpacing(0)
        self.printer_list.itemClicked.connect(self._on_printer_clicked)
        left.addWidget(self.printer_list, 1)

        manual = QHBoxLayout()
        manual.setSpacing(6)
        self.manual_edit = QLineEdit()
        self.manual_edit.setPlaceholderText("http://printer-ip:8080")
        self.manual_edit.returnPressed.connect(self._add_manual)
        add_btn = QPushButton("Add")
        add_btn.setFixedWidth(58)
        add_btn.clicked.connect(self._add_manual)
        manual.addWidget(self.manual_edit, 1)
        manual.addWidget(add_btn)
        left.addLayout(manual)

        self.refresh_btn = QPushButton("Refresh")
        self.refresh_btn.clicked.connect(self._restart_discovery)
        left.addWidget(self.refresh_btn)

        left_frame = QFrame()
        left_frame.setObjectName("panel")
        left_frame.setLayout(left)
        left_frame.setFixedWidth(330)

        # Right: main area
        right = QVBoxLayout()
        right.setSpacing(12)

        header = QHBoxLayout()
        header_text = QVBoxLayout()
        header_text.setSpacing(2)
        self.printer_title = QLabel("No printer selected")
        self.printer_title.setObjectName("printerTitle")
        self.printer_url = QLabel("Pick a scanner on the left")
        self.printer_url.setObjectName("muted")
        header_text.addWidget(self.printer_title)
        header_text.addWidget(self.printer_url)
        header.addLayout(header_text, 1)

        self.status_pill = QLabel("Idle")
        self.status_pill.setObjectName("pill")
        self.status_pill.setAlignment(Qt.AlignmentFlag.AlignCenter)
        header.addWidget(self.status_pill, 0, Qt.AlignmentFlag.AlignTop)
        right.addLayout(header)

        # Settings + actions
        controls = QHBoxLayout()
        controls.setSpacing(10)
        dpi_label = QLabel("Resolution")
        dpi_label.setObjectName("muted")
        self.dpi_combo = QComboBox()
        self.dpi_combo.addItems(["75", "150", "200", "300", "600"])
        self.dpi_combo.setCurrentText("300")
        self.dpi_combo.setFixedWidth(96)

        mode_label = QLabel("Mode")
        mode_label.setObjectName("muted")
        self.color_combo = QComboBox()
        self.color_combo.addItem("Color", "RGB24")
        self.color_combo.addItem("Grayscale", "Grayscale8")
        self.color_combo.addItem("Black & white", "BlackAndWhite1")
        self.color_combo.setFixedWidth(150)

        self.scan_btn = QPushButton("Scan")
        self.scan_btn.setObjectName("primary")
        self.scan_btn.clicked.connect(self.start_scan)
        self.scan_btn.setMinimumWidth(110)

        self.save_btn = QPushButton("Save")
        self.save_btn.clicked.connect(self.save_scan)
        self.save_btn.setEnabled(False)

        self.info_btn = QPushButton("Printer info")
        self.info_btn.clicked.connect(self.show_info)

        controls.addWidget(dpi_label)
        controls.addWidget(self.dpi_combo)
        controls.addSpacing(6)
        controls.addWidget(mode_label)
        controls.addWidget(self.color_combo)
        controls.addStretch(1)
        controls.addWidget(self.info_btn)
        controls.addWidget(self.save_btn)
        controls.addWidget(self.scan_btn)
        right.addLayout(controls)

        # Preview
        preview_panel = QFrame()
        preview_panel.setObjectName("previewPanel")
        pv = QVBoxLayout(preview_panel)
        pv.setContentsMargins(14, 14, 14, 14)
        self.preview = QLabel("No scan yet\n\nSelect a printer and press Scan")
        self.preview.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.preview.setObjectName("previewLabel")
        self.preview.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Expanding)
        pv.addWidget(self.preview)
        right.addWidget(preview_panel, 1)

        # Footer
        footer = QHBoxLayout()
        self.status_label = QLabel("Ready")
        self.status_label.setObjectName("muted")
        footer.addWidget(self.status_label, 1)
        self.details_btn = QPushButton("Details")
        self.details_btn.setObjectName("ghost")
        self.details_btn.clicked.connect(self.show_log)
        footer.addWidget(self.details_btn)
        right.addLayout(footer)

        self.progress = QProgressBar()
        self.progress.setRange(0, 0)
        self.progress.setTextVisible(False)
        self.progress.setFixedHeight(6)
        self.progress.hide()
        right.addWidget(self.progress)

        root.addWidget(left_frame)
        right_widget = QWidget()
        right_widget.setLayout(right)
        root.addWidget(right_widget, 1)

        scan_shortcut = QShortcut(QKeySequence("Ctrl+Return"), self)
        scan_shortcut.activated.connect(self.start_scan)
        save_shortcut = QShortcut(QKeySequence("Ctrl+S"), self)
        save_shortcut.activated.connect(self.save_scan)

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
        self.printer_title.setText("No printer selected")
        self.printer_url.setText("Pick a scanner on the left")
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
                self._set_status("Printer already listed", "ready")
                return
        name = f"Manual — {host}"
        self.printers[name] = url
        self._rebuild_printer_list()
        self._select_printer(name, url)
        self.manual_edit.clear()
        self._log(f"Added manual printer {url}")
        self._set_status("Printer added", "ready")

    def _on_printer_found(self, name: str, url: str):
        existing = self.printers.get(name)
        if existing and existing.startswith("http://") and url.startswith("https://"):
            return

        # Merge a manual entry with the same host into the discovered name.
        host = host_of(url)
        for other_name, other_url in list(self.printers.items()):
            if other_name != name and host_of(other_url) == host:
                if other_url.startswith("http://") and url.startswith("https://"):
                    return
                del self.printers[other_name]
                if self.selected_name == other_name:
                    self.selected_name = None
                    self.selected_url = None

        self.printers[name] = url
        self._rebuild_printer_list()
        self._log(f"Found {name} at {url}")
        if not self.selected_name:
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
            self._select_printer(*data)

    def _select_printer(self, name: str, url: str):
        self.selected_name = name
        self.selected_url = normalize_base(url)
        self.printer_title.setText(name)
        self.printer_url.setText(self.selected_url)
        for i in range(self.printer_list.count()):
            item = self.printer_list.item(i)
            data = item.data(Qt.ItemDataRole.UserRole)
            item.setSelected(bool(data and data[0] == name))
        self._refresh_button_state()

    def _refresh_button_state(self):
        has_printer = bool(self.selected_url)
        self.scan_btn.setEnabled(has_printer)
        self.info_btn.setEnabled(has_printer)

    # ------------------------------------------------------------- status --- #
    def _log(self, text: str):
        self.log_lines.append(text)

    def _set_status(self, text: str, state: str = "idle"):
        self.status_label.setText(text)
        self.status_pill.setText(
            {"scanning": "Scanning", "ready": "Ready", "error": "Error"}.get(state, "Idle")
        )
        self.status_pill.setProperty("state", state)
        self.status_pill.style().unpolish(self.status_pill)
        self.status_pill.style().polish(self.status_pill)

    def _on_status(self, text: str):
        self._log(text)
        self._set_status(text, "scanning")

    def _on_error(self, text: str):
        self._log("ERROR: " + text)
        self.progress.hide()
        self.scan_btn.setEnabled(bool(self.selected_url))
        self._set_status("Scan failed", "error")
        QMessageBox.warning(self, "Scan failed", text)

    # --------------------------------------------------------------- scan --- #
    def start_scan(self):
        if self.scanning:
            return
        if not self.selected_url:
            QMessageBox.information(self, "No printer", "Select a printer first.")
            return
        self.scanning = True
        settings = build_settings(
            int(self.dpi_combo.currentText()),
            self.color_combo.currentData(),
        )
        self.scan_btn.setEnabled(False)
        self.save_btn.setEnabled(False)
        self.progress.show()
        self._set_status("Starting scan…", "scanning")
        self._log(f"Scanned with {self.dpi_combo.currentText()} DPI / {self.color_combo.currentText()}")
        threading.Thread(
            target=self._scan_worker,
            args=(self.selected_url, settings),
            daemon=True,
        ).start()

    def _scan_worker(self, base: str, settings: str):
        try:
            r = None
            for attempt in range(10):
                self.signals.status.emit(f"Posting scan job… ({attempt + 1})")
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
            self.signals.status.emit("Scanning page…")
            img_url = job_url.rstrip("/") + "/NextDocument"
            for _ in range(90):
                try:
                    ir = requests.get(img_url, timeout=60, verify=False)
                    if ir.status_code == 200 and ir.content:
                        self.signals.image.emit(ir.content)
                        return
                except Exception:
                    pass
                time.sleep(1)
            self.signals.error.emit("Timed out waiting for the scanned page.")
        except Exception as e:
            self.signals.error.emit(str(e))
        finally:
            self.signals.scan_done.emit()

    # -------------------------------------------------------------- image --- #
    def _on_image(self, data: bytes):
        self.last_scan = data
        self.last_is_pdf = data[:5] == b"%PDF-"
        try:
            if self.last_is_pdf:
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
            pix.loadFromData(preview_bytes)
            self.preview_pixmap = pix
            self._resize_preview()
            self.save_btn.setEnabled(True)
            self._set_status("Scan ready — press Save to keep it", "ready")
            self._log(f"Got scan: {len(data)} bytes ({'PDF' if self.last_is_pdf else 'image'})")
        except Exception as e:
            self.signals.error.emit(f"Could not render preview: {e}")

    def _resize_preview(self):
        if not self.preview_pixmap:
            return
        area = self.preview.size() - QSize(24, 24)
        if area.width() < 10 or area.height() < 10:
            return
        self.preview.setPixmap(
            self.preview_pixmap.scaled(
                area,
                Qt.AspectRatioMode.KeepAspectRatio,
                Qt.TransformationMode.SmoothTransformation,
            )
        )

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._resize_preview()

    def _on_scan_done(self):
        self.scanning = False
        self.progress.hide()
        self.scan_btn.setEnabled(bool(self.selected_url))

    def save_scan(self):
        if not self.last_scan:
            return
        default = "scan.pdf" if self.last_is_pdf else "scan.jpg"
        filt = "PDF (*.pdf)" if self.last_is_pdf else "Images (*.jpg *.png)"
        path, _ = QFileDialog.getSaveFileName(self, "Save scan", default, filt)
        if not path:
            return
        try:
            with open(path, "wb") as f:
                f.write(self.last_scan)
            self._log("Saved: " + path)
            self._set_status("Saved to " + path, "ready")
        except Exception as e:
            self._on_error(str(e))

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
