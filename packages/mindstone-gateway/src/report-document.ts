/**
 * A plain report document (a title, label/value lines, tables and notes) written as Word (.docx) and
 * as PDF, with no dependency beyond Node (MindStone-Agent #323's usage export). The gateway has no
 * runtime dependencies, so both formats are written here by hand, small and checked:
 *
 * - .docx is a zip of WordprocessingML; the zip is written stored (no compression), with each entry's
 *   CRC from node:zlib.
 * - PDF uses the standard Courier and Helvetica fonts, so nothing is embedded. Courier's glyphs are all
 *   600/1000 em wide, which lets tables line up and be cut to fit exactly. Those fonts show only the
 *   Windows-1252 characters: anything else is shown as "?", and the document then says so and points
 *   to the Word and CSV exports, which show them (Word keeps every character XML allows).
 */
import { crc32 } from "node:zlib";

export type ReportColumn = { label: string; align?: "left" | "right" };
export type ReportTable = {
  title: string;
  columns: ReportColumn[];
  rows: string[][];
  /** A line under the table (e.g. that it was cut short). */
  note?: string;
};
export type ReportDocument = {
  title: string;
  /** Label and value lines under the title: when, who, which range and filters. */
  lines: Array<[string, string]>;
  /** A second block of label and value lines, the totals. */
  totalsTitle: string;
  totals: Array<[string, string]>;
  tables: ReportTable[];
  notesTitle: string;
  notes: string[];
};

// ---------------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------------

/**
 * Text as XML 1.0 allows it: control characters other than tab and newline, lone surrogates and the
 * two non-characters U+FFFE/U+FFFF are not allowed anywhere in an XML document, so they become U+FFFD.
 */
export function xmlSafe(text: string): string {
  let out = "";
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        out += text[i]! + text[i + 1]!;
        i += 1;
      } else out += "�";
      continue;
    }
    if (code >= 0xdc00 && code <= 0xdfff) out += "�";
    else if (code === 0x9 || code === 0xa || code === 0xd) out += text[i];
    else if (code < 0x20 || code === 0xfffe || code === 0xffff) out += "�";
    else out += text[i];
  }
  return out;
}

function xmlText(text: string): string {
  return xmlSafe(text).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

// ---------------------------------------------------------------------------
// Zip (stored)
// ---------------------------------------------------------------------------

/** A zip archive of these entries, stored (no compression), as Word reads a .docx. */
export function zipStored(entries: Array<{ name: string; data: Buffer }>): Buffer {
  const locals: Buffer[] = [];
  const centrals: Buffer[] = [];
  let offset = 0;
  // 1980-01-01 00:00, the zip format's earliest date: the archive is the same for the same content.
  const dosTime = 0;
  const dosDate = (0 << 9) | (1 << 5) | 1;
  for (const entry of entries) {
    const name = Buffer.from(entry.name, "utf8");
    const crc = crc32(entry.data) >>> 0;
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4); // version needed
    local.writeUInt16LE(0x0800, 6); // flags: names are UTF-8
    local.writeUInt16LE(0, 8); // stored
    local.writeUInt16LE(dosTime, 10);
    local.writeUInt16LE(dosDate, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(entry.data.length, 18);
    local.writeUInt32LE(entry.data.length, 22);
    local.writeUInt16LE(name.length, 26);
    local.writeUInt16LE(0, 28);
    locals.push(local, name, entry.data);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4); // version made by
    central.writeUInt16LE(20, 6); // version needed
    central.writeUInt16LE(0x0800, 8);
    central.writeUInt16LE(0, 10);
    central.writeUInt16LE(dosTime, 12);
    central.writeUInt16LE(dosDate, 14);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(entry.data.length, 20);
    central.writeUInt32LE(entry.data.length, 24);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt32LE(offset, 42);
    centrals.push(central, name);
    offset += 30 + name.length + entry.data.length;
  }
  const centralSize = centrals.reduce((sum, part) => sum + part.length, 0);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, ...centrals, end]);
}

// ---------------------------------------------------------------------------
// Word (.docx)
// ---------------------------------------------------------------------------

const W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"';

