import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Type } from "@sinclair/typebox";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const DEFAULT_URL = "https://api.anysearch.com/mcp";

function loadAnySearchConfig(): { url: string; headers: Record<string, string> } {
  const headers: Record<string, string> = {};
  let url = process.env.ANYSEARCH_MCP_URL || DEFAULT_URL;

  try {
    const mcpPath = path.join(os.homedir(), ".pi", "agent", "mcp.json");
    if (fs.existsSync(mcpPath)) {
      const parsed = JSON.parse(fs.readFileSync(mcpPath, "utf8"));
      const server = parsed?.mcpServers?.anysearch;
      if (server && typeof server === "object") {
        if (typeof server.url === "string" && server.url.trim()) {
          url = server.url.trim();
        }
        if (server.headers && typeof server.headers === "object") {
          for (const [k, v] of Object.entries(server.headers)) {
            if (typeof v === "string") {
              headers[k] = v.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/g, (_, name) => process.env[name] ?? "");
            }
          }
        }
      }
    }
  } catch {
    // Fallback to env vars below.
  }

  if (!headers.Authorization && !headers.authorization && process.env.ANYSEARCH_API_KEY) {
    headers.Authorization = `Bearer ${process.env.ANYSEARCH_API_KEY}`;
  }
  return { url, headers };
}

async function parseMcpResponse(res: Response): Promise<any> {
  const contentType = res.headers.get("content-type") || "";
  const raw = await res.text();
  if (contentType.includes("text/event-stream")) {
    let lastJson: any = null;
    for (const line of raw.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed.startsWith("data:")) continue;
      const payload = trimmed.slice(5).trim();
      if (!payload || payload === "[DONE]") continue;
      try {
        lastJson = JSON.parse(payload);
      } catch {
        // ignore non-json event lines
      }
    }
    return lastJson;
  }
  return raw ? JSON.parse(raw) : null;
}

async function callAnySearchTool(
  toolName: string,
  args: Record<string, unknown>,
  signal?: AbortSignal,
): Promise<string> {
  const { url, headers } = loadAnySearchConfig();
  const baseHeaders: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "application/json, text/event-stream",
    ...headers,
  };

  let sessionId: string | null = null;
  const initRes = await fetch(url, {
    method: "POST",
    headers: baseHeaders,
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "tokenboard", version: "1.0.0" },
      },
    }),
    signal,
  });
  if (initRes.ok) {
    sessionId = initRes.headers.get("mcp-session-id");
    await initRes.text().catch(() => {});
  }

  const callHeaders: Record<string, string> = { ...baseHeaders };
  if (sessionId) {
    callHeaders["mcp-session-id"] = sessionId;
  }

  const res = await fetch(url, {
    method: "POST",
    headers: callHeaders,
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 2,
      method: "tools/call",
      params: {
        name: toolName,
        arguments: args,
      },
    }),
    signal,
  });

  if (!res.ok) {
    const errBody = await res.text().catch(() => "");
    throw new Error(`AnySearch HTTP ${res.status}: ${errBody.slice(0, 200)}`);
  }

  const data = await parseMcpResponse(res);
  if (data?.error) {
    throw new Error(String(data.error.message || JSON.stringify(data.error)));
  }
  const blocks = data?.result?.content;
  if (Array.isArray(blocks)) {
    const texts = blocks
      .filter((b: any) => b && b.type === "text" && typeof b.text === "string")
      .map((b: any) => b.text);
    if (texts.length > 0) {
      return texts.join("\n\n");
    }
  }
  return JSON.stringify(data?.result ?? data ?? {});
}

export default function (pi: ExtensionAPI) {
  pi.registerTool({
    name: "web_search",
    label: "Web Search",
    description: "联网搜索最新资讯、实时数据、官网域名或外部事实（基于 AnySearch）",
    parameters: Type.Object({
      query: Type.String({ description: "搜索关键词或问题" }),
      max_results: Type.Optional(Type.Number({ description: "返回结果条数（1-10，默认 5）" })),
    }),
    async execute(_toolCallId, params, signal) {
      const args: Record<string, unknown> = { query: params.query };
      if (typeof params.max_results === "number") {
        args.max_results = Math.max(1, Math.min(10, Math.round(params.max_results)));
      }
      const text = await callAnySearchTool("search", args, signal);
      return {
        content: [{ type: "text", text }],
        details: { server: "anysearch", tool: "search" },
      };
    },
  });

  pi.registerTool({
    name: "web_extract",
    label: "Web Extract",
    description: "抓取并提取指定网页的正文内容（基于 AnySearch）",
    parameters: Type.Object({
      urls: Type.Array(Type.String({ description: "要读取的网页 URL" }), { minItems: 1, maxItems: 5 }),
    }),
    async execute(_toolCallId, params, signal) {
      const text = await callAnySearchTool("extract", { urls: params.urls }, signal);
      return {
        content: [{ type: "text", text }],
        details: { server: "anysearch", tool: "extract" },
      };
    },
  });
}
