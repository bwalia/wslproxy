#!/usr/bin/env node
/**
 * Blog Sidebar Standard v1 for a hand-written static HTML blog.
 *
 *   node <dir>/build-blog.mjs           rewrite posts + regenerate archive pages
 *   node <dir>/build-blog.mjs --check   exit 1 if anything is out of date (CI)
 *
 * Every post (<postsDir>/*.html except index.html) gets, between marker
 * comments so re-running is idempotent:
 *   - stable ids on its H2/H3 headings
 *   - a two-column BlogLayout with a BlogSidebar: On this page (TOC),
 *     Blog archive (this week / this month / years -> months, with counts),
 *     Recent weeks, View full archive, Related links
 *   - the same TOC as a collapsible block above the body for phones
 * and <postsDir>/<archiveDir>/ is regenerated: all posts, per year, per
 * month, per Monday-start week, paginated.
 *
 * Post metadata comes from the post itself: <h1>, meta description,
 * <meta property="article:published_time">, article:section / article:tag
 * metas and the category pattern in config.json. A post with no date meta
 * gets one written in (from the byline pattern, else the date git first saw
 * the file, else today for a file not committed yet) so later builds are
 * deterministic. No dependencies.
 */
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import {
  buildArchiveTree,
  currentPeriods,
  escapeHtml as esc,
  formatDayShort,
  isoDay,
  monthName,
  parseDate,
  recentWeeks,
  relatedPosts,
  relatedSitePages,
  slugifyHeadings,
  stripTags,
  weeksWithPosts,
} from "./blog-archive.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CHECK = process.argv.includes("--check");
const config = JSON.parse(fs.readFileSync(path.join(HERE, "config.json"), "utf8"));
const REPO = path.resolve(HERE, config.repoRoot || "../..");
const POSTS_DIR = path.join(REPO, config.postsDir);
const ARCHIVE = config.archiveDir || "archive";
const ASSETS = config.assetsDir || "assets";
const PAGE_SIZE = config.pageSize || 20;
const RELATIVE = config.linkStyle === "relative";
const STOP = config.stopwords || [];

// ---------------------------------------------------------------- markers
const M = (name) => [`<!-- blog-${name}:start -->`, `<!-- blog-${name}:end -->`];
const BLOCKS = ["assets", "layout", "toc", "sidebar", "script", "date"].map(M);

function stripGenerated(html) {
  let out = html;
  for (const [a, b] of BLOCKS) {
    // Every block is inserted as "\n<indent>START…END", so removing exactly
    // that restores the original text and re-running converges.
    const re = new RegExp(`\\n?[ \\t]*${escRe(a)}[\\s\\S]*?${escRe(b)}`, "g");
    out = out.replace(re, "");
  }
  return out;
}
const escRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

// ---------------------------------------------------------------- links
/** `target` is a path inside postsDir: "slug.html" or a directory "archive/2026/". */
function href(fromDir, target) {
  if (!RELATIVE) return `${config.blogPath}${target}`;
  const isDir = target === "" || target.endsWith("/");
  const rel = path.posix.relative(fromDir || ".", target.replace(/\/$/, "") || ".");
  if (isDir) return `${rel && rel !== "." ? `${rel}/` : ""}index.html`;
  return rel;
}
const absUrl = (target) =>
  `${config.siteUrl}${config.blogPath}${target}${RELATIVE && target.endsWith("/") ? "index.html" : ""}`;

const yearDir = (y) => `${ARCHIVE}/${y}/`;
const monthDir = (y, mm) => `${ARCHIVE}/${y}/${mm}/`;
const weekDir = (start) => `${ARCHIVE}/week/${start}/`;

// ---------------------------------------------------------------- posts
function metaContent(html, prop) {
  const re = new RegExp(`<meta\\s+(?:property|name)="${escRe(prop)}"\\s+content="([^"]*)"`, "gi");
  return [...html.matchAll(re)].map((m) => stripTags(m[1]));
}

