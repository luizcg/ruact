// Issue #116 — the shadcn/ui `table` parts, typed as shadcn types them, for
// the type check ./run makes of the components the guide's steps edit. The
// app's own stand-ins (plain untyped elements) serve the browser check.
import type { ComponentProps, JSX } from "react";

export declare function Table(props: ComponentProps<"table">): JSX.Element;
export declare function TableHeader(props: ComponentProps<"thead">): JSX.Element;
export declare function TableBody(props: ComponentProps<"tbody">): JSX.Element;
export declare function TableRow(props: ComponentProps<"tr">): JSX.Element;
export declare function TableHead(props: ComponentProps<"th">): JSX.Element;
export declare function TableCell(props: ComponentProps<"td">): JSX.Element;
