/** Links in the field are formatting on their title text: a rewrite can only
 *  be typed back without destroying them if every title survives, in order
 *  (mirrors TextHunks.plan on the Swift side). */
export function keepsLinks(rewrite: string, links: string[]): boolean {
  let at = 0;
  for (const title of links) {
    const i = rewrite.indexOf(title, at);
    if (i < 0) return false;
    at = i + title.length;
  }
  return true;
}

/** Instruction naming the link titles the model must copy verbatim. */
export function keepLinksRule(links: string[]): string {
  if (links.length === 0) return "";
  const names = links.map((t) => JSON.stringify(t)).join(", ");
  return (
    ` The text contains ${links.length === 1 ? "a link" : "links"}: ${names}. ` +
    "Copy each exactly, character for character, and keep them in the same order."
  );
}
