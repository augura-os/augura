import { beforeEach, describe, expect, it, vi } from "vitest";
import type { UploadResponse } from "@shared";

const mocks = vi.hoisted(() => ({
  uploadFile: vi.fn(),
}));

vi.mock("../services/api", () => ({
  uploadFile: mocks.uploadFile,
}));

import { resetUploadStoreForTests, useUploadStore } from "./uploadStore";

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

describe("uploadStore", () => {
  beforeEach(() => {
    mocks.uploadFile.mockReset();
    resetUploadStoreForTests();
  });

  it("skips duplicate filenames already queued or uploading without calling uploadFile twice", async () => {
    const first = deferred<UploadResponse>();
    mocks.uploadFile.mockReturnValueOnce(first.promise);

    const fileA = new File(["aaa"], "KS_EN-hero-01.mp4", { type: "video/mp4" });
    const fileB = new File(["aaa"], "KS_EN-hero-01.mp4", { type: "video/mp4" });

    useUploadStore.getState().addFiles([fileA]);
    await Promise.resolve();
    // 模拟切换页面再回来后再次拖入同名文件（首个还在上传中）
    useUploadStore.getState().addFiles([fileB]);

    const items = useUploadStore.getState().items;
    expect(items).toHaveLength(2);
    expect(items[0].status).toBe("uploading");
    expect(items[1].status).toBe("skipped");
    expect(mocks.uploadFile).toHaveBeenCalledTimes(1);

    first.resolve({
      uploaded: [
        {
          id: "a1",
          filename: "KS_EN-hero-01.mp4",
          file_type: "video",
          thumbnail_url: null,
          created_at: "2026-11-28T00:00:00Z",
          analysis_status: "pending",
          creative_name: null,
          confidence: null,
          lifecycle_state: null,
        },
      ],
      skipped: [],
      warnings: [],
    });
    await Promise.resolve();
    await Promise.resolve();

    expect(useUploadStore.getState().items[0].status).toBe("success");
  });

  it("persists active upload items across independent store reads", async () => {
    const pending = deferred<UploadResponse>();
    mocks.uploadFile.mockReturnValueOnce(pending.promise);

    const file = new File(["bbb"], "KS_KR-hero-02.mp4", { type: "video/mp4" });
    useUploadStore.getState().addFiles([file]);
    await Promise.resolve();

    // 模拟组件卸载后重新挂载读取同一个 store
    const snapshot = useUploadStore.getState().items;
    expect(snapshot).toHaveLength(1);
    expect(snapshot[0].file.name).toBe("KS_KR-hero-02.mp4");
    expect(snapshot[0].status).toBe("uploading");

    useUploadStore.getState().clearFinished();
    expect(useUploadStore.getState().items).toHaveLength(1);
  });
});
