/**
 * Pure helpers for the blog sidebar + archive (Blog Sidebar Standard v1).
 * No I/O, no dependencies — unit-tested by blog-archive.test.mjs next to this
 * file (`node --test <dir>/blog-archive.test.mjs`).
 *
 * Posts are { slug, title, published_at: "YYYY-MM-DD"|ISO, tags: [{name, slug}|string] }.
 * All date maths is UTC; weeks start on MONDAY.
 */

const MONTHS = [
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
];
const MONTHS_SHORT = MONTHS.map((m) => m.slice(0, 3));

const pad2 = (n) => String(n).padStart(2, "0");

/** Parse "YYYY-MM-DD" or an ISO timestamp as a UTC Date (null if invalid). */
export function parseDate(value) {
  if (!value) return null;
  const s = String(value);
  const d = new Date(/^\d{4}-\d{2}-\d{2}$/.test(s) ? `${s}T00:00:00Z` : s);
  return Number.isNaN(d.getTime()) ? null : d;
}

/** "YYYY-MM-DD" for a Date, in UTC. */
export function isoDay(d) {
  return `${d.getUTCFullYear()}-${pad2(d.getUTCMonth() + 1)}-${pad2(d.getUTCDate())}`;
}

/** Monday 00:00 UTC of the week containing `date`. */
export function weekStart(date) {
  const d = date instanceof Date ? date : parseDate(date);
  if (!d) return null;
  const day = (d.getUTCDay() + 6) % 7; // Mon=0 … Sun=6
  return new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate() - day));
}

/** "14 Dec 2026" */
export function formatDayShort(date) {
  const d = date instanceof Date ? date : parseDate(date);
  return `${d.getUTCDate()} ${MONTHS_SHORT[d.getUTCMonth()]} ${d.getUTCFullYear()}`;
}

export function monthName(month /* 1-12 */) {
  return MONTHS[month - 1];
}

function datedPosts(posts) {
  return posts
    .map((p) => ({ post: p, date: parseDate(p.published_at) }))
    .filter((x) => x.date)
    .sort((a, b) => b.date - a.date);
}

/**
 * Archive tree: years desc, each with months desc, counts and posts.
 * [{ year, count, posts, months: [{ year, month, mm, count, posts }] }]
 */
export function buildArchiveTree(posts) {
  const years = new Map();
  for (const { post, date } of datedPosts(posts)) {
    const y = date.getUTCFullYear();
    const m = date.getUTCMonth() + 1;
    if (!years.has(y)) years.set(y, { year: y, count: 0, posts: [], months: new Map() });
    const yr = years.get(y);
    yr.count++;
    yr.posts.push(post);
    if (!yr.months.has(m)) yr.months.set(m, { year: y, month: m, mm: pad2(m), count: 0, posts: [] });
    const mo = yr.months.get(m);
    mo.count++;
    mo.posts.push(post);
  }
  return [...years.values()]
    .sort((a, b) => b.year - a.year)
    .map((yr) => ({ ...yr, months: [...yr.months.values()].sort((a, b) => b.month - a.month) }));
}

/** All Monday-start weeks that contain posts, newest first: [{ start: "YYYY-MM-DD", label, count, posts }]. */
export function weeksWithPosts(posts) {
  const weeks = new Map();
  for (const { post, date } of datedPosts(posts)) {
    const key = isoDay(weekStart(date));
    if (!weeks.has(key)) weeks.set(key, { start: key, label: `Week of ${formatDayShort(key)}`, count: 0, posts: [] });
    const w = weeks.get(key);
    w.count++;
    w.posts.push(post);
  }
  return [...weeks.values()].sort((a, b) => b.start.localeCompare(a.start));
}

/** Last `n` weeks that actually contain posts. */
export function recentWeeks(posts, n = 4) {
  return weeksWithPosts(posts).slice(0, n);
}

/** "This week" / "This month" summary relative to `now`. */
export function currentPeriods(posts, now = new Date()) {
  const ws = isoDay(weekStart(now));
  const y = now.getUTCFullYear();
  const m = now.getUTCMonth() + 1;
  let week = 0;
  let month = 0;
  for (const { date } of datedPosts(posts)) {
    if (isoDay(weekStart(date)) === ws) week++;
    if (date.getUTCFullYear() === y && date.getUTCMonth() + 1 === m) month++;
  }
  return {
    week: { start: ws, label: `Week of ${formatDayShort(ws)}`, count: week },
    month: { year: y, month: m, mm: pad2(m), label: `${monthName(m)} ${y}`, count: month },
  };
}

const STOPWORDS = new Set(
  ("a an and are as at be by for from how in into is it its of on or our the this to with your you " +
    "what why when who will can now new more than that just make making like work works using use")
    .split(" "),
);