function run(text: string, opts: { bold?: boolean } = {}): string {
  return `<w:r>${opts.bold ? "<w:rPr><w:b/></w:rPr>" : ""}<w:t xml:space="preserve">${xmlText(text)}</w:t></w:r>`;
}

function para(content: string, opts: { style?: string; align?: "right" } = {}): string {
  const props = [opts.style ? `<w:pStyle w:val="${opts.style}"/>` : "", opts.align ? `<w:jc w:val="${opts.align}"/>` : ""].join("");
  return `<w:p>${props ? `<w:pPr>${props}</w:pPr>` : ""}${content}</w:p>`;
}

/** Usable width of a landscape US Letter page with 0.75 inch margins, in twentieths of a point. */
const DOCX_WIDTH = 15840 - 2 * 1080;

/** Column widths in characters: each as wide as its widest cell, within limits. */
export function columnChars(table: ReportTable): number[] {
  return table.columns.map((column, i) => {
    const longest = Math.max(column.label.length, ...table.rows.map((row) => [...(row[i] ?? "")].length));
    // Two characters more for the cell's padding, so a short header ("Calls") never wraps.
    return Math.min(Math.max(longest, 4), 60) + 2;
  });
}

function docxTable(table: ReportTable): string {
  const chars = columnChars(table);
  const total = chars.reduce((sum, width) => sum + width, 0);
  const widths = chars.map((width) => Math.floor((DOCX_WIDTH * width) / total));
  const cell = (text: string, i: number, bold: boolean) =>
    `<w:tc><w:tcPr><w:tcW w:w="${widths[i]}" w:type="dxa"/></w:tcPr>${para(run(text, { bold }), { style: "TableText", align: table.columns[i]!.align === "right" ? "right" : undefined })}</w:tc>`;
  const header = `<w:tr><w:trPr><w:tblHeader/></w:trPr>${table.columns.map((column, i) => cell(column.label, i, true)).join("")}</w:tr>`;
  const rows = table.rows
    .map((row) => `<w:tr><w:trPr><w:cantSplit/></w:trPr>${table.columns.map((_, i) => cell(row[i] ?? "", i, false)).join("")}</w:tr>`)
    .join("");
  return (
    `<w:tbl><w:tblPr><w:tblStyle w:val="ReportTable"/><w:tblW w:w="${DOCX_WIDTH}" w:type="dxa"/><w:tblLayout w:type="fixed"/><w:tblCellMar><w:top w:w="40" w:type="dxa"/><w:left w:w="108" w:type="dxa"/><w:bottom w:w="40" w:type="dxa"/><w:right w:w="108" w:type="dxa"/></w:tblCellMar><w:tblLook w:val="0420" w:firstRow="1" w:noHBand="1" w:noVBand="1"/></w:tblPr>` +
    `<w:tblGrid>${widths.map((width) => `<w:gridCol w:w="${width}"/>`).join("")}</w:tblGrid>${header}${rows}</w:tbl>`
  );
}

