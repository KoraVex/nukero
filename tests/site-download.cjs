// Exercise the deployed page's actual click handler without a browser dependency.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const {createHash, webcrypto} = require("node:crypto");
const bytes = Buffer.from("test release");
const digest = createHash("sha256").update(bytes).digest("hex");
const source = fs.readFileSync("docs/site/index.html", "utf8")
  .replaceAll("@RELEASE_TAG@", "v1.2.3").replaceAll("@ARCHIVE_SHA256@", digest)
  .match(/<script>([\s\S]*?)<\/script>/)[1];
const elements = {};
let clicks = 0;
const document = {
  documentElement: {},
  querySelectorAll: () => [],
  getElementById: id => elements[id] ??= {
    hidden: true, dataset: {}, style: {setProperty(key, value) { this[key] = value; }},
    addEventListener(event, callback) { this[event] = callback; },
    setAttribute(key, value) { this[key] = value; },
    removeAttribute(key) { delete this[key]; },
    click() { clicks++; }
  }
};
let payload = bytes;
let ok = true;
let blob;
const urls = [];
const shown = [];
vm.runInNewContext(source, {
  navigator: {language:"ru"}, document, crypto:webcrypto, Blob,
  URL: {createObjectURL: value => {blob = value; return "blob:test";}, revokeObjectURL() {}},
  fetch: async (url, options) => {
    urls.push([url,options.redirect]);
    const chunks = [payload.subarray(0, 5), payload.subarray(5)];
    return {
      ok, headers: {get: () => String(payload.length)},
      body: {getReader: () => ({read: async () => {
        shown.push(elements["download-progress"]["aria-valuenow"]);
        return chunks.length ? {done: false, value: chunks.shift()} : {done: true};
      }})}
    };
  }
});
// The counter stays silent without a code, and sends only the referrer's host when configured.
function counted(code, hostname) {
  const sent = [];
  class Image { set src(value) { sent.push(value); } }
  const script = source.replace(/var counter = "[a-z0-9-]*";/, `var counter = "${code}";`);
  vm.runInNewContext(script, {
    navigator: {language:"en"}, URL, Image, location: {hostname}, window: {screen: {width: 1440}},
    document: {documentElement: {}, referrer: "https://example.com/private?token=1", querySelectorAll: () => [],
      getElementById: () => ({dataset: {}, addEventListener() {}, setAttribute() {}})}
  });
  return sent;
}
assert.match(source, /var counter = "[a-z0-9-]*";/);
assert.deepEqual(counted("", "koravex.github.io"), []);
assert.deepEqual(counted("test", "localhost"), []);
const hits = counted("test", "koravex.github.io");
assert.equal(hits.length, 1);
assert.match(hits[0], /^https:\/\/test\.goatcounter\.com\/count\?p=%2F&rnd=\w+&r=example\.com&s=1440$/);
(async () => {
  const button = elements["download-btn"];
  const link = elements["save-again"];
  const status = elements["download-status"];
  await button.click();
  assert.deepEqual(urls, [["./Nukero-v1.2.3-macos-arm64.zip","error"]]);
  assert.equal(clicks,1);
  assert.deepEqual(Buffer.from(await blob.arrayBuffer()), bytes);
  assert.equal(status.dataset.state,"done");
  assert.deepEqual(shown,["0","41","100"]);
  assert.equal(elements["download-progress"].style["--p"],"100%");
  assert.equal(elements["download-progress"].hidden,false);
  assert.equal(elements["download-amount"].hidden,true);
  assert.equal(document.documentElement.lang,"ru");
  for (const [id,lang] of [["en","en"],["zh","zh-Hans"]]) {
    elements[`lang-${id}`].click();
    assert.equal(document.documentElement.lang,lang);
    assert.equal(elements[`lang-${id}`]["aria-pressed"],"true");
    assert.equal(elements["lang-ru"]["aria-pressed"],"false");
  }
  for (const [validResponse,body] of [[true, Buffer.from("changed")],[false,bytes]]) {
    ok = validResponse;
    payload = body;
    await button.click();
    assert.equal(clicks,1);
    assert.equal(status.dataset.state,"error");
    assert.equal(link.hidden,true);
    assert.equal(elements["download-progress"].hidden,true);
    assert.equal(link.href,undefined);
    assert.equal(button.disabled,false);
  }
  ok = true;
  await button.click();
  assert.equal(clicks,2);
})().catch(err => {console.error(err); process.exitCode = 1;});
