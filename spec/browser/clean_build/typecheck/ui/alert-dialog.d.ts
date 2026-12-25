// Issue #116 — shadcn/ui's AlertDialog parts (Radix), typed as shadcn types
// them (see table.d.ts).
import type { ComponentProps, JSX, ReactNode } from "react";

export declare function AlertDialog(props: {
  children?: ReactNode;
  open?: boolean;
  defaultOpen?: boolean;
  onOpenChange?: (open: boolean) => void;
}): JSX.Element;
export declare function AlertDialogContent(props: ComponentProps<"div">): JSX.Element;
export declare function AlertDialogHeader(props: ComponentProps<"div">): JSX.Element;
export declare function AlertDialogFooter(props: ComponentProps<"div">): JSX.Element;
export declare function AlertDialogTitle(props: ComponentProps<"h2">): JSX.Element;
export declare function AlertDialogDescription(props: ComponentProps<"p">): JSX.Element;
export declare function AlertDialogCancel(props: ComponentProps<"button"> & { asChild?: boolean }): JSX.Element;
export declare function AlertDialogAction(props: ComponentProps<"button"> & { asChild?: boolean }): JSX.Element;
