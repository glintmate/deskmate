import { defineConfig } from "vite";
import { resolve } from "node:path";

// 每个窗口一个页面
const pages = ["popup", "history", "settings", "clipboard", "capture"];

export default defineConfig({
  clearScreen: false,
  server: { port: 1420, strictPort: true },
  build: {
    target: "es2022",
    outDir: "dist",
    rollupOptions: {
      input: Object.fromEntries(pages.map((p) => [p, resolve(__dirname, `${p}.html`)])),
    },
  },
});
