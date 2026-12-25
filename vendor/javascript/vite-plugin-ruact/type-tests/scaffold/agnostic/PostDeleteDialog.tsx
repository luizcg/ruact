"use client";

// Post delete confirmation, on the native <dialog> element (no design
// system). The list owns `open` and passes `onConfirm`, which calls
// destroyPost and reports `{ ok, error? }`. On success the list closes the
// dialog and drops the row; on failure the dialog stays open with the message
// (the exception's in development, a generic one in production). Cancel closes
// it without deleting, and so does Escape: the dialog's `close` event tells the
// list through `onOpenChange(false)`.
import { useEffect, useRef, useState } from "react";

// The props an ERB view would pass. PostList renders this dialog itself, so
// ruact has no view tag to check against them.
export const __ruactContract = {
  props: { post: "required" },
};

export function PostDeleteDialog({
  open,
  onOpenChange,
  post,
  onConfirm,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  post: { title: string | null };
  onConfirm: () => Promise<{ ok: boolean; error?: string }>;
}) {
  const dialogRef = useRef<HTMLDialogElement | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Drive the native <dialog> modal state off the controlled `open` prop.
  useEffect(() => {
    const node = dialogRef.current;
    if (!node) return;
    if (open && !node.open) node.showModal();
    if (!open && node.open) node.close();
  }, [open]);

  async function handleConfirm(event: { preventDefault: () => void }) {
    // The list closes the dialog after a success; a failure leaves it open.
    event.preventDefault();
    setError(null);
    setSubmitting(true);
    const res = await onConfirm();
    setSubmitting(false);
    if (!res.ok) {
      setError(res.error ?? "Could not delete this post");
    }
  }

  return (
    <dialog ref={dialogRef} onClose={() => onOpenChange(false)}>
      <h2>Delete “{String(post.title ?? "")}”?</h2>
      <p>This action cannot be undone.</p>
      {error && <p>{error}</p>}
      <p>
        <button type="button" onClick={() => onOpenChange(false)} disabled={submitting}>
          Cancel
        </button>
        {" "}
        <button type="button" onClick={handleConfirm} disabled={submitting}>
          {submitting ? "Deleting…" : "Delete"}
        </button>
      </p>
    </dialog>
  );
}
