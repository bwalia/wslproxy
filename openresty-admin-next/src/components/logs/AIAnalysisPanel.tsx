"use client";

import React, { useCallback, useEffect, useState } from "react";
import {
  Sparkles,
  Brain,
  AlertTriangle,
  CheckCircle2,
  ChevronDown,
  ChevronUp,
  Copy,
  RefreshCw,
  Lightbulb,
  Bug,
  X,
} from "lucide-react";
import { cn } from "@/lib/utils/cn";
import Card from "@/components/ui/Card";
import Button from "@/components/ui/Button";
import Badge from "@/components/ui/Badge";
import { useDataProvider, useList } from "@/hooks/useResource";
import type { AccessLogEntry, AIAnalysisResponse, ErrorLogEntry } from "@/types";

// ── Types ────────────────────────────────────────────────────────────────

interface AIAnalysisPanelProps {
  /** Rows picked with "AI Analyze" elsewhere on the page; analysed instead of the log files. */
  selectedLogs: (AccessLogEntry | ErrorLogEntry)[];
  onClearSelection: () => void;
  onClose: () => void;
}

type LogType = "error" | "access";

// ── Severity styling ────────────────────────────────────────────────────

const SEVERITY_CONFIG: Record<string, { icon: React.ElementType; bg: string; text: string; border: string }> = {
  critical: { icon: AlertTriangle, bg: "bg-red-50 dark:bg-red-900/20", text: "text-red-700 dark:text-red-300", border: "border-red-200 dark:border-red-800" },
  high: { icon: AlertTriangle, bg: "bg-orange-50 dark:bg-orange-900/20", text: "text-orange-700 dark:text-orange-300", border: "border-orange-200 dark:border-orange-800" },
  medium: { icon: Bug, bg: "bg-amber-50 dark:bg-amber-900/20", text: "text-amber-700 dark:text-amber-300", border: "border-amber-200 dark:border-amber-800" },
  low: { icon: CheckCircle2, bg: "bg-green-50 dark:bg-green-900/20", text: "text-green-700 dark:text-green-300", border: "border-green-200 dark:border-green-800" },
};

const LOG_TYPES: { id: LogType; label: string; hint: string }[] = [
  { id: "error", label: "Error logs", hint: "Warnings and errors from the gateway" },
  { id: "access", label: "Access logs", hint: "Requests, status codes and latency" },
];

// ── Analysis result card ────────────────────────────────────────────────

const AnalysisResult = React.memo(function AnalysisResult({
  result,
}: {
  result: AIAnalysisResponse;
}) {
  const [expanded, setExpanded] = useState(true);
  const severity = result.severity || "low";
  const config = SEVERITY_CONFIG[severity] || SEVERITY_CONFIG.low;
  const SevIcon = config.icon;

  const copyToClipboard = useCallback(() => {
    const text = [
      result.analysis,
      result.root_causes?.length ? `\nRoot Causes:\n${result.root_causes.map((r) => `- ${r}`).join("\n")}` : "",
      result.recommendations?.length ? `\nRecommendations:\n${result.recommendations.map((r) => `- ${r}`).join("\n")}` : "",
    ].join("\n");
    navigator.clipboard.writeText(text);
  }, [result]);

  return (
    <div className={cn("rounded-lg border", config.border, config.bg)}>
      {/* Header */}
      <button
        type="button"
        onClick={() => setExpanded(!expanded)}
        className="flex w-full items-center justify-between px-4 py-3"
      >
        <div className="flex min-w-0 items-center gap-2">
          <SevIcon className={cn("h-5 w-5 shrink-0", config.text)} />
          <span className={cn("font-semibold text-sm", config.text)}>
            AI Analysis
          </span>
          <Badge
            variant={severity === "critical" || severity === "high" ? "danger" : severity === "medium" ? "warning" : "success"}
            size="sm"
          >
            {severity.toUpperCase()}
          </Badge>
          {result.source && (
            <span className="truncate text-xs text-slate-500 dark:text-slate-400">
              {result.source}
            </span>
          )}
        </div>
        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={(e) => { e.stopPropagation(); copyToClipboard(); }}
            className="rounded p-1 hover:bg-white/50 dark:hover:bg-slate-800/50"
            title="Copy analysis"
            aria-label="Copy analysis"
          >
            <Copy className="h-3.5 w-3.5 text-slate-500" />
          </button>
          {expanded ? <ChevronUp className="h-4 w-4 text-slate-400" /> : <ChevronDown className="h-4 w-4 text-slate-400" />}
        </div>
      </button>

      {/* Body */}
      {expanded && (
        <div className="border-t border-inherit px-4 pb-4 pt-3 space-y-4">
          <p className="text-sm text-slate-700 dark:text-slate-300 leading-relaxed whitespace-pre-wrap">
            {result.analysis}
          </p>

          {result.root_causes && result.root_causes.length > 0 && (
            <div>
              <h4 className="mb-2 flex items-center gap-1.5 text-sm font-semibold text-slate-700 dark:text-slate-200">
                <Bug className="h-3.5 w-3.5" /> Root Causes
              </h4>
              <ul className="space-y-1.5">
                {result.root_causes.map((cause, i) => (
                  <li key={i} className="flex items-start gap-2 text-sm text-slate-700 dark:text-slate-300">
                    <span className="mt-1.5 h-1.5 w-1.5 shrink-0 rounded-full bg-red-400" />
                    {cause}
                  </li>
                ))}
              </ul>
            </div>
          )}

          {result.recommendations && result.recommendations.length > 0 && (
            <div>
              <h4 className="mb-2 flex items-center gap-1.5 text-sm font-semibold text-slate-700 dark:text-slate-200">
                <Lightbulb className="h-3.5 w-3.5" /> Recommendations
              </h4>
              <ul className="space-y-1.5">
                {result.recommendations.map((rec, i) => (
                  <li key={i} className="flex items-start gap-2 text-sm text-slate-700 dark:text-slate-300">
                    <span className="mt-1.5 h-1.5 w-1.5 shrink-0 rounded-full bg-emerald-400" />
                    {rec}
                  </li>
                ))}
              </ul>
            </div>
          )}

          {result.related_patterns && result.related_patterns.length > 0 && (
            <div className="flex flex-wrap gap-1.5">
              {result.related_patterns.map((pattern, i) => (
                <Badge key={i} variant="default" size="sm">{pattern}</Badge>
              ))}
            </div>
          )}
        </div>
      )}
    </div>
  );
});

