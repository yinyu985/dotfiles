import type { ExtensionAPI } from "@mariozechner/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  pi.on("agent_end", async () => {
    try {
      await fetch("http://127.0.0.1:18763/done/pi", {
        method: "POST",
        body: "",
        headers: { "X-Agent-Done": "1" },
        signal: AbortSignal.timeout(1000),
      });
    } catch {
      // Hammerspoon may be offline during a reload.
    }
  });
}
