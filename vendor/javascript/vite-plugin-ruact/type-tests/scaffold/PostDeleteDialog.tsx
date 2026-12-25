"use client";

// Post delete confirmation: a shadcn/ui AlertDialog. The list owns `open`
// and passes `onConfirm`, which calls destroyPost and reports
// `{ ok, error? }`. On success the list closes the dialog and drops the row; on
// failure the dialog stays open with the message (the exception's in
// development, a generic one in production). Cancel, Escape and a click
// outside close it without deleting, and Radix gives the focus back to the
// row's Delete button.
import { useState } from "react";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";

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
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function handleConfirm(event: { preventDefault: () => void }) {
    // AlertDialogAction closes the dialog on click: keep it open while the
    // delete runs. The list closes it after a success.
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
    <AlertDialog open={open} onOpenChange={onOpenChange}>
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>Delete “{String(post.title ?? "")}”?</AlertDialogTitle>
          <AlertDialogDescription>This action cannot be undone.</AlertDialogDescription>
        </AlertDialogHeader>
        {error && <p className="text-sm text-destructive">{error}</p>}
        <AlertDialogFooter>
          {/* Cancel gets default focus (Radix) — the safe choice is the default. */}
          <AlertDialogCancel disabled={submitting}>Cancel</AlertDialogCancel>
          <AlertDialogAction
            onClick={handleConfirm}
            disabled={submitting}
            className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
          >
            {submitting ? "Deleting…" : "Delete"}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}
