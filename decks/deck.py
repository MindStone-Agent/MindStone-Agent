"""Builds a .pptx from a plain description of slides.

No network, no files outside the brand folder it is given. The description is
checked against fixed limits before anything is built, so the size of the work
is decided by this file, not by the caller.

A brand pack is optional: a folder holding `brand.json` and, usually, a
PowerPoint file to build on. Without one the deck is plain: python-pptx's own
blank presentation at 16:9.

    brand.json
    {
      "template": "master.pptx",          a .pptx in the same folder (optional)
      "layouts": {                        layout names in that file, by kind
        "title": "...", "bullets": "...", "section": "...", "table": "...", "two_column": "..."
      },
      "font": "Montserrat",               (optional) applied to the text this builder writes
      "keep_template_slides": false       (optional) keep the slides the template already holds
    }
"""

from __future__ import annotations

import io
import json
import os
import re
from dataclasses import dataclass

from pptx import Presentation
from pptx.util import Emu, Inches, Pt

MAX_SLIDES = 40
MAX_BULLETS = 12
MAX_TITLE_CHARS = 200
MAX_TEXT_CHARS = 600
MAX_NOTES_CHARS = 4000
MAX_TABLE_COLUMNS = 8
MAX_TABLE_ROWS = 20
MAX_CELL_CHARS = 200
MAX_FILE_NAME_CHARS = 80
#: The finished file may not be larger than this (the gateway keeps files up to 16 MiB).
MAX_DECK_BYTES = 12 * 1024 * 1024

KINDS = ("title", "bullets", "section", "two_column", "table")

#: python-pptx's own blank presentation: the layouts every kind falls back to.
PLAIN_LAYOUTS = {"title": "Title Slide", "bullets": "Title and Content", "section": "Section Header", "two_column": "Two Content", "table": "Title Only"}


class DeckError(ValueError):
    """The description can't be built; the message is for the caller."""


@dataclass
class Brand:
    template: str | None = None
    layouts: dict[str, str] | None = None
    font: str | None = None
    keep_template_slides: bool = False


def load_brand(folder: str | None) -> Brand:
    """Reads `brand.json` from the folder. A missing folder or file is no brand; a bad one is an error at start."""
    if not folder:
        return Brand()
    path = os.path.join(folder, "brand.json")
    if not os.path.isfile(path):
        return Brand()
    with open(path, "r", encoding="utf-8") as handle:
        raw = json.load(handle)
    if not isinstance(raw, dict):
        raise DeckError("brand.json must hold an object")
    template = raw.get("template")
    if template is not None:
        if not isinstance(template, str) or os.path.basename(template) != template or not template.lower().endswith(".pptx"):
            raise DeckError("brand.json: template must be the name of a .pptx file in the brand folder")
        template = os.path.join(folder, template)
        if not os.path.isfile(template):
            raise DeckError("brand.json: the template file is not in the brand folder")
    layouts = raw.get("layouts")
    if layouts is not None and (not isinstance(layouts, dict) or any(key not in KINDS or not isinstance(value, str) for key, value in layouts.items())):
        raise DeckError("brand.json: layouts must map " + ", ".join(KINDS) + " to layout names")
    font = raw.get("font")
    if font is not None and (not isinstance(font, str) or not re.fullmatch(r"[A-Za-z0-9 _-]{1,60}", font)):
        raise DeckError("brand.json: font must be a plain font name")
    return Brand(template=template, layouts=layouts, font=font, keep_template_slides=raw.get("keep_template_slides") is True)


def _text(value: object, what: str, limit: int, required: bool = False) -> str:
    if value is None or value == "":
        if required:
            raise DeckError(f"{what} is required")
        return ""
    if not isinstance(value, str):
        raise DeckError(f"{what} must be text")
    # Control characters have no place on a slide and break the XML writer.
    cleaned = "".join(ch for ch in value if ch in "\n\t" or ord(ch) >= 32).strip()
    if len(cleaned) > limit:
        raise DeckError(f"{what} is longer than {limit} characters")
    if required and not cleaned:
        raise DeckError(f"{what} is required")
    return cleaned


