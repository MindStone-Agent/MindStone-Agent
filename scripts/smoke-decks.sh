#!/usr/bin/env bash
# Deck service smoke: the MCP server in decks/ and the gateway rule that lets the stack name it.
#   - the builder: every kind of slide, the limits, a safe file name, a brand pack's layouts and font
#   - the server: initialize, tools/list, tools/call (text and the .pptx as an embedded resource),
#     an error the model can act on for a deck over the limits, the bearer token, a body too large
#   - the gateway's address rule: plain http to a private name is accepted for an MCP server only when
#     it is exactly MINDSTONE_DECKS_MCP_URL (scheme, host, port, path); nothing else is loosened
#   - through the gateway's admin API, with no private-host opt-in: the stack address is added, any
#     other plain-http address is refused, build_deck is listed as usable and allowed with its hash
# Needs python3. Uses decks/.venv (created here if absent) with the versions decks/requirements.txt
# pins; the hashes in that file are for the Linux image and are not checked on this machine.
# Binds gateway port base+57 and the deck server on base+58. Serialize per smoke protocol.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-decks-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 57))"
DECKS_PORT="$((SMOKE_PORT_BASE + 58))"
cleanup() {
  for pid in "${gateway_pid:-}" "${decks_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export DECKS_SMOKE_TOKEN="decks-smoke-service-token"
export DECKS_SMOKE_ADMIN_TOKEN="decks-smoke-admin-token"
# No private-host opt-in in this smoke: the stack address must be accepted without it.
unset MINDSTONE_ENTERPRISE_PRIVATE_HOSTS
DECKS_URL="http://127.0.0.1:${DECKS_PORT}/mcp"
export MINDSTONE_DECKS_MCP_URL="${DECKS_URL}"
cd "${PROJECT_ROOT}"
echo "== Deck service smoke test =="
npm run build:mindstone

PY="${PROJECT_ROOT}/decks/.venv/bin/python"
if [[ ! -x "${PY}" ]]; then python3 -m venv "${PROJECT_ROOT}/decks/.venv"; fi
# The pinned versions, without the image's hashes.
PINS="$(grep -E '^[a-z-]+==' "${PROJECT_ROOT}/decks/requirements.txt" | sed 's/ \\$//')"
# shellcheck disable=SC2086
"${PY}" -m pip install -q --disable-pip-version-check ${PINS}

# --- The builder on its own.
BRAND_DIR="${TEMP_RUNTIME}/brand" "${PY}" - <<'PY' || fail "the deck builder (see above)"
import io, json, os, sys
sys.path.insert(0, "decks")
import deck
from pptx import Presentation

bad = []
def refuse(description, words, label):
    try:
        deck.build(description)
    except deck.DeckError as error:
        if words not in str(error): bad.append(f"{label}: refused with {error!r}")
    else:
        bad.append(f"{label}: was built")

full = {"title": "Quarterly update", "slides": [
    {"layout": "title", "title": "Quarterly update", "subtitle": "Q4"},
    {"title": "What changed", "bullets": ["One", "Two", ""], "notes": "Say hello"},
    {"layout": "section", "title": "Numbers"},
    {"layout": "two_column", "title": "Compare", "left": ["a", "b"], "right": ["c"]},
    {"layout": "table", "title": "Table", "table": {"columns": ["A", "B"], "rows": [["1", "2"], ["3", "4"]]}},
]}
data, built = deck.build(full)
prs = Presentation(io.BytesIO(data))
slides = list(prs.slides)
if built != {"title": "Quarterly update", "slides": 5} or len(slides) != 5: bad.append(f"five slides asked for, {len(slides)} built: {built}")
if round(prs.slide_width / prs.slide_height, 3) != round(16 / 9, 3): bad.append("a plain deck is not 16:9")
texts = [[shape.text_frame.text for shape in slide.shapes if shape.has_text_frame] for slide in slides]
if texts[0][:2] != ["Quarterly update", "Q4"]: bad.append(f"title slide: {texts[0]}")
if texts[1][:2] != ["What changed", "One\nTwo"]: bad.append(f"bullets slide (an empty line is dropped): {texts[1]}")
if slides[1].notes_slide.notes_text_frame.text != "Say hello": bad.append("the notes were not written")
if texts[3][:3] != ["Compare", "a\nb", "c"]: bad.append(f"two-column slide: {texts[3]}")
table = [shape.table for shape in slides[4].shapes if shape.has_table]
if len(table) != 1 or [[cell.text for cell in row.cells] for row in table[0].rows] != [["A", "B"], ["1", "2"], ["3", "4"]]: bad.append("the table is not as asked")
if prs.core_properties.title != "Quarterly update": bad.append("the file's title property is not the deck's title")

# The limits, each at its edge and one past it.
one = lambda **slide: {"title": "t", "slides": [{"title": "s", **slide}]}
deck.build({"title": "t", "slides": [{"title": "s"}] * deck.MAX_SLIDES})
refuse({"title": "t", "slides": [{"title": "s"}] * (deck.MAX_SLIDES + 1)}, f"at most {deck.MAX_SLIDES} slides", "one slide too many")
deck.build(one(bullets=["x"] * deck.MAX_BULLETS))
refuse(one(bullets=["x"] * (deck.MAX_BULLETS + 1)), f"more than {deck.MAX_BULLETS} lines", "one line too many")
deck.build(one(bullets=["x" * deck.MAX_TEXT_CHARS]))
refuse(one(bullets=["x" * (deck.MAX_TEXT_CHARS + 1)]), f"longer than {deck.MAX_TEXT_CHARS}", "a line one character too long")
refuse(one(notes="n" * (deck.MAX_NOTES_CHARS + 1)), f"longer than {deck.MAX_NOTES_CHARS}", "notes too long")
refuse(one(layout="table", table={"columns": ["c"] * (deck.MAX_TABLE_COLUMNS + 1), "rows": [["x"] * (deck.MAX_TABLE_COLUMNS + 1)]}), "columns", "a table one column too wide")
refuse(one(layout="table", table={"columns": ["c"], "rows": [["x"]] * (deck.MAX_TABLE_ROWS + 1)}), "rows", "a table one row too long")
refuse(one(layout="table", table={"columns": ["a", "b"], "rows": [["only one"]]}), "every row needs 2 cells", "a short row")
refuse(one(layout="poster"), "layout must be one of", "an unknown layout")
refuse({"title": "t", "slides": []}, "at least one slide", "no slides")
refuse({"title": "", "slides": [{"title": "s"}]}, "title is required", "no title")
refuse({"title": "t", "slides": [{"bullets": ["x"]}]}, "slide 1: title is required", "a slide with no title")
refuse({"title": "t", "slides": [{"title": 7}]}, "must be text", "a title that is a number")
refuse("a deck", "must be an object", "a deck that is text")
# Control characters are dropped, not written into the file.
data, _ = deck.build(one(bullets=["a\x00b\x07c"]))
if [shape.text_frame.text for shape in list(Presentation(io.BytesIO(data)).slides)[0].shapes if shape.has_text_frame][1] != "abc": bad.append("control characters were kept")
# So are lone surrogates (JSON can carry one) and U+FFFE/U+FFFF: XML can't hold them, and they used to escape as a crash.
for label, odd in [("a lone surrogate", "\ud800"), ("a low surrogate", "\udfff"), ("U+FFFE", "\ufffe"), ("U+FFFF", "\uffff")]:
    try:
        data, _ = deck.build({"title": "t" + odd, "slides": [{"title": "a" + odd + "b", "bullets": ["c" + odd + "d"], "notes": "n" + odd}]})
        got = [shape.text_frame.text for shape in list(Presentation(io.BytesIO(data)).slides)[0].shapes if shape.has_text_frame][:2]
        if got != ["ab", "cd"]: bad.append(f"{label}: written as {got!r}")
    except Exception as error:
        bad.append(f"{label}: {type(error).__name__}: {error}")
# Text XML can hold is kept as it is, astral characters included.
data, _ = deck.build(one(bullets=["caf\u00e9 \u4e2d \U0001f600 \ufffd"]))
if [shape.text_frame.text for shape in list(Presentation(io.BytesIO(data)).slides)[0].shapes if shape.has_text_frame][1] != "caf\u00e9 \u4e2d \U0001f600 \ufffd": bad.append("ordinary non-ASCII text was changed")
# The size cap is the gateway's per-file cap, 16 MiB, and its base64 fits the gateway's 24 MiB answer with room for the JSON around it.
if deck.MAX_DECK_BYTES != 16 * 1024 * 1024: bad.append(f"the deck cap is {deck.MAX_DECK_BYTES}, not 16 MiB")
if 4 * -(-deck.MAX_DECK_BYTES // 3) > 24 * 1024 * 1024 - 64 * 1024: bad.append("a deck at the cap would not fit the gateway's answer as base64")

# The file's name: no folders, no odd characters, always .pptx.
names = {("../../etc/passwd", "t"): "etc passwd.pptx", ("report.PPTX", "t"): "report.pptx", ("", "Q4: the <plan>"): "Q4 the plan.pptx", ("...", "t"): "deck.pptx", (None, "x" * 200): "x" * deck.MAX_FILE_NAME_CHARS + ".pptx", ("a/b\\c\n.exe", "t"): "a b c .exe.pptx", ("CON", "t"): "deck CON.pptx", ("nul", "t"): "deck nul.pptx", ("com1.notes", "t"): "deck com1.notes.pptx", ("LPT9 ", "t"): "deck LPT9.pptx", (None, "Aux"): "deck Aux.pptx", ("Console", "t"): "Console.pptx", ("COM10", "t"): "COM10.pptx"}
for (wanted, title), want in names.items():
    got = deck.file_name(wanted, title)
    if got != want: bad.append(f"file name for {wanted!r}: {got!r}, not {want!r}")

# A brand pack: its template's layouts by name, its font, and none of the template's own slides.
folder = os.environ["BRAND_DIR"]; os.makedirs(folder)
template = Presentation(); template.slide_width, template.slide_height = 9144000, 5143500
template.slide_layouts[5].name = "Brand Bullets"; template.slide_layouts[0].name = "Brand Cover"
sample = template.slides.add_slide(template.slide_layouts[0]); sample.shapes.title.text = "SAMPLE-SLIDE-IN-TEMPLATE"
template.save(os.path.join(folder, "master.pptx"))
json.dump({"template": "master.pptx", "layouts": {"title": "Brand Cover", "bullets": "Brand Bullets"}, "font": "Montserrat"}, open(os.path.join(folder, "brand.json"), "w"))
brand = deck.load_brand(folder)
data, _ = deck.build({"title": "t", "slides": [{"layout": "title", "title": "Cover"}, {"title": "Points", "bullets": ["p"]}]}, brand)
branded = Presentation(io.BytesIO(data)); slides = list(branded.slides)
if [slide.slide_layout.name for slide in slides] != ["Brand Cover", "Brand Bullets"]: bad.append(f"the brand's layouts were not used: {[slide.slide_layout.name for slide in slides]}")
if any("SAMPLE-SLIDE-IN-TEMPLATE" in shape.text_frame.text for slide in slides for shape in slide.shapes if shape.has_text_frame): bad.append("the template's own slide is in the deck")
if (branded.slide_width, branded.slide_height) != (9144000, 5143500): bad.append("the template's slide size was changed")
fonts = {run.font.name for slide in slides for shape in slide.shapes if shape.has_text_frame for paragraph in shape.text_frame.paragraphs for run in paragraph.runs}
if fonts != {"Montserrat"}: bad.append(f"the brand's font was not applied: {fonts}")
for raw, words in [({"template": "../x.pptx"}, "name of a .pptx"), ({"template": "gone.pptx"}, "not in the brand folder"), ({"layouts": {"poster": "x"}}, "layouts must map"), ({"font": "A<b>"}, "plain font name")]:
    json.dump(raw, open(os.path.join(folder, "brand.json"), "w"))
    try: deck.load_brand(folder)
    except deck.DeckError as error:
        if words not in str(error): bad.append(f"brand.json {raw}: refused with {error!r}")
    else: bad.append(f"brand.json {raw}: accepted")
json.dump({"template": "master.pptx", "layouts": {"bullets": "No Such Layout"}}, open(os.path.join(folder, "brand.json"), "w"))
try: deck.build({"title": "t", "slides": [{"title": "s"}]}, deck.load_brand(folder))
except deck.DeckError as error:
    if "not in its template" not in str(error): bad.append(f"a layout the template lacks: {error!r}")
else: bad.append("a layout the template lacks was built on something else")
# A template with two slide masters (title layouts on one, content layouts on another, a common shape):
# a layout is found by name on any master, the first master that has the name winning, and the two
# fallbacks (the standard name, then the first layout with a title) look at every master too.
import copy
from pptx.opc.constants import RELATIONSHIP_TYPE as RT
from pptx.opc.package import Part
from pptx.opc.packuri import PackURI
from pptx.oxml.ns import qn
from pptx.parts.slide import SlideLayoutPart, SlideMasterPart
def add_master(prs, layouts):
    """Adds a slide master to prs: a copy of the first, with a theme of its own, holding one layout per
    (index, name): a copy of the first master's layout at that index, under that name. python-pptx has
    no call for adding a master, so the parts and the id lists are written here."""
    pkg, first = prs.part.package, prs.slide_masters[0]
    used = [int(e.get("id")) for e in prs.part._element.iter(qn("p:sldMasterId"))]
    used += [int(e.get("id")) for m in prs.slide_masters for e in m._element.iter(qn("p:sldLayoutId"))]
    next_id, n, count = max(used) + 1, len(prs.slide_masters) + 1, sum(len(m.slide_layouts) for m in prs.slide_masters)
    master = SlideMasterPart(PackURI(f"/ppt/slideMasters/slideMaster{n}.xml"), first.part.content_type, pkg, copy.deepcopy(first.part._element))
    theme = first.part.part_related_by(RT.THEME)
    master.relate_to(Part(PackURI(f"/ppt/theme/theme{n}.xml"), theme.content_type, pkg, theme.blob), RT.THEME)
    layout_ids = master._element.find(qn("p:sldLayoutIdLst"))
    for entry in list(layout_ids): layout_ids.remove(entry)
    for offset, (index, name) in enumerate(layouts, start=1):
        source = first.slide_layouts[index].part
        element = copy.deepcopy(source._element); element.find(qn("p:cSld")).set("name", name)
        layout = SlideLayoutPart(PackURI(f"/ppt/slideLayouts/slideLayout{count + offset}.xml"), source.content_type, pkg, element)
        layout.relate_to(master, RT.SLIDE_MASTER)
        layout_ids.append(layout_ids.makeelement(qn("p:sldLayoutId"), {"id": str(next_id), qn("r:id"): master.relate_to(layout, RT.SLIDE_LAYOUT)})); next_id += 1
    master_ids = prs.part._element.find(qn("p:sldMasterIdLst"))
    master_ids.append(master_ids.makeelement(qn("p:sldMasterId"), {"id": str(next_id), qn("r:id"): prs.part.relate_to(master, RT.SLIDE_MASTER)}))
def on_master(slide): return str(slide.slide_layout.slide_master.part.partname)
two = Presentation(); add_master(two, [(1, "Corp Content"), (5, "Title Only")])
if [len(m.slide_layouts) for m in two.slide_masters] != [11, 2] or len(two.slide_layouts) != 11: bad.append("the two-master fixture is not as built")
two.save(os.path.join(folder, "two-masters.pptx"))
json.dump({"template": "two-masters.pptx", "layouts": {"title": "Title Slide", "bullets": "Corp Content", "table": "Title Only"}}, open(os.path.join(folder, "brand.json"), "w"))
try:
    brand_two = deck.load_brand(folder); deck.check_brand(brand_two)
    data, _ = deck.build({"title": "t", "slides": [{"layout": "title", "title": "Cover"}, {"title": "Points", "bullets": ["p"]}, {"layout": "table", "title": "T", "table": {"columns": ["a"], "rows": [["b"]]}}]}, brand_two)
    slides = list(Presentation(io.BytesIO(data)).slides)
    got = [(slide.slide_layout.name, on_master(slide)) for slide in slides]
    if got != [("Title Slide", "/ppt/slideMasters/slideMaster1.xml"), ("Corp Content", "/ppt/slideMasters/slideMaster2.xml"), ("Title Only", "/ppt/slideMasters/slideMaster1.xml")]:
        bad.append(f"two masters: a layout named on the second master, or a name on both (the first wins): {got}")
    if [shape.text_frame.text for shape in slides[1].placeholders] != ["Points", "p"]: bad.append("two masters: the second master's layout was not written into")
except deck.DeckError as error:
    bad.append(f"two masters: a layout named on the second master was refused: {error}")
json.dump({"template": "two-masters.pptx", "layouts": {"bullets": "No Such Layout"}}, open(os.path.join(folder, "brand.json"), "w"))
try: deck.build({"title": "t", "slides": [{"title": "s"}]}, deck.load_brand(folder)); bad.append("two masters: a layout no master has was built on something else")
except deck.DeckError as error:
    if str(error) != "the brand's layout for bullets slides is not in its template": bad.append(f"two masters: a layout no master has: {error!r}")
# The fallbacks on two masters: the first master has no standard names and no layout with a title.
fallback = Presentation(); add_master(fallback, [(1, "Corp Content"), (2, "Section Header")])
for number, layout in enumerate(fallback.slide_masters[0].slide_layouts):
    layout.name = f"Corp {number}"
    for shape in [s for s in layout.placeholders if s.placeholder_format.idx == 0]: shape._element.getparent().remove(shape._element)
fallback.save(os.path.join(folder, "fallback.pptx"))
json.dump({"template": "fallback.pptx"}, open(os.path.join(folder, "brand.json"), "w"))
data, _ = deck.build({"title": "t", "slides": [{"layout": "section", "title": "S"}, {"title": "B", "bullets": ["x"]}]}, deck.load_brand(folder))
got = [(slide.slide_layout.name, on_master(slide)) for slide in Presentation(io.BytesIO(data)).slides]
if got != [("Section Header", "/ppt/slideMasters/slideMaster2.xml"), ("Corp Content", "/ppt/slideMasters/slideMaster2.xml")]:
    bad.append(f"two masters: the standard name and the first layout with a title were not looked for on every master: {got}")
# Both masters have layouts with a title and neither has a standard name: the first master's is used.
order = Presentation(); add_master(order, [(1, "Corp B1")])
for number, layout in enumerate(order.slide_masters[0].slide_layouts): layout.name = f"Corp {number}"
pick = deck._layout(order, deck.Brand(), "bullets")
if pick.name != "Corp 0" or str(pick.slide_master.part.partname) != "/ppt/slideMasters/slideMaster1.xml":
    bad.append(f"two masters: the first layout with a title must come from the first master: {pick.name}")
# One master: the layout chosen is the one the single-master rule always chose, for every kind, with and
# without names, a template with other names and no titles, and one with a name on two layouts (the later one).
def single_master_rule(prs, brand, kind):
    by_name = {layout.name: layout for layout in prs.slide_layouts}
    wanted = (brand.layouts or {}).get(kind)
    if wanted:
        return by_name.get(wanted, "error")
    if deck.PLAIN_LAYOUTS[kind] in by_name: return by_name[deck.PLAIN_LAYOUTS[kind]]
    return next((layout for layout in prs.slide_layouts if any(s.placeholder_format.idx == 0 for s in layout.placeholders)), prs.slide_layouts[0])
untitled = Presentation()
for number, layout in enumerate(untitled.slide_layouts):
    layout.name = f"Corp {number}"
    if number < 3:
        for shape in [s for s in layout.placeholders if s.placeholder_format.idx == 0]: shape._element.getparent().remove(shape._element)
no_titles = Presentation()
for layout in no_titles.slide_layouts:
    for shape in [s for s in layout.placeholders if s.placeholder_format.idx == 0]: shape._element.getparent().remove(shape._element)
twice = Presentation(); twice.slide_layouts[1].name = "Twice"; twice.slide_layouts[5].name = "Twice"
names = {"title": "Title Slide", "bullets": "Twice", "section": "Corp 4", "table": "No Such Layout", "two_column": "Brand Bullets"}
for label, prs in [("plain", Presentation()), ("brand master", Presentation(os.path.join(folder, "master.pptx"))), ("other names", untitled), ("no titles", no_titles), ("a name twice", twice)]:
    for brand in (deck.Brand(), deck.Brand(layouts=names)):
        for kind in deck.KINDS:
            try: chosen = deck._layout(prs, brand, kind)
            except deck.DeckError: chosen = "error"
            before = single_master_rule(prs, brand, kind)
            if getattr(chosen, "part", chosen) is not getattr(before, "part", before): bad.append(f"one master ({label}, {kind}, names {brand.layouts is not None}): a different layout than before")
if deck._layout(twice, deck.Brand(layouts={"bullets": "Twice"}), "bullets").part is not twice.slide_layouts[5].part: bad.append("one master: a name on two layouts no longer takes the later one")
# A template that is not a presentation stops the start, not every deck (DECKS.md, "A brand pack").
open(os.path.join(folder, "broken.pptx"), "wb").write(b"not a zip file")
json.dump({"template": "broken.pptx"}, open(os.path.join(folder, "brand.json"), "w"))
try: deck.load_brand(folder); bad.append("a template that is not a .pptx was accepted at start")
except deck.DeckError as error:
    if "can't be opened as a .pptx" not in str(error): bad.append(f"a broken template: refused with {error!r}")
# A master whose sample slides are also named by a custom show and by PowerPoint's sections.
import re, zipfile
from lxml import etree
P, R, P14 = "http://schemas.openxmlformats.org/presentationml/2006/main", "http://schemas.openxmlformats.org/officeDocument/2006/relationships", "http://schemas.microsoft.com/office/powerpoint/2010/main"
shown = Presentation()
for n in range(3):
    s = shown.slides.add_slide(shown.slide_layouts[1]); s.shapes.title.text = f"SAMPLE-SLIDE-{n}"
root = shown.part._element; entries = list(shown.slides._sldIdLst)
show_list = etree.Element(f"{{{P}}}custShowLst"); root.find(f"{{{P}}}notesSz").addnext(show_list)
show_slides = etree.SubElement(etree.SubElement(show_list, f"{{{P}}}custShow", name="Short", id="0"), f"{{{P}}}sldLst")
for e in entries: etree.SubElement(show_slides, f"{{{P}}}sld").set(f"{{{R}}}id", e.rId)
ext_list = root.find(f"{{{P}}}extLst")
if ext_list is None: ext_list = etree.SubElement(root, f"{{{P}}}extLst")
section = etree.SubElement(etree.SubElement(etree.SubElement(ext_list, f"{{{P}}}ext", uri=deck.SECTIONS_EXT), f"{{{P14}}}sectionLst", nsmap={"p14": P14}), f"{{{P14}}}section", name="Samples", id="{11111111-2222-3333-4444-555555555555}")
section_ids = etree.SubElement(section, f"{{{P14}}}sldIdLst")
for e in entries: etree.SubElement(section_ids, f"{{{P14}}}sldId", id=str(e.id))
shown.save(os.path.join(folder, "shown.pptx"))
for keep in (False, True):
    json.dump({"template": "shown.pptx", "keep_template_slides": keep}, open(os.path.join(folder, "brand.json"), "w"))
    label = "keeping the template's slides" if keep else "dropping the template's slides"
    try:
        data, _ = deck.build({"title": "t", "slides": [{"title": "MINE", "bullets": ["x"]}]}, deck.load_brand(folder))
    except Exception as error:
        bad.append(f"a master with a custom show and sections, {label}: {type(error).__name__}: {error}"); continue
    archive = zipfile.ZipFile(io.BytesIO(data)); names = archive.namelist()
    if len(names) != len(set(names)): bad.append(f"{label}: two parts under one name: {sorted({n for n in names if names.count(n) > 1})}")
    parts = [n for n in set(names) if re.fullmatch(r"ppt/slides/slide\d+\.xml", n)]
    sample_parts = [n for n in parts if b"SAMPLE-SLIDE-" in archive.read(n)]
    result = Presentation(io.BytesIO(data)); xml = archive.read("ppt/presentation.xml").decode()
    if not keep:
        if len(result.slides) != 1 or len(parts) != 1 or sample_parts: bad.append(f"{label}: {len(result.slides)} slides, slide parts {sorted(parts)}, sample text in {sample_parts}")
        if "custShowLst" in xml or "sectionLst" in xml: bad.append(f"{label}: a custom show or sections naming the dropped slides is left in")
    else:
        if len(result.slides) != 4 or len(sample_parts) != 3: bad.append(f"{label}: {len(result.slides)} slides, sample text in {len(sample_parts)} parts")
        live = {str(e.id) for e in result.slides._sldIdLst}; rels = set(result.part.rels)
        tree = etree.fromstring(archive.read("ppt/presentation.xml"))
        section_ids = {e.get("id") for e in tree.iter(f"{{{P14}}}sldId")}; show_rids = {e.get(f"{{{R}}}id") for e in tree.iter(f"{{{P}}}sld")}
        if not section_ids or not show_rids: bad.append(f"{label}: the sections or custom show were lost, so the check below would prove nothing")
        if not section_ids <= live or not show_rids <= rels: bad.append(f"{label}: a section or custom show names a slide that is not there")
# Every relationship reference in every part of a deck resolves: nothing points at a part that is gone.
def dangling(data):
    from pptx.opc.package import OpcPackage
    out = []
    package = Presentation(io.BytesIO(data)).part.package
    for part in package.iter_parts():
        try: root = part._element if getattr(part, "_element", None) is not None else etree.fromstring(part.blob)
        except Exception: continue
        for element in root.iter():
            for key, value in element.attrib.items():
                if key.startswith("{%s}" % R) and value not in part.rels: out.append(f"{part.partname}: {etree.QName(element).localname} {value}")
    return out
# A master whose sample slides are pointed at from elsewhere too: a jump-to-slide button on a layout, the
# outline view (viewProps), and the slide show set to the custom show (presProps).
from pptx.opc.constants import RELATIONSHIP_TYPE as RT
linked = Presentation()
samples = []
for n in range(2):
    s = linked.slides.add_slide(linked.slide_layouts[1]); s.shapes.title.text = f"SAMPLE-SLIDE-{n}"; samples.append(s)
# python-pptx can't add a shape to a layout: build the button on the second sample slide (a link between
# two sample slides, both dropped), then copy it onto a layout with a link of the layout's own.
import copy
button = samples[1].shapes.add_textbox(0, 0, 914400, 457200); button.text_frame.text = "Back to agenda"
button.click_action.target_slide = samples[0]
layout = linked.slide_layouts[1]
copied = copy.deepcopy(button._element)
for link in copied.iter(f"{{http://schemas.openxmlformats.org/drawingml/2006/main}}hlinkClick"):
    link.set(f"{{{R}}}id", layout.part.relate_to(samples[0].part, RT.SLIDE))
layout.shapes._spTree.append(copied)
root = linked.part._element; entries = list(linked.slides._sldIdLst)
show_list = etree.Element(f"{{{P}}}custShowLst"); root.find(f"{{{P}}}notesSz").addnext(show_list)
show_slides = etree.SubElement(etree.SubElement(show_list, f"{{{P}}}custShow", name="Short", id="0"), f"{{{P}}}sldLst")
for e in entries: etree.SubElement(show_slides, f"{{{P}}}sld").set(f"{{{R}}}id", e.rId)
view = linked.part.part_related_by(RT.VIEW_PROPS)
view_root = etree.fromstring(view.blob)
outline = etree.Element(f"{{{P}}}outlineViewPr"); etree.SubElement(etree.SubElement(outline, f"{{{P}}}cViewPr"), f"{{{P}}}origin", x="0", y="0")
outline_list = etree.SubElement(outline, f"{{{P}}}sldLst")
for sample in samples: etree.SubElement(outline_list, f"{{{P}}}sld", collapse="1").set(f"{{{R}}}id", view.relate_to(sample.part, RT.SLIDE))
(view_root.find(f"{{{P}}}slideViewPr") if view_root.find(f"{{{P}}}slideViewPr") is not None else view_root.find(f"{{{P}}}normalViewPr")).addnext(outline)
view._blob = etree.tostring(view_root, xml_declaration=True, encoding="UTF-8", standalone=True)
props = linked.part.part_related_by(RT.PRES_PROPS)
props_root = etree.fromstring(props.blob)
show_pr = props_root.find(f"{{{P}}}showPr")
if show_pr is None: show_pr = etree.SubElement(props_root, f"{{{P}}}showPr"); props_root.insert(0, show_pr)
etree.SubElement(show_pr, f"{{{P}}}custShow", id="0")
props._blob = etree.tostring(props_root, xml_declaration=True, encoding="UTF-8", standalone=True)
linked.save(os.path.join(folder, "linked.pptx"))
if dangling(open(os.path.join(folder, "linked.pptx"), "rb").read()): bad.append("the linked test template itself has dangling references: the check below would prove nothing")
for keep in (False, True):
    json.dump({"template": "linked.pptx", "keep_template_slides": keep}, open(os.path.join(folder, "brand.json"), "w"))
    label = "linked master, " + ("keeping" if keep else "dropping") + " its slides"
    try:
        brand_linked = deck.load_brand(folder); deck.check_brand(brand_linked)
        data, built = deck.build({"title": "t", "slides": [{"title": "MINE", "bullets": ["x"]}]}, brand_linked)
    except Exception as error:
        bad.append(f"{label}: {type(error).__name__}: {error}"); continue
    archive = zipfile.ZipFile(io.BytesIO(data)); names = archive.namelist()
    if len(names) != len(set(names)): bad.append(f"{label}: two parts under one name")
    parts = [n for n in set(names) if re.fullmatch(r"ppt/slides/slide\d+\.xml", n)]
    sample_parts = [n for n in parts if b"SAMPLE-SLIDE-" in archive.read(n)]
    want = 3 if keep else 1
    if built["slides"] != want or len(Presentation(io.BytesIO(data)).slides) != want: bad.append(f"{label}: answer says {built['slides']} slides, file holds {len(Presentation(io.BytesIO(data)).slides)}, expected {want}")
    if not keep and sample_parts: bad.append(f"{label}: sample slides left in {sample_parts}")
    if keep and len(sample_parts) != 2: bad.append(f"{label}: {len(sample_parts)} sample slides kept, not 2")
    for problem in dangling(data): bad.append(f"{label}: a reference to a part that is gone: {problem}")
    if not keep and b"custShow" in archive.read("ppt/presProps.xml"): bad.append(f"{label}: the slide show still names the removed custom show")
# The earlier custom-show-and-sections master: no dangling references, and with its slides kept the deck's slide joins its section.
for keep in (False, True):
    json.dump({"template": "shown.pptx", "keep_template_slides": keep}, open(os.path.join(folder, "brand.json"), "w"))
    data, built = deck.build({"title": "t", "slides": [{"title": "MINE"}]}, deck.load_brand(folder))
    for problem in dangling(data): bad.append(f"shown master, keep={keep}: a reference to a part that is gone: {problem}")
    tree = etree.fromstring(zipfile.ZipFile(io.BytesIO(data)).read("ppt/presentation.xml"))
    if keep and {e.get("id") for e in tree.iter(f"{{{P14}}}sldId")} != {str(e.id) for e in Presentation(io.BytesIO(data)).slides._sldIdLst}: bad.append("shown master, kept: not every slide is in a section")
    if built["slides"] != (4 if keep else 1): bad.append(f"shown master, keep={keep}: the answer counts {built['slides']} slides")
# A master whose notes page has no text area: a deck with notes is still built (the notes have nowhere to go).
bare = Presentation(); master = bare.notes_master
for shape in list(master.placeholders):
    if shape.placeholder_format.type is not None and "BODY" in str(shape.placeholder_format.type): shape._element.getparent().remove(shape._element)
bare.save(os.path.join(folder, "bare-notes.pptx"))
json.dump({"template": "bare-notes.pptx"}, open(os.path.join(folder, "brand.json"), "w"))
try:
    deck.check_brand(deck.load_brand(folder))
    deck.build({"title": "t", "slides": [{"title": "s", "notes": "said aloud"}]}, deck.load_brand(folder))
except Exception as error: bad.append(f"a master whose notes page has no text area: {type(error).__name__}: {error}")
# A brand the start-up check refuses: a test deck can't be built on it.
json.dump({"template": "master.pptx", "layouts": {"table": "No Such Layout"}}, open(os.path.join(folder, "brand.json"), "w"))
try: deck.check_brand(deck.load_brand(folder)); bad.append("a brand pack no deck can be built on passed the start-up check")
except deck.DeckError as error:
    if "a test deck can't be built on the brand pack" not in str(error): bad.append(f"the start-up check refused with {error!r}")
# A brand folder the service can't read stops the start instead of giving plain decks.
locked = os.path.join(os.environ["BRAND_DIR"] + "-locked"); os.makedirs(locked); open(os.path.join(locked, "brand.json"), "w").write("{}"); os.chmod(locked, 0)
try:
    if os.geteuid() != 0:
        try: deck.load_brand(locked); bad.append("a brand folder the service can't read was taken as no brand")
        except deck.DeckError as error:
            if "can't be read by the service" not in str(error): bad.append(f"an unreadable brand folder: {error!r}")
finally: os.chmod(locked, 0o700)
# A template is refused at start if its decks would fetch from outside the file, or carry macros.
risky = Presentation()
risky.slide_masters[0].part.relate_to("file://files.example/share/logo.png", RT.IMAGE, is_external=True)
risky.save(os.path.join(folder, "risky.pptx"))
fine = Presentation(); fine.slide_masters[0].part.relate_to("https://example.com/", RT.HYPERLINK, is_external=True)
fine.save(os.path.join(folder, "fine.pptx"))
macro_path = os.path.join(folder, "macro.pptx")
Presentation().save(macro_path)
with zipfile.ZipFile(macro_path) as source: members = {name: source.read(name) for name in source.namelist()}
members["[Content_Types].xml"] = members["[Content_Types].xml"].replace(b"application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml", b"application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml")
if b"macroEnabled" not in members["[Content_Types].xml"]: bad.append("the macro test template was not made macro-enabled: the check below would prove nothing")
with zipfile.ZipFile(macro_path, "w") as target:
    for name, raw in members.items(): target.writestr(name, raw)
for name, words in [("risky.pptx", "links to a file outside itself"), ("macro.pptx", "plain presentation")]:
    json.dump({"template": name}, open(os.path.join(folder, "brand.json"), "w"))
    try: deck.load_brand(folder); bad.append(f"{name}: accepted")
    except deck.DeckError as error:
        if words not in str(error): bad.append(f"{name}: refused with {error!r}")
json.dump({"template": "fine.pptx"}, open(os.path.join(folder, "brand.json"), "w"))
try: deck.load_brand(folder)
except deck.DeckError as error: bad.append(f"a template with an ordinary web link was refused: {error!r}")
# A deck's file properties are its own: no template author, dates, preview picture or slide titles.
branded_meta = Presentation(); branded_meta.core_properties.author = "BRAND-AUTHOR"; branded_meta.core_properties.keywords = "BRAND-KEYWORDS"
branded_meta.save(os.path.join(folder, "meta.pptx"))
with zipfile.ZipFile(os.path.join(folder, "meta.pptx")) as source: members = {name: source.read(name) for name in source.namelist()}
members["docProps/app.xml"] = members["docProps/app.xml"].replace(b"<Application>", b"<Company>BRAND-COMPANY</Company><Application>")
with zipfile.ZipFile(os.path.join(folder, "meta.pptx"), "w") as target:
    for name, raw in members.items(): target.writestr(name, raw)
json.dump({"template": "meta.pptx"}, open(os.path.join(folder, "brand.json"), "w"))
for label, made in [("plain", deck.build(one(bullets=["x"]))[0]), ("branded", deck.build(one(bullets=["x"]), deck.load_brand(folder))[0])]:
    archive = zipfile.ZipFile(io.BytesIO(made)); props = Presentation(io.BytesIO(made)).core_properties
    docprops = b"".join(archive.read(n) for n in archive.namelist() if n.startswith("docProps/"))
    if any(n.startswith("docProps/thumbnail") for n in archive.namelist()): bad.append(f"{label}: the template's preview picture is in the deck")
    for leak in (b"Steve Canny", b"BRAND-AUTHOR", b"BRAND-KEYWORDS", b"BRAND-COMPANY", b"TitlesOfParts"):
        if leak in docprops: bad.append(f"{label}: the deck's properties carry {leak.decode()}")
    if props.author != "MindStone" or props.title != "t" or props.created.year < 2025: bad.append(f"{label}: properties {props.author!r} {props.title!r} {props.created}")
# Parts that say who worked on the master, and how, stay behind: authors (with their emails), comment
# authors, change and revision history, custom properties (sensitivity labels), document-library XML.
from pptx.opc.package import Part
from pptx.opc.packuri import PackURI
history = Presentation()
s = history.slides.add_slide(history.slide_layouts[1]); s.shapes.title.text = "SAMPLE-SLIDE"
def attach(owner, name, content_type, reltype, marker):
    part = Part(PackURI(name), content_type, history.part.package, f'<?xml version="1.0" encoding="UTF-8"?><x note="{marker}"/>'.encode())
    owner.relate_to(part, reltype)
attach(history.part, "/ppt/authors.xml", "application/vnd.ms-powerpoint.authors+xml", "http://schemas.microsoft.com/office/2018/10/relationships/authors", "AUTHOR-PERSON@example.com")
attach(history.part, "/ppt/commentAuthors.xml", "application/vnd.openxmlformats-officedocument.presentationml.commentAuthors+xml", RT.COMMENT_AUTHORS, "COMMENT-PERSON@example.com")
attach(history.part, "/ppt/changesInfos/changesInfo1.xml", "application/vnd.ms-powerpoint.changesinfo+xml", "http://schemas.microsoft.com/office/2016/11/relationships/changesInfo", "CHANGES-PERSON@example.com")
attach(history.part, "/ppt/revisionInfo.xml", "application/vnd.ms-powerpoint.revisioninfo+xml", "http://schemas.microsoft.com/office/2015/10/relationships/revisionInfo", "REVISION-MARK")
attach(history.part, "/customXml/item1.xml", "application/xml", RT.CUSTOM_XML, "LIBRARY-MARK")
attach(history.part.package, "/docProps/custom.xml", "application/vnd.openxmlformats-officedocument.custom-properties+xml", RT.CUSTOM_PROPERTIES, "MSIP_Label_TEMPLATE")
attach(history.part.package, "/docMetadata/LabelInfo.xml", "application/vnd.ms-office.classificationlabels+xml", "http://schemas.microsoft.com/office/2020/02/relationships/classificationlabels", "LABELINFO-MARK")
history.core_properties.last_printed = __import__("datetime").datetime(2019, 1, 1)
history.save(os.path.join(folder, "history.pptx"))
with zipfile.ZipFile(os.path.join(folder, "history.pptx")) as source:
    if sum(m in source.read(n) for n in source.namelist() for m in (b"AUTHOR-PERSON", b"MSIP_Label_TEMPLATE", b"LIBRARY-MARK")) != 3: bad.append("the history test master lacks its parts: the check below would prove nothing")
for keep in (False, True):
    json.dump({"template": "history.pptx", "keep_template_slides": keep}, open(os.path.join(folder, "brand.json"), "w"))
    made, _ = deck.build(one(bullets=["x"]), deck.load_brand(folder))
    archive = zipfile.ZipFile(io.BytesIO(made)); everything = b"".join(archive.read(n) for n in archive.namelist())
    # No kept slide has a comment, so the author lists go even with the slides kept.
    gone = [b"CHANGES-PERSON", b"REVISION-MARK", b"LIBRARY-MARK", b"MSIP_Label_TEMPLATE", b"LABELINFO-MARK", b"AUTHOR-PERSON", b"COMMENT-PERSON"]
    for marker in gone:
        if marker in everything: bad.append(f"history master, keep={keep}: {marker.decode()} is in the deck")
    if b"lastPrinted" in archive.read("docProps/core.xml"): bad.append(f"history master, keep={keep}: the master's last-printed date is in the deck")
    for problem in dangling(made): bad.append(f"history master, keep={keep}: a reference to a part that is gone: {problem}")
# A kept slide with a comment keeps the comment and the author list it names; dropped, both go.
commented = Presentation(os.path.join(folder, "history.pptx"))
comment_part = Part(PackURI("/ppt/comments/comment1.xml"), "application/vnd.openxmlformats-officedocument.presentationml.comments+xml", commented.part.package, b'<?xml version="1.0" encoding="UTF-8"?><p:cmLst xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cm authorId="0" dt="2020-01-01T00:00:00" idx="1"><p:pos x="10" y="10"/><p:text>KEPT-COMMENT</p:text></p:cm></p:cmLst>')
commented.slides[0].part.relate_to(comment_part, RT.COMMENTS)
commented.save(os.path.join(folder, "commented.pptx"))
for keep in (False, True):
    json.dump({"template": "commented.pptx", "keep_template_slides": keep}, open(os.path.join(folder, "brand.json"), "w"))
    made, _ = deck.build(one(bullets=["x"]), deck.load_brand(folder))
    everything = b"".join(zipfile.ZipFile(io.BytesIO(made)).read(n) for n in zipfile.ZipFile(io.BytesIO(made)).namelist())
    if keep and not (b"KEPT-COMMENT" in everything and b"COMMENT-PERSON" in everything): bad.append("commented master, kept: the kept slide's comment or its author list is gone")
    if not keep and (b"KEPT-COMMENT" in everything or b"COMMENT-PERSON" in everything or b"AUTHOR-PERSON" in everything): bad.append("commented master, dropped: a comment or an author list is in the deck")
    for problem in dangling(made): bad.append(f"commented master, keep={keep}: a reference to a part that is gone: {problem}")
# The same with a modern (2018-style) comment only: the kept slide keeps it and authors.xml.
modern = Presentation(os.path.join(folder, "history.pptx"))
modern_part = Part(PackURI("/ppt/comments/modernComment_100_1.xml"), "application/vnd.ms-powerpoint.comments+xml", modern.part.package, b'<?xml version="1.0" encoding="UTF-8"?><p188:cmLst xmlns:p188="http://schemas.microsoft.com/office/powerpoint/2018/8/main"><p188:cm id="{1}" authorId="{2}"><p188:txBody>MODERN-COMMENT</p188:txBody></p188:cm></p188:cmLst>')
modern.slides[0].part.relate_to(modern_part, "http://schemas.microsoft.com/office/2018/10/relationships/comments")
modern.save(os.path.join(folder, "modern.pptx"))
json.dump({"template": "modern.pptx", "keep_template_slides": True}, open(os.path.join(folder, "brand.json"), "w"))
made, _ = deck.build(one(bullets=["x"]), deck.load_brand(folder))
everything = b"".join(zipfile.ZipFile(io.BytesIO(made)).read(n) for n in zipfile.ZipFile(io.BytesIO(made)).namelist())
if not (b"MODERN-COMMENT" in everything and b"AUTHOR-PERSON" in everything): bad.append("modern-comment master, kept: the comment or authors.xml is gone")
# A brand.json that is a link pointing nowhere inside the container stops the start; so does a brand path that is a file.
linked_folder = os.environ["BRAND_DIR"] + "-dangling"; os.makedirs(linked_folder)
os.symlink("/nowhere/brand.json", os.path.join(linked_folder, "brand.json"))
try: deck.load_brand(linked_folder); bad.append("a brand.json link that points nowhere was taken as no brand")
except deck.DeckError as error:
    if "link the service can't follow" not in str(error): bad.append(f"a dangling brand.json link: {error!r}")
not_a_folder = os.environ["BRAND_DIR"] + "-file"; open(not_a_folder, "w").write("{}")
try: deck.load_brand(not_a_folder); bad.append("a brand path that is a file was accepted")
except deck.DeckError as error:
    if "is a file, not a folder" not in str(error): bad.append(f"a brand path that is a file: {error!r}")
# A brand folder that can be listed but not entered (a common chmod -R 644) stops the start too.
listable = os.environ["BRAND_DIR"] + "-listable"; os.makedirs(listable); open(os.path.join(listable, "brand.json"), "w").write("{}"); os.chmod(listable, 0o644)
try:
    if os.geteuid() != 0:
        try: deck.load_brand(listable); bad.append("a brand folder that can be listed but not entered was taken as no brand")
        except deck.DeckError as error:
            if "can't be read by the service" not in str(error): bad.append(f"a listable, unenterable brand folder: {error!r}")
finally: os.chmod(listable, 0o755)
# A brand pack with layouts and no template is checked at start too: the names must be python-pptx's own.
try: deck.check_brand(deck.Brand(layouts={"table": "No Such Layout"})); bad.append("a brand pack with a bad layout name and no template passed the start-up check")
except deck.DeckError as error:
    if "a test deck can't be built on the brand pack" not in str(error): bad.append(f"layouts without a template: {error!r}")
deck.check_brand(deck.Brand(layouts={"table": "Title Only"}, font="Montserrat"))
# The size cap refuses a deck over it.
saved_cap = deck.MAX_DECK_BYTES; deck.MAX_DECK_BYTES = 1000
try: deck.build(one(bullets=["x"])); bad.append("a deck over the size cap was built")
except deck.DeckError as error:
    if "over the" not in str(error) or "MiB limit" not in str(error): bad.append(f"the size cap refused with {error!r}")
finally: deck.MAX_DECK_BYTES = saved_cap
if deck.load_brand(None) != deck.Brand() or deck.load_brand(os.path.join(folder, "nothing-here")) != deck.Brand(): bad.append("no brand folder is not the plain brand")
if bad: print("\n".join(bad)); sys.exit(1)
print("deck builder checks passed")
PY

# --- A brand pack no deck can be built on stops the server's start, and says why.
BAD_BRAND="${TEMP_RUNTIME}/bad-brand"; mkdir -p "${BAD_BRAND}"
"${PY}" -c "import sys; from pptx import Presentation; Presentation().save(sys.argv[1])" "${BAD_BRAND}/master.pptx"
printf '%s' '{"template": "master.pptx", "layouts": {"table": "No Such Layout"}}' >"${BAD_BRAND}/brand.json"
( cd "${PROJECT_ROOT}/decks" && DECKS_HOST=127.0.0.1 DECKS_PORT="${DECKS_PORT}" DECKS_BRAND_DIR="${BAD_BRAND}" exec "${PY}" server.py ) >"${TEMP_RUNTIME}/bad-brand.log" 2>&1 &
bad_brand_pid=$!
for _ in $(seq 1 60); do kill -0 "${bad_brand_pid}" 2>/dev/null || break; sleep 0.25; done
if kill -0 "${bad_brand_pid}" 2>/dev/null; then kill "${bad_brand_pid}"; wait "${bad_brand_pid}" 2>/dev/null || true; fail "the server started on a brand pack no deck can be built on: $(head -c 300 "${TEMP_RUNTIME}/bad-brand.log")"; fi
bad_brand_status=0; wait "${bad_brand_pid}" || bad_brand_status=$?
[[ "${bad_brand_status}" -ne 0 ]] || fail "the server exited 0 on a brand pack no deck can be built on"
grep -q "the brand pack can't be used: a test deck can't be built on the brand pack" "${TEMP_RUNTIME}/bad-brand.log" || fail "the server's refusal to start doesn't say why: $(head -c 300 "${TEMP_RUNTIME}/bad-brand.log")"
echo "ok: a brand pack no deck can be built on stops the server's start"

# --- The server's handling of a fault, and memory across builds, in its own process.
"${PY}" - <<'PY' || fail "the deck server's fault handling (see above)"
import contextlib, io, sys
sys.path.insert(0, "decks")
import server
bad = []
real = server.deck.build
def broken(*_):
    raise RuntimeError("PERSONS-OWN-DECK-TEXT")
server.deck.build = broken
log = io.StringIO()
with contextlib.redirect_stderr(log):
    out = server.call_build_deck({"title": "t", "slides": [{"title": "s"}]})
server.deck.build = real
if out != {"isError": True, "content": [{"type": "text", "text": "The deck was not built: the deck service failed. An admin should check its log."}]}: bad.append(f"a fault in the builder is answered {out!r}")
if "build_deck failed: RuntimeError" not in log.getvalue(): bad.append(f"a fault is not logged by its type: {log.getvalue()!r}")
if "PERSONS-OWN-DECK-TEXT" in log.getvalue(): bad.append("a fault's message, which can carry the deck's text, is in the log")
if not server._building.acquire(blocking=False): bad.append("the build lock is held after a fault")
else: server._building.release()
# The connection cap and a connection's whole life, with short limits in this process.
import socket, threading, time
server.MAX_CONNECTIONS, server.CONNECTION_SECONDS = 3, 2
httpd = server.Server(("127.0.0.1", 0), server.Handler); port = httpd.server_address[1]
threading.Thread(target=httpd.serve_forever, daemon=True).start()
def closed_within(sock, seconds):
    sock.settimeout(seconds)
    try: return sock.recv(1) == b""
    except (socket.timeout, TimeoutError): return False
    except OSError: return True
drip = socket.create_connection(("127.0.0.1", port)); drip.sendall(b"GET /health HTTP/1.1\r\n")
held = [socket.create_connection(("127.0.0.1", port)) for _ in range(2)]
time.sleep(0.3)
extra = socket.create_connection(("127.0.0.1", port))
if not closed_within(extra, 1.0): bad.append("a connection past the cap was not closed at once")
started = time.monotonic()
while time.monotonic() - started < 5:
    try: drip.sendall(b"X")
    except OSError: break
    if closed_within(drip, 0.5): break
if time.monotonic() - started > 4.5: bad.append("a connection sending a byte at a time was not cut after its time")
for sock in held + [drip, extra]: sock.close()
time.sleep(3.5)
check = socket.create_connection(("127.0.0.1", port)); check.settimeout(3); check.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
if not check.recv(200).startswith(b"HTTP/1.1 200"): bad.append("the server does not serve again once connections are freed")
httpd.shutdown()
if bad: print("\n".join(bad)); sys.exit(1)
print("deck server fault checks passed")
PY
"${PY}" - <<'PY' || fail "memory across builds (see above)"
import resource, sys
sys.path.insert(0, "decks")
import server
def peak_mb():
    value = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return value / (1024 * 1024) if sys.platform == "darwin" else value / 1024
# The largest deck the limits allow: 40 table slides of 8 by 20 full cells, with full notes.
largest = {"title": "W", "slides": [{"layout": "table", "title": "T" * 200, "notes": "n" * 4000, "table": {"columns": ["c" * 200] * 8, "rows": [["x" * 200] * 8] * 20}}] * 40}
if server.call_build_deck(largest).get("isError"): print("the largest deck was not built"); sys.exit(1)
start = peak_mb()
for _ in range(15):
    server.call_build_deck(largest)
growth = peak_mb() - start
# Without collecting after each build this grows by about 10 MB a deck (150 MB over 15); with it, a few MB in all.
if growth > 60: print(f"memory grew {growth:.0f} MB over 15 of the largest decks"); sys.exit(1)
print(f"memory checks passed (grew {growth:.0f} MB over 15 of the largest decks)")
PY

# --- The override file: the gateway's DNS search domain is pinned.
"${PY}" - <<'PY' || fail "the deck override file (see above)"
import re, sys
text = open("deploy/docker/compose.decks.yml").read()
gateway = re.search(r"^  gateway:\n((?:    .*\n|\s*#.*\n|\n)+?)(?=^  \S)", text, re.M)
bad = []
if not gateway: bad.append("no gateway entry in compose.decks.yml")
else:
    body = gateway.group(1)
    if not re.search(r'^    dns_search: \["\."\]\s*$', body, re.M): bad.append('the gateway entry does not set dns_search: ["."]')
    if "MINDSTONE_DECKS_MCP_URL: http://decks:8080/mcp" not in body or not re.search(r"^    networks: \[decks\]", body, re.M): bad.append("the gateway entry lost its address or network")
# The file's own instructions for an existing override name all three gateway entries.
header = text.split("services:", 1)[0]
if not all(word in header for word in ("MINDSTONE_DECKS_MCP_URL", "decks", "dns_search")) or "two entries" in header: bad.append("the file's header doesn't name the gateway's three entries")
if bad: print("\n".join(bad)); sys.exit(1)
print("override file checks passed")
PY

# --- The address rule on its own.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "the MCP address rule (see above)"
import { mcpStackUrl, parseMcpServerUrl } from "./packages/mindstone-core/src/index.ts";
const bad: string[] = [];
const env = { MINDSTONE_DECKS_MCP_URL: "http://decks:8080/mcp" };
const ok = (value: unknown, e: Record<string, string | undefined> = env, policy = {}) => !("error" in parseMcpServerUrl(value, "url", policy, e));
if (!ok("http://decks:8080/mcp")) bad.push("the stack address itself is refused");
for (const other of ["http://decks:8080/mcp/", "http://decks:8080/", "http://decks:8080/mcp/x", "http://decks:8081/mcp", "http://decks/mcp", "http://decks2:8080/mcp", "http://decks.evil.example:8080/mcp", "https://decks:8080/mcp", "http://user@decks:8080/mcp", "http://decks:8080/mcp?x=1", "http://decks:8080/mcp#x", "http://127.0.0.1:8080/mcp", "http://sandbox:8080/mcp", "http://decks:8080/MCP", 7, undefined])
  if (ok(other)) bad.push("accepted as the stack address: " + String(other));
if (!ok("HTTP://DECKS:8080/mcp")) bad.push("the same address in other letter case is refused (scheme and host are not case sensitive)");
if (ok("http://decks:8080/mcp", {})) bad.push("with no stack address set, a private plain-http address is accepted");
for (const unusable of ["", "decks:8080/mcp", "https://decks:8080/mcp", "http://u:p@decks:8080/mcp", "http://decks:8080/mcp?x", "http://decks:8080/mcp#f", "http://decks:8080/mcp?", "http://decks:8080/mcp#", "ftp://decks/mcp"]) {
  if (mcpStackUrl({ MINDSTONE_DECKS_MCP_URL: unusable })) bad.push("usable as the stack address: " + JSON.stringify(unusable));
  if (ok("http://decks:8080/mcp", { MINDSTONE_DECKS_MCP_URL: unusable })) bad.push("a private address accepted under the unusable stack address " + JSON.stringify(unusable));
}
// The add-ons' list (MINDSTONE_STACK_MCP_URLS, #404): the deck address as a list entry gets the same answer
// for every candidate above, and the list set beside the deck address changes none of the deck's answers.
const candidates = ["http://decks:8080/mcp", "HTTP://DECKS:8080/mcp", "http://decks:8080/mcp/", "http://decks:8080/", "http://decks:8080/mcp/x", "http://decks:8081/mcp", "http://decks/mcp", "http://decks2:8080/mcp", "http://decks.evil.example:8080/mcp", "https://decks:8080/mcp", "http://user@decks:8080/mcp", "http://decks:8080/mcp?x=1", "http://decks:8080/mcp#x", "http://127.0.0.1:8080/mcp", "http://sandbox:8080/mcp", "http://decks:8080/MCP", 7, undefined];
const asEntry = { MINDSTONE_STACK_MCP_URLS: "http://decks:8080/mcp" };
const beside = { ...env, MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp" };
for (const candidate of candidates) {
  if (ok(candidate, asEntry) !== ok(candidate)) bad.push("as a list entry, the deck address answers differently for " + String(candidate));
  if (ok(candidate, beside) !== ok(candidate)) bad.push("with the list set, the deck address answers differently for " + String(candidate));
}
if (!ok("http://my-addon:8080/mcp", beside) || ok("http://my-addon:8080/mcp")) bad.push("a listed add-on is not accepted only when listed");
// The ordinary rule is as it was: https to a public host; a private host only with the opt-in, and then only https or plain loopback.
if (!ok("https://mcp.example.com/mcp")) bad.push("an ordinary https address is refused");
if (ok("http://mcp.example.com/mcp")) bad.push("plain http to a public host is accepted");
if (ok("https://10.0.0.5/mcp")) bad.push("a private address is accepted without the opt-in");
if (ok("http://10.0.0.5/mcp", env, { allowPrivateHosts: true })) bad.push("plain http to a private address that is not loopback is accepted with the opt-in");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("address rule checks passed");
TS

# --- The server.
printf '%s' "DECKS-SERVER-TOKEN-7731" >"${TEMP_RUNTIME}/decks-token"
( cd "${PROJECT_ROOT}/decks" && DECKS_HOST=127.0.0.1 DECKS_PORT="${DECKS_PORT}" DECKS_TOKEN_FILE="${TEMP_RUNTIME}/decks-token" exec "${PY}" server.py ) >"${TEMP_RUNTIME}/decks.log" 2>&1 &
decks_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${DECKS_PORT}/health" >/dev/null 2>&1 && break; sleep 0.25; done
DECKS_URL="${DECKS_URL}" PY_CHECK="${PY}" node --input-type=module <<'JS' || fail "the deck server (see above)"
import { execFileSync } from "node:child_process";
import fs from "node:fs";
const bad = [];
const url = process.env.DECKS_URL;
const rpc = async (body, headers = { authorization: "Bearer DECKS-SERVER-TOKEN-7731" }) => {
  let response;
  try {
    response = await fetch(url, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: typeof body === "string" ? body : JSON.stringify(body) });
  } catch (error) {
    // The server dropped the connection without an answer.
    return { status: "no answer (" + (error.cause?.code ?? error.message) + ")", json: undefined, text: "" };
  }
  const text = await response.text();
  let json; try { json = JSON.parse(text); } catch {}
  return { status: response.status, json, text };
};
let r = await rpc({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "smoke", version: "0" } } });
if (r.status !== 200 || r.json?.result?.protocolVersion !== "2025-06-18" || r.json.result.serverInfo?.name !== "mindstone-decks") bad.push("initialize: " + r.text.slice(0, 200));
r = await rpc({ jsonrpc: "2.0", id: 2, method: "initialize", params: { protocolVersion: "1999-01-01" } });
if (r.json?.result?.protocolVersion !== "2025-06-18") bad.push("an unknown version is not answered with the newest this server speaks");
r = await rpc({ jsonrpc: "2.0", method: "notifications/initialized" });
if (r.status !== 202 || r.text !== "") bad.push("a notification is answered " + r.status + " " + r.text.slice(0, 80));
r = await rpc({ jsonrpc: "2.0", id: 3, method: "tools/list" });
const tools = r.json?.result?.tools ?? [];
if (tools.length !== 1 || tools[0].name !== "build_deck" || tools[0].inputSchema?.type !== "object") bad.push("tools/list: " + r.text.slice(0, 200));
// The schema uses only keywords the gateway keeps as they are: none it drops.
if (/"(pattern|patternProperties|format|minLength|maxLength|uniqueItems|\$ref|\$defs)"/.test(JSON.stringify(tools[0]?.inputSchema))) bad.push("the tool's schema uses a keyword the gateway drops");
const deck = { title: "Smoke deck", file_name: "../smoke deck", slides: [{ layout: "title", title: "Smoke deck" }, { title: "Points", bullets: ["one", "two"] }] };
r = await rpc({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "build_deck", arguments: deck } });
const content = r.json?.result?.content ?? [];
const resource = content[1]?.resource;
if (r.json?.result?.isError || content.length !== 2 || content[0]?.type !== "text" || !/^Built smoke deck\.pptx: 2 slide\(s\), \d+ KB\.$/.test(content[0].text)) bad.push("tools/call: " + JSON.stringify(content[0] ?? r.text).slice(0, 200));
if (content[1]?.type !== "resource" || resource?.uri !== "file:///smoke%20deck.pptx" || resource?.name !== "smoke deck.pptx" || resource?.mimeType !== "application/vnd.openxmlformats-officedocument.presentationml.presentation" || typeof resource?.blob !== "string") bad.push("the file is not an embedded resource in the agreed form: " + JSON.stringify({ ...resource, blob: undefined }));
else {
  const file = Buffer.from(resource.blob, "base64");
  if (file.subarray(0, 2).toString() !== "PK" || file.length > 2 * 1024 * 1024) bad.push("the blob is not a small zip file: " + file.length + " bytes");
  fs.writeFileSync(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/smoke.pptx", file);
  const slides = execFileSync(process.env.PY_CHECK, ["-c", "import sys; from pptx import Presentation; print(len(list(Presentation(sys.argv[1]).slides)))", process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/smoke.pptx"]).toString().trim();
  if (slides !== "2") bad.push("the returned file opens with " + slides + " slides, not 2");
}
r = await rpc({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "build_deck", arguments: { title: "t", slides: Array.from({ length: 41 }, () => ({ title: "s" })) } } });
if (r.json?.result?.isError !== true || !/at most 40 slides/.test(r.json.result.content?.[0]?.text ?? "") || r.json.result.content.length !== 1) bad.push("a deck over the limit: " + r.text.slice(0, 200));
r = await rpc({ jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "other", arguments: {} } });
if (r.json?.error?.code !== -32602) bad.push("an unknown tool: " + r.text.slice(0, 120));
r = await rpc({ jsonrpc: "2.0", id: 7, method: "resources/list" });
if (r.json?.error?.code !== -32601) bad.push("an unknown method: " + r.text.slice(0, 120));
r = await rpc("{not json");
if (r.status !== 400) bad.push("a body that is not JSON is answered " + r.status);
r = await rpc({ jsonrpc: "2.0", id: 8, method: "tools/list" }, {});
if (r.status !== 401) bad.push("no token is answered " + r.status);
r = await rpc({ jsonrpc: "2.0", id: 9, method: "tools/list" }, { authorization: "Bearer DECKS-SERVER-TOKEN-7732" });
if (r.status !== 401) bad.push("a wrong token is answered " + r.status);
r = await rpc(JSON.stringify({ jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "build_deck", arguments: { title: "x".repeat(600 * 1024), slides: [] } } }));
if (r.status !== 413) bad.push("a body over the limit is answered " + r.status);
// Text XML can't hold, sent as JSON escapes: a deck, not a dropped connection.
for (const [label, odd] of [["a lone surrogate", "\\ud800"], ["U+FFFE", "\\ufffe"]]) {
  r = await rpc(`{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"build_deck","arguments":{"title":"t${odd}","slides":[{"title":"s${odd}"}]}}}`);
  if (r.status !== 200 || r.json?.result?.isError !== undefined || r.json?.result?.content?.[1]?.type !== "resource") bad.push(label + " in a deck: " + r.status + " " + r.text.slice(0, 160));
}
// JSON nested past Python's recursion limit is a bad request, not a dropped connection.
r = await rpc("[".repeat(200000));
if (r.status !== 400 || r.json?.error?.code !== -32700) bad.push("deeply nested JSON is answered " + r.status + " " + r.text.slice(0, 120));
// A GET that carries a body is answered and its connection closed: the body is never read.
{
  const net = await import("node:net");
  const reply = await new Promise((resolve, reject) => {
    const socket = net.connect(Number(new URL(url).port), "127.0.0.1", () => socket.write("GET /health HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"));
    let data = ""; socket.on("data", (chunk) => { data += chunk; }); socket.on("end", () => resolve(data)); socket.on("error", reject);
    setTimeout(() => { socket.destroy(); resolve(data + "\n[still open after 3 s]"); }, 3000);
  });
  if (!/^HTTP\/1\.1 200/.test(reply) || !/connection: close/i.test(reply) || /still open/.test(reply)) bad.push("a GET with a body: " + JSON.stringify(reply.slice(0, 200)));
}
// Every answer closes its connection, and a request with two lengths, or a length and chunks, is refused.
{
  const net = await import("node:net");
  const raw = (text) => new Promise((resolve, reject) => {
    const socket = net.connect(Number(new URL(url).port), "127.0.0.1", () => socket.write(text));
    let data = ""; socket.on("data", (chunk) => { data += chunk; }); socket.on("end", () => resolve(data)); socket.on("error", reject);
    setTimeout(() => { socket.destroy(); resolve(data + "\n[still open after 3 s]"); }, 3000);
  });
  const ping = JSON.stringify({ jsonrpc: "2.0", id: 13, method: "ping" });
  const auth = "Authorization: Bearer DECKS-SERVER-TOKEN-7731\r\n";
  let reply = await raw(`POST /mcp HTTP/1.1\r\nHost: x\r\n${auth}Content-Type: application/json\r\nContent-Length: ${ping.length}\r\n\r\n${ping}`);
  if (!/^HTTP\/1\.1 200/.test(reply) || !/connection: close/i.test(reply) || /still open/.test(reply)) bad.push("an answer did not close its connection: " + JSON.stringify(reply.slice(0, 160)));
  reply = await raw(`POST /mcp HTTP/1.1\r\nHost: x\r\n${auth}Content-Length: ${ping.length}\r\nContent-Length: 0\r\n\r\n${ping}`);
  if (!/^HTTP\/1\.1 400/.test(reply) || (reply.match(/HTTP\/1\.1/g) ?? []).length !== 1) bad.push("two Content-Lengths: " + JSON.stringify(reply.slice(0, 160)));
  reply = await raw(`POST /mcp HTTP/1.1\r\nHost: x\r\n${auth}Content-Length: ${ping.length}\r\nTransfer-Encoding: chunked\r\n\r\n${ping}`);
  if (!/^HTTP\/1\.1 400/.test(reply)) bad.push("a Content-Length with chunks: " + JSON.stringify(reply.slice(0, 160)));
  reply = await raw(`GET /health HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 40\r\n\r\n${ping}`);
  if ((reply.match(/HTTP\/1\.1/g) ?? []).length !== 1) bad.push("a body after a GET was answered as a second request: " + JSON.stringify(reply.slice(0, 200)));
}
r = await rpc({ jsonrpc: "2.0", id: 12, method: "ping" });
if (r.json?.result === undefined) bad.push("the server no longer answers after the odd requests: " + r.text.slice(0, 120));
for (const [method, path, want] of [["GET", "/mcp", 405], ["DELETE", "/mcp", 405], ["GET", "/other", 404], ["POST", "/other", 404]]) {
  const response = await fetch(url.replace("/mcp", path), { method, headers: { authorization: "Bearer DECKS-SERVER-TOKEN-7731" } });
  if (response.status !== want) bad.push(method + " " + path + " is answered " + response.status + ", not " + want);
}
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("deck server checks passed");
JS
# The log is the server's (its start line is there), and holds nothing a deck said.
grep -q "mindstone-decks .* listening on 127.0.0.1:${DECKS_PORT}" "${TEMP_RUNTIME}/decks.log" || fail "the deck server's log is not where this smoke reads it: $(head -c 300 "${TEMP_RUNTIME}/decks.log")"
if grep -qF -e "Smoke deck" -e "Points" "${TEMP_RUNTIME}/decks.log"; then fail "the deck server logged a deck's text"; fi

