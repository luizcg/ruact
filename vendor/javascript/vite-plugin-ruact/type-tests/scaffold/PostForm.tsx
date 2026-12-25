"use client";

// Post form — shared by `new` (initial == null) and `edit` (initial
// == the serialized record). Each field renders the shadcn control mapped to its
// attribute type (Input / Textarea / Switch / Select), labelled, with the FR98
// server error beneath it. A field with an error is marked `aria-invalid` and
// described by its messages (`aria-describedby`); a `references` field also
// shows what Rails reports on the association (a required `belongs_to` reports
// on `author`, not `author_id`). Submits through the v2 action
// accessors: createPost (POST /posts) or updatePost (PATCH /posts/:id). On
// success the controller drives navigation SERVER-SIDE via `redirect_to`
// (the `$redirect` the runtime follows) — there is no client URL building here.
// On a validation failure the SAME response carries the FR98 attribute-keyed
// `errors` map, surfaced inline per field (the client stays on the form).
// A request that fails gives the form back with the draft and a message
// saying whether the record may already be saved.
//
// The `@/components/ui/*` primitives below are installed by Story 10.5; a freshly
// scaffolded app will not resolve them until then (the live demo is Story 10.7).
//
// Client-side validation is intentionally NOT here — it is server-only with a
// full round-trip (Story 10.6 adds the model-validation bridge). The controlled
// `useState` keeps this dependency-free; to adopt rich client validation later,
// swap the controlled state for react-hook-form's `useForm` + shadcn `<Form>` and
// feed these same FR98 `errors` into `setError` per key (opt-in — not the default).
import { useState, type FormEvent } from "react";
import { createPost, updatePost } from "@/.ruact/server-functions";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Switch } from "@/components/ui/switch";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";

type PostRow = { id: number; title: string | null; body: string | null; published: boolean | null; views: number | null; published_on: string | null; published_at: string | null; author_id: number | null };

type SaveFailure = { message: string; mayBeSaved: boolean };

// FR100 — opt-in call-site contract: `initial` is OPTIONAL (`new` omits it,
// `edit` passes the serialized record); each `references` field adds an
// optional `<name>Options` prop the new/edit views pass. A typo'd prop name
// fails at preprocess time instead of silently arriving as `undefined`.
export const __ruactContract = {
  props: { initial: "optional", authorOptions: "optional" },
};

// A save that fails rejects: with the response's `status` when the server
// answered with an error, without one when no response came back or a
// successful one could not be read. Without a status, or with a 408 or a 5xx,
// the server may have saved the record before the failure; any other status
// means it refused the request. (The form's own names start with `__`: a
// column's state variable never does.)
function __saveFailure(error: unknown, editing: boolean): SaveFailure {
  const status =
    error != null && typeof error === "object" && typeof (error as { status?: unknown }).status === "number"
      ? (error as { status: number }).status
      : null;
  if (status !== null && status !== 408 && status < 500) {
    return { message: `The server rejected the request (status ${status}).`, mayBeSaved: false };
  }
  const cause = status === null ? "The server did not confirm the save" : `The server answered ${status}`;
  const what = editing ? "your changes" : "the post";
  return { message: `${cause}: ${what} may already be saved.`, mayBeSaved: true };
}