def _lines(value: object, what: str) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, list):
        raise DeckError(f"{what} must be a list of lines")
    if len(value) > MAX_BULLETS:
        raise DeckError(f"{what} has more than {MAX_BULLETS} lines")
    return [line for line in (_text(item, f"a line of {what}", MAX_TEXT_CHARS) for item in value) if line]


def check(description: object) -> dict:
    """The description with every limit applied, or DeckError saying which one it broke."""
    if not isinstance(description, dict):
        raise DeckError("the deck must be an object with a title and slides")
    slides_in = description.get("slides")
    if not isinstance(slides_in, list) or not slides_in:
        raise DeckError("slides must be a list with at least one slide")
    if len(slides_in) > MAX_SLIDES:
        raise DeckError(f"a deck has at most {MAX_SLIDES} slides; this one has {len(slides_in)}")
    slides = []
    for number, slide in enumerate(slides_in, start=1):
        where = f"slide {number}"
        if not isinstance(slide, dict):
            raise DeckError(f"{where} must be an object")
        kind = slide.get("layout") or "bullets"
        if kind not in KINDS:
            raise DeckError(f"{where}: layout must be one of " + ", ".join(KINDS))
        entry = {"layout": kind, "title": _text(slide.get("title"), f"{where}: title", MAX_TITLE_CHARS, required=True), "notes": _text(slide.get("notes"), f"{where}: notes", MAX_NOTES_CHARS)}
        if kind in ("title", "section"):
            entry["subtitle"] = _text(slide.get("subtitle"), f"{where}: subtitle", MAX_TEXT_CHARS)
        elif kind == "bullets":
            entry["bullets"] = _lines(slide.get("bullets"), f"{where}: bullets")
        elif kind == "two_column":
            entry["left"] = _lines(slide.get("left"), f"{where}: left")
            entry["right"] = _lines(slide.get("right"), f"{where}: right")
        else:
            table = slide.get("table")
            if not isinstance(table, dict):
                raise DeckError(f"{where}: a table slide needs a table with columns and rows")
            columns, rows = table.get("columns"), table.get("rows")
            if not isinstance(columns, list) or not 1 <= len(columns) <= MAX_TABLE_COLUMNS:
                raise DeckError(f"{where}: a table has 1 to {MAX_TABLE_COLUMNS} columns")
            if not isinstance(rows, list) or not 1 <= len(rows) <= MAX_TABLE_ROWS:
                raise DeckError(f"{where}: a table has 1 to {MAX_TABLE_ROWS} rows")
            entry["columns"] = [_text(cell, f"{where}: a column heading", MAX_CELL_CHARS) for cell in columns]
            entry["rows"] = []
            for row in rows:
                if not isinstance(row, list) or len(row) != len(columns):
                    raise DeckError(f"{where}: every row needs {len(columns)} cells")
                entry["rows"].append([_text(cell, f"{where}: a cell", MAX_CELL_CHARS) for cell in row])
        slides.append(entry)
    return {"title": _text(description.get("title"), "title", MAX_TITLE_CHARS, required=True), "slides": slides}


def file_name(wanted: object, title: str) -> str:
    """A safe name ending in .pptx: letters, digits, spaces, dots, hyphens and underscores only."""
    base = wanted if isinstance(wanted, str) and wanted.strip() else title
    base = re.sub(r"\.pptx$", "", base.strip(), flags=re.IGNORECASE)
    base = re.sub(r"[^A-Za-z0-9 ._-]+", " ", base)
    base = re.sub(r"\s+", " ", base).strip(" .")[:MAX_FILE_NAME_CHARS].strip(" .")
    return (base or "deck") + ".pptx"


def _layout(prs, brand: Brand, kind: str):
    by_name = {layout.name: layout for layout in prs.slide_layouts}
    wanted = (brand.layouts or {}).get(kind)
    if wanted:
        # The brand names the layout: nothing else will do.
        if wanted not in by_name:
            raise DeckError(f"the brand's layout for {kind} slides is not in its template")
        return by_name[wanted]
    if PLAIN_LAYOUTS[kind] in by_name:
        return by_name[PLAIN_LAYOUTS[kind]]
    # A template with other names and no layout named for this kind: the first layout that has a title.
    for layout in prs.slide_layouts:
        if any(shape.placeholder_format.idx == 0 for shape in layout.placeholders):
            return layout
    return prs.slide_layouts[0]


