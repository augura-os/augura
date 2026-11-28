import { create } from "zustand";
import type { SkippedFile, UploadWarning } from "@shared";
import { uploadFile } from "../services/api";
import { apiErrorText } from "../lib/apiErrorText";
import { getLang, translate } from "../lib/i18n";

export type UploadStatus = "queued" | "uploading" | "success" | "skipped" | "error";

export interface UploadItem {
  id: string;
  file: File;
  status: UploadStatus;
  progress: number;
  message: string;
}

const ACCEPTED_EXTENSIONS = ["mp4", "mov", "qt", "png", "jpg", "jpeg", "xlsx", "xls"];

// Mirrors the backend default (Settings.upload_max_bytes, 1 GiB).
export const UPLOAD_MAX_BYTES = 1024 * 1024 * 1024;

export function isAcceptedFile(file: File): boolean {
  const ext = file.name.split(".").pop()?.toLowerCase() ?? "";
  return ACCEPTED_EXTENSIONS.includes(ext);
}

/** 跳过原因：优先按 code 查 upload.skip.* 模板；缺码/缺模板回退后端 reason。 */
export function skippedReasonText(skipped: SkippedFile): string {
  const code = skipped.code?.replace(/^upload_/, "") ?? "";
  const key = `upload.skip.${code}`;
  const template = code ? translate(key) : key;
  return template !== key ? template : skipped.reason;
}

/** 重叠警告：优先按 code 查 upload.warning.* 模板插值；回退后端 message。 */
export function warningText(warning: UploadWarning): string {
  const key = `upload.warning.${warning.code.replace(/^upload_/, "")}`;
  const template = translate(key);
  if (template === key) return warning.message;
  const params = warning.params ?? {};
  const files = Array.isArray(params.files) ? params.files.map(String) : [];
  const filesText =
    getLang() === "zh"
      ? files.map((name) => `《${name}》`).join("、")
      : files.map((name) => `"${name}"`).join(", ");
  return template
    .replace("{filename}", String(params.filename ?? ""))
    .replace("{files}", filesText)
    .replace("{date_min}", String(params.date_min ?? ""))
    .replace("{date_max}", String(params.date_max ?? ""))
    .replace("{rows}", String(params.rows ?? ""));
}

function initialState(
  file: File,
  inFlightNames: Set<string>,
): Pick<UploadItem, "status" | "progress" | "message"> {
  if (!isAcceptedFile(file)) {
    return { status: "error", progress: 0, message: "Unsupported file type" };
  }
  if (file.size > UPLOAD_MAX_BYTES) {
    return {
      status: "error",
      progress: 0,
      message: translate("upload.tooLarge").replace("{n}", "1 GB"),
    };
  }
  if (inFlightNames.has(file.name)) {
    return {
      status: "skipped",
      progress: 100,
      message: skippedReasonText({
        filename: file.name,
        reason: "库中已存在同名素材",
        code: "upload_duplicate",
      }),
    };
  }
  return { status: "queued", progress: 0, message: "" };
}

// 模块级串行队列：切出 /upload 再回来仍延续同一条上传链，不会在后台并发双传。
let uploadQueue: Promise<void> = Promise.resolve();

interface UploadStoreState {
  items: UploadItem[];
  addFiles: (files: File[]) => void;
  clearFinished: () => void;
}

function patchItem(id: string, patch: Partial<UploadItem>) {
  useUploadStore.setState((state) => ({
    items: state.items.map((item) => (item.id === id ? { ...item, ...patch } : item)),
  }));
}

async function uploadOne(id: string, file: File) {
  patchItem(id, { status: "uploading", progress: 0 });
  try {
    const result = await uploadFile(file, (percent) => {
      patchItem(id, { progress: percent });
    });
    if (result.uploaded.length === 0 && result.skipped.length > 0) {
      patchItem(id, {
        status: "skipped",
        progress: 100,
        message: skippedReasonText(result.skipped[0]),
      });
      return;
    }
    const skippedNote = result.skipped.length > 0 ? `, ${result.skipped.length} skipped` : "";
    const warningNote = result.warnings.length > 0 ? ` · ⚠️ ${warningText(result.warnings[0])}` : "";
    patchItem(id, {
      status: "success",
      progress: 100,
      message: `Created ${result.uploaded.length} asset${result.uploaded.length === 1 ? "" : "s"}${skippedNote}${warningNote}`,
    });
  } catch (error) {
    patchItem(id, {
      status: "error",
      message: apiErrorText(error, translate) || "Upload failed",
    });
  }
}

export const useUploadStore = create<UploadStoreState>()((set, get) => ({
  items: [],
  addFiles: (files) => {
    const inFlightNames = new Set(
      get()
        .items.filter((item) => item.status === "queued" || item.status === "uploading")
        .map((item) => item.file.name),
    );
    const next: UploadItem[] = files.map((file) => {
      const init = initialState(file, inFlightNames);
      if (init.status === "queued") {
        inFlightNames.add(file.name);
      }
      return {
        id: crypto.randomUUID(),
        file,
        ...init,
      };
    });
    set((state) => ({ items: [...state.items, ...next] }));
    for (const item of next) {
      if (item.status === "queued") {
        uploadQueue = uploadQueue.then(() => uploadOne(item.id, item.file));
      }
    }
  },
  clearFinished: () => {
    set((state) => ({
      items: state.items.filter(
        (item) => item.status === "queued" || item.status === "uploading",
      ),
    }));
  },
}));

export function resetUploadStoreForTests() {
  uploadQueue = Promise.resolve();
  useUploadStore.setState({ items: [] });
}
