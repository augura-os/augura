import { useState } from "react";
import { useNavigate } from "react-router-dom";
import type { AiTestResult, EmbeddingBackend } from "@shared";
import { Dialog } from "../ui/dialog";
import { Button } from "../ui/button";
import { Input } from "../ui/input";
import { Label } from "../ui/label";
import { useSettings, useUpdateSettings } from "../../hooks/useSettings";
import { testAiConnection } from "../../services/api";
import { aiTestResultText, apiErrorText } from "../../lib/apiErrorText";
import { useT } from "../../lib/i18n";
import { cn } from "../../lib/utils";

const GENRE_VALUES = [
  "casual_slg",
  "idle_tycoon",
  "merge2",
  "rpg",
  "match3",
  "other",
] as const;

const PROVIDER_PRESETS = [
  {
    id: "openai",
    labelKey: "settings.preset.openai.label",
    base_url: "https://api.openai.com/v1",
    vision_model: "gpt-4o",
    embedding_model: "text-embedding-3-small",
    embedding_backend: "provider" as EmbeddingBackend,
  },
  {
    id: "kimi",
    labelKey: "settings.preset.kimi.label",
    base_url: "https://api.moonshot.cn/v1",
    vision_model: "kimi-k2.5",
    embedding_model: "",
    embedding_backend: "local" as EmbeddingBackend,
  },
  {
    id: "kimi-coding",
    labelKey: "settings.preset.kimi-coding.label",
    base_url: "https://api.kimi.com/coding/v1",
    vision_model: "kimi-for-coding",
    embedding_model: "",
    embedding_backend: "local" as EmbeddingBackend,
  },
] as const;

/**
 * 首启引导（两步向导）：Step 1 品类定阈值/先验；Step 2 一键填预设 + 实时测连 AI Key。
 */
