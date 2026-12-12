import { describe, expect, it } from "vitest";
import { adviseError, contextFor, type Span } from "./translate-help";

describe("contextFor", () => {
  const spans: Span[] = [
    { scope: "word", text: "head" },
    { scope: "sentence", text: "Each attention head looks at tokens." },
    { scope: "paragraph", text: "Multi-head attention. Each attention head looks at tokens." },
  ];
  it("词带句子，句子带段落，段落不带", () => {
    expect(contextFor(spans, "word")).toBe(spans[1].text);
    expect(contextFor(spans, "sentence")).toBe(spans[2].text);
    expect(contextFor(spans, "paragraph")).toBeUndefined();
  });
  it("有周围的一两段时优先用它（要包含当前文字、而且更长）", () => {
    const passage = "Transformers rely on attention.\n\nMulti-head attention. Each attention head looks at tokens.";
    expect(contextFor(spans, "word", passage)).toBe(passage);
    expect(contextFor(spans, "paragraph", passage)).toBe(passage);
    // 上下文就是当前段本身：段落不再带
    expect(contextFor(spans, "paragraph", spans[2].text)).toBeUndefined();
    // 不包含当前文字（取错了）：退回原规则
    expect(contextFor(spans, "word", "something else entirely, much longer")).toBe(spans[1].text);
  });
  it("没有句子时退到行、段", () => {
    expect(contextFor([spans[0], { scope: "line", text: "attention head" }], "word")).toBe("attention head");
    expect(contextFor([spans[0]], "word")).toBeUndefined();
  });
});

describe("adviseError", () => {
  it("Key 不对：去设置，并保留服务的原始说明", () => {
    const a = adviseError("API Key 无效或缺失：Incorrect API key provided");
    expect(a.action).toBe("settings");
    expect(a.title).toBe("API Key 无效或缺失");
    expect(a.detail).toBe("Incorrect API key provided");
  });
  it("没设置模型：去设置", () => {
    expect(adviseError("还没有设置大模型：请在设置里填写接口地址和模型").action).toBe("settings");
  });
  it("网络、服务出错：重试", () => {
    expect(adviseError("网络错误：connection refused").action).toBe("retry");
    expect(adviseError("服务出错（502）").action).toBe("retry");
  });
  it("不认识的错误：重试，原话放在详情里", () => {
    const a = adviseError("奇怪的错误");
    expect(a).toMatchObject({ title: "翻译失败", action: "retry", detail: "奇怪的错误" });
  });
});
