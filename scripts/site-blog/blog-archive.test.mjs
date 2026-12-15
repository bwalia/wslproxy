// node --test <this dir>/blog-archive.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  buildArchiveTree,
  currentPeriods,
  escapeHtml,
  isoDay,
  recentWeeks,
  relatedPosts,
  relatedSitePages,
  slugifyHeadings,
  weekStart,
} from "./blog-archive.mjs";

const posts = [
  { slug: "a", title: "Kubeflow and Argo CD MLOps", published_at: "2025-07-21", tags: ["MLOps", "GitOps"] },
  { slug: "b", title: "Resolve Kubernetes incidents", published_at: "2026-10-13", tags: ["SRE", "AI"] },
  { slug: "c", title: "iOS app is live", published_at: "2026-11-04", tags: [{ name: "SRE", slug: "sre" }, "iOS"] },
  { slug: "d", title: "Another October post", published_at: "2026-10-14T09:00:00Z", tags: [] },
];

test("weekStart is the Monday (UTC) of the week", () => {
  assert.equal(isoDay(weekStart("2026-12-14")), "2026-12-14"); // Monday
  assert.equal(isoDay(weekStart("2026-12-20")), "2026-12-14"); // Sunday
  assert.equal(isoDay(weekStart("2026-11-04")), "2026-11-02"); // Wednesday
  assert.equal(isoDay(weekStart("2026-01-01")), "2025-12-29"); // crosses year
});

test("buildArchiveTree groups years/months desc with counts", () => {
  const tree = buildArchiveTree(posts);
  assert.deepEqual(tree.map((y) => [y.year, y.count]), [[2026, 3], [2025, 1]]);
  assert.deepEqual(tree[0].months.map((m) => [m.mm, m.count]), [["11", 1], ["10", 2]]);
  assert.deepEqual(tree[0].months[1].posts.map((p) => p.slug), ["d", "b"]);
});

test("recentWeeks only returns weeks that have posts", () => {
  const w = recentWeeks(posts, 4);
  assert.deepEqual(w.map((x) => [x.start, x.count]), [["2026-11-02", 1], ["2026-10-12", 2], ["2025-07-21", 1]]);
  assert.equal(w[0].label, "Week of 2 Nov 2026");
});

test("currentPeriods counts this week and this month", () => {
  const p = currentPeriods(posts, new Date("2026-10-15T12:00:00Z"));
  assert.equal(p.week.label, "Week of 12 Oct 2026");
  assert.equal(p.week.count, 2);
  assert.equal(p.month.label, "October 2026");
  assert.equal(p.month.count, 2);
});

test("relatedPosts scores tags (3) and title tokens (1), drops zero, excludes self", () => {
  const rel = relatedPosts(posts[1], posts, 5);
  assert.deepEqual(rel.map((p) => p.slug), ["c"]); // shared SRE tag only
  assert.deepEqual(relatedPosts(posts[3], posts, 5), []); // nothing in common
});

test("relatedSitePages matches keyword map against tags/title", () => {
  const map = [{ keywords: ["ios"], title: "iOS", url: "x" }, { keywords: ["helm"], title: "Helm", url: "y" }];
  assert.deepEqual(relatedSitePages(posts[2], map).map((p) => p.title), ["iOS"]);
});

test("slugifyHeadings adds stable unique ids, keeps existing ones", () => {
  const { html, toc } = slugifyHeadings(
    '<h2>What&#39;s new</h2><h3 class="x">🧠 CoPilot: diagnose</h3><h2>What&#39;s new</h2><h2 id="keep">Kept</h2><h4>skip</h4>',
  );
  assert.deepEqual(toc.map((t) => [t.level, t.id]), [[2, "whats-new"], [3, "copilot-diagnose"], [2, "whats-new-2"], [2, "keep"]]);
  assert.match(html, /<h3 id="copilot-diagnose" class="x">/);
  assert.equal(toc[0].text, "What's new");
});

test("relatedPosts ignores per-site stopwords in titles", () => {
  const a = { slug: "a", title: "Tax deductions people miss", published_at: "2026-02-28", tags: [] };
  const b = { slug: "b", title: "Tax fines explained", published_at: "2026-03-05", tags: [] };
  assert.deepEqual(relatedPosts(a, [a, b], 5).map((p) => p.slug), ["b"]); // "tax" shared
  assert.deepEqual(relatedPosts(a, [a, b], 5, { stopwords: ["tax"] }), []); // nothing else shared
});

test("relatedPosts ranks shared tags above title words, then newest first", () => {
  const cur = { slug: "c", title: "MTD quarterly updates", published_at: "2026-02-01", tags: ["mtd"] };
  const all = [
    cur,
    { slug: "old-tag", title: "Something", published_at: "2026-01-01", tags: ["mtd"] },
    { slug: "new-tag", title: "Other", published_at: "2026-03-01", tags: ["MTD"] },
    { slug: "word", title: "Quarterly figures", published_at: "2026-04-01", tags: [] },
  ];
  assert.deepEqual(relatedPosts(cur, all, 5).map((p) => p.slug), ["new-tag", "old-tag", "word"]);
});

test("slugifyHeadings avoids ids used elsewhere on the page and skips TOC ranges", () => {
  const src = '<h2>Menu</h2><div class="cta"><h3>Start now</h3></div>';
  const skipFrom = src.indexOf('<div class="cta">');
  const { html, toc } = slugifyHeadings(src, { reserved: ["menu"], skip: [[skipFrom, src.length]] });
  assert.match(html, /<h2 id="menu-2">/);
  assert.match(html, /<h3 id="start-now">/); // still gets an anchor
  assert.deepEqual(toc.map((t) => t.id), ["menu-2"]); // but stays out of the TOC
});

test("slugifyHeadings is idempotent", () => {
  const once = slugifyHeadings("<h2>A b</h2><h3>C</h3><h2>A b</h2>").html;
  assert.equal(slugifyHeadings(once).html, once);
});

test("escapeHtml escapes markup but keeps existing entities", () => {
  assert.equal(escapeHtml('<b>"x" & y</b>'), "&lt;b&gt;&quot;x&quot; &amp; y&lt;/b&gt;");
  assert.equal(escapeHtml("Workstation&rsquo;s AT&amp;T &#39;"), "Workstation&rsquo;s AT&amp;T &#39;");
});

test("weeks and months group across a year boundary (Monday-start, UTC)", () => {
  const p = [
    { slug: "x", title: "x", published_at: "2025-12-31" },
    { slug: "y", title: "y", published_at: "2026-01-02" },
  ];
  assert.deepEqual(recentWeeks(p, 4).map((w) => [w.start, w.count]), [["2025-12-29", 2]]);
  assert.deepEqual(buildArchiveTree(p).map((y) => [y.year, y.count]), [[2026, 1], [2025, 1]]);
});
