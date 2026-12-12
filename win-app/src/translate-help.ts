// 翻译弹窗的两条规则（纯函数，便于测试）：
// - 取词时，给模型带哪段上下文（帮它判断多义术语的意思）；
// - 翻译出错时，告诉用户发生了什么、下一步点什么（打开设置 / 重试），而不是丢一串原始报错。

export type Scope = "word" | "sentence" | "line" | "paragraph";
export type Span = { scope: Scope; text: string };

/**
 * 当前范围翻译时带上的上下文。取到了周围的上下文（所在段落连同前后各一段）就用它，模型能按这一段的意思解释术语；
 * 没有时：词 → 所在的句子（没有就行、段）；句、行 → 所在的段；段 → 不带。上下文不比要翻译的文字大时不带。
 */
export function contextFor(spans: Span[], scope: Scope, passage?: string | null): string | undefined {
  const current = spans.find((x) => x.scope === scope)?.text ?? "";
  if (passage && passage.trim().length > current.trim().length && passage.includes(current.trim())) return passage;
  const find = (...order: Scope[]) => order.map((s) => spans.find((x) => x.scope === s)?.text).find(Boolean);
  if (scope === "word") return find("sentence", "line", "paragraph");
  if (scope === "sentence" || scope === "line") return find("paragraph");
  return undefined;
}

export type Advice = {
  /** 一句话说明（中文原文，界面里再翻译）。 */
  title: string;
  /** 怎么解决。 */
  fix: string;
  action: "settings" | "retry";
  /** 服务返回的原始说明（有的话），小字显示，方便排查。 */
  detail?: string;
};

/** 把 Rust 返回的错误说明（"API Key 无效或缺失：……"）换成给人看的提示和下一步。 */
export function adviseError(message: string): Advice {
  const i = message.indexOf("：");
  const head = i >= 0 ? message.slice(0, i) : message;
  const detail = i >= 0 ? message.slice(i + 1).trim() || undefined : undefined;
  const rules: [string, Omit<Advice, "detail">][] = [
    ["还没有设置大模型", { title: "还没有设置大模型", fix: "在设置里填写接口地址、模型和 API Key", action: "settings" }],
    [
      "API Key 无效或缺失",
      {
        title: "API Key 无效或缺失",
        fix: "检查设置里的接口地址和 API Key 是否是同一家服务的（Key 只发给保存时填写的地址，换了地址要重新填 Key）",
        action: "settings",
      },
    ],
    ["没有权限使用这个模型", { title: "没有权限使用这个模型", fix: "在设置里换一个模型，或到服务商网站开通", action: "settings" }],
    ["接口地址或模型名不对", { title: "接口地址或模型名不对", fix: "在设置里核对接口地址和模型名（可以点「获取模型列表」）", action: "settings" }],
    ["接口地址不正确", { title: "接口地址不正确", fix: "在设置里修改接口地址", action: "settings" }],
    ["接口返回了跳转", { title: "接口地址需要更新", fix: "在设置里填写服务的最终地址", action: "settings" }],
    ["账户余额不足或付款有问题", { title: "账户余额不足", fix: "到服务商网站充值，或在设置里换一个服务", action: "settings" }],
    ["网络错误", { title: "网络连接失败", fix: "检查网络或代理后重试", action: "retry" }],
    ["请求太频繁或已达到用量上限", { title: "请求太频繁或用量已满", fix: "稍等片刻再试", action: "retry" }],
    ["服务出错", { title: "服务暂时出错", fix: "稍后重试", action: "retry" }],
  ];
  const hit = rules.find(([prefix]) => head.startsWith(prefix));
  if (hit) return { ...hit[1], detail };
  return { title: "翻译失败", fix: "可以重试；一直失败请检查设置", action: "retry", detail: message };
}
