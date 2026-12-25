// Issue #116 — shadcn/ui's Button, typed as shadcn types it (see table.d.ts).
import type { ComponentProps, JSX } from "react";

export declare function Button(
  props: ComponentProps<"button"> & {
    variant?: "default" | "destructive" | "outline" | "secondary" | "ghost" | "link";
    size?: "default" | "sm" | "lg" | "icon";
    asChild?: boolean;
  },
): JSX.Element;
