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

import datetime
import io
import json
import os
import re
import zipfile
from dataclasses import dataclass

from lxml import etree
from pptx import Presentation
from pptx.opc.constants import CONTENT_TYPE as CT, RELATIONSHIP_TYPE as RT
from pptx.oxml.ns import qn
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
#: The finished file may not be larger than this: the most the gateway keeps from an MCP answer
#: (16 MiB). As base64 it is 21.3 MiB, inside the gateway's 24 MiB cap on a tools/call answer.
MAX_DECK_BYTES = 16 * 1024 * 1024

KINDS = ("title", "bullets", "section", "two_column", "table")

#: Names Windows keeps for devices: a file named CON.pptx can't be saved or opened there.
WINDOWS_RESERVED = {"CON", "PRN", "AUX", "NUL", *(f"COM{n}" for n in range(1, 10)), *(f"LPT{n}" for n in range(1, 10))}

#: The extension in presentation.xml that holds PowerPoint's sections (p14:sectionLst).
SECTIONS_EXT = "{521415D9-36F7-43E2-AB2F-B90AF26B5E84}"

#: Relationship attributes (r:id, r:embed, ...) live in this namespace.
R_NS = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
#: Elements that only point at a slide and can go with it: an outline-view entry, a jump-to-slide link.
SLIDE_POINTERS = {qn("p:sld"), qn("a:hlinkClick"), qn("a:hlinkHover")}
#: A template's own XML is read without entities or network.
SAFE_XML = etree.XMLParser(resolve_entities=False, no_network=True, huge_tree=False)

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
    # A folder the service can't list or enter would look empty, and the decks would quietly be plain.
    # Only a folder or brand.json that is really not there means no brand: lstat, so a brand.json
    # link that points nowhere inside the container counts as there, and is refused below.
    try:
        if os.path.exists(folder) and not os.path.isdir(folder):
            raise DeckError("the brand folder is a file, not a folder")
        if os.path.isdir(folder):
            os.listdir(folder)
        os.lstat(path)
    except FileNotFoundError:
        return Brand()
    except OSError:
        raise DeckError("the brand folder or brand.json can't be read by the service: it runs as uid 1000, and needs to read and enter the folder") from None
    try:
        os.stat(path)
    except OSError:
        raise DeckError("brand.json is a link the service can't follow: inside the container only the brand folder is mounted, so put the file itself there") from None
    if not os.path.isfile(path):
        raise DeckError("brand.json is not a file")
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
        # Opened once here, so a file that isn't a presentation stops the start instead of every deck.
        try:
            opened = Presentation(template)
        except Exception as error:
            raise DeckError(f"brand.json: the template can't be opened as a .pptx ({type(error).__name__})") from None
        _check_template(opened)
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
    # Control characters, lone surrogates (JSON can carry one; UTF-8 can't) and U+FFFE/U+FFFF are not
    # allowed in XML: they would break the file's writer.
    cleaned = "".join(ch for ch in value if ch in "\n\t" or (ord(ch) >= 32 and not 0xD800 <= ord(ch) <= 0xDFFF and ch not in "\ufffe\uffff")).strip()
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
    if base.split(".")[0].strip().upper() in WINDOWS_RESERVED:
        base = "deck " + base
    return (base or "deck") + ".pptx"


def _check_template(prs) -> None:
    """Refuses a template whose decks would carry something the person didn't ask for.

    Every deck is a copy of the template, so: a plain presentation only (no macros, no show or template
    file under a .pptx name), and nothing fetched from outside the file when it is opened (a linked
    picture or object at a web or network address). An ordinary hyperlink, followed only when
    clicked, is fine.
    """
    if prs.part.content_type != CT.PML_PRESENTATION_MAIN:
        raise DeckError("brand.json: the template must be a plain presentation (.pptx), not macro-enabled, a show or a template; save it as a PowerPoint Presentation")
    for part in prs.part.package.iter_parts():
        if "vbaproject" in str(part.partname).lower():
            raise DeckError("brand.json: the template carries macros; save it as a PowerPoint Presentation (.pptx)")
        for rel in part.rels.values():
            if rel.is_external and rel.reltype != RT.HYPERLINK:
                raise DeckError(f"brand.json: the template links to a file outside itself ({rel.reltype.rsplit('/', 1)[-1]} at an address); put that file inside the template instead")


