// 弹出菜单和对话框（自己画，样式统一，也能做红色的"删除"按钮）。
import { t } from "./i18n";

export const el = <K extends keyof HTMLElementTagNameMap>(tag: K, cls?: string, text?: string) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
};

export type MenuEntry = { label: string; run: () => void; danger?: boolean; disabled?: boolean } | "separator";

/** 在某个位置弹出菜单；点别处或按 Esc 收起。返回收起函数。 */
export function popupMenu(x: number, y: number, entries: MenuEntry[], onClose?: () => void): () => void {
  const menu = el("div", "menu");
  for (const e of entries) {
    if (e === "separator") {
      menu.append(el("div", "menu-sep"));
      continue;
    }
    const b = el("button", e.danger ? "menu-item danger" : "menu-item", e.label);
    b.disabled = !!e.disabled;
    if (e.disabled) b.style.opacity = "0.4";
    b.onclick = () => {
      close();
      e.run();
    };
    menu.append(b);
  }
  document.body.append(menu);
  const r = menu.getBoundingClientRect();
  menu.style.left = `${Math.min(x, innerWidth - r.width - 6)}px`;
  menu.style.top = `${Math.min(y, innerHeight - r.height - 6)}px`;
  const onDown = (ev: MouseEvent) => {
    if (!menu.contains(ev.target as Node)) close();
  };
  const onKey = (ev: KeyboardEvent) => {
    if (ev.key === "Escape") {
      ev.stopPropagation();
      close();
    }
  };
  setTimeout(() => document.addEventListener("mousedown", onDown, true));
  document.addEventListener("keydown", onKey, true);
  function close() {
    menu.remove();
    document.removeEventListener("mousedown", onDown, true);
    document.removeEventListener("keydown", onKey, true);
    onClose?.();
  }
  return close;
}

/** 确认对话框。danger 时确认按钮是红色。 */
export function confirmDialog(o: { title: string; message: string; confirm: string; danger?: boolean }): Promise<boolean> {
  return new Promise((resolve) => {
    const back = el("div", "dialog-backdrop");
    const d = el("div", "dialog");
    const ok = el("button", o.danger ? "button danger" : "button primary", o.confirm);
    const cancel = el("button", "button", t("取消"));
    const buttons = el("div", "dialog-buttons");
    buttons.append(cancel, ok);
    d.append(el("h3", undefined, o.title), el("p", undefined, o.message), buttons);
    back.append(d);
    document.body.append(back);
    const done = (v: boolean) => {
      back.remove();
      document.removeEventListener("keydown", onKey, true);
      resolve(v);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.stopPropagation();
        done(false);
      }
    };
    document.addEventListener("keydown", onKey, true);
    ok.onclick = () => done(true);
    cancel.onclick = () => done(false);
    // 删除类操作默认焦点放在"取消"上，误按回车不会删
    (o.danger ? cancel : ok).focus();
  });
}

/** 输入对话框（重命名）。取消返回 null。 */
export function promptDialog(title: string, value: string): Promise<string | null> {
  return new Promise((resolve) => {
    const back = el("div", "dialog-backdrop");
    const d = el("div", "dialog");
    const input = el("input");
    input.value = value;
    const ok = el("button", "button primary", t("好"));
    const cancel = el("button", "button", t("取消"));
    const buttons = el("div", "dialog-buttons");
    buttons.append(cancel, ok);
    d.append(el("h3", undefined, title), input, buttons);
    back.append(d);
    document.body.append(back);
    const done = (v: string | null) => {
      back.remove();
      resolve(v);
    };
    input.onkeydown = (e) => {
      if (e.key === "Enter" && !e.isComposing) done(input.value.trim());
      if (e.key === "Escape") {
        e.stopPropagation();
        done(null);
      }
    };
    ok.onclick = () => done(input.value.trim());
    cancel.onclick = () => done(null);
    input.focus();
    input.select();
  });
}
