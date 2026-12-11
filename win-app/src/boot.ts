// 页面出错时把错误显示在窗口底部（单独加载，主脚本加载失败也能显示），方便截图反馈。
function show(text: string) {
  let box = document.getElementById("boot-error");
  if (!box) {
    box = document.createElement("pre");
    box.id = "boot-error";
    box.style.cssText = "position:fixed;left:8px;right:8px;bottom:8px;max-height:40vh;overflow:auto;margin:0;padding:8px 10px;background:#fee2e2;color:#991b1b;font:12px/1.4 monospace;white-space:pre-wrap;border-radius:8px;z-index:9999;user-select:text";
    document.body.append(box);
  }
  box.textContent = (box.textContent ? box.textContent + "\n" : "") + text;
}
window.addEventListener("error", (e) => show(`${e.message}\n  at ${e.filename}:${e.lineno}:${e.colno}`));
window.addEventListener("unhandledrejection", (e) => show(`Unhandled: ${e.reason instanceof Error ? e.reason.stack ?? e.reason.message : String(e.reason)}`));
