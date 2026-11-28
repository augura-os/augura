import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Check, History, RotateCcw, X } from "lucide-react";
import type { AutoMergeRecord } from "@shared";
import { fetchAutoMerges, undoAutoMerge } from "../../services/api";
import { apiErrorText } from "../../lib/apiErrorText";
import { useT } from "../../lib/i18n";
import { Button } from "../ui/button";

interface AutoMergeAuditDrawerProps {
  onSelectCreative: (nodeId: string) => void;
}

const DEFAULT_HOURS = 72;

function formatTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}`;
}

export function AutoMergeAuditDrawer({ onSelectCreative }: AutoMergeAuditDrawerProps) {
  const t = useT();
  const queryClient = useQueryClient();
  const [open, setOpen] = useState(false);
  const [includeUndone, setIncludeUndone] = useState(false);
  const [confirmingId, setConfirmingId] = useState<string | null>(null);
  const [reason, setReason] = useState("");
  const [feedback, setFeedback] = useState<{ kind: "ok" | "err"; text: string } | null>(null);

  const { data } = useQuery({
    queryKey: ["auto-merges", DEFAULT_HOURS, includeUndone],
    queryFn: () => fetchAutoMerges(DEFAULT_HOURS, includeUndone),
    refetchInterval: 30_000,
  });

  const undoMutation = useMutation({
    mutationFn: ({ id, undoReason }: { id: string; undoReason: string }) =>
      undoAutoMerge(id, undoReason),
    onSuccess: (res) => {
      setConfirmingId(null);
      setReason("");
      setFeedback({
        kind: "ok",
        text: t("graph.autoMerge.undoSuccess").replace("{name}", res.restored_creative_name),
      });
      void queryClient.invalidateQueries({ queryKey: ["auto-merges"] });
      void queryClient.invalidateQueries({ queryKey: ["graph"] });
      void queryClient.invalidateQueries({ queryKey: ["review-queue"] });
      void queryClient.invalidateQueries({ queryKey: ["recommendations"] });
      void queryClient.invalidateQueries({ queryKey: ["recent-creative-ids"] });
    },
    onError: (err) => {
      setFeedback({
        kind: "err",
        text: apiErrorText(err, t) || t("graph.autoMerge.undoFailed"),
      });
    },
  });

  const totalActive = data?.total_active ?? 0;
  const totalVariants = data?.total_variants_merged ?? 0;
  const targetCount = data?.target_creative_count ?? 0;
  const items = data?.items ?? [];

  if (totalActive === 0 && !open) {
    return null;
  }

  const handleSelectTarget = (record: AutoMergeRecord) => {
    if (!record.target_creative_id) return;
    onSelectCreative(`creative:${record.target_creative_id}`);
  };

  return (
    <>
      <div className="pointer-events-auto flex items-center gap-2 rounded-lg border border-[#e5e5e5] bg-white px-3 py-1.5 text-xs text-neutral-700 shadow-sm">
        <History className="h-3.5 w-3.5 text-neutral-500" />
        <span>
          {t("graph.autoMerge.banner")
            .replace("{hours}", String(DEFAULT_HOURS))
            .replace("{variants}", String(totalVariants))
            .replace("{targets}", String(targetCount))}
        </span>
        <button
          type="button"
          onClick={() => {
            setFeedback(null);
            setOpen(true);
          }}
          className="font-medium text-neutral-900 underline underline-offset-2 hover:text-neutral-600"
        >
          {t("graph.autoMerge.viewDetails")}
        </button>
      </div>

      {open ? (
        <div className="pointer-events-auto fixed inset-y-0 right-0 z-40 flex w-[420px] max-w-[92vw] flex-col border-l border-[#e5e5e5] bg-white shadow-lg">
          <div className="flex items-center justify-between border-b border-[#e5e5e5] px-4 py-3">
            <div>
              <h2 className="text-sm font-semibold text-neutral-900">
                {t("graph.autoMerge.drawerTitle")}
              </h2>
              <p className="mt-0.5 text-[11px] text-neutral-500">
                {t("graph.autoMerge.drawerHint")}
              </p>
            </div>
            <button
              type="button"
              aria-label={t("common.close")}
              onClick={() => setOpen(false)}
              className="rounded p-1 text-neutral-500 hover:bg-neutral-100 hover:text-neutral-900"
            >
              <X className="h-4 w-4" />
            </button>
          </div>

          <div className="flex items-center justify-between border-b border-[#f0f0f0] px-4 py-2 text-[11px] text-neutral-500">
            <span>
              {t("graph.autoMerge.activeCount").replace("{count}", String(totalActive))}
            </span>
            <label className="flex cursor-pointer items-center gap-1.5 select-none">
              <input
                type="checkbox"
                checked={includeUndone}
                onChange={(e) => setIncludeUndone(e.target.checked)}
                className="h-3 w-3 rounded border-neutral-300"
              />
              {t("graph.autoMerge.showUndone")}
            </label>
          </div>

          {feedback ? (
            <div
              className={
                feedback.kind === "ok"
                  ? "border-b border-[#e5e5e5] bg-neutral-50 px-4 py-2 text-xs text-neutral-800"
                  : "border-b border-red-200 bg-red-50 px-4 py-2 text-xs text-red-700"
              }
            >
              {feedback.text}
            </div>
          ) : null}

          <div className="flex-1 space-y-2 overflow-y-auto p-4">
            {items.length === 0 ? (
              <p className="py-8 text-center text-xs text-neutral-400">
                {t("graph.autoMerge.empty")}
              </p>
            ) : (
              items.map((record) => {
                const isConfirming = confirmingId === record.id;
                const isUndone = Boolean(record.undone_at);
                return (
                  <div
                    key={record.id}
                    className="rounded-lg border border-[#e5e5e5] bg-white p-3 text-xs"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="rounded bg-neutral-100 px-1.5 py-0.5 text-[10px] font-medium text-neutral-700">
                        {record.kind === "cluster"
                          ? t("graph.autoMerge.kindCluster")
                          : t("graph.autoMerge.kindMerge")}
                      </span>
                      <span className="text-[11px] text-neutral-400">
                        {formatTime(record.created_at)}
                      </span>
                    </div>

                    <div className="mt-2 space-y-1">
                      <p className="break-all text-neutral-600">
                        <span className="text-neutral-400">{t("graph.autoMerge.source")}: </span>
                        {record.source_creative_name || "—"}
                      </p>
                      <p className="break-all font-medium text-neutral-900">
                        <span className="font-normal text-neutral-400">
                          {t("graph.autoMerge.target")}:{" "}
                        </span>
                        {record.target_creative_id ? (
                          <button
                            type="button"
                            onClick={() => handleSelectTarget(record)}
                            className="text-left underline decoration-neutral-300 underline-offset-2 hover:decoration-neutral-900"
                          >
                            {record.target_creative_name}
                          </button>
                        ) : (
                          record.target_creative_name
                        )}
                        <span className="ml-1.5 font-normal text-neutral-400">
                          ({t("graph.autoMerge.variantCount").replace(
                            "{n}",
                            String(record.moved_variant_count),
                          )})
                        </span>
                      </p>
                      {record.evidence ? (
                        <p className="text-[11px] text-neutral-500">{record.evidence}</p>
                      ) : null}
                    </div>

                    <div className="mt-2.5 flex items-center justify-end gap-2">
                      {isUndone ? (
                        <span className="inline-flex items-center gap-1 text-[11px] text-neutral-500">
                          <Check className="h-3 w-3" />
                          {t("graph.autoMerge.undoneBadge")}
                        </span>
                      ) : !record.can_undo ? (
                        <span className="text-[11px] text-neutral-400">
                          {t("graph.autoMerge.cannotUndo")}
                        </span>
                      ) : isConfirming ? (
                        <div className="w-full space-y-2 border-t border-[#f0f0f0] pt-2">
                          <input
                            type="text"
                            value={reason}
                            onChange={(e) => setReason(e.target.value)}
                            placeholder={t("graph.autoMerge.reasonPlaceholder")}
                            className="w-full rounded border border-[#e5e5e5] px-2 py-1 text-xs focus:border-neutral-900 focus:outline-none"
                          />
                          <div className="flex items-center justify-end gap-1.5">
                            <Button
                              size="sm"
                              variant="ghost"
                              disabled={undoMutation.isPending}
                              onClick={() => {
                                setConfirmingId(null);
                                setReason("");
                              }}
                            >
                              {t("common.cancel")}
                            </Button>
                            <Button
                              size="sm"
                              variant="destructive"
                              disabled={undoMutation.isPending}
                              onClick={() =>
                                undoMutation.mutate({
                                  id: record.id,
                                  undoReason: reason.trim(),
                                })
                              }
                            >
                              {undoMutation.isPending
                                ? t("graph.autoMerge.undoing")
                                : t("graph.autoMerge.confirmUndo")}
                            </Button>
                          </div>
                        </div>
                      ) : (
                        <Button
                          size="sm"
                          variant="outline"
                          onClick={() => {
                            setFeedback(null);
                            setConfirmingId(record.id);
                            setReason("");
                          }}
                        >
                          <RotateCcw className="mr-1 h-3 w-3" />
                          {t("graph.autoMerge.undoButton")}
                        </Button>
                      )}
                    </div>
                  </div>
                );
              })
            )}
          </div>
        </div>
      ) : null}
    </>
  );
}