export function OnboardingDialog() {
  const t = useT();
  const navigate = useNavigate();
  const { data, isLoading } = useSettings();
  const updateMutation = useUpdateSettings();
  const [step, setStep] = useState<1 | 2>(1);
  const [selected, setSelected] = useState<string>("");
  const [baseUrl, setBaseUrl] = useState("https://api.openai.com/v1");
  const [visionModel, setVisionModel] = useState("gpt-4o");
  const [embeddingModel, setEmbeddingModel] = useState("text-embedding-3-small");
  const [embeddingBackend, setEmbeddingBackend] = useState<EmbeddingBackend>("provider");
  const [apiKey, setApiKey] = useState("");
  const [testing, setTesting] = useState(false);
  const [testResult, setTestResult] = useState<AiTestResult | null>(null);

  const open = !isLoading && data !== undefined && data.project_category === "";
  if (!open) return null;

  const saveGenreOnly = (genre: string) => {
    updateMutation.mutate({ project_category: genre });
  };

  const onTest = () => {
    setTesting(true);
    setTestResult(null);
    testAiConnection({
      vision_model: visionModel.trim() || undefined,
      base_url: baseUrl.trim() || undefined,
      api_key: apiKey.trim() || undefined,
    })
      .then((res) => setTestResult(res))
      .catch((err) =>
        setTestResult({
          ok: false,
          message: apiErrorText(err, t) || t("settings.testFailed"),
        }),
      )
      .finally(() => setTesting(false));
  };

  const onSaveAllAndUpload = () => {
    updateMutation.mutate(
      {
        project_category: selected || "other",
        ...(apiKey.trim() ? { api_key: apiKey.trim() } : {}),
        ...(baseUrl.trim() ? { base_url: baseUrl.trim() } : {}),
        ...(visionModel.trim() ? { vision_model: visionModel.trim() } : {}),
        embedding_model: embeddingModel.trim(),
        embedding_backend: embeddingBackend,
      },
      {
        onSuccess: () => {
          navigate("/upload");
        },
      },
    );
  };

  return (
    <Dialog
      open={open}
      onOpenChange={() => {}}
      title={step === 1 ? t("onboarding.title") : t("onboarding.aiStepTitle")}
    >
      {step === 1 ? (
        <div className="space-y-4">
          <p className="text-sm text-neutral-500">{t("onboarding.intro")}</p>
          <div className="grid grid-cols-2 gap-2">
            {GENRE_VALUES.map((value) => (
              <button
                key={value}
                onClick={() => setSelected(value)}
                className={cn(
                  "rounded-lg border px-3 py-2.5 text-left transition",
                  selected === value
                    ? "border-neutral-900 bg-neutral-900 text-white"
                    : "border-black/10 bg-white text-neutral-800 hover:border-neutral-400",
                )}
              >
                <p className="text-sm font-medium">{t(`onboarding.genre.${value}.label`)}</p>
                <p
                  className={cn(
                    "text-[11px]",
                    selected === value ? "text-neutral-300" : "text-neutral-400",
                  )}
                >
                  {t(`onboarding.genre.${value}.desc`)}
                </p>
              </button>
            ))}
          </div>
          <div className="space-y-1.5 rounded-lg bg-neutral-50 p-3 text-[13px] text-neutral-600">
            <p>{t("onboarding.stepsTitle")}</p>
            <p>
              {t("onboarding.step1a")}
              <span className="font-medium text-neutral-900">{t("nav.settings")}</span>
              {t("onboarding.step1b")}
            </p>
            <p>
              {t("onboarding.step2a")}
              <span className="font-medium text-neutral-900">{t("nav.upload")}</span>
              {t("onboarding.step2b")}
              <span className="font-medium text-neutral-900">{t("onboarding.facebookReport")}</span>
              {t("onboarding.step2c")}
            </p>
          </div>
          <div className="flex items-center justify-between">
            <button
              onClick={() => saveGenreOnly("other")}
              className="text-xs text-neutral-400 underline-offset-2 hover:text-neutral-600 hover:underline"
            >
              {t("onboarding.decideLater")}
            </button>
            <Button disabled={!selected || updateMutation.isPending} onClick={() => setStep(2)}>
              {t("onboarding.nextStepAi")}
            </Button>
          </div>
        </div>
      ) : (
        <div className="space-y-3">
          <p className="text-sm text-neutral-500">{t("onboarding.aiStepIntro")}</p>
          <div className="flex flex-wrap gap-1.5">
            {PROVIDER_PRESETS.map((preset) => (
              <button
                key={preset.id}
                type="button"
                onClick={() => {
                  setBaseUrl(preset.base_url);
                  setVisionModel(preset.vision_model);
                  setEmbeddingModel(preset.embedding_model);
                  setEmbeddingBackend(preset.embedding_backend);
                  setTestResult(null);
                }}
                className={cn(
                  "rounded-md border px-2.5 py-1 text-xs font-medium transition",
                  baseUrl === preset.base_url
                    ? "border-neutral-900 bg-neutral-900 text-white"
                    : "border-black/10 bg-white text-neutral-700 hover:border-neutral-400",
                )}
              >
                {t(preset.labelKey)}
              </button>
            ))}
          </div>
          <div className="space-y-1">
            <Label htmlFor="onb-key">API Key</Label>
            <Input
              id="onb-key"
              type="password"
              placeholder="sk-..."
              value={apiKey}
              onChange={(event) => setApiKey(event.target.value)}
            />
          </div>
          <div className="grid grid-cols-2 gap-2">
            <div className="space-y-1">
              <Label htmlFor="onb-url">Base URL</Label>
              <Input
                id="onb-url"
                value={baseUrl}
                onChange={(event) => setBaseUrl(event.target.value)}
              />
            </div>
            <div className="space-y-1">
              <Label htmlFor="onb-model">{t("settings.visionModel")}</Label>
              <Input
                id="onb-model"
                value={visionModel}
                onChange={(event) => setVisionModel(event.target.value)}
              />
            </div>
          </div>
          <div className="flex items-center gap-2">
            <Button
              type="button"
              size="sm"
              variant="outline"
              disabled={!apiKey.trim() || testing}
              onClick={onTest}
            >
              {testing ? t("settings.testing") : t("settings.testConnection")}
            </Button>
            {testResult ? (
              <span className={cn("text-xs", testResult.ok ? "text-emerald-600" : "text-red-600")}>
                {aiTestResultText(testResult, t)}
              </span>
            ) : null}
          </div>
          <div className="flex items-center justify-between pt-2">
            <div className="flex items-center gap-3">
              <button
                type="button"
                onClick={() => setStep(1)}
                className="text-xs text-neutral-500 hover:text-neutral-800"
              >
                {t("onboarding.back")}
              </button>
              <button
                type="button"
                disabled={updateMutation.isPending}
                onClick={() => saveGenreOnly(selected || "other")}
                className="text-xs text-neutral-400 underline-offset-2 hover:text-neutral-600 hover:underline"
              >
                {t("onboarding.skipAi")}
              </button>
            </div>
            <Button
              disabled={updateMutation.isPending || !apiKey.trim()}
              onClick={onSaveAllAndUpload}
            >
              {updateMutation.isPending ? t("common.saving") : t("onboarding.saveAndUpload")}
            </Button>
          </div>
        </div>
      )}
    </Dialog>
  );
}
