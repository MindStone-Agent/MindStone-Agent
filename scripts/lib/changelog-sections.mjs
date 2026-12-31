// The one place a script reads CHANGELOG.md's entries (#888). An entry sits under the Unreleased heading until a
// release moves it into that release's own section, so a script that checks an entry looks in Unreleased and every
// released section; the file's intro above Unreleased isn't a section. npm run check:changelog-readers fails on any
// other script under scripts/ that names the Unreleased heading itself, so a check can't go back to reading Unreleased
// alone. A script that needs the heading's text (a test's own small CHANGELOG, say) uses UNRELEASED_HEADING.

/** The heading the CHANGELOG's unreleased entries sit under. */
export const UNRELEASED_HEADING = "## [Unreleased]";

/**
 * Unreleased and each released section of a CHANGELOG text, in order, each starting at a line that begins "## ["
 * (a code fence isn't recognized). Unreleased is its heading at the start of a line, so an intro that quotes the
 * heading doesn't start a section.
 */
export function changelogSections(text) {
  const heading = /^## \[Unreleased\]/m.exec(text);
  return heading ? text.slice(heading.index).split(/\n(?=## \[)/) : [];
}

/** Everything from Unreleased to the end of the file: Unreleased and every released section, as one text. */
export function changelogEntries(text) {
  return changelogSections(text).join("\n");
}

/** The heading of the first section (Unreleased or a release) whose text includes `needle`, or undefined. */
export function changelogSectionHolding(text, needle) {
  return changelogSections(text).find((section) => section.includes(needle))?.split("\n")[0];
}
