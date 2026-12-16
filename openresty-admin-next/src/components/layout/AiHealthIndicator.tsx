"use client";

import React from "react";
import {
  useAiHealth,
  type AiHealthStatus,
} from "@/hooks/useAiHealth";

/* ──────────────────────────────────────────────────────────────────────────
   Compact AI pill rendered next to the API health pill in the AppBar.
   Operators see at a glance whether AI log analysis (AWS Bedrock,
   settings.json `bedrock`) is configured.
   ────────────────────────────────────────────────────────────────────────── */

interface PresentationConfig {
  fg: string;
  bg: string;
  label: string;
}

const STATUS: Record<AiHealthStatus, PresentationConfig> = {
  checking: {
    fg: "text-amber-600 dark:text-amber-400",
    bg: "bg-amber-500/10 border-amber-500/30",
    label: "Checking AI…",
  },
  healthy: {
    fg: "text-emerald-600 dark:text-emerald-400",
    bg: "bg-emerald-500/10 border-emerald-500/30",
    label: "AI Ready",
  },
  degraded: {
    fg: "text-amber-600 dark:text-amber-400",
    bg: "bg-amber-500/10 border-amber-500/30",
    label: "AI Slow",
  },
  down: {
    fg: "text-red-600 dark:text-red-400",
    bg: "bg-red-500/10 border-red-500/30",
    label: "AI Not Configured",
  },
  error: {
    fg: "text-red-600 dark:text-red-400",
    bg: "bg-red-500/10 border-red-500/30",
    label: "AI Error",
  },
};

export default function AiHealthIndicator() {
  const { status, latencyMs, modelCount, endpoint, error, refresh } =
    useAiHealth();
  const config = STATUS[status];

  const detailParts: string[] = [];
  if (endpoint) detailParts.push(endpoint);
  if (modelCount !== null && status !== "checking") {
    detailParts.push(
      modelCount === 1 ? "1 model" : `${modelCount} models`,
    );
  }
  if (latencyMs !== null && status !== "checking") {
    detailParts.push(`${latencyMs}ms`);
  }
  if (error && (status === "down" || status === "error")) {
    detailParts.push(error);
  }
  detailParts.push("click to re-check");

  const tooltip = detailParts.join(" · ");

  return (
    <button
      type="button"
      onClick={refresh}
      title={tooltip}
      aria-label={tooltip}
      className={`inline-flex items-center gap-1.5 rounded-md border px-2 py-1 text-xs font-medium transition-colors hover:brightness-105 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary-500/30 ${config.bg} ${config.fg}`}
    >
      <span
        className={`inline-block h-2 w-2 rounded-full ${
          status === "checking" ? "animate-pulse" : ""
        }`}
        style={{ backgroundColor: "currentColor" }}
        aria-hidden="true"
      />
      <span className="whitespace-nowrap">
        {config.label}
      </span>
      {latencyMs !== null && status !== "checking" && (
        <span className="opacity-70">{latencyMs}ms</span>
      )}
    </button>
  );
}