function gitAddedDate(file) {
  try {
    const out = execFileSync("git", ["log", "--diff-filter=A", "--follow", "--format=%aI", "--", file], {
      cwd: REPO,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    const first = out.split("\n").filter(Boolean).pop();
    return first ? isoDay(new Date(first)) : null;
  } catch {
    return null;
  }
}

const MONTHS = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"];
function parseBylineDate(text) {
  const m = String(text).match(/(\d{1,2})\s+([A-Za-z]+)\s+(\d{4})/);
  if (!m) return null;
  const mi = MONTHS.findIndex((x) => x.startsWith(m[2].toLowerCase().slice(0, 3)));
  if (mi < 0) return null;
  return isoDay(new Date(Date.UTC(Number(m[3]), mi, Number(m[1]))));
}

/** Insert or keep the article:published_time meta; returns { html, date, source }. */
function ensureDate(html, file) {
  const existing = metaContent(html, "article:published_time")[0];
  if (existing && parseDate(existing)) return { html, date: existing.slice(0, 10), source: "meta" };
  let date = null;
  let source = null;
  if (config.bylineDatePattern) {
    const m = html.match(new RegExp(config.bylineDatePattern));
    date = m && parseBylineDate(stripTags(m[1]));
    source = date && "byline";
  }
  if (!date) {
    date = gitAddedDate(path.relative(REPO, file));
    source = date && "git";
  }
  if (!date && !CHECK) {
    // Not committed yet: it is being published now.
    date = isoDay(new Date());
    source = "today";
  }
  if (!date) return { html, date: null, source: null };
  const tag = `<meta property="article:published_time" content="${date}" />`;
  const out = html.replace(/(<title>[\s\S]*?<\/title>)/i, `$1\n  ${tag}`);
  return { html: out, date, source };
}

function readPost(file) {
  let html = stripGenerated(fs.readFileSync(file, "utf8"));
  const slug = path.basename(file, ".html");
  const dated = ensureDate(html, file);
  html = dated.html;
  const h1 = html.match(/<h1[^>]*>([\s\S]*?)<\/h1>/i);
  const title = h1 ? stripTags(h1[1]) : stripTags((html.match(/<title>([\s\S]*?)<\/title>/i) || [])[1] || slug);
  const description = metaContent(html, "description")[0] || "";
  const categories = [];
  for (const c of metaContent(html, "article:section")) categories.push(c);
  if (config.categoryPattern) {
    const m = html.match(new RegExp(config.categoryPattern, "i"));
    if (m) for (const part of stripTags(m[1]).split(config.categorySplit || /\u0000/)) if (part.trim()) categories.push(part.trim());
  }
  const tags = metaContent(html, "article:tag");
  return {
    file,
    slug,
    html,
    title,
    description,
    categories: [...new Set(categories)],
    tags,
    published_at: dated.date,
    dateSource: dated.source,
    target: `${slug}.html`,
  };
}

// ---------------------------------------------------------------- components
const badge = (n, label) => `<span class="sb-count" aria-label="${n} ${n === 1 ? "post" : "posts"}${label ? ` ${esc(label)}` : ""}">${n}</span>`;

function TableOfContents(toc, { mobile = false } = {}) {
  if (toc.length < 2) return "";
  const items = toc
    .map((h) => `<li class="toc-l${h.level}"><a href="#${esc(h.id)}">${esc(h.text)}</a></li>`)
    .join("\n          ");
  const list = `<ul>\n          ${items}\n        </ul>`;
  if (mobile)
    return `<details class="toc-mobile">\n        <summary>On this page</summary>\n        <nav class="toc-nav" aria-label="On this page (mobile)">\n        ${list}\n        </nav>\n      </details>`;
  return `<section class="sb-section sb-toc">\n        <h2 class="sb-title" id="sb-toc-title">On this page</h2>\n        <nav class="toc-nav" aria-labelledby="sb-toc-title">\n        ${list}\n        </nav>\n      </section>`;
}

function BlogArchive(posts, fromDir, active = {}) {
  const tree = buildArchiveTree(posts);
  const weeks = {};
  for (const w of weeksWithPosts(posts)) weeks[w.start] = w.count;
  const months = {};
  for (const y of tree) for (const m of y.months) months[`${y.year}-${m.mm}`] = m.count;
  const now = currentPeriods(posts, new Date());
  const periodLink = (label, count, dir, cls) =>
    count > 0
      ? `<a class="sb-period ${cls}" href="${href(fromDir, dir)}"><span class="sb-label">${esc(label)}</span>${badge(count)}</a>`
      : `<span class="sb-period ${cls}"><span class="sb-label">${esc(label)}</span>${badge(0)}</span>`;
  const years = tree
    .map((y) => {
      const open = active.year ? active.year === y.year : y === tree[0];
      const id = `sb-year-${y.year}`;
      const monthsHtml = y.months
        .map((m) => {
          const cur = active.year === y.year && active.month === m.month ? ' aria-current="true"' : "";
          return `<li><a href="${href(fromDir, monthDir(y.year, m.mm))}"${cur}><span class="sb-label">${monthName(m.month)}</span>${badge(m.count, `in ${monthName(m.month)} ${y.year}`)}</a></li>`;
        })
        .join("\n              ");
      return `<li class="sb-year">
            <div class="sb-year-row">
              <button type="button" class="sb-toggle" aria-expanded="${open}" aria-controls="${id}" aria-label="Show months in ${y.year}"><span aria-hidden="true">&#9656;</span></button>
              <a href="${href(fromDir, yearDir(y.year))}"${active.year === y.year && !active.month ? ' aria-current="true"' : ""}><span class="sb-label">${y.year}</span>${badge(y.count, `in ${y.year}`)}</a>
            </div>
            <ul class="sb-months" id="${id}"${open ? "" : " hidden"}>
              ${monthsHtml}
            </ul>
          </li>`;
    })
    .join("\n          ");
  // The "this week / this month" pair depends on today's date, so it is
  // wrapped in a period block (ignored by --check) and refreshed in the
  // browser by blog-sidebar.js from data-weeks / data-months.
  return `<section class="sb-section sb-archive" data-weeks='${JSON.stringify(weeks)}' data-months='${JSON.stringify(months)}' data-archive-base="${esc(href(fromDir, `${ARCHIVE}/`).replace(/index\.html$/, ""))}" data-index-suffix="${RELATIVE ? "index.html" : ""}">
        <h2 class="sb-title" id="sb-archive-title">Blog archive</h2>
        <nav aria-labelledby="sb-archive-title">
        <!-- period:start --><div class="sb-periods">
          ${periodLink(now.week.label, now.week.count, weekDir(now.week.start), "sb-this-week")}
          ${periodLink(now.month.label, now.month.count, monthDir(now.month.year, now.month.mm), "sb-this-month")}
        </div><!-- period:end -->
        <ul class="sb-years">
          ${years}
        </ul>
        </nav>
      </section>`;
}

function RecentWeeks(posts, fromDir, activeWeek) {
  const weeks = recentWeeks(posts, 4);
  if (!weeks.length) return "";
  const items = weeks
    .map(
      (w) =>
        `<li><a href="${href(fromDir, weekDir(w.start))}"${activeWeek === w.start ? ' aria-current="true"' : ""}><span class="sb-label">${esc(w.label)}</span>${badge(w.count)}</a></li>`,
    )
    .join("\n          ");
  return `<section class="sb-section sb-weeks">
        <h2 class="sb-title" id="sb-weeks-title">Recent weeks</h2>
        <nav aria-labelledby="sb-weeks-title">
        <ul>
          ${items}
        </ul>
        </nav>
      </section>`;
}

const FullArchiveLink = (fromDir) =>
  `<section class="sb-section sb-full">
        <a class="sb-full-link" href="${href(fromDir, `${ARCHIVE}/`)}">View full archive <span aria-hidden="true">&rarr;</span></a>
      </section>`;

function RelatedLinks(post, posts, fromDir) {
  const rel = relatedPosts(post, posts, config.relatedLimit || 5, { stopwords: STOP });
  const pages = relatedSitePages(post, config.sitePages || [], config.relatedPagesLimit || 2, { stopwords: STOP });
  if (!rel.length && !pages.length) return "";
  const items = [
    ...rel.map(
      (p) =>
        `<li><a href="${href(fromDir, p.target)}">${esc(p.title)}</a><span class="sb-sub"><time datetime="${p.published_at}">${formatDayShort(p.published_at)}</time>${p.categories[0] ? ` · ${esc(p.categories[0])}` : ""}</span></li>`,
    ),
    ...pages.map(
      (pg) =>
        // pg.url is as written in config.json: absolute, root-relative, or
        // relative to postsDir (related links are only rendered on posts).
        `<li class="sb-page"><a href="${esc(pg.url)}">${esc(pg.title)}</a>${pg.note ? `<span class="sb-sub">${esc(pg.note)}</span>` : ""}</li>`,
    ),
  ].join("\n          ");
  return `<section class="sb-section sb-related">
        <h2 class="sb-title" id="sb-related-title">Related links</h2>
        <nav aria-labelledby="sb-related-title">
        <ul>
          ${items}
        </ul>
        </nav>
      </section>`;
}

function BlogSidebar(sections) {
  return `<aside class="blog-sidebar" aria-label="Blog sidebar">
      ${sections.filter(Boolean).join("\n      ")}
    </aside>`;
}

/** Wraps an existing <article>…</article> (posts) or new main content (archive pages). */
function BlogLayout(main, sidebar) {
  return `${M("layout")[0]}<div class="blog-layout">${M("layout")[1]}
  ${main.trimStart()}
  ${M("sidebar")[0]}
    ${sidebar}
  </div>${M("sidebar")[1]}`;
}

// ---------------------------------------------------------------- posts → html
function allIds(html) {
  return [...html.matchAll(/\sid\s*=\s*["']([^"']+)["']/gi)].map((m) => m[1]);
}

function skipRanges(articleHtml) {
  const ranges = [];
  for (const marker of config.tocExcludeBlocks || []) {
    let i = articleHtml.indexOf(marker);
    while (i >= 0) {
      const end = articleHtml.indexOf("</div>", i);
      ranges.push([i, end < 0 ? articleHtml.length : end]);
      i = articleHtml.indexOf(marker, i + 1);
    }
  }
  return ranges;
}

function renderPost(post, posts) {
  const html = post.html;
  const aStart = html.search(/<article[\s>]/i);
  const aEnd = html.lastIndexOf("</article>");
  if (aStart < 0 || aEnd < 0) throw new Error(`${post.slug}: no <article> element`);
  const before = html.slice(0, aStart);
  let article = html.slice(aStart, aEnd + "</article>".length);
  const after = html.slice(aEnd + "</article>".length);

  const outside = allIds(before + after);
  const { html: withIds, toc } = slugifyHeadings(article, { reserved: outside, skip: skipRanges(article) });
  article = withIds;

  // Visible publication date for posts whose byline has none.
  if (config.insertDateAfter) {
    const re = new RegExp(config.insertDateAfter);
    article = article.replace(
      re,
      (m) =>
        `${m}\n      ${M("date")[0]}<p class="post-date">Published <time datetime="${post.published_at}">${formatDayShort(post.published_at)}</time></p>${M("date")[1]}`,
    );
  }

  const mobileToc = TableOfContents(toc, { mobile: true });
  if (mobileToc) {
    const block = `${M("toc")[0]}\n      ${mobileToc}\n      ${M("toc")[1]}`;
    let placed = false;
    if (config.mobileTocBefore && article.includes(config.mobileTocBefore)) {
      article = article.replace(config.mobileTocBefore, `${block}\n      ${config.mobileTocBefore}`);
      placed = true;
    }
    if (!placed && config.mobileTocAfter) {
      const re = new RegExp(config.mobileTocAfter);
      if (re.test(article)) {
        article = article.replace(re, (m) => `${m}\n      ${block}`);
        placed = true;
      }
    }
    if (!placed) article = article.replace(/<h2[\s>]/i, (m) => `${block}\n      ${m}`);
  }

  const d = parseDate(post.published_at);
  const sidebar = BlogSidebar([
    TableOfContents(toc),
    BlogArchive(posts, "", { year: d.getUTCFullYear(), month: d.getUTCMonth() + 1 }),
    RecentWeeks(posts, ""),
    FullArchiveLink(""),
    RelatedLinks(post, posts, ""),
  ]);

  let out = before + BlogLayout(article, sidebar) + after;
  out = injectAssets(out, "");
  return out;
}

function injectAssets(html, fromDir) {
  const css = `${M("assets")[0]}<link rel="stylesheet" href="${href(fromDir, `${ASSETS}/blog-sidebar.css`)}" />${M("assets")[1]}`;
  const js = `${M("script")[0]}<script src="${href(fromDir, `${ASSETS}/blog-sidebar.js`)}" defer></script>${M("script")[1]}`;
  return html
    .replace(/\n?<\/head>/i, (m) => `\n  ${css}${m}`)
    .replace(/\n?<\/body>(?![\s\S]*<\/body>)/i, (m) => `\n  ${js}${m}`);
}

// ---------------------------------------------------------------- archive pages
/** Shell = template post's chrome (head, header, footer) with its article removed. */
function archiveShell(template) {
  const html = template.html;
  const aStart = html.search(/<article[\s>]/i);
  const aEnd = html.lastIndexOf("</article>") + "</article>".length;
  let head = html.slice(0, aStart);
  const tail = html.slice(aEnd);
  head = head
    .replace(/\s*<meta\s+property="(?:article:[^"]+|og:image|og:type)"[^>]*>/gi, "")
    .replace(/\s*<link\s+rel="canonical"[^>]*>/gi, "");
  return { head, tail };
}

function rebase(html, depth) {
  if (!RELATIVE || depth === 0) return html;
  const up = "../".repeat(depth);
  return html.replace(/\s(href|src)="(?!https?:|\/|#|data:|mailto:|tel:|javascript:)([^"]*)"/g, (m, a, v) => ` ${a}="${up}${v}"`);
}

