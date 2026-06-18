FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    poppler-utils \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN pip install --no-cache-dir fastapi "uvicorn[standard]" pydantic

RUN cat > /app/main.py <<'PY'
import base64
import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import List, Optional

from fastapi import FastAPI, Header, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel

app = FastAPI(title="3aqdi PDF Normalizer", version="1.0.0")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["*"],
)

PDF_NORMALIZER_TOKEN = os.getenv("PDF_NORMALIZER_TOKEN", "").strip()
MAX_PDF_MB = int(os.getenv("MAX_PDF_MB", "12"))
MAX_PAGES = int(os.getenv("MAX_PAGES", "40"))
PDF_DPI = int(os.getenv("PDF_DPI", "180"))


class NormalizeRequest(BaseModel):
    filename: Optional[str] = "document.pdf"
    content_type: Optional[str] = "application/pdf"
    pdf_base64: str
    target: Optional[str] = "page-images"
    max_pages: Optional[int] = None


@app.get("/healthz")
def healthz():
    return {"ok": True, "service": "pdf-normalizer"}


def check_auth(authorization: Optional[str]):
    if not PDF_NORMALIZER_TOKEN:
        return
    expected = "Bearer " + PDF_NORMALIZER_TOKEN
    if authorization != expected:
        raise HTTPException(status_code=401, detail="unauthorized")


def run(cmd: List[str], cwd: Path):
    try:
        return subprocess.run(cmd, cwd=str(cwd), check=True, capture_output=True, text=True, timeout=120)
    except subprocess.CalledProcessError as exc:
        msg = (exc.stderr or exc.stdout or str(exc)).strip()[-1000:]
        raise HTTPException(status_code=422, detail="pdf_normalize_failed: " + msg)
    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=504, detail="pdf_normalize_timeout")


@app.post("/normalize-pdf")
def normalize_pdf(payload: NormalizeRequest, authorization: Optional[str] = Header(default=None)):
    check_auth(authorization)

    if payload.target and payload.target != "page-images":
        raise HTTPException(status_code=400, detail="only page-images target is supported")

    try:
        pdf_bytes = base64.b64decode(payload.pdf_base64, validate=True)
    except Exception:
        raise HTTPException(status_code=400, detail="invalid_base64")

    if not pdf_bytes.startswith(b"%PDF"):
        raise HTTPException(status_code=400, detail="not_a_pdf")

    if len(pdf_bytes) > MAX_PDF_MB * 1024 * 1024:
        raise HTTPException(status_code=413, detail="pdf_too_large")

    page_limit = min(int(payload.max_pages or MAX_PAGES), MAX_PAGES)
    tmp = Path(tempfile.mkdtemp(prefix="aqd_pdf_"))
    try:
        src = tmp / "input.pdf"
        src.write_bytes(pdf_bytes)
        out_prefix = tmp / "page"

        run([
            "pdftoppm",
            "-png",
            "-r", str(PDF_DPI),
            "-f", "1",
            "-l", str(page_limit),
            str(src),
            str(out_prefix),
        ], tmp)

        page_files = sorted(tmp.glob("page-*.png"))
        if not page_files:
            raise HTTPException(status_code=422, detail="no_pages_returned")

        pages = []
        for idx, png in enumerate(page_files, start=1):
            data = png.read_bytes()
            pages.append({
                "page": idx,
                "data_url": "data:image/png;base64," + base64.b64encode(data).decode("ascii"),
            })

        return {
            "ok": True,
            "filename": payload.filename or "document.pdf",
            "pages": pages,
            "page_count": len(pages),
            "dpi": PDF_DPI,
        }
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
PY

ENV PORT=10000
CMD ["sh", "-c", "uvicorn main:app --host 0.0.0.0 --port ${PORT:-10000}"]