const DOCX_STYLES = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles ${W}>
<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="Calibri" w:cs="Calibri"/><w:sz w:val="20"/><w:szCs w:val="20"/><w:lang w:val="en-US"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="60" w:line="259" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>
<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:after="120"/></w:pPr><w:rPr><w:b/><w:sz w:val="36"/><w:szCs w:val="36"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="240" w:after="80"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/><w:szCs w:val="26"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="TableText"><w:name w:val="Table Text"/><w:basedOn w:val="Normal"/><w:pPr><w:spacing w:after="0" w:line="240" w:lineRule="auto"/></w:pPr><w:rPr><w:sz w:val="18"/><w:szCs w:val="18"/></w:rPr></w:style>
<w:style w:type="table" w:default="1" w:styleId="TableNormal"><w:name w:val="Normal Table"/><w:tblPr><w:tblInd w:w="0" w:type="dxa"/><w:tblCellMar><w:top w:w="0" w:type="dxa"/><w:left w:w="108" w:type="dxa"/><w:bottom w:w="0" w:type="dxa"/><w:right w:w="108" w:type="dxa"/></w:tblCellMar></w:tblPr></w:style>
<w:style w:type="table" w:styleId="ReportTable"><w:name w:val="Report Table"/><w:basedOn w:val="TableNormal"/><w:tblPr><w:tblBorders><w:top w:val="single" w:sz="4" w:space="0" w:color="999999"/><w:bottom w:val="single" w:sz="4" w:space="0" w:color="999999"/><w:insideH w:val="single" w:sz="2" w:space="0" w:color="DDDDDD"/></w:tblBorders><w:tblCellMar><w:top w:w="40" w:type="dxa"/><w:bottom w:w="40" w:type="dxa"/></w:tblCellMar></w:tblPr></w:style>
</w:styles>`;

/** The document as a Word (.docx) file. */
export function renderDocx(doc: ReportDocument): Buffer {
  const pairs = (items: Array<[string, string]>) => items.map(([label, value]) => para(run(`${label}: `, { bold: true }) + run(value))).join("");
  const body = [
    para(run(doc.title), { style: "Title" }),
    pairs(doc.lines),
    para(run(doc.totalsTitle), { style: "Heading1" }),
    pairs(doc.totals),
    ...doc.tables.flatMap((table) => [
      para(run(table.title), { style: "Heading1" }),
      table.rows.length ? docxTable(table) : para(run("Nothing in this range.")),
      table.note ? para(run(table.note)) : "",
    ]),
    para(run(doc.notesTitle), { style: "Heading1" }),
    ...doc.notes.map((note) => para(run(note))),
  ].join("");
  // US Letter, landscape (the tables are wide), 0.75 inch margins.
  const section = `<w:sectPr><w:pgSz w:w="15840" w:h="12240" w:orient="landscape"/><w:pgMar w:top="1080" w:right="1080" w:bottom="1080" w:left="1080" w:header="720" w:footer="720" w:gutter="0"/></w:sectPr>`;
  const document = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n<w:document ${W}><w:body>${body}${section}</w:body></w:document>`;
  const contentTypes = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/></Types>`;
  const rels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/></Relationships>`;
  const documentRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>`;
  const core = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>${xmlText(doc.title)}</dc:title><dc:creator>MindStone</dc:creator></cp:coreProperties>`;
  const utf8 = (text: string) => Buffer.from(text, "utf8");
  return zipStored([
    { name: "[Content_Types].xml", data: utf8(contentTypes) },
    { name: "_rels/.rels", data: utf8(rels) },
    { name: "word/document.xml", data: utf8(document) },
    { name: "word/_rels/document.xml.rels", data: utf8(documentRels) },
    { name: "word/styles.xml", data: utf8(DOCX_STYLES) },
    { name: "docProps/core.xml", data: utf8(core) },
  ]);
}

// ---------------------------------------------------------------------------
// PDF
// ---------------------------------------------------------------------------

/** Windows-1252's characters from 0x80 to 0x9F (the rest of 0xA0 to 0xFF is Latin-1's). */
const CP1252_HIGH: Record<number, number> = {
  0x20ac: 0x80, 0x201a: 0x82, 0x0192: 0x83, 0x201e: 0x84, 0x2026: 0x85, 0x2020: 0x86, 0x2021: 0x87, 0x02c6: 0x88,
  0x2030: 0x89, 0x0160: 0x8a, 0x2039: 0x8b, 0x0152: 0x8c, 0x017d: 0x8e, 0x2018: 0x91, 0x2019: 0x92, 0x201c: 0x93,
  0x201d: 0x94, 0x2022: 0x95, 0x2013: 0x96, 0x2014: 0x97, 0x02dc: 0x98, 0x2122: 0x99, 0x0161: 0x9a, 0x203a: 0x9b,
  0x0153: 0x9c, 0x017e: 0x9e, 0x0178: 0x9f,
};

/** One character as a Windows-1252 byte, or null when the standard fonts can't show it. */
function cp1252(char: string): number | null {
  const code = char.codePointAt(0)!;
  if (code >= 0x20 && code <= 0x7e) return code;
  if (code >= 0xa0 && code <= 0xff) return code;
  return CP1252_HIGH[code] ?? null;
}

/** Text as the PDF shows it, a character per code point; `lossy` says whether any became "?". */
export function pdfChars(text: string): { chars: string[]; lossy: boolean } {
  const chars: string[] = [];
  let lossy = false;
  for (const char of text) {
    if (char === "\t") {
      chars.push(" ");
      continue;
    }
    if (cp1252(char) === null) {
      chars.push("?");
      lossy = true;
    } else chars.push(char);
  }
  return { chars, lossy };
}

