import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { test } from "node:test";
import { load, stringStream } from "cheerio";

// Exercise both the document and streaming adapters used by link previews.
// Stay offline and avoid loading the messaging client or its configuration.
test("link preview parser decodes the same title through both adapters", async () => {
  const html = "<title>Notes &amp; sketches</title><p>Local fixture</p>";
  const title = "Notes & sketches";
  assert.equal(load(html)("title").text(), title);
  const streamTitle = await new Promise<string>((resolve, reject) => {
    const stream = stringStream({}, (error, $) => {
      if (error) return reject(error);
      resolve($("title").text());
    });
    stream.write(html.slice(0, 14));
    stream.end(html.slice(14));
  });
  assert.equal(streamTitle, title);

  // The messaging dependency also loads the CommonJS entry point.
  const commonJS = createRequire(import.meta.url)("cheerio") as typeof import("cheerio");
  assert.equal(commonJS.load(html)("title").text(), title);
});
