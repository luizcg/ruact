// Issue #116 — shadcn/ui's dropdown menu parts (Radix), typed as shadcn types
// them (see table.d.ts).
import type { ComponentProps, JSX, ReactNode } from "react";

export declare function DropdownMenu(props: {
  children?: ReactNode;
  open?: boolean;
  defaultOpen?: boolean;
  onOpenChange?: (open: boolean) => void;
}): JSX.Element;
export declare function DropdownMenuTrigger(props: ComponentProps<"button"> & { asChild?: boolean }): JSX.Element;
export declare function DropdownMenuContent(
  props: ComponentProps<"div"> & { align?: "start" | "center" | "end"; sideOffset?: number },
): JSX.Element;
export declare function DropdownMenuItem(
  props: Omit<ComponentProps<"div">, "onSelect"> & {
    asChild?: boolean;
    inset?: boolean;
    variant?: "default" | "destructive";
    onSelect?: (event: Event) => void;
  },
): JSX.Element;
