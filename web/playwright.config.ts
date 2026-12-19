import type { PlaywrightTestConfig } from "@playwright/test";

const pin = process.env.WEB_TEST_SPKI;
if (!pin)
  throw new Error("Use the isolated t09_03 driver. A pinned localhost certificate is required.");

export default {
  testDir: "../tests/e2e",
  testMatch: ["t09_03.spec.ts", "t09_04.spec.ts", "t10_04.spec.ts", "t15_02.spec.ts", "t12_02.spec.ts"],
  workers: 1,
  retries: 0,
  timeout: 100000,
  reporter: "list",
  use: {
    channel: "chrome",
    actionTimeout: 7500,
    baseURL: "https://localhost:8000",
    viewport: { width: 1360, height: 860 },
    launchOptions: { args: ["--ignore-certificate-errors-spki-list=" + pin, "--no-proxy-server"] },
    locale: "zh-CN",
    colorScheme: "light",
  },
} satisfies PlaywrightTestConfig;
