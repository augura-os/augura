import { useMemo } from "react";
import { Link } from "react-router-dom";
import { useUpload } from "../hooks/useUpload";
import { useSettings, useUpdateSettings } from "../hooks/useSettings";
import { DropZone } from "../components/upload/DropZone";
import { UploadFileList } from "../components/upload/UploadFileList";
import { Button } from "../components/ui/button";
import { useT } from "../lib/i18n";

const PREFIX_RE = /^([A-Z][A-Z0-9_]{1,7})[-_]/;

export default function UploadPage() {
  const t = useT();
  const { items, addFiles, clearFinished } = useUpload();
  const { data: settings } = useSettings();
  const updateSettings = useUpdateSettings();
  const doneCount = items.filter((item) => item.status === "success").length;
  const uploading = items.some((item) => item.status === "uploading" || item.status === "queued");

  const candidatePrefixes = useMemo(() => {
    if (!settings) return [];
    const configured = new Set(settings.market_prefixes.map((p) => p.toUpperCase()));
    const knownCodes = new Set([...Object.keys(settings.market_codes ?? {}), "EN"]);
    const counts = new Map<string, number>();
    for (const item of items) {
      const match = PREFIX_RE.exec(item.file.name.trim());
      if (!match) continue;
      const prefix = match[1].toUpperCase();
      if (configured.has(prefix) || !/^[A-Z_]{2,8}$/.test(prefix)) continue;
      counts.set(prefix, (counts.get(prefix) ?? 0) + 1);
    }
    return [...counts.entries()]
      .filter(([prefix, count]) => {
        if (count >= 2) return true;
        for (let size = Math.min(prefix.length, 4); size >= 2; size--) {
          if (knownCodes.has(prefix.slice(-size))) return true;
        }
        return false;
      })
      .map(([prefix]) => prefix);
  }, [items, settings]);

  const enablePrefix = (prefix: string) => {
    if (!settings) return;
    if (settings.market_prefixes.includes(prefix)) return;
    updateSettings.mutate({ market_prefixes: [...settings.market_prefixes, prefix] });
  };

  return (
    <div className="h-full overflow-y-auto">
      <div className="mx-auto max-w-3xl space-y-6 p-8">
        <header>
          <h1 className="text-lg font-semibold text-neutral-900">{t("upload.title")}</h1>
          <p className="mt-1 text-sm text-neutral-500">
            {t("upload.subtitle")} {t("upload.maxSizeNote").replace("{n}", "1 GB")}
          </p>
          <p className="mt-1.5 rounded-md bg-amber-50 px-2.5 py-1.5 text-xs text-amber-800">
            {t("upload.fbNoteA")}
            <span className="font-medium">{t("upload.fbName")}</span>
            {t("upload.fbNoteB")}
          </p>
        </header>

        {settings && !settings.api_key_set ? (
          <div className="flex items-center justify-between gap-3 rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-800">
            <span>{t("upload.missingAiKey")}</span>
            <Link
              to="/settings?section=ai"
              className="shrink-0 font-medium underline underline-offset-2 hover:text-amber-950"
            >
              {t("upload.goSettings")}
            </Link>
          </div>
        ) : null}

        <DropZone onFiles={addFiles} />

        {candidatePrefixes.length > 0 ? (
          <div className="flex flex-wrap items-center gap-2 rounded-lg border border-sky-200 bg-sky-50 px-3 py-2 text-xs text-sky-900">
            <span>{t("upload.detectedPrefixes")}</span>
            {candidatePrefixes.map((prefix) => (
              <button
                key={prefix}
                type="button"
                disabled={updateSettings.isPending}
                onClick={() => enablePrefix(prefix)}
                className="rounded-md bg-white px-2 py-0.5 font-medium text-sky-700 ring-1 ring-sky-300 transition hover:bg-sky-100 disabled:opacity-40"
              >
                + {prefix}
              </button>
            ))}
          </div>
        ) : null}

        <UploadFileList items={items} />

        <div className="flex flex-wrap items-center gap-4">
          {doneCount > 0 ? (
            <>
              <Link
                to="/assets"
                className="text-sm font-medium text-neutral-900 underline underline-offset-2 hover:text-neutral-600"
              >
                {t("upload.viewUploaded")
                  .replace("{n}", String(doneCount))
                  .replace("{s}", doneCount === 1 ? "" : "s")}
              </Link>
              <Link
                to="/graph"
                className="text-sm font-medium text-emerald-700 underline underline-offset-2 hover:text-emerald-900"
              >
                {t("upload.goGraph")}
              </Link>
            </>
          ) : null}
          {items.length > 0 && !uploading ? (
            <Button size="sm" variant="ghost" onClick={clearFinished}>
              {t("upload.clearList")}
            </Button>
          ) : null}
        </div>
      </div>
    </div>
  );
}
