// Issue #116 — shadcn/ui's Badge, typed as shadcn types it (see table.d.ts).
import type { ComponentProps, JSX } from "react";

export declare function Badge(
  props: ComponentProps<"span"> & {
    variant?: "default" | "secondary" | "destructive" | "outline";
    asChild?: boolean;
  },
): JSX.Element;
