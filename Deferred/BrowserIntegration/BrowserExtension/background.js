// SPDX-License-Identifier: GPL-3.0-only
const host = "com.harshsanket.drift";
const pending = new Set();
chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => chrome.contextMenus.create({
    id: "send", title: "Send link to Drift", contexts: ["link"]
  }));
});

async function send(raw, tabId) {
  if (!raw || pending.has(raw)) return;
  pending.add(raw);
  let message = "Open Drift and connect this browser in Settings → Downloads.";
  let ok = false;
  try {
    const url = new URL(raw);
    if (!["http:", "https:", "magnet:"].includes(url.protocol) || url.username || url.password || raw.length > 8192) {
      message = "Choose an HTTP, HTTPS or magnet link.";
    } else {
      const reply = await chrome.runtime.sendNativeMessage(host, { url: url.href });
      ok = reply?.ok === true;
      if (ok) message = "Review in Drift";
    }
  } catch {
    // Leave the original page and any browser download untouched.
  } finally {
    setTimeout(() => pending.delete(raw), 1500);
  }
  await chrome.action.setBadgeText({ tabId, text: ok ? "✓" : "!" });
  await chrome.action.setTitle({ tabId, title: message });
}

chrome.action.onClicked.addListener(tab => send(tab.url, tab.id));
chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === "send") return send(info.linkUrl, tab?.id);
});