export function PostForm({ initial = null, authorOptions = [] }: { initial?: PostRow | null; authorOptions?: { id: number; label: string }[] }) {
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [title, setTitle] = useState(String(initial?.title ?? ""));
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [body, setBody] = useState(String(initial?.body ?? ""));
  const [published, setPublished] = useState(Boolean(initial?.published ?? false));
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [views, setViews] = useState(String(initial?.views ?? ""));
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [publishedOn, setPublishedOn] = useState(String(initial?.published_on ?? ""));
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [publishedAt, setPublishedAt] = useState(String(initial?.published_at ?? ""));
  // String-valued state: native/shadcn controls bind `string` (numbers + refs
  // arrive on the row as numbers, so coerce here). The controller re-coerces.
  const [authorId, setAuthorId] = useState(String(initial?.author_id ?? ""));
  // FR98 — keyed { [attr]: string[] }; `{}` means "no errors" (always present).
  const [errors, setErrors] = useState<Record<string, string[]>>({});
  const [saving, setSaving] = useState(false);
  // A request that failed: what the form says about it (null: none).
  const [__failure, __setFailure] = useState<SaveFailure | null>(null);

  async function handleSubmit(event: FormEvent) {
    event.preventDefault();
    setSaving(true);
    setErrors({});
    __setFailure(null);

    const payload = {
      title: title,
      body: body,
      published: published,
      views: views,
      published_on: publishedOn,
      published_at: publishedAt,
      author_id: authorId,
    };

    // On success the server returns a `$redirect` and the runtime navigates
    // away; on a validation failure we get the keyed `errors` map back instead.
    // A request that fails rejects: the form keeps the draft, says what
    // happened, and waits for the user to submit again.
    try {
      const result = (initial != null
        ? await updatePost({ id: initial.id, ...payload })
        : await createPost(payload)) as { errors?: Record<string, string[]> } | string | null;
      // A 2xx whose body is not JSON (a page from a proxy or a captive
      // portal) resolves as its text: the server did not confirm the save.
      if (typeof result === "string") {
        throw new Error("The save answered with a body that is not JSON");
      }
      if (result && result.errors) {
        setErrors(result.errors);
      }
    } catch (error) {
      globalThis.console.error(error);
      __setFailure(__saveFailure(error, initial != null));
    } finally {
      setSaving(false);
    }
  }

  // The messages for these keys of the errors map, in order. Only the map's
  // own keys count: it is a plain object, so `errors["constructor"]` would be
  // the Object function, not a field's messages.
  const errorsFor = (...attrs: string[]) =>
    attrs.flatMap((attr) => (Object.prototype.hasOwnProperty.call(errors, attr) ? errors[attr] : []));

  return (
    <form onSubmit={handleSubmit} className="mx-auto max-w-xl space-y-6 px-4 py-8">
      <h1 className="text-2xl font-semibold tracking-tight">
        {initial != null ? `Edit Post #${initial.id}` : "New Post"}
      </h1>

      {errorsFor("base").length > 0 && (
        <div className="rounded-md border border-destructive/50 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          <ul className="list-disc space-y-1 pl-4">
            {errorsFor("base").map((message, i) => (
              <li key={i}>{message}</li>
            ))}
          </ul>
        </div>
      )}

      <div className="space-y-2">
        <Label htmlFor="title">Title</Label>
        <Input
          id="title"
          type="text"
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("title").length > 0}
          aria-describedby={errorsFor("title").length > 0 ? "title-error" : undefined}
        />
        {errorsFor("title").length > 0 && (
          <div id="title-error" className="space-y-1">
            {errorsFor("title").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <Label htmlFor="body">Body</Label>
        <Textarea
          id="body"
          value={body}
          onChange={(e) => setBody(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("body").length > 0}
          aria-describedby={errorsFor("body").length > 0 ? "body-error" : undefined}
        />
        {errorsFor("body").length > 0 && (
          <div id="body-error" className="space-y-1">
            {errorsFor("body").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <div className="flex items-center gap-2">
          <Switch
            id="published"
            checked={published}
            onCheckedChange={setPublished}
            disabled={saving}
            aria-invalid={errorsFor("published").length > 0}
            aria-describedby={errorsFor("published").length > 0 ? "published-error" : undefined}
          />
          <Label htmlFor="published">Published</Label>
        </div>
        {errorsFor("published").length > 0 && (
          <div id="published-error" className="space-y-1">
            {errorsFor("published").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <Label htmlFor="views">Views</Label>
        <Input
          id="views"
          type="number"
          value={views}
          onChange={(e) => setViews(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("views").length > 0}
          aria-describedby={errorsFor("views").length > 0 ? "views-error" : undefined}
        />
        {errorsFor("views").length > 0 && (
          <div id="views-error" className="space-y-1">
            {errorsFor("views").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <Label htmlFor="published_on">Published on</Label>
        <Input
          id="published_on"
          type="date"
          value={publishedOn}
          onChange={(e) => setPublishedOn(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("published_on").length > 0}
          aria-describedby={errorsFor("published_on").length > 0 ? "published_on-error" : undefined}
        />
        {errorsFor("published_on").length > 0 && (
          <div id="published_on-error" className="space-y-1">
            {errorsFor("published_on").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <Label htmlFor="published_at">Published at</Label>
        <Input
          id="published_at"
          type="datetime-local"
          value={publishedAt}
          onChange={(e) => setPublishedAt(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("published_at").length > 0}
          aria-describedby={errorsFor("published_at").length > 0 ? "published_at-error" : undefined}
        />
        {errorsFor("published_at").length > 0 && (
          <div id="published_at-error" className="space-y-1">
            {errorsFor("published_at").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <Label htmlFor="author_id">Author</Label>
        {/* Eager <Select> of controller-provided options (ivar → `authorOptions` prop),
            capped at the generator's REFERENCE_OPTIONS_LIMIT. For a parent set
            larger than that, swap this for a server-search combobox backed by a
            parent-options read query (opt-in follow-up — that query is out of this
            scaffold's scope since the parent model isn't scaffolded here). */}
        <Select
          value={authorId}
          onValueChange={setAuthorId}
          disabled={saving}
        >
          <SelectTrigger
            id="author_id"
            aria-invalid={errorsFor("author_id", "author").length > 0}
            aria-describedby={errorsFor("author_id", "author").length > 0 ? "author_id-error" : undefined}
          >
            <SelectValue placeholder="Select author" />
          </SelectTrigger>
          <SelectContent>
            {authorOptions.map((option) => (
              <SelectItem key={option.id} value={String(option.id)}>
                {option.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
        {errorsFor("author_id", "author").length > 0 && (
          <div id="author_id-error" className="space-y-1">
            {errorsFor("author_id", "author").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
        )}
      </div>

      {__failure != null && (
        <p role="alert" className="rounded-md border border-destructive/50 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {__failure.message}
          {__failure.mayBeSaved && initial == null && (
            <span>
              {" "}Check the <a href="/posts" target="_blank" rel="noopener" className="underline">list of posts</a> (it opens in a new tab) before you submit again, or it may be saved twice.
            </span>
          )}
        </p>
      )}

      <div className="flex items-center gap-3 pt-2">
        <Button type="submit" disabled={saving}>
          {saving ? "Saving…" : initial != null ? "Update post" : "Create post"}
        </Button>
        <Button variant="outline" asChild>
          <a href={initial != null ? `/posts/${initial.id}` : "/posts"}>Cancel</a>
        </Button>
      </div>
    </form>
  );
}