// ── Main component ──────────────────────────────────────────────────────

const AIAnalysisPanel: React.FC<AIAnalysisPanelProps> = ({
  selectedLogs,
  onClearSelection,
  onClose,
}) => {
  const dp = useDataProvider();
  const [logType, setLogType] = useState<LogType>("error");
  const [domain, setDomain] = useState("");
  const [analyzing, setAnalyzing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [results, setResults] = useState<AIAnalysisResponse[]>([]);
  const [ai, setAi] = useState<{ ready: boolean; model?: string; error?: string } | null>(null);

  // Domain suggestions come from the configured servers.
  const { data: servers } = useList<{ server_name?: string }>("servers", {
    pagination: { page: 1, perPage: 1000 },
  });

  useEffect(() => {
    dp.getAIModels()
      .then((r) => setAi({ ready: r.data.healthy === true, model: r.data.default, error: r.data.error }))
      .catch(() => setAi({ ready: false, error: "Could not check the AI configuration" }));
  }, [dp]);

  const usingSelection = selectedLogs.length > 0;
  const trimmedDomain = domain.trim().toLowerCase();

  const runAnalysis = useCallback(async () => {
    setAnalyzing(true);
    setError(null);
    try {
      const res = await dp.analyzeWithAI(
        usingSelection
          ? { logs: selectedLogs }
          : { log_type: logType, domain: trimmedDomain || undefined },
      );
      setResults((prev) => [res.data, ...prev]);
    } catch (err) {
      setError((err as Error).message || "Analysis failed");
    } finally {
      setAnalyzing(false);
    }
  }, [dp, usingSelection, selectedLogs, logType, trimmedDomain]);

  const buttonLabel = usingSelection
    ? `Analyze ${selectedLogs.length} selected ${selectedLogs.length === 1 ? "entry" : "entries"}`
    : `Analyze ${logType} logs${trimmedDomain ? ` for ${trimmedDomain}` : ""}`;

  return (
    <div className="space-y-4">
      <Card>
        <Card.Header>
          <div className="flex items-center justify-between">
            <div className="flex items-center gap-3">
              <div className="flex h-9 w-9 items-center justify-center rounded-lg bg-primary-600">
                <Brain className="h-5 w-5 text-white" />
              </div>
              <div>
                <h3 className="text-base font-bold text-slate-900 dark:text-slate-100">
                  AI Log Analysis
                </h3>
                <p className="text-sm text-slate-600 dark:text-slate-300">
                  Claude on AWS Bedrock{ai?.model ? ` · ${ai.model}` : ""}
                </p>
              </div>
            </div>
            <div className="flex items-center gap-2">
              {ai && (
                <Badge variant={ai.ready ? "success" : "warning"} size="sm">
                  {ai.ready ? "AI Ready" : "AI Not Configured"}
                </Badge>
              )}
              <button
                type="button"
                onClick={onClose}
                aria-label="Close AI analysis"
                className="rounded-lg p-1.5 text-slate-400 hover:bg-slate-100 dark:hover:bg-slate-800"
              >
                <X className="h-4 w-4" />
              </button>
            </div>
          </div>
        </Card.Header>

        <Card.Body className="space-y-4">
          {ai && !ai.ready && ai.error && (
            <p className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-800 dark:border-amber-800 dark:bg-amber-900/20 dark:text-amber-300">
              {ai.error}
            </p>
          )}

          {usingSelection ? (
            <div className="flex items-center justify-between gap-3 rounded-lg border border-slate-200 bg-slate-50 px-3 py-2 text-sm text-slate-700 dark:border-slate-700 dark:bg-slate-800/50 dark:text-slate-300">
              <span>
                Analysing the {selectedLogs.length} log {selectedLogs.length === 1 ? "entry" : "entries"} you selected.
              </span>
              <Button variant="ghost" size="sm" onClick={onClearSelection}>
                Analyse log files instead
              </Button>
            </div>
          ) : (
            <>
              <fieldset>
                <legend className="mb-2 text-sm font-medium text-slate-700 dark:text-slate-200">
                  Which logs do you want to analyse?
                </legend>
                <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                  {LOG_TYPES.map((t) => (
                    <button
                      key={t.id}
                      type="button"
                      aria-pressed={logType === t.id}
                      onClick={() => setLogType(t.id)}
                      className={cn(
                        "rounded-lg border px-3 py-2.5 text-left transition-colors",
                        logType === t.id
                          ? "border-primary-400 bg-primary-50 dark:border-primary-600 dark:bg-primary-900/20"
                          : "border-slate-200 hover:border-slate-300 dark:border-slate-700 dark:hover:border-slate-600",
                      )}
                    >
                      <span className="block text-sm font-medium text-slate-900 dark:text-slate-100">{t.label}</span>
                      <span className="block text-xs text-slate-500 dark:text-slate-400">{t.hint}</span>
                    </button>
                  ))}
                </div>
              </fieldset>

              <div>
                <label htmlFor="ai-domain" className="mb-2 block text-sm font-medium text-slate-700 dark:text-slate-200">
                  Domain <span className="font-normal text-slate-500 dark:text-slate-400">(optional)</span>
                </label>
                <input
                  id="ai-domain"
                  type="text"
                  list="ai-domain-options"
                  value={domain}
                  onChange={(e) => setDomain(e.target.value)}
                  onKeyDown={(e) => e.key === "Enter" && !analyzing && runAnalysis()}
                  placeholder="All domains, or e.g. api.example.com"
                  autoComplete="off"
                  spellCheck={false}
                  className="w-full rounded-lg border border-slate-200 bg-white px-3 py-2 text-sm text-slate-900 placeholder:text-slate-500 focus:border-primary-400 focus:outline-none focus:ring-2 focus:ring-primary-500/20 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-100 dark:placeholder:text-slate-400"
                />
                <datalist id="ai-domain-options">
                  {servers.map((s) =>
                    s.server_name ? <option key={s.server_name} value={s.server_name} /> : null,
                  )}
                </datalist>
              </div>
            </>
          )}

          <div className="flex items-center gap-3">
            <Button
              variant="primary"
              icon={<Sparkles className="h-4 w-4" />}
              loading={analyzing}
              disabled={analyzing || ai?.ready === false}
              onClick={runAnalysis}
            >
              {analyzing ? "Analysing… this can take a minute" : buttonLabel}
            </Button>
            {results.length > 0 && (
              <Button variant="ghost" size="sm" icon={<RefreshCw className="h-4 w-4" />} onClick={() => setResults([])}>
                Clear Results
              </Button>
            )}
          </div>

          {error && (
            <p role="alert" className="rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700 dark:border-red-800 dark:bg-red-900/20 dark:text-red-300">
              {error}
            </p>
          )}

          {results.length > 0 && (
            <div className="space-y-3">
              {results.map((result, i) => (
                <AnalysisResult key={i} result={result} />
              ))}
            </div>
          )}
        </Card.Body>
      </Card>
    </div>
  );
};

export default React.memo(AIAnalysisPanel);