function setHead(head, { title, description, canonical }) {
  const t = `${title}${config.titleSuffix || ""}`;
  let out = head.replace(/<title>[\s\S]*?<\/title>/i, `<title>${esc(t)}</title>`);
  out = out.replace(/(<meta\s+name="description"\s+content=")[^"]*(")/i, `$1${esc(description)}$2`);
  out = out.replace(/(<meta\s+property="og:title"\s+content=")[^"]*(")/i, `$1${esc(t)}$2`);
  out = out.replace(/(<title>[\s\S]*?<\/title>)/i, `$1\n  <link rel="canonical" href="${esc(canonical)}" />`);
  return out;
}

function FullArchivePage(view, posts, shell) {
  const { dir, title, heading, intro, list, page, pages, active } = view;
  const depth = dir.split("/").filter(Boolean).length;
  const tree = buildArchiveTree(posts);
  const yearChips = [
    `<a class="ar-chip" href="${href(dir, `${ARCHIVE}/`)}"${!active.year && !active.week ? ' aria-current="page"' : ""}>All ${badge(posts.length)}</a>`,
    ...tree.map(
      (y) =>
        `<a class="ar-chip" href="${href(dir, yearDir(y.year))}"${active.year === y.year && !active.month ? ' aria-current="page"' : ""}>${y.year} ${badge(y.count)}</a>`,
    ),
  ].join("\n            ");
  const yr = active.year && tree.find((y) => y.year === active.year);
  const monthChips = yr
    ? `<div class="ar-filter"><span class="ar-filter-label" id="ar-month-label">Month</span><nav class="ar-chips" aria-labelledby="ar-month-label">
            ${yr.months
              .map(
                (m) =>
                  `<a class="ar-chip" href="${href(dir, monthDir(yr.year, m.mm))}"${active.month === m.month ? ' aria-current="page"' : ""}>${monthName(m.month)} ${badge(m.count)}</a>`,
              )
              .join("\n            ")}
          </nav></div>`
    : "";
  const items = list
    .map((p) => {
      const seen = new Set();
      const chips = [...p.categories, ...p.tags.map((t) => t.replace(/-/g, " "))]
        .filter((c) => !seen.has(c.toLowerCase()) && seen.add(c.toLowerCase()))
        .slice(0, 4)
        .map((c) => `<span class="ar-tag">${esc(c)}</span>`)
        .join("");
      return `<li class="ar-item">
            <a class="ar-item-title" href="${href(dir, p.target)}">${esc(p.title)}</a>
            <div class="ar-item-meta"><time datetime="${p.published_at}">${formatDayShort(p.published_at)}</time>${chips}</div>
            ${p.description ? `<p>${esc(p.description)}</p>` : ""}
          </li>`;
    })
    .join("\n          ");
  const base = dir.replace(/page\/\d+\/$/, "");
  const pageHref = (n) => href(dir, n === 1 ? base : `${base}page/${n}/`);
  const pager =
    pages > 1
      ? `<nav class="ar-pager" aria-label="Archive pages">
          ${page > 1 ? `<a rel="prev" href="${pageHref(page - 1)}">&larr; Newer</a>` : "<span></span>"}
          <span>Page ${page} of ${pages}</span>
          ${page < pages ? `<a rel="next" href="${pageHref(page + 1)}">Older &rarr;</a>` : "<span></span>"}
        </nav>`
      : "";
  const main = `  <main class="blog-archive-main" id="main">
    <div class="${config.archiveWrapClass || "wrap"}">
      <nav class="ar-crumbs" aria-label="Breadcrumb"><a href="${href(dir, config.blogIndex || `${ARCHIVE}/`)}">Blog</a> <span aria-hidden="true">/</span> <a href="${href(dir, `${ARCHIVE}/`)}">Archive</a></nav>
      <h1>${esc(heading)}</h1>
      <p class="ar-intro">${esc(intro)}</p>
      <div class="ar-filter"><span class="ar-filter-label" id="ar-year-label">Year</span><nav class="ar-chips" aria-labelledby="ar-year-label">
            ${yearChips}
          </nav></div>
      ${monthChips}
      <ul class="ar-list">
          ${items || '<li class="ar-empty">No posts in this period.</li>'}
      </ul>
      ${pager}
    </div>
  </main>`;
  const sidebar = BlogSidebar([
    BlogArchive(posts, dir, { year: active.year, month: active.month }),
    RecentWeeks(posts, dir, active.week),
    active.year || active.week || page > 1 ? FullArchiveLink(dir) : "",
  ]);
  const head = setHead(rebase(shell.head, depth), {
    title,
    description: intro,
    canonical: absUrl(dir),
  });
  const html = head + BlogLayout(main, sidebar) + rebase(shell.tail, depth);
  return injectAssets(html, dir);
}

function archiveViews(posts) {
  const sorted = [...posts].sort((a, b) => b.published_at.localeCompare(a.published_at) || a.title.localeCompare(b.title));
  const views = [];
  const paged = (dir, list, v) => {
    const pages = Math.max(1, Math.ceil(list.length / PAGE_SIZE));
    for (let page = 1; page <= pages; page++) {
      views.push({
        ...v,
        dir: page === 1 ? dir : `${dir}page/${page}/`,
        title: page === 1 ? v.title : `${v.title} (page ${page})`,
        list: list.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE),
        page,
        pages,
      });
    }
  };
  const n = (k) => `${k} ${k === 1 ? "post" : "posts"}`;
  paged(`${ARCHIVE}/`, sorted, {
    title: "Blog archive",
    heading: "Blog archive",
    intro: `All ${n(sorted.length)}, newest first. Filter by year or month.`,
    active: {},
  });
  for (const y of buildArchiveTree(sorted)) {
    paged(yearDir(y.year), y.posts, {
      title: `Blog archive: ${y.year}`,
      heading: `Posts from ${y.year}`,
      intro: `${n(y.count)} published in ${y.year}.`,
      active: { year: y.year },
    });
    for (const m of y.months) {
      paged(monthDir(y.year, m.mm), m.posts, {
        title: `Blog archive: ${monthName(m.month)} ${y.year}`,
        heading: `Posts from ${monthName(m.month)} ${y.year}`,
        intro: `${n(m.count)} published in ${monthName(m.month)} ${y.year}.`,
        active: { year: y.year, month: m.month },
      });
    }
  }
  for (const w of weeksWithPosts(sorted)) {
    paged(weekDir(w.start), w.posts, {
      title: `Blog archive: ${w.label}`,
      heading: w.label,
      intro: `${n(w.count)} published in the week starting ${formatDayShort(w.start)}.`,
      active: { week: w.start },
    });
  }
  return views;
}

// ---------------------------------------------------------------- main
function build() {
  const files = fs
    .readdirSync(POSTS_DIR)
    .filter((f) => f.endsWith(".html") && f !== "index.html" && !(config.exclude || []).includes(f))
    .map((f) => path.join(POSTS_DIR, f));
  const posts = files.map(readPost);
  const undated = posts.filter((p) => !p.published_at);
  if (undated.length)
    throw new Error(
      `No publication date for: ${undated.map((p) => p.slug).join(", ")}. ` +
        `Run node ${path.relative(REPO, path.join(HERE, "build-blog.mjs"))} (it pins one), or add <meta property="article:published_time" content="YYYY-MM-DD" />.`,
    );
  const out = new Map();
  for (const p of posts) out.set(p.file, renderPost(p, posts));
  const template = posts.find((p) => `${p.slug}.html` === config.archiveTemplate) || posts[0];
  const shell = archiveShell(template);
  for (const v of archiveViews(posts)) out.set(path.join(POSTS_DIR, v.dir, "index.html"), FullArchivePage(v, posts, shell));
  return { out, posts };
}

function listFiles(dir) {
  if (!fs.existsSync(dir)) return [];
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? listFiles(path.join(dir, e.name)) : [path.join(dir, e.name)],
  );
}

const normalise = (s) => s.replace(/<!-- period:start -->[\s\S]*?<!-- period:end -->/g, "");

function removeEmptyDirs(dir) {
  if (!fs.existsSync(dir)) return;
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) if (e.isDirectory()) removeEmptyDirs(path.join(dir, e.name));
  if (!fs.readdirSync(dir).length) fs.rmdirSync(dir);
}

function main() {
  let built;
  try {
    built = build();
  } catch (e) {
    console.error(`blog sidebar: ${e.message}`);
    process.exit(1);
  }
  const { out, posts } = built;
  const archiveRoot = path.join(POSTS_DIR, ARCHIVE);
  const stale = listFiles(archiveRoot).filter((f) => !out.has(f));
  const changed = [...out].filter(([f, html]) => !fs.existsSync(f) || normalise(fs.readFileSync(f, "utf8")) !== normalise(html));
  const rel = (f) => path.relative(REPO, f);
  if (CHECK) {
    if (changed.length || stale.length) {
      for (const [f] of changed) console.error(`out of date: ${rel(f)}`);
      for (const f of stale) console.error(`stale: ${rel(f)}`);
      console.error(`\nRun: node ${path.relative(REPO, path.join(HERE, "build-blog.mjs"))}`);
      process.exit(1);
    }
    console.log(`blog sidebar + archive up to date (${posts.length} posts, ${out.size - posts.length} archive pages)`);
    return;
  }
  for (const f of stale) fs.rmSync(f);
  removeEmptyDirs(archiveRoot);
  for (const [f, html] of changed) {
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.writeFileSync(f, html);
  }
  for (const p of posts) if (p.dateSource && p.dateSource !== "meta") console.log(`dated ${p.slug} ${p.published_at} (from ${p.dateSource})`);
  console.log(`${posts.length} posts, ${out.size - posts.length} archive pages; wrote ${changed.length}, removed ${stale.length}`);
}

main();
