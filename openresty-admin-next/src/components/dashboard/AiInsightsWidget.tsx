"use client";

import { useCallback, useState } from "react";
import {
  AlertTriangle,
  Sparkles,
  Loader2,
  ChevronDown,
  ChevronUp,
  Lightbulb,
  Info,
} from "lucide-react";
import Card from "@/components/ui/Card";
import Button from "@/components/ui/Button";
import Badge from "@/components/ui/Badge";
import { useDataProvider } from "@/hooks/useResource";
import { useNotification } from "@/contexts/NotificationContext";
import { cn } from "@/lib/utils/cn";
import { SEVERITY_BADGE } from "@/lib/dashboard/constants";
import type { AIAnalysisResponse } from "@/types";

/* ──────────────────────────────────────────────────────────────────────────
   Dashboard AI-insights widget: one click analyses the recent nginx error
   log with Claude on AWS Bedrock (POST /api/ai/analyze, log_type "error";
   the backend reads the log tail itself — see api/ai_analyze.lua).
   ────────────────────────────────────────────────────────────────────────── */

export default function AiInsightsWidget() {
  const dp = useDataProvider();
  const { notify } = useNotification();

  const [loading, setLoading] = useState(false);
  const [result, setResult] = useState<AIAnalysisResponse | null>(null);
  const [modelName, setModelName] = useState<string | null>(null);
  const [aiAvailable, setAiAvailable] = useState<boolean | null>(null);
  const [aiError, setAiError] = useState<string | null>(null);
  const [expanded, setExpanded] = useState(true);

  const run = useCallback(async () => {
    setLoading(true);
    setResult(null);
    try {
      // Fail fast with the configuration problem rather than a 503.
      if (aiAvailable === null) {
        try {
          const models = await dp.getAIModels();
          const available = models?.data?.healthy === true;
          setAiAvailable(available);
          setModelName(models?.data?.default ?? null);
          setAiError(models?.data?.error ?? null);
          if (!available) return;
        } catch {
          /* fall through — analyze will surface the underlying error */
        }
      }

      const res = await dp.analyzeWithAI({ log_type: "error" });
      setResult(res?.data ?? null);
      if (!res?.data) {
        notify("Analysis returned no result", { type: "info" });
      }
    } catch (err) {
      notify(
        "Analysis failed: " + ((err as Error).message || String(err)),
        { type: "error" },
      );
    } finally {
      setLoading(false);
    }
  }, [dp, aiAvailable, notify]);

  const severityKey = (result?.severity ?? "low") as keyof typeof SEVERITY_BADGE;
  const severity = SEVERITY_BADGE[severityKey] ?? SEVERITY_BADGE.low;

  return (
    <Card>
      <Card.Header>
        <div className="flex min-w-0 items-center gap-2">
          <div className="flex h-8 w-8 shrink-0 items-center justify-center rounded-lg bg-primary-50 text-primary-600 dark:bg-primary-950/40 dark:text-primary-400">
            <Sparkles className="h-4 w-4" aria-hidden="true" />
          </div>
          <div className="min-w-0">
            <h2 className="text-sm font-semibold text-slate-900 dark:text-slate-100">
              AI Error Log Analysis
            </h2>
            <p className="truncate text-xs text-slate-500 dark:text-slate-400">
              Claude on AWS Bedrock
              {modelName ? ` · ${modelName}` : ""}
            </p>
          </div>
        </div>
        <Button
          type="button"
          size="sm"
          onClick={run}
          disabled={loading || aiAvailable === false}
          icon={
            loading ? (
              <Loader2 className="h-3.5 w-3.5 animate-spin" />
            ) : (
              <Sparkles className="h-3.5 w-3.5" />
            )
          }
        >
          {loading
            ? "Analyzing…"
            : result
              ? "Re-analyze"
              : "Analyze with AI"}
        </Button>
      </Card.Header>
      <Card.Body>
        {aiAvailable === false && (
          <div className="flex items-start gap-2 rounded-md border border-amber-200 bg-amber-50 p-3 text-xs text-amber-800 dark:border-amber-900 dark:bg-amber-950/30 dark:text-amber-300">
            <Info className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
            <span>{aiError ?? "AI log analysis is not configured."}</span>
          </div>
        )}

        {!result && aiAvailable !== false && !loading && (
          <div className="flex items-start gap-2 text-sm text-slate-500 dark:text-slate-400">
            <Info className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
            <span>
              Click <em>Analyze with AI</em> to summarize recurring errors,
              cluster similar failures, and surface actionable fixes from the
              current nginx error log.
            </span>
          </div>
        )}

        {result && (
          <div>
            <div className="mb-3 flex items-center gap-2">
              <Badge variant={severity.badge} size="sm">
                {severity.label}
              </Badge>
              <button
                type="button"
                onClick={() => setExpanded((v) => !v)}
                className="ml-auto flex items-center gap-1 text-xs text-slate-500 hover:text-slate-700 dark:text-slate-400 dark:hover:text-slate-200"
                aria-expanded={expanded}
              >
                {expanded ? "Collapse" : "Expand"}
                {expanded ? (
                  <ChevronUp className="h-3.5 w-3.5" />
                ) : (
                  <ChevronDown className="h-3.5 w-3.5" />
                )}
              </button>
            </div>

            {result.analysis && (
              <p className="whitespace-pre-wrap text-sm leading-relaxed text-slate-700 dark:text-slate-200">
                {result.analysis}
              </p>
            )}

            {expanded && (
              <>
                {Array.isArray(result.root_causes) &&
                  result.root_causes.length > 0 && (
                    <Section
                      icon={AlertTriangle}
                      iconTone="text-amber-500"
                      title={`Root Causes (${result.root_causes.length})`}
                    >
                      <ul className="space-y-1 text-sm text-slate-700 dark:text-slate-300">
                        {result.root_causes.map((c, i) => (
                          <li
                            key={i}
                            className="rounded border-l-2 border-amber-300 bg-amber-50/40 px-3 py-1.5 dark:border-amber-700 dark:bg-amber-950/20"
                          >
                            {String(c)}
                          </li>
                        ))}
                      </ul>
                    </Section>
                  )}

                {Array.isArray(result.recommendations) &&
                  result.recommendations.length > 0 && (
                    <Section
                      icon={Lightbulb}
                      iconTone="text-emerald-500"
                      title={`Recommendations (${result.recommendations.length})`}
                    >
                      <ul className="space-y-1 text-sm text-slate-700 dark:text-slate-300">
                        {result.recommendations.map((r, i) => (
                          <li
                            key={i}
                            className="rounded border-l-2 border-emerald-300 bg-emerald-50/40 px-3 py-1.5 dark:border-emerald-700 dark:bg-emerald-950/20"
                          >
                            {String(r)}
                          </li>
                        ))}
                      </ul>
                    </Section>
                  )}
              </>
            )}
          </div>
        )}
      </Card.Body>
    </Card>
  );
}

function Section({
  icon: Icon,
  iconTone,
  title,
  children,
}: {
  icon: React.ComponentType<{ className?: string }>;
  iconTone: string;
  title: string;
  children: React.ReactNode;
}) {
  return (
    <div className="mt-4">
      <div className="mb-1.5 flex items-center gap-1.5">
        <Icon className={cn("h-3.5 w-3.5", iconTone)} aria-hidden="true" />
        <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500 dark:text-slate-400">
          {title}
        </h3>
      </div>
      {children}
    </div>
  );
}