#: Parts that say who worked on the template and how: dropped from every deck. Comment authors stay
#: when the template's slides are kept, since their comments name them.
HISTORY_RELS = {
    RT.CUSTOM_PROPERTIES,  # docProps/custom.xml: custom fields, sensitivity labels
    RT.CUSTOM_XML,  # customXml/*: document-library metadata
    "http://schemas.microsoft.com/office/2016/11/relationships/changesInfo",
    "http://schemas.microsoft.com/office/2015/10/relationships/revisionInfo",
}
AUTHOR_RELS = {RT.COMMENT_AUTHORS, "http://schemas.microsoft.com/office/2018/10/relationships/authors"}
#: A slide's comments, old and new style: when a kept slide has some, the author lists stay for them.
COMMENT_RELS = {RT.COMMENTS, "http://schemas.microsoft.com/office/2018/10/relationships/comments"}
#: A sensitivity label stored as its own part (docMetadata/LabelInfo.xml).
LABEL_REL = "http://schemas.microsoft.com/office/2020/02/relationships/classificationlabels"

#: What a deck says about itself: nothing of the template's or python-pptx's own history.
APP_PROPERTIES = (b'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                  b'<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
                  b'<Application>MindStone</Application></Properties>')


def _fresh_metadata(prs, title: str, kept_slides: bool = False) -> None:
    """The file's properties are this deck's: the template's authors, history, dates, preview and slide titles stay behind."""
    props = prs.core_properties
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0, tzinfo=None)
    props.title, props.author, props.last_modified_by = title, "MindStone", "MindStone"
    for field in ("subject", "keywords", "comments", "category", "content_status", "identifier", "language", "version"):
        setattr(props, field, "")
    props.created, props.modified, props.revision = now, now, 1
    for printed in props._element.findall("{http://schemas.openxmlformats.org/package/2006/metadata/core-properties}lastPrinted"):
        props._element.remove(printed)
    package = prs.part.package
    for rid, rel in list(package._rels.items()):
        if rel.reltype in (RT.THUMBNAIL, RT.CUSTOM_PROPERTIES, LABEL_REL):
            # A picture of the template's first slide, shown in file previews; its custom fields; its label.
            package._rels.pop(rid)
        elif rel.reltype == RT.EXTENDED_PROPERTIES:
            # app.xml lists the template's slide titles, its company and its manager.
            rel.target_part._blob = APP_PROPERTIES
    commented = kept_slides and any(rel.reltype in COMMENT_RELS for slide in prs.slides for rel in slide.part.rels.values())
    drop = HISTORY_RELS if commented else HISTORY_RELS | AUTHOR_RELS
    for rid, rel in list(prs.part.rels.items()):
        if not rel.is_external and rel.reltype in drop:
            prs.part.rels.pop(rid)


def _all_layouts(prs):
    """Every layout in the file, master by master in the file's order.

    `prs.slide_layouts` holds only the first slide master's layouts; a template often keeps its
    title and section layouts on one master and its content layouts on another.
    """
    return [layout for master in prs.slide_masters for layout in master.slide_layouts]


def _layout(prs, brand: Brand, kind: str):
    # By name, the first slide master that has the name wins. Within one master the last layout of a
    # name wins, as it always has for a file with one master.
    by_name = {}
    for master in prs.slide_masters:
        for name, layout in {layout.name: layout for layout in master.slide_layouts}.items():
            by_name.setdefault(name, layout)
    wanted = (brand.layouts or {}).get(kind)
    if wanted:
        # The brand names the layout: nothing else will do.
        if wanted not in by_name:
            raise DeckError(f"the brand's layout for {kind} slides is not in its template")
        return by_name[wanted]
    if PLAIN_LAYOUTS[kind] in by_name:
        return by_name[PLAIN_LAYOUTS[kind]]
    # A template with other names and no layout named for this kind: the first layout that has a title.
    for layout in _all_layouts(prs):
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


def _xml_of(part):
    """A part's XML to edit, and a function that keeps the edit. python-pptx parses only some parts."""
    element = getattr(part, "_element", None)
    if element is not None:
        return element, lambda: None
    root = etree.fromstring(part.blob, SAFE_XML)
    def keep() -> None:
        part._blob = etree.tostring(root, xml_declaration=True, encoding="UTF-8", standalone=True)
    return root, keep


def _part_related(prs, reltype):
    try:
        return prs.part.part_related_by(reltype)
    except KeyError:
        return None