/** A PDF hex string of Windows-1252 bytes (no escaping to get wrong). */
function pdfHex(chars: string[]): string {
  return `<${chars.map((char) => (cp1252(char) ?? 0x3f).toString(16).padStart(2, "0")).join("")}>`;
}

const PAGE_W = 792;
const PAGE_H = 612;
const MARGIN = 48;
const BODY_SIZE = 8.5;
const CHAR_W = BODY_SIZE * 0.6; // Courier: every glyph is 600/1000 em
const LINE = 11;
const COLS = Math.floor((PAGE_W - 2 * MARGIN) / CHAR_W);

/** Cut to a width in characters, with an ellipsis when cut. */
function fit(chars: string[], width: number): string[] {
  if (chars.length <= width) return chars;
  return [...chars.slice(0, Math.max(0, width - 1)), "…"];
}

/** Words wrapped to a width in characters; a word longer than the width is broken. */
function wrap(chars: string[], width: number): string[][] {
  const lines: string[][] = [];
  let line: string[] = [];
  let word: string[] = [];
  const flushWord = () => {
    while (word.length > width) {
      if (line.length) {
        lines.push(line);
        line = [];
      }
      lines.push(word.slice(0, width));
      word = word.slice(width);
    }
    const need = line.length ? line.length + 1 + word.length : word.length;
    if (need > width) {
      lines.push(line);
      line = [...word];
    } else line = line.length ? [...line, " ", ...word] : [...word];
    word = [];
  };
  for (const char of chars) {
    if (char === " " || char === "\n") {
      if (word.length) flushWord();
      if (char === "\n") {
        lines.push(line);
        line = [];
      }
    } else word.push(char);
  }
  if (word.length) flushWord();
  if (line.length || lines.length === 0) lines.push(line);
  return lines;
}