def _placeholders(slide):
    """The slide's title placeholder and its other text placeholders, in order."""
    title, others = None, []
    for shape in slide.placeholders:
        if shape.placeholder_format.idx == 0:
            title = shape
        elif shape.has_text_frame:
            others.append(shape)
    return title, others


def _write(shape, lines: list[str], font: str | None) -> None:
    frame = shape.text_frame
    frame.clear()
    for index, line in enumerate(lines or [""]):
        paragraph = frame.paragraphs[0] if index == 0 else frame.add_paragraph()
        run = paragraph.add_run()
        run.text = line
        if font:
            run.font.name = font


def _box(slide, prs, left: float, top: float, width: float, height: float):
    return slide.shapes.add_textbox(Emu(int(prs.slide_width * left)), Emu(int(prs.slide_height * top)), Emu(int(prs.slide_width * width)), Emu(int(prs.slide_height * height)))


def build(description: object, brand: Brand | None = None) -> tuple[bytes, dict]:
    """The deck as .pptx bytes, and what was built (title, slide count)."""
    deck = check(description)
    brand = brand or Brand()
    prs = Presentation(brand.template) if brand.template else Presentation()
    if not brand.template:
        prs.slide_width, prs.slide_height = Inches(13.333), Inches(7.5)
    elif not brand.keep_template_slides:
        # A template usually carries sample slides: the deck is only what was asked for.
        ids = prs.slides._sldIdLst
        for entry in list(ids):
            prs.part.drop_rel(entry.rId)
            ids.remove(entry)
    for entry in deck["slides"]:
        kind = entry["layout"]
        slide = prs.slides.add_slide(_layout(prs, brand, kind))
        title, others = _placeholders(slide)
        if title is None:
            title = _box(slide, prs, 0.06, 0.06, 0.88, 0.14)
        _write(title, [entry["title"]], brand.font)
        if kind in ("title", "section"):
            if entry["subtitle"]:
                _write(others[0] if others else _box(slide, prs, 0.06, 0.55, 0.88, 0.2), [entry["subtitle"]], brand.font)
        elif kind == "bullets":
            if entry["bullets"]:
                _write(others[0] if others else _box(slide, prs, 0.06, 0.24, 0.88, 0.66), entry["bullets"], brand.font)
        elif kind == "two_column":
            left = others[0] if len(others) > 0 else _box(slide, prs, 0.06, 0.24, 0.42, 0.66)
            right = others[1] if len(others) > 1 else _box(slide, prs, 0.52, 0.24, 0.42, 0.66)
            _write(left, entry["left"], brand.font)
            _write(right, entry["right"], brand.font)
        else:
            rows, columns = len(entry["rows"]) + 1, len(entry["columns"])
            height = min(0.66, 0.06 * rows)
            table = slide.shapes.add_table(rows, columns, Emu(int(prs.slide_width * 0.06)), Emu(int(prs.slide_height * 0.26)), Emu(int(prs.slide_width * 0.88)), Emu(int(prs.slide_height * height))).table
            for r, row in enumerate([entry["columns"], *entry["rows"]]):
                for c, cell_text in enumerate(row):
                    cell = table.cell(r, c)
                    cell.text = cell_text
                    for paragraph in cell.text_frame.paragraphs:
                        for run in paragraph.runs:
                            run.font.size = Pt(12)
                            if brand.font:
                                run.font.name = brand.font
        if entry["notes"]:
            slide.notes_slide.notes_text_frame.text = entry["notes"]
    prs.core_properties.title = deck["title"]
    out = io.BytesIO()
    prs.save(out)
    data = out.getvalue()
    if len(data) > MAX_DECK_BYTES:
        raise DeckError(f"the finished deck is {len(data) // (1024 * 1024)} MB, over the {MAX_DECK_BYTES // (1024 * 1024)} MB limit; use fewer slides")
    return data, {"title": deck["title"], "slides": len(deck["slides"])}