def _drop_template_slides(prs) -> None:
    """Removes the template's own slides, and everything in the file that points at them.

    A slide still pointed at by any part is still written, under a name the deck's own slides then
    reuse. So every pointer goes: the slide list's entries; a custom show (p:custShowLst) and the
    slide-show setting that names it (presProps); PowerPoint's sections (p14:sectionLst, by slide id);
    an outline-view entry (viewProps); a jump-to-slide link on a master or layout. A pointer of any
    other kind is refused, naming keep_template_slides.
    """
    pres = prs.part._element
    if pres.findall(qn("p:custShowLst")):
        for show_list in pres.findall(qn("p:custShowLst")):
            pres.remove(show_list)
        props = _part_related(prs, RT.PRES_PROPS)
        if props is not None:
            root, keep = _xml_of(props)
            for show in root.iter(qn("p:custShow")):
                show.getparent().remove(show)
            keep()
    ext_list = pres.find(qn("p:extLst"))
    if ext_list is not None:
        for ext in ext_list.findall(qn("p:ext")):
            if ext.get("uri") == SECTIONS_EXT:
                ext_list.remove(ext)
    ids = prs.slides._sldIdLst
    dropped_parts = set()
    for entry in list(ids):
        dropped_parts.add(prs.part.related_part(entry.rId))
        ids.remove(entry)
        prs.part.rels.pop(entry.rId)
    # Every part still in the file, walked from the package without going into a dropped slide.
    seen, pending = set(), [prs.part]
    while pending:
        part = pending.pop()
        if part in seen or part in dropped_parts:
            continue
        seen.add(part)
        for rid, rel in list(part.rels.items()):
            if rel.is_external:
                continue
            if rel.target_part not in dropped_parts:
                pending.append(rel.target_part)
                continue
            root, keep = _xml_of(part)
            for element in [e for e in root.iter() if any(k.startswith(R_NS) and v == rid for k, v in e.attrib.items())]:
                if element.tag not in SLIDE_POINTERS:
                    raise DeckError("the brand's template points at its own slides in a way this service can't remove; set keep_template_slides to true in brand.json, or save the template without its slides")
                element.getparent().remove(element)
            keep()
            part.rels.pop(rid)


def _add_to_last_section(prs, slide_ids: list[int]) -> None:
    """With the template's slides kept and sections in it, the deck's slides join the last section."""
    ext_list = prs.part._element.find(qn("p:extLst"))
    if ext_list is None:
        return
    for ext in ext_list.findall(qn("p:ext")):
        if ext.get("uri") != SECTIONS_EXT:
            continue
        sections = ext.findall(".//{http://schemas.microsoft.com/office/powerpoint/2010/main}section")
        if not sections:
            return
        target = sections[-1].find("{http://schemas.microsoft.com/office/powerpoint/2010/main}sldIdLst")
        if target is None:
            target = etree.SubElement(sections[-1], "{http://schemas.microsoft.com/office/powerpoint/2010/main}sldIdLst")
        for slide_id in slide_ids:
            etree.SubElement(target, "{http://schemas.microsoft.com/office/powerpoint/2010/main}sldId", id=str(slide_id))


def check_brand(brand: Brand) -> None:
    """Builds a small deck on the brand at start, so a template that can't carry a deck stops the start."""
    if brand == Brand():
        return
    sample = {"title": "Brand check", "slides": [{"layout": kind, "title": kind, "notes": "notes", **extra} for kind, extra in (
        ("title", {"subtitle": "s"}), ("section", {}), ("bullets", {"bullets": ["a"]}), ("two_column", {"left": ["a"], "right": ["b"]}),
        ("table", {"table": {"columns": ["a"], "rows": [["b"]]}}))]}
    try:
        build(sample, brand)
    except DeckError as error:
        raise DeckError(f"a test deck can't be built on the brand pack: {error}") from None
    except Exception as error:
        raise DeckError(f"a test deck can't be built on the brand pack ({type(error).__name__})") from None


def build(description: object, brand: Brand | None = None) -> tuple[bytes, dict]:
    """The deck as .pptx bytes, and what was built (title, slide count)."""
    deck = check(description)
    brand = brand or Brand()
    prs = Presentation(brand.template) if brand.template else Presentation()
    if not brand.template:
        prs.slide_width, prs.slide_height = Inches(13.333), Inches(7.5)
    elif not brand.keep_template_slides:
        # A template usually carries sample slides: the deck is only what was asked for.
        _drop_template_slides(prs)
    kept = len(prs.slides)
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
            frame = slide.notes_slide.notes_text_frame
            # A notes page with no text area on the brand's master has nowhere to put notes.
            if frame is not None:
                frame.text = entry["notes"]
    if brand.template and brand.keep_template_slides:
        _add_to_last_section(prs, [entry.id for entry in list(prs.slides._sldIdLst)[kept:]])
    _fresh_metadata(prs, deck["title"], kept_slides=bool(brand.template and brand.keep_template_slides))
    out = io.BytesIO()
    prs.save(out)
    data = out.getvalue()
    if len(data) > MAX_DECK_BYTES:
        raise DeckError(f"the finished deck is {len(data) / (1024 * 1024):.1f} MiB, over the {MAX_DECK_BYTES // (1024 * 1024)} MiB limit; use fewer slides, or a brand master with smaller pictures")
    # Two parts under one name make a file PowerPoint repairs or refuses: never hand one out.
    names = zipfile.ZipFile(io.BytesIO(data)).namelist()
    if len(names) != len(set(names)):
        raise DeckError("the deck came out with two parts under one name; set keep_template_slides to true in brand.json, or save the template without its slides")
    return data, {"title": deck["title"], "slides": len(prs.slides)}