/** The document as a PDF file (US Letter, landscape: the tables are wide). */
export function renderPdf(doc: ReportDocument): Buffer {
  let lossy = false;
  const chars = (text: string) => {
    const result = pdfChars(text);
    lossy ||= result.lossy;
    return result.chars;
  };
  const pages: string[][] = [];
  let ops: string[] = [];
  let y = 0;
  const newPage = () => {
    ops = [];
    pages.push(ops);
    y = PAGE_H - MARGIN;
  };
  const text = (font: string, size: number, x: number, line: string[]) => {
    if (line.length) ops.push(`BT /${font} ${size} Tf ${x.toFixed(2)} ${y.toFixed(2)} Td ${pdfHex(line)} Tj ET`);
  };
  const need = (height: number) => {
    if (y - height < MARGIN + LINE) newPage();
  };
  const body = (line: string[], bold = false) => {
    need(LINE);
    y -= LINE;
    text(bold ? "F3" : "F2", BODY_SIZE, MARGIN, line);
  };
  const heading = (title: string, size: number) => {
    // Kept with what follows: room for the heading, a table's header and its first rows.
    need(size * 1.6 + 4 + LINE * 5);
    y -= size * 1.6;
    text("F1", size, MARGIN, fit(chars(title), Math.floor((PAGE_W - 2 * MARGIN) / (size * 0.6))));
    y -= 4;
  };
  const pairs = (items: Array<[string, string]>) => {
    for (const [label, value] of items) {
      const head = chars(`${label}: `);
      const lines = wrap([...head, ...chars(value)], COLS);
      lines.forEach((line) => body(line));
    }
  };
  newPage();
  heading(doc.title, 16);
  pairs(doc.lines);
  heading(doc.totalsTitle, 11);
  pairs(doc.totals);
  for (const table of doc.tables) {
    heading(table.title, 11);
    if (!table.rows.length) {
      body(chars("Nothing in this range."));
    } else {
      const cells = table.rows.map((row) => table.columns.map((_, i) => chars(row[i] ?? "")));
      const heads = table.columns.map((column) => chars(column.label));
      // Each column as wide as its widest cell; while the table is wider than the page, the widest
      // column gives up a character (cut with an ellipsis), so no column is squeezed to nothing.
      const widths = table.columns.map((_, i) => Math.max(heads[i]!.length, ...cells.map((row) => row[i]!.length)));
      const tableWidth = () => widths.reduce((sum, width) => sum + width, 0) + 2 * (widths.length - 1);
      while (tableWidth() > COLS) {
        const widest = widths.indexOf(Math.max(...widths));
        if (widths[widest]! <= 6) break;
        widths[widest] = widths[widest]! - 1;
      }
      const line = (row: string[][]) => {
        const out: string[] = [];
        row.forEach((cell, i) => {
          const width = widths[i]!;
          const shown = fit(cell, width);
          const pad = Array<string>(Math.max(0, width - shown.length)).fill(" ");
          if (i > 0) out.push(" ", " ");
          out.push(...(table.columns[i]!.align === "right" ? [...pad, ...shown] : [...shown, ...pad]));
        });
        return fit(out, COLS);
      };
      const header = () => {
        body(line(heads), true);
        ops.push(`0.6 G 0.5 w ${MARGIN} ${(y - 3).toFixed(2)} m ${PAGE_W - MARGIN} ${(y - 3).toFixed(2)} l S 0 G`);
        y -= 2;
      };
      need(LINE * 3);
      header();
      for (const row of cells) {
        if (y - LINE < MARGIN + LINE) {
          newPage();
          header();
        }
        body(line(row));
      }
    }
    if (table.note) wrap(chars(table.note), COLS).forEach((line) => body(line));
  }
  heading(doc.notesTitle, 11);
  const notes = [...doc.notes];
  for (const note of notes) wrap(chars(note), COLS).forEach((line) => body(line));
  if (lossy) {
    const said = "Some characters can't be shown in this PDF's fonts and are shown as \"?\". The Word and CSV exports show them.";
    y -= 4;
    wrap(chars(said), COLS).forEach((line) => body(line));
  }
  // Page numbers, now that the count is known.
  pages.forEach((page, i) => {
    page.push(`BT /F2 ${BODY_SIZE} Tf ${MARGIN} ${(MARGIN - LINE).toFixed(2)} Td ${pdfHex(chars(`${doc.title} - page ${i + 1} of ${pages.length}`))} Tj ET`);
  });

  // Objects: 1 catalog, 2 pages, 3-5 fonts, 6 info, then a page and its content per page.
  const objects: string[] = [];
  const pageIds = pages.map((_, i) => 7 + i * 2);
  objects[1] = "<< /Type /Catalog /Pages 2 0 R >>";
  objects[2] = `<< /Type /Pages /Kids [${pageIds.map((id) => `${id} 0 R`).join(" ")}] /Count ${pages.length} >>`;
  objects[3] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>";
  objects[4] = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>";
  objects[5] = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold /Encoding /WinAnsiEncoding >>";
  objects[6] = `<< /Title ${pdfHex(chars(doc.title))} /Producer (MindStone) >>`;
  pages.forEach((page, i) => {
    const content = page.join("\n");
    objects[pageIds[i]!] =
      `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${PAGE_W} ${PAGE_H}] /Resources << /Font << /F1 3 0 R /F2 4 0 R /F3 5 0 R >> >> /Contents ${pageIds[i]! + 1} 0 R >>`;
    objects[pageIds[i]! + 1] = `<< /Length ${Buffer.byteLength(content, "latin1")} >>\nstream\n${content}\nendstream`;
  });
  // Every byte here is ASCII (text is hex), so string lengths are byte offsets.
  let out = "%PDF-1.4\n%âãÏÓ\n";
  const offsets: number[] = [];
  for (let id = 1; id < objects.length; id += 1) {
    offsets[id] = Buffer.byteLength(out, "latin1");
    out += `${id} 0 obj\n${objects[id]}\nendobj\n`;
  }
  const xref = Buffer.byteLength(out, "latin1");
  out += `xref\n0 ${objects.length}\n0000000000 65535 f \n`;
  for (let id = 1; id < objects.length; id += 1) out += `${String(offsets[id]).padStart(10, "0")} 00000 n \n`;
  out += `trailer\n<< /Size ${objects.length} /Root 1 0 R /Info 6 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return Buffer.from(out, "latin1");
}