# --- Through the gateway's admin API, with no private-host opt-in.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "DECKS_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "DECKS_SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
BASE="http://127.0.0.1:${GATEWAY_PORT}"
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
BODY="${TEMP_RUNTIME}/body.json"
ADMIN=(-H "Authorization: Bearer ${DECKS_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${DECKS_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
expect() { [[ "$1" == "$2" ]] || fail "$3: expected $2, got $1: $(head -c 600 "${BODY}")"; }
expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"
expect "$(post /admin/secrets/mcp-decks.token '{"value":"DECKS-SERVER-TOKEN-7731"}')" 200 "storing the deck server's token"
expect "$(post /admin/mcp/servers/other '{"url":"http://127.0.0.1:'"${DECKS_PORT}"'/other","secret":"mcp-decks.token"}')" 400 "another plain-http address on this machine, without the opt-in"
expect "$(post /admin/mcp/servers/decks '{"url":"'"${DECKS_URL}"'","secret":"mcp-decks.token"}')" 200 "adding the stack's deck server"
expect "$(post /admin/mcp/servers/decks/discover '{}')" 200 "listing the deck server's tools"
HASH="$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const t=(b.tools||[]).find((t)=>t.name==="build_deck"); if(!t||t.unusable||t.schemaTooLarge||!t.schemaHash){console.error(JSON.stringify(b).slice(0,600));process.exit(1)} process.stdout.write(t.schemaHash)' "${BODY}")" || fail "build_deck is not listed as a tool that can be allowed"
expect "$(post /admin/mcp/servers/decks/tools '{"name":"build_deck","schemaHash":"'"${HASH}"'"}')" 200 "allowing build_deck with its hash"
grep -q 'DECKS-SERVER-TOKEN-7731' "${TEMP_RUNTIME}/gateway.log" && fail "the deck server's token is in the gateway log"

# --- The allowed tool as an owner turn runs it: the address is checked again at the call, under the same rule.
DATA="${TEMP_RUNTIME}/mindstone" DECKS_URL="${DECKS_URL}" node --input-type=module <<'NODE' || fail "the build_deck call through the gateway's MCP extension (see above)"
import { mcpCallTool } from "./packages/mindstone-core/dist/index.js";
import { mcpExtensionFactory } from "./packages/mindstone-gateway/dist/mcp-extension.js";
const bad = [];
const called = [], stored = [];
const turn = () => {
  const tools = new Map();
  mcpExtensionFactory({
    paths: { dataDir: process.env.DATA },
    allowPrivateHosts: false,
    readSecret: (name) => (name === "mcp-decks.token" ? "DECKS-SERVER-TOKEN-7731" : undefined),
    callTool: (target, ...rest) => { called.push(target.url); return mcpCallTool(target, ...rest); },
    storeFile: (file) => { stored.push(file); return { ok: true, line: `[${file.name}](/api/mindstone/files/${"0".repeat(32)}/x)` }; },
  })({ registerTool: (t) => tools.set(t.name, t) });
  return tools;
};
let tools = turn();
const tool = [...tools.values()].find((t) => t.label === "decks: build_deck");
if (!tool) { console.error("build_deck is not registered for an owner turn: " + [...tools.keys()].join(", ")); process.exit(1); }
const args = { title: "Call path", slides: [{ layout: "title", title: "Call path" }, { title: "One", bullets: ["a"] }] };
let out = await tool.execute("c1", args);
if (called.join() !== process.env.DECKS_URL) bad.push("the call did not go to the stack's address: " + JSON.stringify(called));
if (out.details?.error || out.details?.isError) bad.push("the call was refused or failed: " + out.content[0].text.slice(0, 300));
if (stored.length !== 1 || stored[0].name !== "Call path.pptx" || stored[0].bytes.subarray(0, 2).toString() !== "PK") bad.push("the deck was not handed to the file store: " + JSON.stringify(stored.map((f) => ({ name: f.name, size: f.bytes.length }))));
if (!out.content[0].text.includes("MindStone kept these files")) bad.push("the model is not told about the file: " + out.content[0].text.slice(0, 200));
// With the stack's address unset, the same registered server is refused at the call, and nothing is sent.
delete process.env.MINDSTONE_DECKS_MCP_URL;
tools = turn();
out = await [...tools.values()].find((t) => t.label === "decks: build_deck").execute("c2", args);
if (out.details?.error !== "address" || called.length !== 1) bad.push("with MINDSTONE_DECKS_MCP_URL unset, the call is " + JSON.stringify({ details: out.details, called }));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("ok: an owner turn's build_deck call goes to the stack's address and its deck is stored; with the address unset it is refused at the call");
NODE

echo "PASS: the deck builder (slides, limits, text XML can't hold, file names, a brand pack and its start check, masters whose slides are pointed at, refused masters, fresh file properties), the deck server (MCP, the .pptx as an embedded resource, token, limits, faults answered, memory flat, one request a connection, connection cap and lifetime), the override file, the gateway's rule that accepts the stack's deck address exactly and nothing else, and an owner turn's call through it"
