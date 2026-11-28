import {
  UPLOAD_MAX_BYTES,
  isAcceptedFile,
  skippedReasonText,
  useUploadStore,
  warningText,
  type UploadItem,
  type UploadStatus,
} from "../stores/uploadStore";

export {
  UPLOAD_MAX_BYTES,
  isAcceptedFile,
  skippedReasonText,
  warningText,
  type UploadItem,
  type UploadStatus,
};

/**
 * Upload manager backed by a persistent Zustand store so switching routes
 * keeps progress intact and prevents duplicate concurrent queues.
 */
export function useUpload() {
  const items = useUploadStore((state) => state.items);
  const addFiles = useUploadStore((state) => state.addFiles);
  const clearFinished = useUploadStore((state) => state.clearFinished);

  return { items, addFiles, clearFinished };
}