function tagKeys(p) {
  return new Set(
    [...(p.tags || []), ...(p.categories || [])]
      .map((t) => (typeof t === "string" ? t : t.slug || t.name || ""))
      .map((t) => String(t).toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "-").replace(/^-|-$/g, ""))
      .filter(Boolean),
  );
}

export function titleTokens(title, extraStopwords = []) {
  const extra = new Set(extraStopwords.map((w) => String(w).toLowerCase()));
  return new Set(
    String(title || "")
      .toLowerCase()
      .split(/[^\p{L}\p{N}]+/u)
      .filter((w) => w.length >= 3 && !STOPWORDS.has(w) && !extra.has(w)),
  );
}

/**
 * Score other posts against `current`: shared tag/category = 3, shared title token = 1,
 * recency breaks ties. Score 0 is dropped (never pad with unrelated posts).
 */
export function relatedPosts(current, posts, n = 5, { stopwords = [] } = {}) {
  const cTags = tagKeys(current);
  const cTokens = titleTokens(current.title, stopwords);
  return posts
    .filter((p) => p.slug !== current.slug)
    .map((p) => {
      let score = 0;
      for (const t of tagKeys(p)) if (cTags.has(t)) score += 3;
      for (const w of titleTokens(p.title, stopwords)) if (cTokens.has(w)) score += 1;
      return { post: p, score, date: parseDate(p.published_at) || new Date(0) };
    })
    .filter((x) => x.score > 0)
    .sort((a, b) => b.score - a.score || b.date - a.date)
    .slice(0, n)
    .map((x) => x.post);
}

/**
 * Internal site pages from a config keyword map, matched against the post's
 * tags/categories/title. map: [{ keywords: [..], title, url }]
 */
export function relatedSitePages(current, pageMap = [], n = 3, { stopwords = [] } = {}) {
  const hay = new Set([...tagKeys(current), ...titleTokens(current.title, stopwords)]);
  return (pageMap || [])
    .filter((pg) =>
      (pg.keywords || []).some((k) => {
        const key = String(k).toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "-").replace(/^-|-$/g, "");
        return hay.has(key);
      }),
    )
    .slice(0, n);
}

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', "#39": "'", apos: "'", nbsp: " " };

export function stripTags(html) {
  return String(html || "")
    .replace(/<[^>]+>/g, "")
    .replace(/&(#x[0-9a-f]+|#\d+|\w+);/gi, (m, e) => {
      if (ENTITIES[e.toLowerCase()] !== undefined) return ENTITIES[e.toLowerCase()];
      if (e[0] === "#") {
        const code = e[1].toLowerCase() === "x" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
        return Number.isFinite(code) ? String.fromCodePoint(code) : m;
      }
      return m;
    })
    .replace(/\s+/g, " ")
    .trim();
}

export function slugifyHeading(text) {
  return (
    stripTags(text)
      .toLowerCase()
      .replace(/['’`]/g, "")
      .replace(/[^\p{L}\p{N}]+/gu, "-")
      .replace(/^-+|-+$/g, "") || "section"
  );
}

/**
 * Give every H2/H3 a stable id (keeps existing ids, de-duplicates with -2, -3 …)
 * and return the TOC. → { html, toc: [{ level, id, text }] }
 * options.reserved: ids used elsewhere on the page (nav, SVG gradients …).
 * options.skip: [[start, end)] offsets whose headings get ids but stay out of
 * the TOC (e.g. a call-to-action box).
 */
export function slugifyHeadings(html, { reserved = [], skip = [] } = {}) {
  const used = new Set(reserved);
  for (const m of String(html).matchAll(/\sid\s*=\s*["']([^"']+)["']/gi)) used.add(m[1]);
  const toc = [];
  const out = String(html).replace(
    /<h([23])(\s[^>]*)?>([\s\S]*?)<\/h\1>/gi,
    (full, lvl, attrs = "", inner, offset) => {
      const text = stripTags(inner);
      const existing = attrs.match(/\sid\s*=\s*["']([^"']+)["']/i);
      let id;
      if (existing) {
        id = existing[1];
      } else {
        const base = slugifyHeading(inner);
        id = base;
        for (let i = 2; used.has(id); i++) id = `${base}-${i}`;
        used.add(id);
        attrs = ` id="${id}"${attrs}`;
      }
      if (!skip.some(([a, b]) => offset >= a && offset < b)) toc.push({ level: Number(lvl), id, text });
      return `<h${lvl}${attrs}>${inner}</h${lvl}>`;
    },
  );
  return { html: out, toc };
}

export function extractToc(html) {
  return slugifyHeadings(html).toc;
}

/** Escape text for HTML content and double-quoted attributes (existing entities such as &rsquo; are kept). */
export function escapeHtml(value) {
  return String(value ?? "")
    .replace(/&(?!(?:#\d+|#x[0-9a-f]+|[a-z][a-z0-9]*);)/gi, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}
