// Chromium API contract test, without installing the extension.
const assert = require("node:assert/strict");
const hooks = {};
const on = name => ({addListener: fn => {hooks[name] = fn;}});
let requests = [], badge;
global.chrome = {
  runtime: { onInstalled: on("install"), sendNativeMessage: async (host, msg) => {
    assert.equal(host,"com.harshsanket.drift");
    requests.push(msg);
    if (msg.url.includes("offline")) throw Error("offline");
    return {ok:true};
  }},
  contextMenus: {onClicked: on("link"),removeAll: cb=>cb(),create: menu=>assert.equal(menu.id,"send")},
  action: {onClicked: on("page"),setBadgeText: ({text})=>{badge=text;},setTitle:()=>{}}
};
require("../../BrowserExtension/background.js");
(async()=>{
  hooks.install();
  const url = "https://example.org/file?test=1&b=2";
  await hooks.page({url,id:1});
  assert.equal(badge,"✓");
  await hooks.link({menuItemId:"send",linkUrl:url},{id:1});
  assert.equal(requests.length,1);
  for(const bad of ["file:///tmp/test","javascript:void(0)","https://a:b@example.org","https://example.org/"+"a".repeat(8200)]) {
    await hooks.page({url:bad,id:2});
    assert.equal(badge,"!");
  }
  await hooks.link({menuItemId:"send",linkUrl:"magnet:?xt=urn:btih:abc"},{id:1});
  assert.equal(requests.length,2);
  await hooks.page({url:"https://example.org/offline",id:1});
  assert.equal(badge,"!");
  console.log("Browser handoff contract passed");
})();
